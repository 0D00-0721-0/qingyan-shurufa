"""Break down exact-commit v2 scores without loading any Rime user data."""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path

CORPUS = Path(__file__).resolve().parents[1] / "tests/fixtures/input-quality-v2.tsv"


def cases():
    rows = CORPUS.read_text(encoding="utf-8").splitlines()
    if rows[0] != "group\tinput\texpected":
        raise ValueError("unexpected TSV header")
    return [tuple(row.split("\t")) for row in rows[1:]]


def typo_kind(clean, typed):
    if len(typed) == len(clean) + 1:
        for i, key in enumerate(clean):
            if typed == clean[:i] + key + clean[i:]:
                return "repeat"
    elif len(typed) == len(clean) - 1:
        for i in range(len(clean)):
            if typed == clean[:i] + clean[i+1:]:
                return "omission"
    elif len(typed) == len(clean):
        changes = [i for i, pair in enumerate(zip(clean, typed)) if pair[0] != pair[1]]
        if len(changes) == 2 and changes[1] == changes[0] + 1:
            i, j = changes
            if (clean[i], clean[j]) == (typed[j], typed[i]):
                return "transpose"
        if len(changes) == 1:
            i = changes[0]
            for row in ("qwertyuiop", "asdfghjkl", "zxcvbnm"):
                if clean[i] in row and typed[i] in row and abs(row.index(clean[i]) - row.index(typed[i])) == 1:
                    return "neighbor"
    raise ValueError(f"invalid one-key error: {clean} -> {typed}")


def buckets(rows):
    clean = {target: code for group, code, target in rows if group == "common"}
    indices = defaultdict(list)
    for group, code, target in rows:
        index = len(indices[group])
        indices[group].append(index)
        if group == "typo":
            indices["typo/" + typo_kind(clean[target], code)].append(index)
        elif group == "mixed":
            position = "prefix" if target[0].isascii() else "suffix" if target[-1].isascii() else "middle"
            indices["mixed/" + position].append(index)
    return indices


def ranks(report):
    scores = report["quality"]
    if (scores["corpusSHA256"] != hashlib.sha256(CORPUS.read_bytes()).hexdigest()
            or scores["metric"] != "exact-whole-commit" or scores["learningEnabled"] is not False
            or not report["dataIsolated"] or scores["count"] != 5000
            or set(scores["groups"]) != {"common", "sentence", "mixed", "term", "typo"}):
        raise ValueError("expected isolated v2 exact-commit results with learning disabled")
    result = {}
    for group, values in scores["groups"].items():
        items = values["ranks"]
        if (values["count"] != 1000 or len(items) != 1000
                or any(type(rank) is not int or not 0 <= rank <= 5 for rank in items)
                or items.count(1) != values["top1"] or len(items) - items.count(0) != values["top5"]):
            raise ValueError(f"inconsistent counts in {group}")
        result[group] = items
    return result


def read_report(path):
    text = path.read_text(encoding="utf-8")
    return json.loads(text[text.index("{"):])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("--baseline", type=Path, help="compare first choices within the same profile")
    args = parser.parse_args()
    report = read_report(args.report)
    current = ranks(report)
    baseline = None
    if args.baseline:
        previous = read_report(args.baseline)
        if any(previous.get(key) != report.get(key) for key in ("profile", "schema", "modelSHA256")):
            parser.error("different profile, schema or model")
        baseline = ranks(previous)

    print("group\tcount\ttop1\ttop5" + ("\tgained\tlost" if baseline else ""))
    for name, indices in buckets(cases()).items():
        group = name.split("/")[0]
        new = [current[group][i] for i in indices]
        line = [name, len(new), new.count(1), len(new) - new.count(0)]
        if baseline:
            old = [baseline[group][i] for i in indices]
            line.extend([sum(a != 1 and b == 1 for a, b in zip(old, new)),
                         sum(a == 1 and b != 1 for a, b in zip(old, new))])
        print(*line, sep="\t")


if __name__ == "__main__":
    main()
