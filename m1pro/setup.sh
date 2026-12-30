#!/usr/bin/env bash
# m1pro/setup.sh — M1/M2 Apple Silicon stack: Qwen4-REAP192-Cyber on mlx-lm.
#
# Target:  M1/M2 Mac 32 GB (the main llm-setup.sh needs Splash → GPU Family 9 → M3/M4 only).
# Model:   rezraf/Qwen4-REAP192-Cyber-MLX-4bit
#          192-expert pruned Qwen4-35B-A3B with Cyber security fine-tune baked in.
#          23.5 GiB resident + 12.8 GiB PLE streamed from SSD = fits 32 GB.
#          Benchmarks: SecBench EN 81% · Rook-SecOps 93.5% · Sigma 6/6 · 0/12 loops.
#
# What this builds:
#   1. uv (Python package manager, faster than pip)
#   2. mlx-lm (OpenAI-compatible server for MLX safetensors models)
#   3. iogpu wired limit 26 GB (persistent) — needed to keep 23.5 GiB resident
#   4. Qwen4-REAP192-Cyber-MLX-4bit safetensors + ple-q4.rows (~38 GB disk)
#   5. qwen4-cyber CLI (~/.local/bin) — start/stop/status/logs
#   6. omp provider registration (local-omlx)
#
# Engine difference from main llm-setup.sh:
#   main: oMLX + Splash (custom Metal kernels, M3/M4 only, ~104 tok/s)
#   this: mlx-lm (Apple's MLX framework, M1+ compatible, ~35-50 tok/s)
#
# Requires: Homebrew, Python 3.11+, HF token.
set -euo pipefail

# ── Hardware preflight ────────────────────────────────────────────────────────
CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "unknown")
RAM_GB=$(( $(sysctl -n hw.memsize) / 1073741824 ))
if echo "$CHIP" | grep -qE "M3|M4|M5"; then
  echo "NOTE: M3/M4/M5 detected ($CHIP). The main llm-setup.sh (Splash + oMLX) gives"
  echo "      ~104 tok/s vs ~35-50 here. Run ./llm-setup.sh instead unless you want"
  echo "      the Cyber model specifically on this engine."
fi
if [ "$RAM_GB" -lt 24 ]; then
  echo "ERROR: needs >= 24 GB RAM (detected ${RAM_GB} GB). 16 GB machines cannot hold the REAP192 model."
  exit 1
fi
# ─────────────────────────────────────────────────────────────────────────────

# ── tune per machine ─────────────────────────────────────────────────────────
WIRED_LIMIT_MB=26624  # iogpu.wired_limit_mb — 26 GB wired on 32 GB (~6 GB left for macOS)
CTX=65536             # context window; 65536 is safe on 32 GB, raise to 131072 if memory permits
PORT=9090
MODEL_REPO="rezraf/Qwen4-REAP192-Cyber-MLX-4bit"
MODEL_ID="Qwen4-REAP192-Cyber-MLX-4bit"
MODELS_DIR="$HOME/.mlx/models"
# ─────────────────────────────────────────────────────────────────────────────

TOKEN="${HF_TOKEN:-$(cat ~/.cache/huggingface/token 2>/dev/null || true)}"
[ -z "$TOKEN" ] && { echo "ERROR: no HF token (set HF_TOKEN or ~/.cache/huggingface/token)"; exit 1; }

step() { echo; echo "── $* ─────────────────────────────────"; }

# ── download helper ───────────────────────────────────────────────────────────
# Plain curl — avoids hf_transfer Xet CDN stubs (can serve <1KB placeholder files)
dl() {
  local repo="$1" file="$2" dest="$3"
  mkdir -p "$dest"
  local out="$dest/$(basename "$file")"
  [ -f "$out" ] && { echo "  skip (exists): $file"; return; }
  echo "  downloading $file ..."
  curl -fL --retry 3 -m 7200 \
    -H "Authorization: Bearer $TOKEN" \
    "https://huggingface.co/$repo/resolve/main/$file" \
    -o "$out"
  local size
  size=$(stat -f%z "$out" 2>/dev/null || stat -c%s "$out" 2>/dev/null || echo 0)
  [ "$size" -lt 1000 ] && { echo "ERROR: $file corrupt ($size bytes) — Xet stub?"; exit 1; }
}
# ─────────────────────────────────────────────────────────────────────────────

