# M1 / M2 Mac setup (32 GB)

The main `llm-setup.sh` does **not** work on M1/M2 or 32 GB machines — two hard blockers:

| Blocker | Detail |
|---|---|
| **Splash requires GPU Family 9** (M3+) | M1 Pro/Max/Ultra = Family 7; M2 = Family 8. Splash exits with `apple_gpu_family_9_required` |
| **35B model exceeds Metal ceiling** | The oQ4e-MTP checkpoint is ~34 GB. macOS caps Metal allocation at ~25 GB on a 32 GB machine — the model never loads even with streaming |

## Best alternative: Inkling-2-Mini 26B abliterated via native MLX

A 4-bit Inkling-2-Mini runs entirely in MLX (no Splash needed), fits well under the Metal
ceiling, and is fully abliterated — the same use case the main stack was built for. Newer
architecture than Qwen2.5 and purpose-tuned for reasoning/agent work.

| Metric | Value |
|---|---|
| Model | `mr-andrey-isachenko/Tenet-Inkling-2-Mini-26B-A3B-Abliterated-Unslop-v3-MLX-4bit` |
| RAM | ~14 GB Metal (25 GB ceiling, 11 GB headroom for apps) |
| Context | 32,768 tokens |
| Speed | ~35-45 tok/s on M1 Pro, ~55-65 tok/s on M1 Max/Ultra |
| Censorship | abliterated + de-slopped (no refusals, no preamble waste) |
| Splash needed | ❌ — standard MLX engine, works on M1/M2/M3/M4 |

## Setup

### 1. Install oMLX (stable 0.8.5+ — no HEAD build needed)

```bash
brew install jundot/omlx/omlx
brew services start jundot/omlx/omlx
```

### 2. Download the model

```bash
pip install huggingface_hub
python3 - <<'EOF'
from huggingface_hub import snapshot_download
    snapshot_download(
        "mr-andrey-isachenko/Tenet-Inkling-2-Mini-26B-A3B-Abliterated-Unslop-v3-MLX-4bit",
        local_dir=os.path.expanduser("~/.omlx/models/Inkling-2-Mini-26B-Abliterated-4bit")
    )
EOF
```

### 3. Configure oMLX

`~/.omlx/model_settings.json` — add under `models`:

```json
"Inkling-2-Mini-26B-Abliterated-4bit": {
  "max_context_window": 32768,
  "memory_guard_tier": "balanced"
}
```

`~/.omlx/settings.json`:

```json
{
  "server": { "port": 9090 },
  "memory": { "memory_guard_tier": "balanced" }
}
```

### 4. Register in omp

`~/.omp/agent/models.yml`:

```yaml
local-omlx:
  type: openai
  baseUrl: http://127.0.0.1:9090/v1
  models:
    - id: Inkling-2-Mini-26B-Abliterated-4bit
      contextWindow: 32768
```

### 5. Start and verify

```bash
brew services restart jundot/omlx/omlx
sleep 15
curl -s http://127.0.0.1:9090/v1/models | python3 -c "import json,sys; print([m['id'] for m in json.load(sys.stdin)['data']])"
```

## Memory tuning knobs for 32 GB

```bash
# In ~/.omlx/settings.json — tighten if you see guard rejections:
"memory_guard_tier": "balanced"   # start here
"memory_guard_tier": "aggressive" # only if balanced still rejects

# In model_settings.json — reduce context if memory is tight:
"max_context_window": 16384  # fall back from 32k if needed
```

## Why not the 35B model on M1?

Even with llama.cpp hybrid splits (which stream MoE experts over the memory fabric), Qwen4-35B
still loads ~16+ GB of non-expert weights Metal-resident, leaving almost nothing for KV or macOS.
The practical context ceiling ends up around 8-16k — worse than the 32B at full 32k. The 32B
abliterated model is the right tool for this hardware.
