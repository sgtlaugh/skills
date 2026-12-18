#!/usr/bin/env python3
"""Check that a tightened ticket draft kept everything the original had.

Usage: python3 keep.py <<'EOF'
       <original draft>
       === TIGHTENED ===
       <tightened draft>
       EOF

Each draft is `Title: ...`, a blank line, the Markdown body, then `--- Comment ---` and the comment (or `none`).
Prints `keep: ok` and exits 0, or prints each problem and exits 1. A problem is: a number, link, ticket key or
mention that was lost or added; fewer open questions or acceptance criteria (two merged into one); or a summary
over two sentences.
"""
import re
import sys

MARKER = "=== TIGHTENED ==="
SENTENCE = re.compile(r"(?<=[.!?])\s+(?=[A-Z`\[(])")


def items(md):
    text = re.sub(r"\]\([^)]*\)", "]", md)
    text = re.sub(r"(?m)^\s*\d+\.\s", "", text)
    numbers = set()
    for digits, k in re.findall(r"(?<![\w./#-])(\d[\d,.]*\d|\d)(k?)(?![\w/])", text):
        try:
            value = float(digits.replace(",", "")) * (1000 if k else 1)
        except ValueError:
            continue
        numbers.add(str(int(value)) if value == int(value) else str(value))
    return {
        "numbers": numbers,
        "links": set(re.findall(r"\]\(([^)]+)\)", md)),
        "ticket keys": set(re.findall(r"\b[A-Z][A-Z0-9]+-\d+\b", text)),
        "mentions": set(re.findall(r"@\[[^\]]+\]\([^)]+\)", md)),
        "open questions": count_items(md, "question"),
        "acceptance criteria": count_items(md, "acceptance"),
    }


def count_items(md, heading):
    n, inside = 0, False
    for line in md.splitlines():
        if line.startswith("#"):
            inside = heading in line.lower()
        elif line.startswith(":::"):
            inside = False
        elif inside and re.match(r"^\s*([-*]|\d+\.)\s", line):
            n += 1
    return n


def summary_sentences(md):
    md = md.lstrip()
    body = md.split("\n", 1)[1] if md.startswith("Title:") else md
    for para in re.split(r"\n\s*\n", body):
        para = "\n".join(l for l in para.splitlines() if not l.startswith(":::")).strip()
        if para and not para.startswith("#"):
            return len([s for s in SENTENCE.split(para) if s.strip()])
    return 0


def problems(original, tightened):
    a, b = items(original), items(tightened)
    out = []
    for kind in ("numbers", "links", "ticket keys", "mentions"):
        if a[kind] - b[kind]:
            out.append(f"lost {kind}: {sorted(a[kind] - b[kind])}")
        if b[kind] - a[kind]:
            out.append(f"new {kind}: {sorted(b[kind] - a[kind])}")
    for kind in ("open questions", "acceptance criteria"):
        if b[kind] < a[kind]:
            out.append(f"{kind}: {a[kind]} -> {b[kind]}")
    if summary_sentences(tightened) > 2:
        out.append("summary over 2 sentences")
    return out


def main():
    text = sys.stdin.read()
    if MARKER not in text:
        print(f"keep: no '{MARKER}' line between the two drafts", file=sys.stderr)
        sys.exit(2)
    original, tightened = text.split(MARKER, 1)
    found = problems(original, tightened)
    print("\n".join(found) or "keep: ok")
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
