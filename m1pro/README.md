# M1 / M2 Mac setup (32 GB)

> **Automated:** `./m1pro/setup.sh` runs the whole Option A stack end-to-end (idempotent).
> The steps below are the same thing, manual, with the explanations.

The main `llm-setup.sh` does **not** work on M1/M2 — two hard blockers:

| Blocker | Detail |
|---|---|
| **Splash requires GPU Family 9** (M3+) | M1 Pro/Max/Ultra = Family 7; M2 = Family 8. Splash exits with `apple_gpu_family_9_required` |
| **35B oQ4e checkpoint exceeds Metal ceiling** | The oQ4e-MTP checkpoint is ~34 GB. macOS caps Metal allocation at ~25 GB on a 32 GB machine |

Note: **M1 Pro was sold with 16 or 32 GB only — there is no 36 GB M1 Pro.** The guide below
targets 32 GB. A 16 GB M1 Pro cannot run the 35B model at any quant — use Option B with a
smaller model.

What you *can* get on M1 Pro: the **same uncensored Qwen4-35B-A3B model** at a smaller quant
(oQ2.5e) through oMLX's **native MLX engine** (no Splash). Less context (128k vs 262k) and
~2-3× slower decode than the M4 Max, but the same model family and no refusals.

## Option A — Qwen4-35B-A3B Uncensored oQ2.5e (native MLX engine)

| Metric | Value (M1 Pro 32 GB) |
|---|---|
| Model | `studio-rizi/Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp` |
| Disk | ~28 GB (512 GB SSD is fine) |
| Metal resident | ~16 GB (PLE table streams from SSD via `qwen4_ple_ssd_offload`) |
| Context | **131,072** target (KV ~3.3 GB @ 100k) — drop to 65,536 if the guard rejects |
| Speed | ~35-50 tok/s with DFlash2 draft (`RadixArk/Qwen4-35B-A3B-Dflash2`) |
| Censorship | uncensored (abliterated) |
| Splash needed | ❌ — standard MLX engine, works on M1/M2/M3/M4 |

### 1. Install oMLX 0.8.7 via DMG (brew formula needs full Xcode)

```bash
curl -sL -o /tmp/omlx-0.8.7.dmg \
  https://github.com/jundot/omlx/releases/download/v0.8.7/oMLX-0.8.7-macos26-27.dmg
hdiutil attach /tmp/omlx-0.8.7.dmg -quiet -nobrowse -mountpoint /Volumes/oMLX087
cp -R /Volumes/oMLX087/oMLX.app /Applications/
hdiutil detach /Volumes/oMLX087 -quiet && rm /tmp/omlx-0.8.7.dmg
ln -sf /Applications/oMLX.app/Contents/MacOS/omlx-cli /opt/homebrew/bin/omlx
omlx --version   # 0.8.7
```

macOS 15 (Sequoia): use the `macos15-sequoia` DMG URL instead.

### 2. Raise the GPU wired limit (persistent)

