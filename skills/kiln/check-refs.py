#!/usr/bin/env python3
"""Check that the files, script flags and skill flags a skill's markdown references exist.

Usage: check-refs.py [--root DIR] FILE...

--root is the skills dir references resolve against (default ~/.claude/skills).
Prints one FAIL line per broken reference and exits 1, else prints a summary and exits 0.
"""
import os
import re
import sys

PATH_RE = re.compile(r"~/\.claude/skills/([A-Za-z0-9._-]+)/([A-Za-z0-9._/-]*[A-Za-z0-9_-])")
CODE_RE = re.compile(r"`(/[a-z][a-z0-9-]*)((?: [^`\n]*)?)`")
FENCE_LINE_RE = re.compile(r"^\s*(/[a-z][a-z0-9-]*)((?: .*)?)$")
FLAG_RE = re.compile(r"--[a-z][a-z0-9-]*")
STOP_TOKENS = {"|", "||", "&&", ";", ">", "2>&1", "<<", "<<<"}


def main(argv):
    root = os.path.expanduser("~/.claude/skills")
    files = []
    args = iter(argv)
    for a in args:
        if a == "--root":
            root = next(args, None)
            if root is None:
                return usage()
        elif a.startswith("-"):
            return usage()
        else:
            files.append(a)
    if not files:
        return usage()

    failures, checked = [], 0
    for path in files:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
        in_fence = False
        for n, line in enumerate(lines, 1):
            if line.lstrip().startswith("```"):
                in_fence = not in_fence
                continue
            where = f"{path}:{n}"
            for m in PATH_RE.finditer(line):
                checked += 1
                failures += check_path(root, m, line, where)
            calls = [(m.group(1), m.group(2)) for m in CODE_RE.finditer(line)]
            if in_fence and (m := FENCE_LINE_RE.match(line)):
                calls.append((m.group(1), m.group(2)))
            for name, rest in calls:
                checked += 1
                failures += check_skill_call(root, name[1:], rest, where)

    for f in failures:
        print(f"FAIL {f}")
    if failures:
        return 1
    print(f"OK: {checked} references in {len(files)} file(s)")
    return 0


def check_path(root, m, line, where):
    skill, rel = m.group(1), m.group(2)
    target = os.path.join(root, skill, rel)
    if not os.path.exists(target):
        return [f"{where}: {m.group(0)} does not exist"]
    if not rel.endswith((".sh", ".py")):
        return []
    with open(target, encoding="utf-8") as f:
        script = f.read()
    return [
        f"{where}: {m.group(0)} has no {flag} option"
        for flag in flags_after(line[m.end():])
        if not re.search(re.escape(flag) + r"(?![a-z0-9-])", script)
    ]


def check_skill_call(root, name, rest, where):
    flags = FLAG_RE.findall(rest)
    if not flags:
        return []
    own = os.path.join(root, name, "SKILL.md")
    if not os.path.isfile(own):
        return [f"{where}: /{name} is not an installed skill"]
    # A skill that runs another skill (/jury gadfly --prd) passes that skill's flags through.
    docs = [read(own)] + [
        read(p)
        for word in rest.split()
        if re.fullmatch(r"[a-z][a-z0-9-]*", word)
        and os.path.isfile(p := os.path.join(root, word, "SKILL.md"))
    ]
    return [
        f"{where}: /{name} has no {flag} flag"
        for flag in dict.fromkeys(flags)
        if not any(re.search(re.escape(flag) + r"(?![a-z0-9-])", d) for d in docs)
    ]


def flags_after(tail):
    flags = []
    # An allowed-tools grant (`render.sh:*),`) is followed by punctuation, not arguments.
    if not tail[:1].isspace():
        return flags
    for token in tail.split():
        if token in STOP_TOKENS or token.startswith(("|", ";", ">", "2>")):
            break
        word = token.split("`")[0]
        if word.startswith("--") and (m := FLAG_RE.match(word)):
            flags.append(m.group(0))
        if "`" in token or token.endswith(")"):
            break
    return flags


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def usage():
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
