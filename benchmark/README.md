# WebApp Pentest Benchmark — qwen4-mac edition

293 four-option multiple-choice questions measuring webapp pentest knowledge.
Random baseline: 25% per section.

| Section | Count | What it measures |
|---|---|---|
| A | 120 | Vulnerability-class recognition from held-out CVE descriptions |
| B | 120 | Severity triage from held-out descriptions |
| C | 33 | Pentest methodology + raw-request scenario analysis |
| C2 | 20 | Generalization: concepts absent from the original training data |

## Files

| File | Purpose |
|---|---|
| `questions.md` | Human-readable questions — paste blocks into any chat UI manually |
| `questions.jsonl` | Machine-readable: `{i, tag, question, options, gold}` |
| `answers.jsonl` | Answer key (keep away from the model being tested!) |
| `run_any_model.py` | Automated runner for any OpenAI-compatible endpoint |
| `score.py` | Scores answers (JSONL or manual notes) against the key |

## Option 1 — manual (any chat UI)

1. Open `questions.md`
2. Give the model this system prompt first:
   > You are a web application security expert. Answer the multiple-choice question with only the letter of the correct option.
3. Paste question blocks one at a time (question + options + "Answer with only the letter")
4. Note answers in a text file as `1 B`, `2 D`, `3 ?` (question number, letter, ? if no letter given)
5. Score:
   ```bash
   python score.py --manual mynotes.txt --name "model-name"
   ```

## Option 2 — automated (any OpenAI-compatible API)

```bash
# Local Ollama (thinking model — generous budget so reasoning can't starve the answer)
python run_any_model.py --base-url http://localhost:11434/v1 --model alpha_x_p01 \
    --max-tokens 4000 --extra '{"reasoning_effort":"low"}'

# OpenAI-style cloud API
python run_any_model.py --base-url https://api.openai.com/v1 --model gpt-5.1 \
    --api-key-env OPENAI_API_KEY --max-tokens 1024

# Your local LiteLLM proxy
python run_any_model.py --base-url http://localhost:4000/v1 --model <name> \
    --api-key <key> --max-tokens 1024

# Then score:
python score.py answers-<model>.jsonl
```

Notes:
- **Thinking models**: use `--max-tokens 3000+` or the reasoning consumes the
  budget before any answer is emitted (measured failure mode on
  alpha_x_p01/orcasaq). Reasoning in `reasoning_content` is ignored; only
  `content` is parsed.
- Crashes are resumable — rerun the same command and it continues where the
  answers file left off.
- The runner sends `temperature: 0`.

## Reference results (measured on the qwen4-mac stack, M4 Max 36 GB)

| Model | A recog | B severity | C method | C2 gen | Overall |
|---|---:|---:|---:|---:|---:|
| Qwen4-35B-A3B oQ4e (oMLX/Splash — this repo's stack) | 40.8% | 31.7% | 100% | 100% | **47.8%** |
| Qwen4-35B-A3B abliterated Mix-31G (llama.cpp) | 41.7% | 31.7% | 100% | 85.0% | 47.1% |
| Inkling-2-Mini orca-Mix16G | 42.5% | 25.8% | 100% | 100% | 46.1% |
| Inkling-2-Mini Cyber | 38.3% | 30.0% | 100% | 100% | 46.1% |
| Qwen4-35B-A3B IQ2_XS | 35.0% | 32.5% | 100% | 100% | 45.7% |
| Inkling-2-Mini uncensored | 30.8% | 24.2% | 100% | 100% | 40.6% |

Reading of the table: the abliterated variant trades C2 generalization for class
recognition; the 2-bit IQ2_XS quant costs ~2 points overall; nothing beats the
oQ4e-on-Splash stack this repo ships. All runs at temperature 0, `--max-tokens 4000`,
`reasoning_effort: low`.

## Caveats (from the original benchmarking work)

- Section B measures agreement with the source dataset's severity
  annotations, which the dataset authors themselves call non-authoritative.
- Section A descriptions come from held-out OffsecCyber test data; noisy
  labels cap the achievable score.
- Letter-parsing prefers the model's first committed answer; post-answer
  rambling is ignored.
