#!/usr/bin/env bash
# llm-setup.sh — replicate the proven Qwen4/Splash local-LLM stack on another Apple Silicon Mac.
#
# Validated on: M4 Max 36 GB, macOS 26/27 — 262k ctx, ~95-120 tok/s, Splash budget 22 GB,
# SSD-streamed weights + PLE table. Works on 24 GB+ Macs (tune SPLASH_MAX_GB down).
#
# What this builds:
#   1. Splash 1.9.3 engine (incoai/tap/splash; patches the tap formula if it still ships 1.9.0)
#      — requires M3/M4 (GPU Family 9+)
#   2. oMLX 0.8.9 (DMG install — stable release with Qwen4-on-Splash support)
#   3. Qwen4-35B-A3B-Uncensored MLX oQ4e-MTP model + DFlash2 draft (HuggingFace, ~34 GB)
#   4. Tokenizer setup (the uncensored repo ships a ready tokenizer-compat — validated, not converted)
#   5. oMLX settings: Splash engine, 22 GB budget, custom 28 GB guard, port 9090, 262k ctx
#   6. omp registration: local-omlx provider, contextWindow 262144
#   7. qwen4 CLI (~/.local/bin)
#
# Model note: Chungulus/Qwen4-35B-A3B-Uncensored-MLX-oQ4e-MTP is an abliterated (uncensored)
# build with the EXACT same oQ4e-MTP quant layout as mlx-community's original (3260/3260
# tensors identical, same shards). Uncensored = no refusal friction on RCE/exploit-PoC work
# for authorized security testing. The censored original can be swapped in by changing the
# repo/id below if preferred.
#
# Requires: Homebrew, HF token (in ~/.cache/huggingface/token or exported as HF_TOKEN).
set -euo pipefail

# ── Hardware preflight ────────────────────────────────────────────────────────
# Splash requires Apple GPU Family 9 (M3 / M4). M1 and M2 will fail at runtime.
GPU_FAMILY=$(system_profiler SPDisplaysDataType 2>/dev/null | awk '/Metal Family:/{print $NF}')
CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "unknown")
RAM_GB=$(( $(sysctl -n hw.memsize) / 1073741824 ))

if [[ "$GPU_FAMILY" =~ ^[0-8]$ ]] || echo "$CHIP" | grep -qE "M1|M2"; then
  echo "ERROR: This setup requires an M3 or M4 chip (Apple GPU Family 9+)."
  echo "       Detected: $CHIP (GPU Family ${GPU_FAMILY:-unknown})"
  echo "       Splash will not start on this hardware."
  echo ""
  echo "       For M1/M2 or 32 GB Macs: see m1pro/README.md"
  exit 1
fi

if [ "$RAM_GB" -lt 36 ]; then
  echo "WARNING: This Mac has ${RAM_GB} GB RAM. The 35B model needs 36 GB."
  echo "         Continuing — but reduce SPLASH_MAX_GB below if you hit guard errors."
  echo "         (For 32 GB machines the model won't fit at all — see m1pro/README.md)"
fi
# ─────────────────────────────────────────────────────────────────────────────

# ── tune per machine ─────────────────────────────────────────────────────────
SPLASH_MAX_GB=22      # Splash RAM budget (22 on 36GB — required for oMLX DFlash2 ceiling math; ~14 on 24GB machines)
GUARD_CEILING_GB=28   # oMLX memory guard custom ceiling (28 on 36GB; ~20 on 24GB)
CTX=262144            # context window (262144 validated; up to 1048576 native)
PORT=9090
MODEL_REPO="Chungulus/Qwen4-35B-A3B-Uncensored-MLX-oQ4e-MTP"
MODEL_ID="Qwen4-35B-A3B-Uncensored-oQ4e-MTP"
MODELS_DIR="$HOME/.omlx/models"
# ─────────────────────────────────────────────────────────────────────────────

TOKEN="${HF_TOKEN:-$(cat ~/.cache/huggingface/token 2>/dev/null || true)}"
[ -z "$TOKEN" ] && { echo "ERROR: no HF token (set HF_TOKEN or put it in ~/.cache/huggingface/token)"; exit 1; }

