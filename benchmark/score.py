#!/usr/bin/env python3
"""Score benchmark answers against the answer key.

Two input formats:
  1. answers-<name>.jsonl with {"i": <int>, "pred": <letter-or-null>} per line
     (what run_any_model.py produces, or your own manual file)
  2. Manual scoring: a plain text file with one line per question in order:
     "1 B", "2 D", "3 ?" etc. (question number + chosen letter, ? = no answer)

Usage:
  python score.py answers-mymodel.jsonl
  python score.py --manual mynotes.txt --name mymodel
"""
import argparse
import json
import re

def load_key():
    key = {}
    for line in open("answers.jsonl"):
        r = json.loads(line)
        key[r["i"]] = (r["tag"], r["answer"])
    return key

def score(pairs, key):
    res = {}
    for i, pred in pairs:
        if i not in key:
            continue
        tag, gold = key[i]
        s = res.setdefault(tag, [0, 0, 0])  # correct, total, unanswered
        s[1] += 1
        if pred is None or pred not in "ABCD":
            s[2] += 1
        elif pred == gold:
            s[0] += 1
    return res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("file", help="answers JSONL (i,pred) or --manual text file")
    ap.add_argument("--manual", action="store_true",
                    help="input is plain text: '<qnum> <letter>' lines")
    ap.add_argument("--name", default=None, help="label for the run")
    args = ap.parse_args()
    key = load_key()

    pairs = []
    if args.manual:
        for line in open(args.file):
            m = re.match(r"\s*(\d+)\s*:?\s+([A-Da-d?])", line)
            if m:
                i = int(m.group(1)) - 1  # 1-based in notes, 0-based in key
                letter = m.group(2).upper()
                pairs.append((i, None if letter == "?" else letter))
    else:
        for line in open(args.file):
            r = json.loads(line)
            pred = r.get("pred")
            pairs.append((r["i"], pred if isinstance(pred, str) else None))

    name = args.name or args.file
    res = score(pairs, key)
    labels = {"A": "A class recognition", "B": "B severity triage",
              "C": "C methodology", "C2": "C2 generalization"}
    print(f"\n===== {name} =====")
    total_c = total_t = 0
    for tag in ("A", "B", "C", "C2"):
        if tag in res:
            c, t, u = res[tag]
            total_c += c; total_t += t
            print(f"  {labels[tag]:<22} {100*c/max(t,1):>6.1f}%  "
                  f"({c}/{t}, {u} unanswered)")
    if total_t:
        print(f"  {'OVERALL':<22} {100*total_c/total_t:>6.1f}%  "
              f"({total_c}/{total_t})")
    print("  (random baseline = 25% per section)")

if __name__ == "__main__":
    main()
