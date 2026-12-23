#!/usr/bin/env bash
# Tests for kiln/check-refs.py, then the check itself over every skill in this repo
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$DIR/.."
SCRIPT="$REPO/skills/kiln/check-refs.py"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
pass=0; fail=0 cases=0

mkdir -p "$ROOT/owl/references" "$ROOT/jury" "$ROOT/gadfly"
printf '#!/usr/bin/env bash\ncase "$1" in --hoot) ;; --wing=*) ;; esac\n' > "$ROOT/owl/hoot.sh"
printf '# Night shift\n' > "$ROOT/owl/references/night.md"
printf -- '---\nname: owl\n---\n/owl --perch\n' > "$ROOT/owl/SKILL.md"
printf -- '---\nname: jury\n---\n/jury <skill> --headless\n' > "$ROOT/jury/SKILL.md"
printf -- '---\nname: gadfly\n---\n/gadfly <spec> --prd <prd>\n' > "$ROOT/gadfly/SKILL.md"

# check <desc> <expected exit> <needle or ""> <markdown>
check() {
    local desc="$1" expected="$2" needle="$3" md out rc
    # A counter: BSD mktemp keeps X's before a suffix literal, so each case after the first collided on macOS
    cases=$((cases + 1)); md="$ROOT/case-$cases.md"
    printf '%s\n' "$4" > "$md"
    out=$(python3 "$SCRIPT" --root "$ROOT" "$md" 2>&1); rc=$?
    if [ "$rc" = "$expected" ] && { [ -z "$needle" ] || grep -qF -- "$needle" <<<"$out"; }; then
        echo "  PASS: $desc"; pass=$((pass+1))
    else
        echo "  FAIL: $desc (expected $expected${needle:+ with \"$needle\"}, got $rc: $out)"; fail=$((fail+1))
    fi
}

echo "=== check-refs.py ==="
check "existing script and reference doc pass" 0 "OK: 2 references" 'Run `bash ~/.claude/skills/owl/hoot.sh`, then read ~/.claude/skills/owl/references/night.md.'
check "renamed script fails" 1 "hoot-v2.sh does not exist" 'Run `bash ~/.claude/skills/owl/hoot-v2.sh`.'
check "sentence-ending period is not part of the path" 0 "" 'Read ~/.claude/skills/owl/references/night.md.'
check "script flag the script parses passes" 0 "" '`bash ~/.claude/skills/owl/hoot.sh --hoot --wing=left <dir>`'
check "script flag the script lacks fails" 1 "has no --screech option" '`bash ~/.claude/skills/owl/hoot.sh --hoot --screech`'
check "a flag after a pipe belongs to the next command" 0 "" '`bash ~/.claude/skills/owl/hoot.sh --hoot | grep --count owl`'
check "an allowed-tools grant is not a call" 0 "" 'allowed-tools: Bash(bash ~/.claude/skills/owl/hoot.sh:*), Bash(git branch -r --contains:*)'
check "skill flag the skill documents passes" 0 "" 'Then run `/owl --perch`.'
check "skill flag the skill lacks fails" 1 "/owl has no --swoop flag" 'Then run `/owl --swoop`.'
check "a passed-through skill lends its flags" 0 "" 'Run `/jury gadfly <spec> --prd <prd> --headless`.'
check "unknown skill with a flag fails" 1 "/heron is not an installed skill" 'Run `/heron --fish`.'
check "a path in code without flags is not a skill call" 0 "" 'Write it to `/tmp/owl-notes.md`.'
check "a fenced usage line is checked too" 1 "/owl has no --nap flag" $'```\n/owl --nap\n```'

echo ""
echo "=== every skill in this repo ==="
out=$(python3 "$SCRIPT" --root "$REPO/skills" "$REPO"/skills/*/SKILL.md "$REPO"/skills/*/references/*.md 2>&1); rc=$?
if [ "$rc" = 0 ] && ! grep -q "OK: 0 references" <<<"$out"; then
    echo "  PASS: $out"; pass=$((pass+1))
else
    echo "  FAIL: ${out:-no output}"; fail=$((fail+1))
fi

echo ""
echo "  --- $pass passed, $fail failed ---"
[ "$fail" -eq 0 ]
