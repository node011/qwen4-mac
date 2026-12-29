#!/usr/bin/env bash
# m1pro/setup.sh — M1/M2 Apple Silicon stack: Qwen4-35B-A3B Uncensored oQ2.5e on oMLX native MLX engine.
#
# Target: M1 Pro 32 GB (the main llm-setup.sh needs Splash → GPU Family 9 → M3/M4 only).
# What this builds:
#   1. oMLX 0.8.7 (DMG install — brew formula requires full Xcode)
#   2. iogpu wired limit 26 GB (persistent) — needed for weights + KV on 32 GB
#   3. Qwen4-35B-A3B-Uncensored oQ2.5e-MTP + DFlash2 draft (~29 GB disk)
#   4. Tokenizer setup (repo ships tokenizer-compat; auto_map neutralized)
#   5. oMLX settings: native MLX engine (NO Splash), 24 GB guard ceiling, 131072 ctx, port 9090
#   6. omp registration: local-omlx provider
#   7. qwen4 CLI (~/.local/bin)
#
# No Splash: M1/M2 are Apple GPU Family 7/8 — Splash requires Family 9 (M3+).
# Expected on M1 Pro 32 GB: ~35-50 tok/s, ~128k ctx (reduce to 64k if the guard rejects).
#
# Requires: Homebrew, HF token (in ~/.cache/huggingface/token or HF_TOKEN).
set -euo pipefail

# ── Hardware preflight ────────────────────────────────────────────────────────
CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "unknown")
RAM_GB=$(( $(sysctl -n hw.memsize) / 1073741824 ))
if ! echo "$CHIP" | grep -qE "M1|M2"; then
  echo "NOTE: this script targets M1/M2. Detected: $CHIP — the main llm-setup.sh (Splash) may be the right script."
fi
if [ "$RAM_GB" -lt 24 ]; then
  echo "ERROR: needs >= 24 GB RAM for the 35B model (detected ${RAM_GB} GB). Use a smaller model."
  exit 1
fi
# ─────────────────────────────────────────────────────────────────────────────

# ── tune per machine ─────────────────────────────────────────────────────────
GUARD_CEILING_GB=24   # memory guard custom ceiling (24 on 32 GB; ~18 on 24 GB)
WIRED_LIMIT_MB=26624  # iogpu.wired_limit_mb — 26 GB wired on 32 GB (~6 GB left for macOS)
CTX=131072            # context window (drop to 65536 / 32768 if the guard rejects)
PORT=9090
MODEL_REPO="studio-rizi/Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp"
MODEL_ID="Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp"
MODELS_DIR="$HOME/.omlx/models"
# ─────────────────────────────────────────────────────────────────────────────

TOKEN="${HF_TOKEN:-$(cat ~/.cache/huggingface/token 2>/dev/null || true)}"
[ -z "$TOKEN" ] && { echo "ERROR: no HF token (set HF_TOKEN or put it in ~/.cache/huggingface/token)"; exit 1; }

step() { echo; echo "── $* ─────────────────────────────────"; }

step "1/7 Homebrew deps"
brew install -q python@3.11 2>/dev/null || true

step "2/7 oMLX 0.8.7 (DMG install)"
MACOS_MAJOR=$(sw_vers -productVersion | cut -d. -f1)
if [ "$MACOS_MAJOR" -ge 26 ]; then OMLX_DMG="oMLX-0.8.7-macos26-27.dmg"; else OMLX_DMG="oMLX-0.8.7-macos15-sequoia.dmg"; fi
OMLX_URL="https://github.com/jundot/omlx/releases/download/v0.8.7/$OMLX_DMG"
OMLX_CLI="/Applications/oMLX.app/Contents/MacOS/omlx-cli"
if [ ! -f "$OMLX_CLI" ] || ! "$OMLX_CLI" --version 2>/dev/null | grep -q "0.8.7"; then
  echo "  Downloading $OMLX_DMG (~390 MB)..."
  curl -sL -m 600 "$OMLX_URL" -o /tmp/omlx-0.8.7.dmg
  hdiutil attach /tmp/omlx-0.8.7.dmg -quiet -nobrowse -mountpoint /Volumes/oMLX087
  cp -R /Volumes/oMLX087/oMLX.app /Applications/
  hdiutil detach /Volumes/oMLX087 -quiet
  rm /tmp/omlx-0.8.7.dmg
fi
ln -sf "$OMLX_CLI" /opt/homebrew/bin/omlx
omlx --version
"$OMLX_CLI" stop >/dev/null 2>&1 || true

