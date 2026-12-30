# M1 / M2 Mac setup (32 GB)

> **Automated:** `./m1pro/setup.sh` runs the whole stack end-to-end (idempotent).

The main `llm-setup.sh` does **not** work on M1/M2 — two hard blockers:

| Blocker | Detail |
|---|---|
| **Splash requires GPU Family 9** (M3+) | M1 Pro/Max/Ultra = Family 7; M2 = Family 8. Splash exits with `apple_gpu_family_9_required` |
| **35B oQ4e checkpoint exceeds Metal ceiling** | The oQ4e-MTP checkpoint is ~34 GB. macOS caps Metal allocation at ~25 GB on a 32 GB machine |

Note: **M1 Pro was sold with 16 or 32 GB only — there is no 36 GB M1 Pro.** The guide below
targets 32 GB. A 16 GB M1 Pro cannot run the full 35B model — use the 192-expert REAP192 Cyber build.

## Option A — Qwen4-REAP192-Cyber (mlx-lm, Apple MLX)

The M1 Pro stack now runs `rezraf/Qwen4-REAP192-Cyber-MLX-4bit` — a 192-expert (256→192, -25% MoE)
Cyber security fine-tune with Frozen-GDN anti-loop recovery training.

| Metric | Value (M1 Pro 32 GB) |
|---|---|
| Model | `rezraf/Qwen4-REAP192-Cyber-MLX-4bit` |
| Disk | ~38 GB (25.3 GB shards + 12.8 GB PLE on SSD) |
| Metal resident | **~23.5 GiB** (PLE streams from SSD via mmap) |
| Context | **65,536** default — raise to 131,072 if memory allows |
| Speed | ~35–50 tok/s (Apple MLX Metal, no DFlash2 on this engine) |
| Engine | **mlx-lm** (Apple MLX framework, no Splash, no oMLX needed) |
| Security benchmarks | SecBench EN **81%** · Rook-SecOps **93.5%** · Sigma **6/6** · **0/12 loops** |
| Expert quality retained | **92.25% saliency mass** (REAP pruning from 256 experts) |
| Splash needed | ❌ — standard Apple MLX, works on M1/M2/M3/M4 |

### 1. Install mlx-lm

No Xcode, no oMLX DMG needed. `uv` installs it in seconds:

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
uv tool install mlx-lm --upgrade
uv tool install "huggingface_hub[cli]" --upgrade
pip install --upgrade tiktoken   # required by Qwen4 tokenizer
```

Verify: `python3 -m mlx_lm.server --help` should print usage.

### 2. Raise the GPU wired limit (persistent)

On 32 GB the default Metal ceiling is ~21 GB — the REAP192 model needs 23.5 GiB resident.

```bash
echo 'iogpu.wired_limit_mb=26624' | sudo tee -a /etc/sysctl.conf
sudo sysctl iogpu.wired_limit_mb=26624
```

26 GB wired leaves ~6 GB for macOS. If sluggish, lower to 24576.

### 3. Download model (~38 GB total)

```bash
TOKEN=$(cat ~/.cache/huggingface/token)
MODEL_DIR=~/.mlx/models/Qwen4-REAP192-Cyber-MLX-4bit
mkdir -p "$MODEL_DIR"

# config + tokenizer files
for f in config.json generation_config.json chat_template.jinja \
          tokenizer.json tokenizer_config.json tiktoken.model \
          EXTERNAL_PLE.json ple-store.json \
          preprocessor_config.json processor_config.json \
          processing_qwen4.py encoding_qwen4.py qwen4_detector.py \
          tokenization_qwen4.py model.safetensors.index.json; do
  curl -fL --retry 3 -H "Authorization: Bearer $TOKEN" \
    "https://huggingface.co/rezraf/Qwen4-REAP192-Cyber-MLX-4bit/resolve/main/$f" \
    -o "$MODEL_DIR/$f"
done

