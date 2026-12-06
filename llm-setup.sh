#!/usr/bin/env bash
# llm-setup.sh — replicate the proven Qwen4/Splash local-LLM stack on another Apple Silicon Mac.
#
# Validated on: M4 Max 36 GB, macOS 26.x — 262k ctx, ~104 tok/s, Splash pinned at 18 GB,
# SSD-streamed weights + PLE table. Works on 24 GB+ Macs (tune SPLASH_MAX_GB down).
#
# What this builds:
#   1. oMLX (HEAD build — carries Qwen4-on-Splash support, PRs #5928 + #6069)
#   2. Splash 1.7.7 engine (incoai/tap/splash)
#   3. Qwen4-35B-A3B-oQ4e-mtp model + DFlash2 draft (HuggingFace, ~34 GB download)
#   4. Tokenizer-compat conversion (tiktoken.model -> tokenizer.json) — Qwen4 ships no HF fast tokenizer
#   5. Real chat_template.jinja (mlx-community Qwen4-35B-A3B-4bit — the oQ4e repo's is absent)
#   6. oMLX settings: Splash engine, 18 GB budget, custom 28 GB guard, port 9090, 262k ctx
#   7. omp registration: local-omlx provider, contextWindow 262144
#   8. omlx-model CLI (~/.local/bin)
#
# Requires: Homebrew, HF token with access to mlx-community (in ~/.cache/huggingface/token
#           or exported as HF_TOKEN).
set -euo pipefail

# ── tune per machine ─────────────────────────────────────────────────────────
SPLASH_MAX_GB=18      # Splash RAM budget (18 on 36GB; ~12-14 on 24GB machines)
GUARD_CEILING_GB=28   # oMLX memory guard custom ceiling (28 on 36GB; ~20 on 24GB)
CTX=262144            # context window (262144 validated; up to 1048576 native)
PORT=9090
MODEL_ID="Qwen4-35B-A3B-oQ4e-mtp"
MODELS_DIR="$HOME/.omlx/models"
# ─────────────────────────────────────────────────────────────────────────────

TOKEN="${HF_TOKEN:-$(cat ~/.cache/huggingface/token 2>/dev/null || true)}"
[ -z "$TOKEN" ] && { echo "ERROR: no HF token (set HF_TOKEN or put it in ~/.cache/huggingface/token)"; exit 1; }

step() { echo; echo "── $* ─────────────────────────────────"; }

step "1/7 Homebrew deps"
brew install -q python@3.11 2>/dev/null || true

step "2/7 Splash engine"
brew install incoai/tap/splash 2>/dev/null || true
splash --version

step "3/7 oMLX (HEAD build — required: Qwen4 Splash support)"
# The stable 0.8.5 formula predates Qwen4-on-Splash (PR #5928). HEAD has it.
if ! brew list --versions jundot/omlx/omlx >/dev/null 2>&1; then
  brew install --HEAD jundot/omlx/omlx
else
  # already installed: verify Qwen4 splash support, else rebuild as HEAD
  if ! grep -q "_QWEN4_FAMILY" /opt/homebrew/opt/omlx/libexec/lib/python3*/site-packages/omlx/engine/splash.py 2>/dev/null; then
    brew uninstall jundot/omlx/omlx || true
    brew install --HEAD jundot/omlx/omlx
  fi
fi
grep -q "_QWEN4_FAMILY" /opt/homebrew/opt/omlx/libexec/lib/python3*/site-packages/omlx/engine/splash.py \
  || { echo "ERROR: installed oMLX lacks Qwen4 Splash support (need HEAD)"; exit 1; }
omlx stop >/dev/null 2>&1 || true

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