step "3/7 iogpu wired limit (persistent)"
if ! grep -q "iogpu.wired_limit_mb" /etc/sysctl.conf 2>/dev/null; then
  echo "iogpu.wired_limit_mb=$WIRED_LIMIT_MB" | sudo tee -a /etc/sysctl.conf >/dev/null
fi
sudo sysctl "iogpu.wired_limit_mb=$WIRED_LIMIT_MB"

step "4/7 Download models (~29 GB total)"
mkdir -p "$MODELS_DIR"
dl() {  # dl <repo> <file> <dest-dir>  (plain curl — hf_transfer can serve corrupt stubs via Xet)
  local repo="$1" file="$2" dest="$3"
  if [ -s "$dest/$file" ]; then echo "  have $dest/$file"; return 0; fi
  echo "  $repo/$file"
  curl -f -L --retry 3 -H "Authorization: Bearer $TOKEN" \
    "https://huggingface.co/$repo/resolve/main/$file" -o "$dest/$file"
  local size=$(stat -f%z "$dest/$file" 2>/dev/null || echo 0)
  [ "$size" -lt 1000 ] && { echo "ERROR: $file download corrupt ($size bytes)"; exit 1; }
}

MAIN_DIR="$MODELS_DIR/$MODEL_ID"
DRAFT_DIR="$MODELS_DIR/Qwen4-35B-A3B-Dflash2"
mkdir -p "$MAIN_DIR/tokenizer-compat" "$DRAFT_DIR"

dl "$MODEL_REPO" config.json "$MAIN_DIR"
dl "$MODEL_REPO" generation_config.json "$MAIN_DIR"
dl "$MODEL_REPO" model.safetensors.index.json "$MAIN_DIR"
dl "$MODEL_REPO" preprocessor_config.json "$MAIN_DIR" || true
dl "$MODEL_REPO" tokenizer_config.json "$MAIN_DIR"
dl "$MODEL_REPO" tiktoken.model "$MAIN_DIR"
dl "$MODEL_REPO" chat_template.jinja "$MAIN_DIR"
dl "$MODEL_REPO" oq_imatrix_report.json "$MAIN_DIR" || true
for f in tokenizer.json tokenizer_config.json; do
  dl "$MODEL_REPO" "tokenizer-compat/$f" "$MAIN_DIR/tokenizer-compat"
done
# DFlash2 draft (790 MB)
dl RadixArk/Qwen4-35B-A3B-Dflash2 config.json "$DRAFT_DIR"
dl RadixArk/Qwen4-35B-A3B-Dflash2 model.safetensors "$DRAFT_DIR"

# main shards listed in the index
while IFS=$'\t' read -r repo file; do dl "$repo" "$file" "$MAIN_DIR"; done \
  < <(python3 - "$MAIN_DIR/model.safetensors.index.json" "$MODEL_REPO" <<'EOF'
import json, sys
idx = json.load(open(sys.argv[1]))
for shard in sorted(set(idx["weight_map"].values())):
    print(f"{sys.argv[2]}\t{shard}")
EOF
)

step "5/7 Tokenizer setup"
OMPYPY=/opt/homebrew/opt/omlx/libexec/bin/python3.11
"$OMPYPY" - "$MAIN_DIR" <<'EOF'
import json, sys, shutil
model_dir = sys.argv[1]
from tokenizers import Tokenizer
tok = Tokenizer.from_file(f"{model_dir}/tokenizer-compat/tokenizer.json")
probe = "The quick brown fox jumps over the lazy dog! naïve café 中文 🚀"
assert tok.decode(tok.encode(probe).ids) == probe, "tokenizer roundtrip FAILED"
print("tokenizer-compat roundtrip OK")
tc = json.load(open(f"{model_dir}/tokenizer_config.json"))
tc.pop("auto_map", None)
tc["tokenizer_class"] = "PreTrainedTokenizerFast"
json.dump(tc, open(f"{model_dir}/tokenizer_config.json", "w"), indent=2)
shutil.copy(f"{model_dir}/tokenizer_config.json", f"{model_dir}/tokenizer-compat/tokenizer_config.json")
shutil.copy(f"{model_dir}/tokenizer-compat/tokenizer.json", f"{model_dir}/tokenizer.json")
print("tokenizer_config neutralized; tokenizer.json at root + compat")
EOF

step "6/7 oMLX settings"
mkdir -p ~/.omlx
if [ ! -f ~/.omlx/settings.json ]; then
  "$OMLX_CLI" start >/dev/null 2>&1 || true; sleep 10; "$OMLX_CLI" stop >/dev/null 2>&1 || true