step "1/6 uv + mlx-lm"
if ! command -v uv &>/dev/null; then
  curl -LsSf https://astral.sh/uv/install.sh | sh
  export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
fi
# mlx-lm: Apple's official MLX inference library; also installs mlx, mlx-vlm deps
uv tool install mlx-lm --upgrade 2>/dev/null || pip install --upgrade mlx-lm
# huggingface_hub CLI for shard listing
uv tool install "huggingface_hub[cli]" --upgrade 2>/dev/null || pip install --upgrade "huggingface_hub[cli]"
# tiktoken required by Qwen4 tokenizer
pip install --upgrade tiktoken 2>/dev/null || uv pip install tiktoken 2>/dev/null || true
echo "mlx-lm: $(python3 -c 'import mlx_lm; print(mlx_lm.__version__)')"

step "2/6 iogpu wired limit (persistent) — holds 23.5 GiB resident"
# Without raising this limit macOS caps Metal allocation at ~21 GB on a 32 GB machine,
# which is too tight for the 23.5 GiB REAP192 weights.
SYSCTL_CONF=/etc/sysctl.conf
if ! grep -q "iogpu.wired_limit_mb" "$SYSCTL_CONF" 2>/dev/null; then
  echo "iogpu.wired_limit_mb=$WIRED_LIMIT_MB" | sudo tee -a "$SYSCTL_CONF" >/dev/null
  echo "  wrote iogpu.wired_limit_mb=$WIRED_LIMIT_MB to $SYSCTL_CONF (persists across reboots)"
fi
sudo sysctl "iogpu.wired_limit_mb=$WIRED_LIMIT_MB"
echo "  iogpu.wired_limit_mb=$(sysctl -n iogpu.wired_limit_mb 2>/dev/null || echo 'check manually')"

step "3/6 Download model (~38 GB total)"
MAIN_DIR="$MODELS_DIR/$MODEL_ID"
mkdir -p "$MAIN_DIR"

# --- config and tokenizer files ---
for f in \
  config.json \
  generation_config.json \
  model.safetensors.index.json \
  chat_template.jinja \
  EXTERNAL_PLE.json \
  ple-store.json \
  tiktoken.model \
  tokenizer.json \
  tokenizer_config.json \
  tokenizer_config.json \
  preprocessor_config.json \
  processor_config.json \
  processing_qwen4.py \
  encoding_qwen4.py \
  qwen4_detector.py \
  tokenization_qwen4.py \
  video_preprocessor_config.json \
  configuration.json; do
  dl "$MODEL_REPO" "$f" "$MAIN_DIR" || true   # non-critical files skipped with || true
done
# re-run critical files without fallback
dl "$MODEL_REPO" config.json                   "$MAIN_DIR"
dl "$MODEL_REPO" generation_config.json        "$MAIN_DIR"
dl "$MODEL_REPO" model.safetensors.index.json  "$MAIN_DIR"
dl "$MODEL_REPO" tokenizer.json                "$MAIN_DIR"
dl "$MODEL_REPO" tokenizer_config.json         "$MAIN_DIR"
dl "$MODEL_REPO" tiktoken.model                "$MAIN_DIR"
dl "$MODEL_REPO" chat_template.jinja           "$MAIN_DIR"

# --- safetensors shards (6 shards, ~25.3 GB combined) ---
# Parse the index to get the exact shard list (avoids hardcoding shard count)
python3 - "$MAIN_DIR/model.safetensors.index.json" "$MODEL_REPO" "$MAIN_DIR" "$TOKEN" <<'PYEOF'
import json, sys, subprocess, os, urllib.request

