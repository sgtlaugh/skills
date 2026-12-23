#!/usr/bin/env bash
# Tests for the portability lint, then the lint over this repo's shell files.
# Catches GNU-only forms that break on macOS's BSD tools from the Linux job, without waiting for a macOS run.
DIR="$(cd "$(dirname "$0")" && pwd)"
SANDBOX=$(mktemp -d) || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
pass=0; fail=0
check() { if eval "$2"; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1"; fail=$((fail+1)); fi; }

# lint [files...]: prints file:line: rule - fix, exit 1 on any; with no files it scans the repo's tracked shell files
lint() {
    python3 -I - "$DIR/.." "$0" "$@" <<'PY'
import os, re, subprocess, sys

repo, me, files = sys.argv[1], os.path.realpath(sys.argv[2]), sys.argv[3:]
CMD = r'(?:^|[\s;&|(`])'
RULES = [
    ('sed -i', CMD + r'sed\s+(?:-[A-Za-z]+\s+)*-[A-Za-z]*i(?:\s|$)', "BSD sed takes the next word as a backup suffix: sed -i.bak ... && rm the .bak"),
    ('mktemp suffix', r'mktemp\b[^|;&]*?X{3,}[^X\s"\'/)}]', 'BSD mktemp only fills trailing X\'s: end the template in X\'s, then mv to add a suffix'),
    ('date -d', CMD + r'date\s+(?:-[A-Za-z]+\s+)*(?:-[A-Za-z]*d\b|--date\b)', 'BSD date has no -d: fall back with || date -j -f ... or -v'),
    ('find -printf', CMD + r'find\b[^|;&]*\s-printf\b', 'BSD find has no -printf: use stat, or ls on the results'),
    ('stat -c', CMD + r'stat\s+(?:-[A-Za-z]+\s+)*(?:-[A-Za-z]*c\b|--format\b|--printf\b)', 'BSD stat takes -f: fall back with || stat -f ...'),
    ('fallocate', CMD + r'fallocate\b', 'macOS has no fallocate: dd if=/dev/zero bs=1048576 count=N'),
    ('grep -P', CMD + r'grep\s+(?:-[A-Za-z]+\s+)*-[A-Za-z]*P', 'BSD grep has no -P: use -E, or perl or python'),
    ('dd bs=<n>M', r'\bdd\b[^|;&]*\bbs=\d+[KMG]\b', 'BSD dd wants a lowercase or plain size: bs=1048576'),
    ('touch -d relative', CMD + r'touch\s+(?:-[A-Za-z]+\s+)*-d\s+[\'"][^\'"]*\b(?:ago|hours?|days?|minutes?|tomorrow|yesterday)\b',
     "BSD touch -d takes only an absolute time: touch -t, or compute the time first"),
    ('tac/numfmt', r'(?:^\s*|[;&|(`]\s*|\b(?:then|do|else)\s+)(?:tac|numfmt)(?=\s|$)', 'macOS has neither: tail -r, or awk'),
]
LINUX_ONLY = re.compile(r'uname[^\n]*[^!]=\s*Linux\s*\]\s*\|\||#.*\bLinux only')
PLATFORM = re.compile(r'\b(?:GNU|BSD|macOS|Linux)\b')

def shell_files():
    out = subprocess.run(['git', '-C', repo, 'ls-files', '-z'], capture_output=True, text=True, check=True).stdout
    for rel in filter(None, out.split('\0')):
        path = os.path.join(repo, rel)
        if not os.path.isfile(path) or os.path.islink(path):
            continue
        if rel.endswith(('.sh', '.bash')):
            yield path
            continue
        try:
            with open(path, encoding='utf-8') as f:
                if re.match(r'#!.*\b(?:ba|z|da)?sh\b', f.readline()):
                    yield path
        except (UnicodeDecodeError, OSError):
            pass

def split_comment(line):
    """(code, comment): the comment starts at the first # outside quotes that begins a word."""
    quote, k = None, 0
    while k < len(line):
        ch = line[k]
        if ch == '\\' and quote != "'":
            k += 2
            continue
        if quote:
            quote = None if ch == quote else quote
        elif ch in '\'"':
            quote = ch
        elif ch == '#' and (k == 0 or line[k - 1] in ' \t'):
            return line[:k], line[k:]
        k += 1
    return line, ''

found = 0
for path in (files or shell_files()):
    if os.path.realpath(path) == me:
        continue
    with open(path, encoding='utf-8', errors='replace') as f:
        parts = [split_comment(l) for l in f.read().split('\n')]
    # A file that refuses to run off Linux, or says in a comment it is Linux only, may use GNU forms freely
    if any(LINUX_ONLY.search(code + comment) for code, comment in parts[:40]):
        continue
    for i, (code, _) in enumerate(parts):
        for name, pattern, fix in RULES:
            m = re.search(pattern, code)
            if not m:
                continue
            tool = re.escape(name.split()[0].split('/')[0])
            # A fallback is the command right after ||, the same tool in another form (|| stat -f), on this line or the next
            nxt = parts[i + 1][0].lstrip() if i + 1 < len(parts) else ''
            alts = code[m.end():].split('||', 1)[1:] + ([nxt[2:]] if nxt.startswith('||') else [])
            firsts = [re.split(r'[;|&)]', a)[0] for a in alts]
            if any(re.match(r'\s*(?:\{\s*)?(?:\w+=\S*\s+)*' + tool + r'\b', a) and not re.search(pattern, a) for a in firsts):
                continue
            # So is a comment on the line or close by that names this tool and the platform it is for
            near = [comment for _, comment in parts[max(0, i - 3):i + 2]]
            if any(PLATFORM.search(c) and re.search(r'\b' + tool + r'\b', c) for c in near):
                continue
            print(f'{os.path.relpath(path, repo)}:{i + 1}: {name} - {fix}')
            found += 1
sys.exit(1 if found else 0)
PY
}

echo "=== portability lint ==="
flags() {  # flags <rule> <shell line>: the lint names that rule for the line
    printf '#!/bin/sh\n%s\n' "$2" > "$SANDBOX/case.sh"
    lint "$SANDBOX/case.sh" | grep -qF ": $1 - "
}
clean() {  # clean <shell text>: the lint passes it
    printf '#!/bin/sh\n%s\n' "$1" > "$SANDBOX/case.sh"
    lint "$SANDBOX/case.sh" >/dev/null
}
check "sed -i with no suffix" 'flags "sed -i" "sed -i \"s/owl/hawk/\" nest.txt"'
check "sed -E -i, which BSD reads as suffix -i" 'flags "sed -i" "sed -E -i \"s/a/b/\" f"'
check "a mktemp suffix after the X's" 'flags "mktemp suffix" "md=\$(mktemp \"\$d/case-XXXX.md\")"'
check "date -d" 'flags "date -d" "until=\$(date -d \"\$day + 1 day\" +%s)"'
check "find -printf" 'flags "find -printf" "find . -name \"*.json\" -printf \"%T@ %p\\n\""'
check "stat -c" 'flags "stat -c" "[ \"\$(stat -c %Y f)\" -lt 9 ]"'
check "fallocate" 'flags "fallocate" "fallocate -l 2G pellets.bin"'
check "grep -P" 'flags "grep -P" "grep -oP \"\\d+\" log"'
check "dd bs=1M" 'flags "dd bs=<n>M" "dd if=/dev/zero of=f bs=1M count=2"'
check "touch -d with a relative time" 'flags "touch -d relative" "touch -h -d \"5 hours ago\" f"'
check "tac" 'flags "tac/numfmt" "tac events.log | head -1"'
check "sed -i with a backup suffix is portable" 'clean "sed -i.bak \"s/a/b/\" f && rm f.bak"'
check "X's at the end of a mktemp template are portable" 'clean "d=\$(mktemp -d \"\${TMPDIR:-/tmp}/owl-XXXXXX\")"'
check "a GNU form with a BSD fallback passes" 'clean "since=\$(date -d \"-7 days\" +%F 2>/dev/null || date -v-7d +%F)"'
check "a fallback on the next line passes" 'clean "$(printf "x=\$(date -d \"\$t\" +%%s 2>/dev/null \\\\\\n    || date -j -f %%F \"\$t\" +%%s)")"'
check "a nearby comment naming the platform passes" 'clean "$(printf "# GNU date on Linux; the else branch is BSD\\nmonth_end() { date -d \\"\$1\\" +%%F; }")"'
check "a comment that mentions a GNU form passes" 'clean "# BSD find has no -printf, so this sorts with ls -tr"'
check "git --stat --format is no stat -c" 'clean "git show --stat --format=%s HEAD"'
check "an option named --date on another command passes" 'clean "C due --date tomorrow"'
check "a file that says it is Linux only is skipped" 'clean "$(printf "# Linux only: cron on the desktop runs it\\nsed -i \\"/x/d\\" f")"'
cat > "$SANDBOX/refuses.sh" <<'SH'
#!/bin/sh
[ "$(uname)" = Linux ] || { echo "Linux only"; exit 2; }
stat -c %Y f
SH
check "a file that refuses to run off Linux is skipped" 'lint "$SANDBOX/refuses.sh" >/dev/null'
check "|| with something else after it is no fallback" 'flags "stat -c" "[ \"\$(stat -c %Y f)\" -lt 9 ] || continue"'
check "the tool's name later on the line is no fallback" 'flags "stat -c" "[ \"\$(stat -c %Y f)\" -lt 9 ] || { echo \"stat failed\"; continue; }"'
check "a fallback that repeats the GNU form is none" 'flags "date -d" "x=\$(date -d \"\$t\" +%s 2>/dev/null || date -d \"@\$t\" +%s)"'
check "a later command on the line is no fallback" 'flags "date -d" "x=\$(date -d \"\$t\" +%s || echo 0); y=\$(date +%F)"'
check "combined flags are caught" 'flags "date -d" "date -ud \"\$x\" +%s" && flags "stat -c" "stat -Lc %Y f"'
check "a nearby comment about something else waives nothing" 'flags "stat -c" "$(printf "# Linux desktop notifications below\n:\n:\nstat -c %%Y f")"'
check "a trailing comment is not linted" 'clean "x=1  # never sed -i here"'
check "tac as a plain word is no command" 'clean "echo tac"'
cat > "$SANDBOX/some-linux.sh" <<'SH'
#!/bin/sh
[ "$(uname)" != Linux ] || notify-send hi
usage() { echo "flag --x is Linux only"; }
stat -c %Y f
SH
check "a guard that only branches, or Linux only in a string, skips no file" 'lint "$SANDBOX/some-linux.sh" | grep -q ": stat -c - "'

out=$(lint); rc=$?
check "no GNU-only form outside Linux-only files in this repo" '[ "$rc" = 0 ]'
[ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/    /'

echo "  --- $pass passed, $fail failed ---"
[ "$fail" -eq 0 ]
