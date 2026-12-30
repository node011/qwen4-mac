# Daily operations

## CLIs

```bash
qwen4 start     # start oMLX + Splash (serves on http://127.0.0.1:9090/v1)
qwen4 status    # shows model, context, memory, port
qwen4 stop
qwen4 logs      # tail -f the server log
```

oMLX auto-starts at login via brew services; `qwen4 start` is only needed after a
stop or a boot where the service didn't come up.

## Model ids

```
Qwen4-35B-A3B-Uncensored-oQ4e-MTP   # the main model (262144 ctx) — use this one
Qwen4-35B-A3B-Dflash2               # the draft model; appears in /v1/models, never select it
```

## What normal looks like

| Turn | Time |
|---|---|
| cache-hit (repeat or grow slightly) | 0.8–3s |
| 35k+ new-context prefill (turn 1, post-restart) | 10–30s |
| 100k+ deep prefill | 27–50s (KV past ~254k reads from SSD) |

Memory: Splash pinned at the budget (22 GB), system ~30% free. The oMLX guard log may
show `Memory pressure level: ok -> soft` cycling — that's normal breathing, not a fault.

## Monitoring memory during a session

```bash
./mem-monitor.sh /tmp/session-mem.log 5   # samples free%, Splash GB, swap every 5s
```

Run it in the background (`nohup ./mem-monitor.sh &`) while a workload session runs,
then read the log afterwards: peaks, whether the Splash budget held, and whether swap
grew (new debt) or stayed flat. Note that `ps` RSS lies on macOS — Metal GPU-wired
memory is excluded; the script uses `footprint`'s phys_footprint, which includes it.

## Troubleshooting

**`Request aborted: process memory limit exceeded`** — another process ate the headroom
(the budget is static, macOS's share isn't). Close the offender or lower
`splash_max_memory_gb`. If it persists: `omlx restart`.

**Slow deep-context turns** — expected past ~254k tokens: KV is served from the SSD
cache. Resident budget scales with `splash_max_memory_gb` if you need more in RAM.

**409 "Splash cannot serve ... needs tokenizer.json"** — the compat dir was removed or
the model dir was re-downloaded. Re-run `./llm-setup.sh` — every step is idempotent and
it will rebuild only what's missing.

**Garbage/corrupted model output** — tokenizer-compat problem (only possible on the original mlx-community model that needs the hand-built conversion). Verify:
`python3 -c "from tokenizers import Tokenizer; t=Tokenizer.from_file('<model>/tokenizer-compat/tokenizer.json'); print(t.decode(t.encode('hello world').ids))"`
If it doesn't roundtrip, re-run step 5 of the setup script.

**oMLX updated and lost Qwen4 Splash support** — install the DMG release instead
(`oMLX-0.8.9-macos26-27.dmg`; brew formula needs full Xcode). Keep `iogpu.wired_limit_mb=33792`
active (LaunchDaemon `com.local.iogpu-wired-limit.plist`) or DFlash2 drops out and speed falls to ~53 tok/s.

## omp integration

Provider `local-omlx` is registered by the script:

```yaml
local-omlx:
  baseUrl: http://127.0.0.1:9090/v1
  models:
    - id: Qwen4-35B-A3B-Uncensored-oQ4e-MTP
      contextWindow: 262144
      maxTokens: 16384
      reasoning: True
      tool_call: True
```

Set as default in `~/.omp/agent/config.yml`:
`default: local-omlx/Qwen4-35B-A3B-Uncensored-oQ4e-MTP:low`. Config is read at session start —
new sessions only.

## Reverting

The MLX-engine path still exists (it's just the default engine without
`external_engine: splash`) and runs at 102 tok/s / 56k context if you ever need it:

```json
// model_settings.json: set "external_engine": null, "max_context_window": 57344
```