# main model shards + config (read the shard list from the index)
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp config.json "$MAIN_DIR"
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp generation_config.json "$MAIN_DIR"
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp model.safetensors.index.json "$MAIN_DIR"
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp preprocessor_config.json "$MAIN_DIR" || true
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp processor_config.json "$MAIN_DIR" || true
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp tokenizer_config.json "$MAIN_DIR"
dl mlx-community/Qwen4-35B-A3B-oQ4e-mtp tiktoken.model "$MAIN_DIR"
# DFlash2 draft (790 MB) — required by Splash for Qwen4
dl RadixArk/Qwen4-35B-A3B-Dflash2 config.json "$DRAFT_DIR"
dl RadixArk/Qwen4-35B-A3B-Dflash2 model.safetensors "$DRAFT_DIR"

# chat template — the oQ4e repo does not ship one; the 4bit repo's is the real Qwen4 template
dl mlx-community/Qwen4-35B-A3B-4bit chat_template.jinja "$MAIN_DIR"
[ "$(stat -f%z "$MAIN_DIR/chat_template.jinja")" -lt 1000 ] && { echo "ERROR: chat_template.jinja corrupt"; exit 1; }

# download the main shards listed by the index
while IFS=$'\t' read -r repo file; do dl "$repo" "$file" "$MAIN_DIR"; done \
  < <(python3 - "$MAIN_DIR/model.safetensors.index.json" <<'EOF'
import json, sys
idx = json.load(open(sys.argv[1]))
for shard in sorted(set(idx["weight_map"].values())):
    print(f"mlx-community/Qwen4-35B-A3B-oQ4e-mtp\t{shard}")
EOF
)

step "5/7 Build tokenizer-compat (Qwen4 has no HF tokenizer.json)"
# Splash requires tokenizer.json; Qwen4 ships tiktoken.model + custom code.
# Convert with transformers' TikTokenConverter using Qwen4's exact pre-tokenizer regex,
# then add ByteLevel pre_tokenizer/decoder + special tokens. Validated: roundtrip-exact
# on text, code, unicode.
OMPYPY=/opt/homebrew/opt/omlx/libexec/bin/python3.11
"$OMPYPY" -m pip install -q tiktoken xgrammar 2>/dev/null || \
  /opt/homebrew/opt/omlx/libexec/bin/pip3.11 install -q tiktoken xgrammar
mkdir -p "$MAIN_DIR/tokenizer-compat"
"$OMPYPY" - "$MAIN_DIR" <<'EOF'
import json, sys
from transformers.convert_slow_tokenizer import TikTokenConverter
model_dir = sys.argv[1]
# Qwen4 pat_str (from tokenization_qwen4.py)
pat = ("(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?[\\p{L}\\p{M}]+|\\p{N}"
       "| ?[^\\s\\p{L}\\p{M}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+")
conv = TikTokenConverter(f"{model_dir}/tiktoken.model", pattern=pat)
fast = conv.tokenizer()
out = f"{model_dir}/tokenizer-compat/tokenizer.json"
fast.save(out)
# ByteLevel pre_tokenizer + decoder (without these, encode splits every character)
d = json.load(open(out))
d["pre_tokenizer"] = {"type": "Sequence", "pretokenizers": [
    {"type": "ByteLevel", "add_prefix_space": False, "trim_offsets": True, "use_regex": False}]}
d["decoder"] = {"type": "ByteLevel", "add_prefix_space": False, "trim_offsets": True, "use_regex": False}
# special tokens from tokenizer_config.json
tc = json.load(open(f"{model_dir}/tokenizer_config.json"))
d["added_tokens"] = [
    {"id": int(t), "content": s["content"], "special": True, "single_word": False,
     "lstrip": False, "rstrip": False, "normalized": False}
    for t, s in (tc.get("added_tokens_decoder") or {}).items()]
