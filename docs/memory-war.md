# The memory war — every dead end, measured

M4 Max, 36 GB unified memory. Goal: Qwen4-35B-A3B at 128k+ context in daily-driver
sessions, without breaking the machine or evicting the user's apps.

This documents the full search so nobody repeats it. Every number below was measured
on live hardware, not estimated.

## The naive path and why it dies

oMLX's default engine (MLX / VLMBatchedEngine) loads the oQ4e checkpoint Metal-resident:

```
weights (GPU-resident, PLE already offloaded to SSD):  ~22 GB
KV + SDPA at ~100k tokens:                             ~3.3 GB
fp16 activation pools during prefill:                  ~1-2 GB
peak during a 100k+ prefill:                           ~25.4 GB
```

Against a 28 GB memory-guard ceiling (hard watermark ~24-26 GB after macOS takes its
share), a 100k prefill needs more than it's allowed. Result: `Request aborted: process
memory limit exceeded` — mid-session, unpredictably, because it depends on how much
memory macOS and the user's apps are holding that hour.

## Dead ends, in order

| Attempt | Result |
|---|---|
| 128k + turboquant KV (4-bit) + fp16 activations | guard rejects at ~50k mid-session growth |
| Memory guard tier `aggressive` | let oMLX climb to 30.9 GB → **macOS forced restart**. Do not do this. |
| Chunked prefill + safe-zone tuning | delays, doesn't fix: peak is the problem |
| Custom ceiling 30 GB | ceiling knob is ignored unless tier = `custom`; after setting tier correctly, 85k+ prefills still reject |
| 64k window | stable — but half the requirement |
| 56k window | stable with margin — still not 128k |
| Smaller quant (oQ3e) | same ~31 GB on disk — the PLE table dominates and doesn't shrink |
| Abliterated MLX build | 34 GB — same size class |
| Raising `iogpu.wired_limit_mb` (sysctl) | more GPU headroom, same guard math — and it resets on reboot |

Eight configurations. All failed for the same reason: **the MLX engine's architecture
buys 102 tok/s decode by pinning all weights in Metal memory, and a 33 GB checkpoint
plus 128k of KV does not fit in what's left of 36 GB.**

## The pattern that should have been obvious sooner

A friend's config note said "4.7 GB RSS, weights managed via SSD offload and lazy
loading." We compared configs, saw he had 64 GB RAM, and concluded RAM was the
difference. Wrong — **the low RSS was the engine, not the RAM.**

## The fix: the Splash engine

oMLX can serve models through an external engine — Splash (`incoai/tap/splash`) —
instead of its in-process MLX engine. Splash:

- streams weights from SSD (only touched rows load)
- streams the 11.5 GB PLE n-gram table via `pread` — never resident
- pages KV to an SSD cache past the resident budget (~254k tokens)
- uses DFlash2 speculative decoding to keep decode at ~104 tok/s

Two upstream PRs made Qwen4-on-Splash work:

- [jundot/omlx#5928](https://github.com/jundot/omlx/pull/5928) — Qwen4-35B-A3B support
- [jundot/omlx#6069](https://github.com/jundot/omlx/pull/6069) — counts the streamed PLE
  table correctly in the memory estimate (before it: 30.43 GiB estimated for what
  actually runs in ~17)

Both merged to `main` after the 0.8.5 release — **install oMLX HEAD** (`brew install
--HEAD jundot/omlx/omlx`). The setup script checks for the support marker and refuses
to continue without it.

Validation from the #6069 author (24 GB M4 Pro, oQ2.5e quant): a 255,635-token prompt
answered correctly with a 16.95 GiB peak footprint. Our numbers on 36 GB with oQ4e:
full 44k→259k growth curve passing, 18 GB pinned budget, ~30% system free.

## The final configuration

```json
// ~/.omlx/model_settings.json (per-model)
{
  "external_engine": "splash",
  "dflash_draft_model": "~/.omlx/models/Qwen4-35B-A3B-Dflash2",
  "max_context_window": 262144,
  "qwen4_ple_ssd_offload": true,
  "mtp_enabled": true,
  "preserve_thinking": true
}
// ~/.omlx/settings.json
{
  "server":  { "port": 9090 },
  "memory":  { "memory_guard_tier": "custom",
               "memory_guard_custom_ceiling_gb": 28.0 },
  "integrations": { "splash_max_memory_gb": 18.0 }
}
```

`splash_max_memory_gb` is the headroom knob: Splash plans within it, resident KV shrinks
as context grows, spill goes to the SSD cache (~96 GiB quota). Uncapped, Splash planned
25.2 GB for itself and system-wide usage peaked at 34 GB; capped at 18, the same
262k workload holds the whole machine at ~30% free.

## Gotchas found the hard way

1. **Qwen4 ships no `tokenizer.json`** — Splash requires one. Convert from
   `tiktoken.model` (see llm-setup.sh step 5). Without the ByteLevel pre_tokenizer and
   decoder, tokenization silently splits every character — outputs are garbage.
2. **The oQ4e repo's `chat_template.jinja` may be a 15-byte "Entry not found" stub**
   (Xet CDN corruption). Splash errors with "chat template must end with an assistant
   generation prefix". Pull the real one from `mlx-community/Qwen4-35B-A3B-4bit`.
3. **`memory_guard_custom_ceiling_gb` is ignored unless `memory_guard_tier` is
   `"custom"`** — the tier picks whether the custom number is used at all.
4. **Never set the guard tier to `aggressive` to squeeze past a prefill limit.** It
   trades the safety margin that keeps macOS from killing the machine.
5. **`ps` RSS excludes Metal GPU-wired memory on macOS.** Measure with
   `footprint <pid>` (phys_footprint includes IOAccelerator) or you'll believe a
   22 GB process is 3 GB.

## Lessons

- When memory math won't close, question the engine's **residency model**, not its settings.
- A config difference you can't explain (4.7 GB RSS on identical models) is an engine
  difference, not noise — chase it.
- Measure peak, not idle. Measure footprint, not RSS.
