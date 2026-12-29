"""Generate one-key deletions for v2 words outside the original omission set."""
import hashlib

from input_quality import CORPUS, cases, typo_kind


def samples():
    rows = cases()
    common = {text: code for group, code, text in rows if group == "common"}
    original = {text for group, code, text in rows
                if group == "typo" and typo_kind(common[text], code) == "omission"}
    used = {code for _, code, _ in rows}
    for suffix in ("v1", "transfer"):
        fixture = CORPUS.with_name(f"input-quality-{suffix}.tsv")
        used.update(row.split("\t")[1] for row in fixture.read_text(encoding="utf-8").splitlines()[1:])

    # A stable per-word order spreads omissions over initials and finals.
    # Never assign an existing input code to a second target.
    for group, clean, text in rows:
        if group not in ("common", "term") or text in original:
            continue
        positions = sorted(range(len(clean)),
                           key=lambda i: hashlib.sha256(f"{clean}/{i}".encode()).digest())
        for index in positions:
            typed = clean[:index] + clean[index + 1:]
            if typed not in used:
                used.add(typed)
                yield group, clean, typed, text
                break
        else:
            raise ValueError(f"no unused deletion for {clean}")


if __name__ == "__main__":
    print("group\tinput\texpected")
    for _, _, typed, text in samples():
        print("typo", typed, text, sep="\t")