json.dump(d, open(out, "w"))
# validate roundtrip
from tokenizers import Tokenizer
tok = Tokenizer.from_file(out)
probe = "The quick brown fox jumps over the lazy dog! naïve café 中文 🚀"
assert tok.decode(tok.encode(probe).ids) == probe, "roundtrip FAILED"
print("tokenizer-compat OK (roundtrip verified)")
EOF
cp "$MAIN_DIR/tokenizer-compat/tokenizer.json" "$MAIN_DIR/tokenizer.json"
# neutralize custom-code references (auto_map points at files we don't ship)
python3 - "$MAIN_DIR" <<'EOF'
import json, sys
d = sys.argv[1]
tc = json.load(open(f"{d}/tokenizer_config.json"))
tc.pop("auto_map", None)
tc["tokenizer_class"] = "PreTrainedTokenizerFast"
json.dump(tc, open(f"{d}/tokenizer_config.json", "w"), indent=2)
import shutil; shutil.copy(f"{d}/tokenizer_config.json", f"{d}/tokenizer-compat/tokenizer_config.json")
print("tokenizer_config: PreTrainedTokenizerFast, auto_map removed")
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
m = d["models"].setdefault("Qwen4-35B-A3B-oQ4e-mtp", {})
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
cat > ~/.local/bin/omlx-model <<'CLI'
#!/usr/bin/env bash
# omlx-model — start/stop the oMLX Qwen4/Splash server from anywhere.
# Usage: omlx-model {start|stop|status|logs}
# Server: http://127.0.0.1:9090/v1  model id: Qwen4-35B-A3B-oQ4e-mtp
set -u
PORT=9090
MODEL_ID="Qwen4-35B-A3B-oQ4e-mtp"
running() { curl -s -m 2 "http://127.0.0.1:$PORT/v1/models" 2>/dev/null | grep -q "$MODEL_ID"; }
case "${1:-}" in
  start)
    if running; then echo "oMLX already running on :$PORT"; exit 0; fi
    brew services start jundot/omlx/omlx 2>&1 | tail -1
    echo -n "waiting for server"
    for i in $(seq 1 60); do
      if running; then echo " ok (http://127.0.0.1:$PORT/v1, $MODEL_ID)"; exit 0; fi
      echo -n "."; sleep 5
    done
    echo " timeout — check: omlx-model logs"; exit 1 ;;
  stop) brew services stop jundot/omlx/omlx 2>&1 | tail -1 ;;
  status)
    if running; then
      CTX=$(curl -s -m 2 "http://127.0.0.1:$PORT/v1/models" | python3 -c "import json,sys; print(json.load(sys.stdin)['data'][0]['max_model_len'])" 2>/dev/null)
      echo "oMLX RUNNING — $MODEL_ID | ${CTX:-?} ctx | http://127.0.0.1:$PORT/v1"
    else echo "oMLX stopped"; fi ;;
  logs) tail -n 50 -f ~/.omlx/logs/server.log ;;
  *) echo "usage: omlx-model {start|stop|status|logs}"; exit 1 ;;
esac
CLI
chmod +x ~/.local/bin/omlx-model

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
      - id: Qwen4-35B-A3B-oQ4e-mtp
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
omlx-model start
sleep 5
# first request triggers Splash load + staging (~40s cold)
echo "warming (loads Splash)…"
curl -s -m 300 -X POST "http://127.0.0.1:$PORT/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"$MODEL_ID\",\"messages\":[{\"role\":\"user\",\"content\":\"What is 17*23? Answer with the number only.\"}],\"max_tokens\":50}" \
  | python3 -c "import json,sys; r=json.load(sys.stdin); print('reply:', r['choices'][0]['message'].get('content','')[:60] or '(thinking)', '| expected: 391')"
echo
echo "DONE. Stack: Splash engine | ${CTX} ctx | ${SPLASH_MAX_GB}GB Splash budget | ${GUARD_CEILING_GB}GB guard | :${PORT}"
echo "omp model: local-omlx/Qwen4-35B-A3B-oQ4e-mtp  (set as default in ~/.omp/agent/config.yml)"
echo "Verify in a NEW omp session (config is read at session start)."
