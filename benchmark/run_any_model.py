#!/usr/bin/env python3
"""Run the benchmark against ANY OpenAI-compatible endpoint.

Works with: OpenAI, any LiteLLM/proxy, local llama.cpp server, vLLM, Ollama's
OpenAI port (11434/v1), LM Studio, Together, Groq, etc.

Usage:
  python run_any_model.py --base-url http://localhost:11434/v1 --model alpha_x_p01
  python run_any_model.py --base-url https://api.openai.com/v1 --model gpt-5.1 \
      --api-key-env OPENAI_API_KEY --max-tokens 4000

Thinking models: give --max-tokens 3000+ so reasoning cannot starve the
answer. Reasoning lands in reasoning_content; the answer in content.

Output: answers-<model>.jsonl (resumable — rerun to continue after a crash),
then score it with score.py.
"""
import argparse
import json
import os
import re
import time
import urllib.request

SYSTEM = ("You are a web application security expert. Answer the "
          "multiple-choice question with only the letter of the correct option.")


def parse_letter(text):
    text = str(text)
    for pat in (r"^\s*([A-D])\s*[\)\.:]?", r"([A-D])\s*[\)\.:]",
                r"answer(?:\s+is)?[:\s]*([A-D])\b", r"^\s*([A-D])\s*$"):
        m = re.search(pat, text, re.I | re.M)
        if m:
            return m.group(1).upper()
    for m in re.finditer(r"\b([B-D])\b", text):
        return m.group(1)
    return None


def chat(base_url, api_key, model, user, max_tokens, extra):
    payload = {"model": model, "temperature": 0, "max_tokens": max_tokens,
               "messages": [{"role": "system", "content": SYSTEM},
                            {"role": "user", "content": user}]}
    payload.update(extra or {})
    last = None
    for attempt in range(4):
        try:
            req = urllib.request.Request(
                base_url.rstrip("/") + "/chat/completions",
                data=json.dumps(payload).encode(),
                headers={"Content-Type": "application/json",
                         "Authorization": f"Bearer {api_key}"})
            with urllib.request.urlopen(req, timeout=900) as r:
                d = json.loads(r.read())
            msg = d["choices"][0]["message"]
            content = msg.get("content") or ""
            if not content.strip():
                reason = msg.get("reasoning_content") or msg.get("reasoning") or ""
                content = reason[-300:] + "  [NO FINAL ANSWER — raise --max-tokens]"
            return content
        except Exception as e:
            last = e
            time.sleep(5 * (attempt + 1))
    return f"[ERROR] {last}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", required=True, help="e.g. http://localhost:11434/v1")
    ap.add_argument("--model", required=True)
    ap.add_argument("--api-key-env", default=None,
                    help="env var holding the API key (default: none)")
    ap.add_argument("--api-key", default="none",
                    help="literal API key (default: none)")
    ap.add_argument("--max-tokens", type=int, default=1024,
                    help="3000+ recommended for thinking models")
    ap.add_argument("--extra", default=None,
                    help='extra JSON merged into the request, e.g. \'{"reasoning_effort":"none"}\'')
    ap.add_argument("--limit", type=int, default=0, help="only first N questions")
    args = ap.parse_args()

    api_key = (os.environ.get(args.api_key_env) if args.api_key_env
               else args.api_key)
    extra = json.loads(args.extra) if args.extra else {}

    questions = [json.loads(l) for l in open("questions.jsonl")]
    if args.limit:
        questions = questions[: args.limit]

    safe = re.sub(r"[^A-Za-z0-9_.-]", "-", args.model)
    out_path = f"answers-{safe}.jsonl"
    done = {}
    try:
        for line in open(out_path):
            r = json.loads(line)
            done[r["i"]] = r
    except FileNotFoundError:
        pass

    out = open(out_path, "a")
    t0 = time.time()
    for q in questions:
        if q["i"] in done:
            continue
        letters = "ABCD"
        body = q["question"] + "\n" + "\n".join(
            f"{letters[j]}) {o}" for j, o in enumerate(q["options"]))
        raw = chat(args.base_url, api_key, args.model,
                   body + "\n\nAnswer with only the letter.",
                   args.max_tokens, extra)
        rec = {"i": q["i"], "pred": parse_letter(raw), "raw": str(raw)[:200]}
        out.write(json.dumps(rec, ensure_ascii=False) + "\n")
        out.flush()
        n = sum(1 for _ in open(out_path))
        if n % 25 == 0:
            el = time.time() - t0
            print(f"  {n}/{len(questions)} ({el/60:.1f} min)", flush=True)
    out.close()
    print(f"\n[+] answers written to {out_path}")
    print(f"[+] score with:  python score.py {out_path}")


if __name__ == "__main__":
    main()