index_file, repo, dest, token = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
idx = json.load(open(index_file))
shards = sorted(set(idx["weight_map"].values()))
print(f"  {len(shards)} shards to download")
for shard in shards:
    out = os.path.join(dest, shard)
    if os.path.exists(out):
        sz = os.path.getsize(out)
        if sz > 1_000_000:
            print(f"  skip (exists, {sz/1e9:.2f} GB): {shard}")
            continue
    url = f"https://huggingface.co/{repo}/resolve/main/{shard}"
    print(f"  downloading {shard} ...", flush=True)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=7200) as r, open(out, "wb") as f:
        while True:
            chunk = r.read(8 * 1024 * 1024)
            if not chunk:
                break
            f.write(chunk)
    sz = os.path.getsize(out)
    print(f"  done: {shard} ({sz/1e9:.2f} GB)")
    if sz < 1_000_000:
        print(f"ERROR: {shard} corrupt ({sz} bytes)")
        sys.exit(1)
PYEOF

# --- PLE (n-gram table) — 12.8 GB, streams from SSD at runtime ---
# This is the Per-Layer Embedding lookup table. It is NOT loaded into RAM;
# mlx-lm mmaps it from SSD and reads one row per token.
PLE_FILE="$MAIN_DIR/ple-q4.rows"
if [ -f "$PLE_FILE" ]; then
  PLE_SIZE=$(stat -f%z "$PLE_FILE" 2>/dev/null || stat -c%s "$PLE_FILE" 2>/dev/null || echo 0)
  if [ "$PLE_SIZE" -gt 10000000000 ]; then
    echo "  skip ple-q4.rows (exists, $(echo "$PLE_SIZE / 1000000000" | bc) GB)"
  else
    echo "  ple-q4.rows exists but small ($PLE_SIZE bytes) — re-downloading"
    rm -f "$PLE_FILE"
    dl "$MODEL_REPO" "ple-q4.rows" "$MAIN_DIR"
  fi
else
  dl "$MODEL_REPO" "ple-q4.rows" "$MAIN_DIR"
fi

step "4/6 Verify downloads"
python3 - "$MAIN_DIR" <<'PYEOF'
import os, sys, json

d = sys.argv[1]
idx = json.load(open(f"{d}/model.safetensors.index.json"))
shards = sorted(set(idx["weight_map"].values()))
errors = []
for s in shards:
    p = os.path.join(d, s)
    if not os.path.exists(p):
        errors.append(f"MISSING: {s}")
    elif os.path.getsize(p) < 1_000_000:
        errors.append(f"CORRUPT: {s} ({os.path.getsize(p)} bytes)")
    else:
        print(f"  OK {s} ({os.path.getsize(p)/1e9:.2f} GB)")

ple = os.path.join(d, "ple-q4.rows")
if not os.path.exists(ple) or os.path.getsize(ple) < 10_000_000_000:
    errors.append(f"MISSING/CORRUPT: ple-q4.rows ({os.path.getsize(ple) if os.path.exists(ple) else 0} bytes)")
else:
    print(f"  OK ple-q4.rows ({os.path.getsize(ple)/1e9:.2f} GB)")

for e in errors:
    print(f"ERROR: {e}")
if errors:
    sys.exit(1)
print(f"\nAll {len(shards)} shards + PLE verified.")
PYEOF

step "5/6 qwen4-cyber CLI + omp registration"
mkdir -p ~/.local/bin
cat > ~/.local/bin/qwen4-cyber <<CLISCRIPT
#!/usr/bin/env bash
# qwen4-cyber — start/stop the mlx-lm Qwen4-REAP192-Cyber server (M1 Pro stack).
set -u
PORT=$PORT
MODEL_DIR="$MAIN_DIR"
MODEL_ID="$MODEL_ID"
CTX=$CTX
LOG=\$HOME/.mlx/server.log
PID_FILE=\$HOME/.mlx/server.pid

running() { [ -f "\$PID_FILE" ] && kill -0 "\$(cat "\$PID_FILE")" 2>/dev/null; }

