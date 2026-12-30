# qwen4-mac

Run **Qwen4-35B-A3B-Uncensored** (262k context, ~95-120 tok/s) on a **36 GB M3/M4 Apple Silicon Mac** — with full app headroom.

> **⚠️ Hardware requirement: M3 or M4 chip only.**
> This stack uses [Splash](https://github.com/incoai/splash) for SSD weight streaming. Splash requires Apple GPU Family 9 (M3+). M1 and M2 chips (GPU Family 7/8) will get a hard error at startup:
> `Splash needs Apple GPU family 9 or newer (M3 or later) on macOS 26.4 or newer`
> The 35B model also requires a 36 GB machine — a 32 GB Mac's Metal ceiling (~25 GB) is too small to load it even without streaming.
> **On M1/M2 or 32 GB machines, use the [`m1pro/`](m1pro/) folder** — a separate stack:
> [m1pro/README.md](m1pro/README.md) (plan) + `./m1pro/setup.sh` (automated).
> It runs the same uncensored Qwen4-35B model as oQ2.5e through oMLX's **native MLX engine**
> (no Splash), targeting 128k context at ~35-50 tok/s on an M1 Pro 32 GB.
> 32 GB configs must lower the ceiling/wired limit and may need 64k context.
>
> | | M3/M4 36 GB (this README) | M1/M2 32 GB ([m1pro/](m1pro/)) |
> |---|---|---|
> | Engine | Splash 1.9.3 (SSD streaming + DFlash2) | oMLX native MLX |
> | Model | Chungulus Uncensored oQ4e-MTP (~34 GB) | studio-rizi Uncensored oQ2.5e-MTP (~28 GB) |
> | Context | 262k | 128k target (64k fallback) |
> | Wired limit | 33 GB persistent | 26 GB persistent |
> | Guard ceiling | 28 GB | 24 GB |
>
> Run on the MacBook: `git clone https://github.com/node011/qwen4-mac && ./qwen4-mac/m1pro/setup.sh`
>
> The M1 Pro setup is a plan (not hardware-tested here) — details, Option B (Inkling-2-Mini 26B,
> ~14 GB) and tuning fallbacks are in [m1pro/README.md](m1pro/README.md).

This is the setup that survived the memory war. The naive path (oMLX's default MLX engine) pins
~22 GB of weights Metal-resident and hits the memory guard at ~50k context. The working path
serves the **abliterated (uncensored) Chungulus oQ4e-MTP build** through **oMLX + the Splash engine**, which streams weights and the 11.5 GB
PLE n-gram table from SSD and pins RAM at a budget you choose.

## Model choice: uncensored (abliterated)

The stack now defaults to `Chungulus/Qwen4-35B-A3B-Uncensored-MLX-oQ4e-MTP` — an abliterated
build with the identical oQ4e-MTP quant layout (3260/3260 tensors match the mlx-community
original). Why: the censored model doesn't hard-refuse exploit work, it burns its output
budget on compliance preambles that truncate PoCs mid-build — measured on RCE/command-injection
prompts during authorized testing. The uncensored build delivers the vulnerable pattern plus
the fix directly.

Both models are drop-in interchangeable: change `MODEL_REPO`/`MODEL_ID` at the top of
`llm-setup.sh` to the mlx-community originals if you want the censored variant.

## Results (M4 Max, 36 GB)

| Metric | Value |
|---|---|
| Context window | **262,144 tokens** (1,048,576 native — KV spills to SSD past ~254k) |
| Decode speed | ~95-120 tok/s (DFlash2 speculative decoding; oMLX 0.8.9 + Splash 1.9.3) |
| Splash RAM budget | 22 GB (pinned; system stays ~30% free for apps) |
| Full growth curve 44k→259k | all pass, 0.8–50s per request |
| Cached turns | 0.8–1.1s |

## Quick start

```bash
# requires: Homebrew + HF token with mlx-community access
export HF_TOKEN=hf_...

git clone https://github.com/node011/qwen4-mac
cd qwen4-mac
./llm-setup.sh
```

~35 GB download (model + DFlash2 draft). Every step is idempotent — a failed run resumes cleanly.

## What the script does

1. Installs **Splash 1.9.3** (`incoai/tap/splash`; if the tap formula still points at 1.9.0
   the script patches it to 1.9.3) — the streaming engine
2. Installs **oMLX 0.8.9** (DMG release) — stable build with Qwen4-on-Splash support
   ([jundot/omlx#5928](https://github.com/jundot/omlx/pull/5928) + [#6069](https://github.com/jundot/omlx/pull/6069)),
   plus the persistent iogpu wired-limit LaunchDaemon required for DFlash2
3. Downloads `Chungulus/Qwen4-35B-A3B-Uncensored-MLX-oQ4e-MTP` + the `RadixArk/Qwen4-35B-A3B-Dflash2`
   draft, with corrupt-stub size checks on every file (Xet CDN occasionally serves
   "Entry not found" placeholders — never trust a 15-byte chat template)
4. **Tokenizer setup** — the uncensored repo ships a ready, roundtrip-validated `tokenizer-compat/`;
   the script verifies it and neutralizes the custom-code auto_map (the original mlx-community
   repo ships no tokenizer.json — see git history for the hand-built TikTokenConverter path)
5. Uses the repo's real `chat_template.jinja` (the original mlx-community oQ4e repo doesn't ship one)
6. Writes the validated config: Splash engine, 22 GB budget, custom 28 GB memory guard,
   262k context, port 9090
7. Registers a `qwen4` CLI (`start|stop|status|logs`) and an omp provider
   (`local-omlx/Qwen4-35B-A3B-Uncensored-oQ4e-MTP`)

## Tuning per machine

Top of `llm-setup.sh`:

```bash
SPLASH_MAX_GB=22    # Splash RAM budget (22 on 36GB; ~12-14 on 24GB)
GUARD_CEILING_GB=28 # oMLX memory guard ceiling (28 on 36GB; ~20 on 24GB)
CTX=262144          # 262144 validated; up to 1048576 native
```

## Why not the default engine?

The full story is in [docs/memory-war.md](docs/memory-war.md) — every dead end we measured
(guard tiers, turboquant, fp16, ceiling math, 8 configurations, one system crash) and why the
Splash engine's SSD-streaming architecture is the only thing that closes the math on 36 GB.

## Benchmarking models

[`benchmark/`](benchmark/) carries a 293-question webapp-pentest benchmark
(4-option multiple choice: vuln-class recognition from held-out CVE descriptions,
severity triage, methodology, generalization). It works with any
OpenAI-compatible endpoint:

```bash
cd benchmark
python3 run_any_model.py --base-url http://127.0.0.1:9090/v1 --model Qwen4-35B-A3B-Uncensored-oQ4e-MTP
python3 score.py answers-Qwen4-35B-A3B-Uncensored-oQ4e-MTP.jsonl
```

The `--model` id must match `/v1/models` exactly. Random baseline: 25%.

## Layout

```
llm-setup.sh        # the whole setup, one idempotent script (M3/M4, Splash)
m1pro/              # M1/M2 32 GB stack: README.md (plan) + setup.sh (automated)
qwen4-tunnel.sh     # SSH tunnel helper (client/reverse/check) for reaching :9090 from another host
mem-monitor.sh      # live memory sampler (free%, Splash footprint, swap) for session monitoring
benchmark/          # 293-question webapp-pentest benchmark + runner + scorer
docs/
  memory-war.md     # what didn't work and why — read before tuning anything
  operations.md     # daily use, CLIs, fallback lanes, troubleshooting
```

## License

MIT — see [LICENSE](LICENSE).
