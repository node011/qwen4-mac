# qwen4-mac

Run **Qwen4-35B-A3B** (262k context, ~104 tok/s) on a 36 GB Apple Silicon Mac — with full app headroom.

This is the setup that survived the memory war. The naive path (oMLX's default MLX engine) pins
~22 GB of weights Metal-resident and hits the memory guard at ~50k context. The working path
serves the model through **oMLX + the Splash engine**, which streams weights and the 11.5 GB
PLE n-gram table from SSD and pins RAM at a budget you choose.

## Results (M4 Max, 36 GB)

| Metric | Value |
|---|---|
| Context window | **262,144 tokens** (1,048,576 native — KV spills to SSD past ~254k) |
| Decode speed | ~104 tok/s (DFlash2 speculative decoding) |
| Splash RAM budget | 18 GB (pinned; system stays ~30% free for apps) |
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

1. Installs **Splash 1.7.7** (`incoai/tap/splash`) — the streaming engine
2. Installs **oMLX HEAD** — stable 0.8.5 predates Qwen4-on-Splash support
   (needs [jundot/omlx#5928](https://github.com/jundot/omlx/pull/5928) + [#6069](https://github.com/jundot/omlx/pull/6069));
   the script verifies the support marker and refuses to continue without it
3. Downloads `mlx-community/Qwen4-35B-A3B-oQ4e-mtp` + the `RadixArk/Qwen4-35B-A3B-Dflash2`
   draft, with corrupt-stub size checks on every file (Xet CDN occasionally serves
   "Entry not found" placeholders — never trust a 15-byte chat template)
4. **Builds `tokenizer.json` from `tiktoken.model`** — Qwen4 ships no HF fast tokenizer, and
   Splash requires one. Converted via transformers' `TikTokenConverter` with Qwen4's exact
   pre-tokenizer regex + ByteLevel pre_tokenizer/decoder + special tokens, roundtrip-asserted
   before install
5. Pulls the real `chat_template.jinja` (the oQ4e repo doesn't ship one)
6. Writes the validated config: Splash engine, 18 GB budget, custom 28 GB memory guard,
   262k context, port 9090
7. Registers an `omlx-model` CLI (`start|stop|status|logs`) and an omp provider
   (`local-omlx/Qwen4-35B-A3B-oQ4e-mtp`)

## Tuning per machine

Top of `llm-setup.sh`:

```bash
SPLASH_MAX_GB=18    # Splash RAM budget (18 on 36GB; ~12-14 on 24GB)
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
python3 run_any_model.py --base-url http://127.0.0.1:9090/v1 --model Qwen4-35B-A3B-oQ4e-mtp
python3 score.py answers-Qwen4-35B-A3B-oQ4e-mtp.jsonl
```

The `--model` id must match `/v1/models` exactly. Random baseline: 25%.

## Layout

```
llm-setup.sh        # the whole setup, one idempotent script
mem-monitor.sh      # live memory sampler (free%, Splash footprint, swap) for session monitoring
benchmark/          # 293-question webapp-pentest benchmark + runner + scorer
docs/
  memory-war.md     # what didn't work and why — read before tuning anything
  operations.md     # daily use, CLIs, fallback lanes, troubleshooting
```

## License

MIT — see [LICENSE](LICENSE).