On a 32 GB Mac the default Metal ceiling is ~21 GB — not enough for the weights + KV.
This sysctl raises it (also lets oMLX's DFlash2 draft load):

```bash
echo 'iogpu.wired_limit_mb=26624' | sudo tee -a /etc/sysctl.conf
sudo sysctl iogpu.wired_limit_mb=26624
```

(26 GB wired on a 32 GB machine leaves ~6 GB for macOS + apps. If the system gets sluggish,
lower to 24576.)

### 3. Download the model + draft

```bash
TOKEN=$(cat ~/.cache/huggingface/token)
MODEL_DIR=~/.omlx/models/Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp
DRAFT_DIR=~/.omlx/models/Qwen4-35B-A3B-Dflash2
mkdir -p "$MODEL_DIR" "$DRAFT_DIR"
# model: all files are public; plain curl avoids the Xet stub issue
curl -sL -H "Authorization: Bearer $TOKEN" \
  "https://huggingface.co/studio-rizi/Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp/resolve/main/<file>" \
  -o "$MODEL_DIR/<file>"   # repeat for every file in the repo (config, tokenizer*, chat_template, shards)
# draft:
curl -sL -H "Authorization: Bearer $TOKEN" \
  "https://huggingface.co/RadixArk/Qwen4-35B-A3B-Dflash2/resolve/main/model.safetensors" \
  -o "$DRAFT_DIR/model.safetensors"
curl -sL -H "Authorization: Bearer $TOKEN" \
  "https://huggingface.co/RadixArk/Qwen4-35B-A3B-Dflash2/resolve/main/config.json" \
  -o "$DRAFT_DIR/config.json"
```

Or via `huggingface_hub.snapshot_download(repo_id=..., local_dir=...)` — verify each shard is
non-zero afterwards (Xet CDN occasionally serves truncated stubs).

### 4. oMLX settings

`~/.omlx/settings.json`:

```json
{
  "server": { "port": 9090 },
  "memory": {
    "memory_guard_tier": "custom",
    "memory_guard_custom_ceiling_gb": 24.0
  }
}
```

`~/.omlx/model_settings.json` → `models`:

```json
"Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp": {
  "max_context_window": 131072,
  "qwen4_ple_ssd_offload": true,
  "dflash_draft_model": "/Users/<you>/.omlx/models/Qwen4-35B-A3B-Dflash2",
  "mtp_enabled": true,
  "trust_remote_code": true
}
```

No `external_engine` — leave it unset so oMLX uses the native MLX engine (Splash will not
run on M1).

### 5. Register in omp

`~/.omp/agent/models.yml`:

```yaml
local-omlx:
  type: openai
  baseUrl: http://127.0.0.1:9090/v1
  models:
    - id: Qwen4-35B-A3B-Uncensored-oQ2.5e-mtp
      contextWindow: 131072
```

### 6. Start and verify

```bash
/Applications/oMLX.app/Contents/MacOS/omlx-cli start
sleep 20
curl -s http://127.0.0.1:9090/v1/models | python3 -c "import json,sys; print([m['id'] for m in json.load(sys.stdin)['data']])"
```

### Tuning if the guard rejects

- `max_context_window`: 131072 → 65536 → 32768 (each step frees ~2-3 GB of KV)
- `memory_guard_custom_ceiling_gb`: 24 → 22 (matches a lower wired limit)
- `iogpu.wired_limit_mb`: keep below ~75% of physical RAM

Expected speed note: M1 Pro memory bandwidth is ~200 GB/s vs ~546 GB/s on M4 Max. The same
MLX-engine config that does ~100 tok/s on M4 Max lands around ~35-50 tok/s on M1 Pro.

## Option B — Inkling-2-Mini 26B abliterated (lighter, faster)

If 128k context is not needed, or the 35B at oQ2.5e feels tight/slow, Inkling-2-Mini fits
with a lot of headroom (~14 GB Metal) and decodes faster on M1.

| Metric | Value |
|---|---|
| Model | `mr-andrey-isachenko/Tenet-Inkling-2-Mini-26B-A3B-Abliterated-Unslop-v3-MLX-4bit` |
| RAM | ~14 GB Metal (25 GB ceiling, 11 GB headroom) |
| Context | 32,768 tokens (may go higher — check the model card) |
| Speed | ~35-55 tok/s on M1 Pro |
| Censorship | abliterated + de-slopped |
| Splash needed | ❌ — standard MLX engine |

Setup is the same as Option A except the model id and no `dflash_draft_model`:

```json
"Inkling-2-Mini-26B-Abliterated-4bit": {
  "max_context_window": 32768,
  "memory_guard_tier": "balanced"
}
```

## What is NOT possible on M1 Pro (vs the M4 Max stack)

| M4 Max 36 GB stack | M1 Pro 32 GB reality |
|---|---|
| Splash SSD streaming, 18-22 GB budget | ❌ Splash needs GPU Family 9 (M3+) |
| 262,144 ctx | ~131k best-case with oQ2.5e (KV spills impossible without Splash) |
| ~88-104 tok/s | ~35-50 tok/s (bandwidth-bound) |
| PLE table ~11.5 GB SSD-streamed | Possible via `qwen4_ple_ssd_offload` in MLX engine |