step() { echo; echo "── $* ─────────────────────────────────"; }

step "1/7 Homebrew deps"
brew install -q python@3.11 2>/dev/null || true

step "2/7 Splash engine (1.9.3)"
brew install incoai/tap/splash 2>/dev/null || true
# Homebrew tap may lag behind releases (it shipped 1.9.0 while 1.9.3 was current).
# If the tap formula still points at 1.9.0, patch it to 1.9.3 (tarball + bottle sha256).
TAP=$(brew --repo incoai/tap 2>/dev/null || true)
if [ -n "$TAP" ] && [ -f "$TAP/Formula/splash.rb" ] && grep -q 'releases/download/1.9.0/splash-1.9.0-arm64-macos26' "$TAP/Formula/splash.rb"; then
  python3 - "$TAP/Formula/splash.rb" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('releases/download/1.9.0/splash-1.9.0-arm64-macos26.tar.gz',
              'releases/download/1.9.3/splash-1.9.3-arm64-macos26.tar.gz')
s = re.sub(r'sha256 "[0-9a-f]{64}"', 'sha256 "d6af21edb269290b286c270b1e5f9e866561f49c56eb65f7e15e3ed6d1b19756"', s, count=1)
s = s.replace('root_url "https://github.com/incoai/splash/releases/download/1.9.0"',
              'root_url "https://github.com/incoai/splash/releases/download/1.9.3"')
s = re.sub(r'arm64_tahoe: "[0-9a-f]{64}"', 'arm64_tahoe: "536caa8eac206dc71e846448093123c28139ae8e4a4477378234205c4831ede9"', s)
open(p, 'w').write(s)
PY
  brew reinstall incoai/tap/splash 2>/dev/null || true
fi
splash --version

step "3/7 oMLX 0.8.9 (DMG install — stable release with Qwen4 Splash support)"
# 0.8.9 ships as a DMG (no brew bottle, no Xcode needed). The brew formula
# requires full Xcode.app to compile — the DMG is the correct install path.
OMLX_DMG_URL="https://github.com/jundot/omlx/releases/download/v0.8.9/oMLX-0.8.9-macos26-27.dmg"
OMLX_CLI="/Applications/oMLX.app/Contents/MacOS/omlx-cli"
if [ ! -f "$OMLX_CLI" ] || ! "$OMLX_CLI" --version 2>/dev/null | grep -q "0.8.9"; then
  echo "  Downloading oMLX 0.8.9 DMG (~387 MB)..."
  curl -sL -m 900 "$OMLX_DMG_URL" -o /tmp/omlx-0.8.9.dmg
  hdiutil attach /tmp/omlx-0.8.9.dmg -quiet -nobrowse -mountpoint /Volumes/oMLX089
  cp -R /Volumes/oMLX089/oMLX.app /Applications/
  hdiutil detach /Volumes/oMLX089 -quiet
  rm /tmp/omlx-0.8.9.dmg
fi
ln -sf "$OMLX_CLI" /opt/homebrew/bin/omlx
omlx --version
omlx stop >/dev/null 2>&1 || true

step "3b/7 iogpu wired limit — persistent via LaunchDaemon (required for DFlash2 on 0.8.7+)"
# oMLX reads max_recommended_working_set_size; without raising it, DFlash2
# draft speculation is disabled and speed drops from ~104 to ~53 tok/s.
PLIST_DST="/Library/LaunchDaemons/com.local.iogpu-wired-limit.plist"
if [ ! -f "$PLIST_DST" ]; then
  sudo cp "$(dirname "$0")/com.local.iogpu-wired-limit.plist" "$PLIST_DST"
  sudo launchctl load "$PLIST_DST"
fi
sudo sysctl iogpu.wired_limit_mb=33792