# 6 safetensors shards (~25.3 GB)
for i in 1 2 3 4 5 6; do
  SHARD="model-0000${i}-of-00006.safetensors"
  curl -fL --retry 3 -m 7200 -H "Authorization: Bearer $TOKEN" \
    "https://huggingface.co/rezraf/Qwen4-REAP192-Cyber-MLX-4bit/resolve/main/$SHARD" \
    -o "$MODEL_DIR/$SHARD"
done

# PLE n-gram table — 12.8 GB, stays on SSD (mmap at runtime, never loads into RAM)
curl -fL --retry 3 -m 7200 -H "Authorization: Bearer $TOKEN" \
  "https://huggingface.co/rezraf/Qwen4-REAP192-Cyber-MLX-4bit/resolve/main/ple-q4.rows" \
  -o "$MODEL_DIR/ple-q4.rows"
```

Verify each shard > 1 MB after download (Xet CDN occasionally serves truncated stubs).

### 4. Start the server

```bash
python3 -m mlx_lm.server \
  --model ~/.mlx/models/Qwen4-REAP192-Cyber-MLX-4bit \
  --port 9090 \
  --max-tokens 65536 \
  --trust-remote-code
```

Or use the `qwen4-cyber` CLI installed by `setup.sh`:

```bash
qwen4-cyber start    # start server in background
qwen4-cyber status   # check running
qwen4-cyber stop     # stop
qwen4-cyber logs     # tail logs
```

### 5. Register in omp

`~/.omp/agent/models.yml`:

```yaml
local-omlx:
  type: openai
  baseUrl: http://127.0.0.1:9090/v1
  models:
    - id: Qwen4-REAP192-Cyber-MLX-4bit
      contextWindow: 65536
```

### 6. Verify

```bash
curl -s http://127.0.0.1:9090/v1/models | python3 -c \
  "import json,sys; print([m['id'] for m in json.load(sys.stdin)['data']])"
# → ['Qwen4-REAP192-Cyber-MLX-4bit']

curl -s -X POST http://127.0.0.1:9090/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model":"Qwen4-REAP192-Cyber-MLX-4bit","messages":[{"role":"user","content":"17*23?"}],"max_tokens":10,"temperature":0}' \
  | python3 -c "import json,sys; print(json.load(sys.stdin)['choices'][0]['message']['content'])"
# → 391
```

### Tuning

- **Context too large (guard rejects):** lower `--max-tokens` to 32768
- **Sluggish system:** lower wired limit to `iogpu.wired_limit_mb=24576`
- **Speed:** ~35–50 tok/s is normal for M1 Pro bandwidth (~200 GB/s vs M4 Max's ~546 GB/s)

## Option B — Inkling-2-Mini (lighter, faster, ~14 GB)

If 65k context is not needed or REAP192 feels tight, `strata-engine/Inkling-2-Mini-Strata`
fits with 14 GB resident and decodes faster on M1 via Strata Metal.

```bash
curl -fsSL https://github.com/Niko1221/Strata/releases/latest/download/install.sh \
  -o install.sh && sh install.sh
strata launch --family inkling-2-mini --model SQ-10
```

## What is NOT possible on M1 Pro (vs the M4 Max stack)

| M4 Max 36 GB stack | M1 Pro 32 GB reality |
|---|---|
| Splash SSD streaming, oMLX engine | ❌ Splash needs GPU Family 9 (M3+) |
| 262,144 ctx | 65,536 default (raise to 131,072 if memory permits) |
| ~104 tok/s (DFlash2 speculative) | ~35–50 tok/s (bandwidth-bound, no DFlash2 on mlx-lm) |
| oQ4e-MTP format (~34 GB resident) | ❌ exceeds Metal ceiling; REAP192 at 23.5 GiB fits |
| PLE streamed via oMLX SSD offload | ✅ same via mlx-lm mmap (`ple-q4.rows`) |
