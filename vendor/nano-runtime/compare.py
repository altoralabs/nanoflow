"""Check paired outputs from a local Nano runtime build. No transcript content is printed."""
# Copyright 2026 Whisper Notes. Apache-2.0
import argparse
import json
from pathlib import Path
import subprocess
import sys

def run(exe, mode, lang, inputs):
    # Keep stderr out of the report as a platform diagnostic might contain input file names.
    proc = subprocess.run([exe, mode, lang, *inputs], capture_output=True, check=False)
    if proc.returncode:
        raise ValueError(mode + " failed. Check language, input format and model resources.")
    rows = [json.loads(s) for s in proc.stdout.splitlines()]
    position = 0
    for i in range(len(inputs)):
        n = 0
        start = 0.0
        while position < len(rows) and rows[position]["index"] == i:
            row = rows[position]
            if row["window"] != n or row["start"] != start or not row["end"] > start:
                raise ValueError("Noncontiguous output")
            n += 1
            start = row["end"]
            position += 1
        if n == 0:
            raise ValueError("Missing input")
    if position != len(rows):
        raise ValueError("Unexpected input")
    return rows

def diff(a, b):
    if len(a) != len(b):
        raise ValueError("Different window counts")
    count = {"text": 0, "status": 0, "word_labels": 0, "word_times": 0}
    for x, y in zip(a, b):
        if any(x[k] != y[k] for k in ("index", "window", "start", "end")):
            raise ValueError("Different window boundaries")
        count["text"] += x["text"] != y["text"]
        count["status"] += x["alignment"] != y["alignment"]
        count["word_labels"] += [w["text"] for w in x["words"]] != [w["text"] for w in y["words"]]
        count["word_times"] += [(w["start"], w["end"]) for w in x["words"]] != [
            (w["start"], w["end"]) for w in y["words"]]
    return count

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path)
    p.add_argument("language")
    p.add_argument("audio", type=Path, nargs="+")
    args = p.parse_args()
    try:
        exe = (args.runtime / "nano").resolve(strict=True)
        a = run(exe, "original", args.language, args.audio)
        results = {m: diff(a, run(exe, m, args.language, args.audio)) for m in ("single", "batch")}
        print(json.dumps(dict(files=len(args.audio), windows=len(a),
                              original_words=sum(len(x["words"]) for x in a),
                              differing_windows=results), indent=2))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        p.exit(1, "Check failed. " + str(exc) + "\n")
    sys.exit(2 if any(any(v.values()) for v in results.values()) else 0)