step "4/7 Download models (~35 GB total)"
mkdir -p "$MODELS_DIR"
dl() {  # dl <repo> <file> <dest-dir>  (plain curl — hf_transfer serves corrupt stubs via Xet)
  local repo="$1" file="$2" dest="$3"
  if [ -s "$dest/$file" ]; then echo "  have $dest/$file"; return 0; fi
  echo "  $repo/$file"
  curl -f -L --retry 3 -H "Authorization: Bearer $TOKEN" \
    "https://huggingface.co/$repo/resolve/main/$file" -o "$dest/$file"
  # corrupt-stub check: never accept tiny "Entry not found" placeholders for big files
  local size=$(stat -f%z "$dest/$file" 2>/dev/null || echo 0)
  [ "$size" -lt 1000 ] && { echo "ERROR: $file download corrupt ($size bytes)"; exit 1; }
}

MAIN_DIR="$MODELS_DIR/$MODEL_ID"
DRAFT_DIR="$MODELS_DIR/Qwen4-35B-A3B-Dflash2"
mkdir -p "$MAIN_DIR" "$DRAFT_DIR"

# main model files (the uncensored repo ships everything needed)
dl "$MODEL_REPO" config.json "$MAIN_DIR"
dl "$MODEL_REPO" generation_config.json "$MAIN_DIR"
dl "$MODEL_REPO" model.safetensors.index.json "$MAIN_DIR"
dl "$MODEL_REPO" preprocessor_config.json "$MAIN_DIR" || true
dl "$MODEL_REPO" processor_config.json "$MAIN_DIR" || true
dl "$MODEL_REPO" tokenizer_config.json "$MAIN_DIR"
dl "$MODEL_REPO" tiktoken.model "$MAIN_DIR"
dl "$MODEL_REPO" chat_template.jinja "$MAIN_DIR"
dl "$MODEL_REPO" oq_imatrix_report.json "$MAIN_DIR" || true
# their tokenizer-compat is ready-made and validated (roundtrip-exact)
mkdir -p "$MAIN_DIR/tokenizer-compat"
curl -f -L --retry 3 -H "Authorization: Bearer $TOKEN" \
  "https://huggingface.co/$MODEL_REPO/resolve/main/tokenizer-compat/tokenizer.json" \
  -o "$MAIN_DIR/tokenizer-compat/tokenizer.json"
# DFlash2 draft (790 MB) — required by Splash for Qwen4
dl RadixArk/Qwen4-35B-A3B-Dflash2 config.json "$DRAFT_DIR"
dl RadixArk/Qwen4-35B-A3B-Dflash2 model.safetensors "$DRAFT_DIR"

# download the main shards listed by the index
while IFS=$'\t' read -r repo file; do dl "$repo" "$file" "$MAIN_DIR"; done \
  < <(python3 - "$MAIN_DIR/model.safetensors.index.json" "$MODEL_REPO" <<'EOF'
import json, sys
idx = json.load(open(sys.argv[1]))
for shard in sorted(set(idx["weight_map"].values())):
    print(f"{sys.argv[2]}\t{shard}")
EOF
)

step "5/7 Tokenizer setup"
# The uncensored repo ships a ready tokenizer-compat/tokenizer.json (validated roundtrip-exact
# on text/code/unicode) and a real chat_template.jinja — no conversion needed. We only:
#   1. verify the roundtrip (fail fast on corrupt downloads)
#   2. neutralize the custom-code auto_map in tokenizer_config.json (fast class is enough)
#   3. mirror tokenizer.json + config into root and compat dir for both lookup paths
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
# global settings: port, memory guard, Splash budget
if [ -f ~/.omlx/settings.json ]; then
  python3 - "$PORT" "$GUARD_CEILING_GB" "$SPLASH_MAX_GB" <<'EOF'