case "\${1:-status}" in
  start)
    if running; then echo "qwen4-cyber already running on :\$PORT"; exit 0; fi
    mkdir -p "\$(dirname "\$LOG")"
    echo "Starting qwen4-cyber (mlx-lm, port \$PORT, ctx \$CTX)..."
    nohup python3 -m mlx_lm.server \\
      --model "\$MODEL_DIR" \\
      --port \$PORT \\
      --max-tokens \$CTX \\
      --trust-remote-code \\
      >> "\$LOG" 2>&1 &
    echo \$! > "\$PID_FILE"
    echo -n "waiting for server"
    for i in \$(seq 1 60); do
      if curl -sf "http://127.0.0.1:\$PORT/v1/models" >/dev/null 2>&1; then
        echo " ok (http://127.0.0.1:\$PORT/v1)"
        exit 0
      fi
      echo -n "."; sleep 3
    done
    echo " timeout — check: qwen4-cyber logs"; exit 1 ;;
  stop)
    if running; then
      kill "\$(cat "\$PID_FILE")" 2>/dev/null; rm -f "\$PID_FILE"
      echo "qwen4-cyber stopped"
    else echo "qwen4-cyber not running"; fi ;;
  status)
    if running; then
      echo "qwen4-cyber RUNNING — \$MODEL_ID | ctx \$CTX | http://127.0.0.1:\$PORT/v1"
    else echo "qwen4-cyber stopped"; fi ;;
  logs) tail -n 50 -f "\$LOG" ;;
  *) echo "usage: qwen4-cyber {start|stop|status|logs}"; exit 1 ;;
esac
CLISCRIPT
chmod +x ~/.local/bin/qwen4-cyber
echo "  installed: ~/.local/bin/qwen4-cyber"

# omp provider registration (idempotent)
if [ -f ~/.omp/agent/models.yml ]; then
  if ! grep -q "local-omlx:" ~/.omp/agent/models.yml; then
    cat >> ~/.omp/agent/models.yml <<YAMLEOF

  local-omlx:
    baseUrl: http://127.0.0.1:$PORT/v1
    apiKey: local
    api: openai-completions
    models:
      - id: $MODEL_ID
        contextWindow: $CTX
YAMLEOF
    echo "  registered local-omlx provider in models.yml"
  else
    echo "  local-omlx already in models.yml — skipping"
  fi
fi

step "6/6 Start + validate"
# Ensure PATH includes uv-installed tools
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

qwen4-cyber start

echo "warming up (first token takes ~15s while Metal compiles kernels)..."
REPLY=$(curl -s -m 120 -X POST "http://127.0.0.1:$PORT/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d "{
    \"model\": \"$MODEL_ID\",
    \"messages\": [{\"role\": \"user\", \"content\": \"What is 17*23? Answer with the number only.\"}],
    \"max_tokens\": 10,
    \"temperature\": 0
  }" | python3 -c "
import json, sys
try:
    r = json.load(sys.stdin)
    print(r['choices'][0]['message'].get('content','').strip())
except Exception as e:
    print('parse error:', e)
")
echo "reply: $REPLY  | expected: 391"

echo
echo "════════════════════════════════════════════════════════"
echo "DONE. M1 Pro Cyber stack:"
echo "  Model  : $MODEL_ID"
echo "  Engine : mlx-lm (Apple MLX, Metal native — no Splash needed)"
echo "  RAM    : ~23.5 GiB resident + 12.8 GiB PLE on SSD"
echo "  Context: ${CTX} tokens (raise to 131072 if memory permits)"
echo "  Port   : $PORT"
echo "  omp    : local-omlx/$MODEL_ID"
echo "  CLI    : qwen4-cyber {start|stop|status|logs}"
echo ""
echo "Security benchmarks (REAP192, 192/256 experts, Frozen-GDN):"
echo "  SecBench EN (Q4): 81.0%  |  Rook-SecOps: 93.5%"
echo "  Sigma YAML: 6/6  |  Anti-loop gate: 0/12 loops"
echo ""
echo "If guard rejects at 65k ctx: qwen4-cyber stop, edit CTX=32768 in"
echo "  ~/.local/bin/qwen4-cyber, then qwen4-cyber start"
echo "════════════════════════════════════════════════════════"