fi
python3 - "$PORT" "$GUARD_CEILING_GB" <<'EOF'
import json, sys, os
port, guard = int(sys.argv[1]), float(sys.argv[2])
p = os.path.expanduser("~/.omlx/settings.json")
d = json.load(open(p)) if os.path.exists(p) else {}
d.setdefault("server", {})["port"] = port
d.setdefault("memory", {}).update({
  "memory_guard_tier": "custom",
  "memory_guard_custom_ceiling_gb": guard,
  "prefill_memory_guard": True, "chunked_prefill": True,
  "soft_threshold": 0.85, "hard_threshold": 0.95,
})
json.dump(d, open(p, "w"), indent=2)
print("settings.json patched")
EOF
python3 - "$CTX" "$DRAFT_DIR" <<'EOF'
import json, sys, os
ctx, draft = int(sys.argv[1]), sys.argv[2]
p = os.path.expanduser("~/.omlx/model_settings.json")
d = json.load(open(p)) if os.path.exists(p) else {"models": {}}
m = d.setdefault("models", {}).setdefault("Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp", {})
m.pop("external_engine", None)   # native MLX engine — Splash cannot run on M1/M2
m.update({
  "dflash_draft_model": draft,
  "max_context_window": ctx,
  "qwen4_ple_ssd_offload": True,
  "mtp_enabled": True,
  "preserve_thinking": True,
  "trust_remote_code": True,
  "temperature": 1.0, "top_p": 0.95, "top_k": 20,
})
json.dump(d, open(p, "w"), indent=2)
print(f"model_settings: native MLX engine, {ctx} ctx")
EOF

step "7/7 CLI + omp registration"
mkdir -p ~/.local/bin
cat > ~/.local/bin/qwen4 <<'CLI'
#!/usr/bin/env bash
# qwen4 — start/stop the oMLX Qwen4 server (M1 Pro native-MLX stack).
set -u
PORT=9090
MODEL_ID="Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp"
OMLX_CLI="/Applications/oMLX.app/Contents/MacOS/omlx-cli"
running() { curl -s -m 2 "http://127.0.0.1:$PORT/v1/models" 2>/dev/null | grep -q "$MODEL_ID"; }
case "${1:-}" in
  start)
    if running; then echo "qwen4 already running on :$PORT"; exit 0; fi
    "$OMLX_CLI" start 2>&1 | tail -1
    echo -n "waiting for server"
    for i in $(seq 1 60); do
      if running; then echo " ok (http://127.0.0.1:$PORT/v1, $MODEL_ID)"; exit 0; fi
      echo -n "."; sleep 5
    done
    echo " timeout — check: qwen4 logs"; exit 1 ;;
  stop) "$OMLX_CLI" stop 2>&1 | tail -1 ;;
  status)
    if running; then
      CTX=$(curl -s -m 2 "http://127.0.0.1:$PORT/v1/models" | python3 -c "import json,sys; d=[m for m in json.load(sys.stdin)['data'] if m['id']=='$MODEL_ID']; print(d[0]['max_model_len'] if d else '?')" 2>/dev/null)
      echo "qwen4 RUNNING — $MODEL_ID | ${CTX:-?} ctx | http://127.0.0.1:$PORT/v1"
    else echo "qwen4 stopped"; fi ;;
  logs) tail -n 50 -f ~/.omlx/logs/server.log ;;
  *) echo "usage: qwen4 {start|stop|status|logs}"; exit 1 ;;
esac
CLI
chmod +x ~/.local/bin/qwen4

# omp provider registration (idempotent)
if [ -f ~/.omp/agent/models.yml ] && ! grep -q "local-omlx:" ~/.omp/agent/models.yml; then
  cat >> ~/.omp/agent/models.yml <<EOF

  local-omlx:
    baseUrl: http://127.0.0.1:$PORT/v1
    apiKey: local
    api: openai-completions
    models:
      - id: $MODEL_ID
        contextWindow: $CTX
EOF
fi

step "Start + validate"
qwen4 start || true
sleep 5
echo "warming (loads model)…"
curl -s -m 300 -X POST "http://127.0.0.1:$PORT/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"$MODEL_ID\",\"messages\":[{\"role\":\"user\",\"content\":\"What is 17*23? Answer with the number only.\"}],\"max_tokens\":50}" \
  | python3 -c "import json,sys; r=json.load(sys.stdin); print('reply:', (r['choices'][0]['message'].get('content') or r['choices'][0]['message'].get('reasoning_content',''))[:60], '| expected: 391')"
echo
echo "DONE. M1 Pro stack: native MLX engine | ${CTX} ctx | ${GUARD_CEILING_GB}GB guard | ${WIRED_LIMIT_MB}MB wired limit | :${PORT}"
echo "If the memory guard rejects: lower CTX to 65536 in ~/.omlx/model_settings.json and restart."