import json, sys
port, guard, splash = int(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
p = "~/.omlx/settings.json".replace("~", __import__("os").path.expanduser("~"))
d = json.load(open(p))
d["server"]["port"] = port
d.setdefault("memory", {})
d["memory"].update({"memory_guard_tier": "custom", "memory_guard_custom_ceiling_gb": guard,
                    "prefill_memory_guard": True, "chunked_prefill": True,
                    "soft_threshold": 0.85, "hard_threshold": 0.95})
d.setdefault("integrations", {})
d["integrations"]["splash_max_memory_gb"] = splash
json.dump(d, open(p, "w"), indent=2)
print("settings.json patched")
EOF
else
  omlx start >/dev/null 2>&1 || true; sleep 10; omlx stop >/dev/null 2>&1 || true
  [ -f ~/.omlx/settings.json ] || { echo "ERROR: omlx did not create settings.json"; exit 1; }
  exec bash "$0"  # re-run now that settings.json exists
fi
# model settings: Splash engine, draft, ctx
python3 - "$CTX" "$DRAFT_DIR" <<'EOF'
import json, sys, os
ctx, draft = int(sys.argv[1]), sys.argv[2]
p = os.path.expanduser("~/.omlx/model_settings.json")
d = json.load(open(p))
m = d["models"].setdefault("Qwen4-35B-A3B-Uncensored-oQ4e-MTP", {})
m.update({
  "external_engine": "splash",
  "dflash_draft_model": draft,
  "max_context_window": ctx,
  "qwen4_ple_ssd_offload": True,
  "mtp_enabled": True,
  "preserve_thinking": True,
  "trust_remote_code": True,
  "temperature": 1.0, "top_p": 0.95, "top_k": 20,
})
json.dump(d, open(p, "w"), indent=2)
print(f"model_settings: splash engine, {ctx} ctx")
EOF

step "7/7 CLI + omp registration"
mkdir -p ~/.local/bin
cat > ~/.local/bin/qwen4 <<'CLI'
#!/usr/bin/env bash
# qwen4 — start/stop the oMLX Qwen4/Splash server from anywhere.
# Usage: qwen4 {start|stop|status|logs}
# Server: http://127.0.0.1:9090/v1  model id: Qwen4-35B-A3B-Uncensored-oQ4e-MTP
set -u
PORT=9090
MODEL_ID="Qwen4-35B-A3B-Uncensored-oQ4e-MTP"
running() { curl -s -m 2 "http://127.0.0.1:$PORT/v1/models" 2>/dev/null | grep -q "$MODEL_ID"; }
case "${1:-}" in
  start)
    if running; then echo "qwen4 already running on :$PORT"; exit 0; fi
    brew services start jundot/omlx/omlx 2>&1 | tail -1
    echo -n "waiting for server"
    for i in $(seq 1 60); do
      if running; then echo " ok (http://127.0.0.1:$PORT/v1, $MODEL_ID)"; exit 0; fi
      echo -n "."; sleep 5
    done
    echo " timeout — check: qwen4 logs"; exit 1 ;;
  stop) brew services stop jundot/omlx/omlx 2>&1 | tail -1 ;;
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
  python3 - "$CTX" <<'EOF'
import sys
ctx = sys.argv[1]
block = f"""
  local-omlx:
    baseUrl: http://127.0.0.1:9090/v1
    apiKey: local
    api: openai-completions
    models:
      - id: Qwen4-35B-A3B-Uncensored-oQ4e-MTP
        contextWindow: {ctx}
        maxTokens: 16384
        reasoning: True
        tool_call: True
"""
import os
p = os.path.expanduser("~/.omp/agent/models.yml")
src = open(p).read()
open(p, "w").write(src.rstrip() + "\n" + block)
print("omp: local-omlx provider added")
EOF
fi

step "Start + validate"
qwen4 start
sleep 5
# first request triggers Splash load + staging (~40s cold)
echo "warming (loads Splash)…"
curl -s -m 300 -X POST "http://127.0.0.1:$PORT/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"$MODEL_ID\",\"messages\":[{\"role\":\"user\",\"content\":\"What is 17*23? Answer with the number only.\"}],\"max_tokens\":50}" \
  | python3 -c "import json,sys; r=json.load(sys.stdin); print('reply:', r['choices'][0]['message'].get('content','')[:60] or '(thinking)', '| expected: 391')"
echo
echo "DONE. Stack: Splash engine | ${CTX} ctx | ${SPLASH_MAX_GB}GB Splash budget | ${GUARD_CEILING_GB}GB guard | :${PORT}"
echo "omp model: local-omlx/Qwen4-35B-A3B-Uncensored-oQ4e-MTP  (set as default in ~/.omp/agent/config.yml)"
echo "Verify in a NEW omp session (config is read at session start)."
