#!/usr/bin/env bash
# Tests for niceticket/keep.py: what counts as a lost item when a draft is tightened, and what doesn't
DIR="$(cd "$(dirname "$0")" && pwd)"
K="$DIR/../skills/niceticket/keep.py"
pass=0; fail=0
assert() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi
}
ORIG='Title: Owl Mail Stops at the First 5,000 Letters

Owl mail stops at the first 5,000 letters, so large roosts lose post. It cut short 212 deliveries across 40 roosts.

### Cause
- One query is capped at 5,000 rows: [post.ts:88-92](https://github.com/acme/owlpost/blob/3f9c2d1/src/post.ts#L88-L92).
- The cap protects the shared sorting barn, flooded on Dec 9, 2026 (see OWL-120).

### Open questions
1. Is this worth building?
2. What pace is safe?

### Acceptance criteria
- Every letter arrives, whatever the roost size.
- A restarted delivery resumes.

:::expand Evidence
- About 750k letters wait in the barn.
:::

--- Comment ---
@[Ada Owl](5b10ac8d) can you answer the open questions?'
check() { printf '%s\n=== TIGHTENED ===\n%s\n' "$ORIG" "$1" | python3 "$K"; echo "rc=$?"; }
edit() { python3 -c 'import sys; print(sys.argv[1].replace(sys.argv[2], sys.argv[3]))' "$ORIG" "$1" "$2"; }

echo "=== keep.py ==="
assert "an unchanged draft passes" "keep: ok|rc=0" "$(check "$ORIG" | paste -sd'|' -)"
out=$(check "$(edit 'with a shorter sentence' '' | python3 -c 'import sys; s=sys.stdin.read(); print(s.replace("- About 750k letters wait in the barn.\n:::", "- About 750k letters wait in the barn.\n- The cap protects the shared sorting barn.\n:::"))')")
assert "rewording and moving a fact into Evidence passes" "rc=0" "$(tail -1 <<<"$out")"
assert "a dropped number fails and names it" "1:rc=1" "$(check "$(edit ' It cut short 212 deliveries across 40 roosts.' '')" | grep -c "lost numbers: \['212', '40'\]"):$(check "$(edit ' It cut short 212 deliveries across 40 roosts.' '')" | tail -1)"
assert "an invented number fails" "1" "$(check "$(edit '212 deliveries' '213 deliveries')" | grep -c "new numbers: \['213'\]")"
assert "750k and 750,000 are the same number" "rc=0" "$(check "$(edit '750k' '750,000')" | tail -1)"
assert "a dropped link, ticket key or mention each fail" "1:1:1" \
    "$(check "$(edit ': [post.ts:88-92](https://github.com/acme/owlpost/blob/3f9c2d1/src/post.ts#L88-L92)' '')" | grep -c '^lost links'):$(check "$(edit ' (see OWL-120)' '')" | grep -c "lost ticket keys: \['OWL-120'\]"):$(check "$(edit '@[Ada Owl](5b10ac8d) can' 'Can')" | grep -c '^lost mentions')"
assert "merging two open questions fails" "1" "$(check "$(edit $'1. Is this worth building?\n2. What pace is safe?' '1. Is this worth building, and at what pace?')" | grep -c 'open questions: 2 -> 1')"
assert "splitting an acceptance criterion in two passes" "rc=0" "$(check "$(edit '- A restarted delivery resumes.' $'- A restarted delivery resumes.\n- It resumes where it stopped.')" | tail -1)"
assert "Evidence bullets are not counted as acceptance criteria" "rc=0" "$(check "$(edit '- About 750k letters wait in the barn.' $'- About 750k letters wait in the barn.\n- The barn is shared.')" | tail -1)"
assert "list numbers are not facts: renumbering questions passes" "rc=0" "$(check "$(edit $'1. Is this worth building?\n2. What pace is safe?' $'1. What pace is safe?\n2. Is this worth building?')" | tail -1)"
assert "a summary split into three sentences fails" "1" "$(check "$(edit 'so large roosts lose post.' 'Large roosts lose post. That hurts.')" | grep -c 'summary over 2 sentences')"
assert "a summary inside a panel is still checked" "1" \
    "$(check "$(edit 'Owl mail stops' $':::info\nOwl mail stops' | python3 -c 'import sys; s=sys.stdin.read(); print(s.replace("40 roosts.", "40 roosts. That hurts.\n:::", 1))')" | grep -c 'summary over 2 sentences')"
assert "input without the marker line exits 2" "2" "$(printf 'one draft only\n' | python3 "$K" 2>/dev/null; echo $?)"

echo "  --- $pass passed, $fail failed ---"
[ "$fail" -eq 0 ]
