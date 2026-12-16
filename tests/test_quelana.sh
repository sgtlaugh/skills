#!/usr/bin/env bash
# Tests for skills/quelana: collect.sh against a stubbed gh and a throwaway clone, cards.sh on a temp store
DIR="$(cd "$(dirname "$0")" && pwd)"
Q="$DIR/../skills/quelana"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
assert() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

mkdir -p "$T/bin" "$T/ws"
# gh stub: canned answers per endpoint, every call logged
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/gh.log"
case "$1 $2" in
    "search prs") cat "$STUB/search.json" ;;
    "api user") echo '{"login": "owlsmith"}' ;;
    "api repos/barn/roost/pulls/7") echo '{"merge_commit_sha": "abc7", "merged_at": "2025-07-12T10:00:00Z", "additions": 120, "deletions": 30, "head": {"ref": "OWL-7-perch"}}' ;;
    "api repos/barn/roost/pulls/7/files") echo '[{"filename": "roost/perch.py", "patch": "@@\n+    except TimeoutError:\n+        retry(perch)\n-old"}, {"filename": "roost/nest.py", "patch": "+x = 1"}]' ;;
    "api repos/barn/roost/pulls/7/comments") echo '[{"user": {"login": "hooter"}, "body": "Why retry here?"}, {"user": {"login": "owlsmith"}, "in_reply_to_id": 1}, {"user": {"login": "hooter"}, "in_reply_to_id": 1}]' ;;
    "api repos/barn/roost/pulls/8") echo '{"merge_commit_sha": "abc8", "merged_at": "2025-07-12T11:00:00Z", "additions": 4, "deletions": 4, "head": {"ref": "bump"}}' ;;
    "api repos/barn/roost/pulls/8/files") echo '[{"filename": "package-lock.json", "patch": "+\"lodash\": \"4.17.21\""}, {"filename": "README.md", "patch": "+docs"}]' ;;
    "api repos/barn/roost/pulls/8/comments") echo '[]' ;;
    "api repos/barn/roost/pulls/9") echo '{"merge_commit_sha": "abc9", "additions": 50, "deletions": 5, "head": {"ref": "OWL-9-roost-rename"}}' ;;
    "api repos/barn/roost/pulls/9/files") echo '[{"filename": "docs/spec.md", "patch": "+retry the password delete on timeout"}, {"filename": "roost/new_branch.py", "status": "added", "patch": "+y = 2"}, {"filename": "roost/den.py", "previous_filename": "roost/nest.py", "status": "renamed", "patch": "+z = 3"}, {"filename": "roost/big.bin"}]' ;;
    "api repos/barn/roost/pulls/9/comments") echo '[{"user": {"login": "Copilot", "type": "Bot"}, "body": "Consider"}, {"user": {"login": "lint[bot]"}, "body": "Style"}]' ;;
    *) echo "unexpected: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" STUB="$T" WORKSPACE="$T/ws" HOME="$T/home"
mkdir -p "$HOME"
jq -n '[{url: "https://github.com/barn/roost/pull/7", title: "OWL-7: Retry a Perch That Times Out", number: 7, repository: {nameWithOwner: "barn/roost"}},
        {url: "https://github.com/barn/roost/pull/8", title: "Bump lodash", number: 8, repository: {nameWithOwner: "barn/roost"}},
        {url: "https://github.com/barn/roost/pull/9", title: "Fix UTF-8 names when the den moves", number: 9, repository: {nameWithOwner: "barn/roost"}}]' > "$T/search.json"

# The clone: you committed to nest.py long ago, never to perch.py
R="$T/ws/roost"; git init -q "$R"; mkdir -p "$R/roost"
g() { git -C "$R" -c user.email=owlsmith@barn.test -c user.name=owlsmith -c core.hooksPath=/dev/null "$@"; }
git -C "$R" config user.email owlsmith@barn.test
echo "x = 0" > "$R/roost/nest.py"; g add .; GIT_AUTHOR_DATE=2023-05-23T10:00:00 GIT_COMMITTER_DATE=2023-05-23T10:00:00 g commit -qm "chore: nest"
echo "p = 0" > "$R/roost/perch.py"; g add .; g commit -qm "chore: perch, recently, by an agent as you"

echo "=== collect.sh ==="
out=$(QUELANA_KNOWN_BEFORE=2025-01-01 bash "$Q/collect.sh" --since 2025-07-05 --org barn 2>"$T/err")
assert "every merged PR comes back, the risky one first and the routine one last" "7 9 8" "$(jq -r '[.[].number] | join(" ")' <<<"$out")"
p9=$(jq -c '.[] | select(.number == 9)' <<<"$out")
assert "a docs file full of on-call words scores no on-call" "0" "$(jq -r '[.reasons[] | select(startswith("on-call"))] | length' <<<"$p9")"
assert "an added file never counts, a rename is checked under its old path (known), the binary is new" \
    "new to you: 1 of 2 changed files you had no commit in before 2025-01-01" "$(jq -r '.reasons[] | select(startswith("new to you"))' <<<"$p9")"
assert "a file GitHub shows no diff for is named, not scored" "1 file(s) too large for GitHub to show a diff, not scored" \
    "$(jq -r '.reasons[] | select(test("too large"))' <<<"$p9")"
assert "bot review threads are no discussion" "0" "$(jq -r '[.reasons[] | select(startswith("discussed"))] | length' <<<"$p9")"
assert "the ticket comes from the branch, and UTF-8 in a title is no ticket" "OWL-9" "$(jq -r .ticket <<<"$p9")"
assert "it searches your merged PRs in the org since the date" "1" "$(grep -c -- 'search prs --author=@me --owner barn --merged --merged-at >=2025-07-05' "$T/gh.log")"
assert "the ticket key comes from the title" "OWL-7" "$(jq -r '.[0].ticket' <<<"$out")"
assert "on-call words come from added lines only" "on-call: touches except, retry" "$(jq -r '.[0].reasons[0]' <<<"$out")"
assert "a file you never committed to before the cutoff is new to you; one you did is not" \
    "new to you: 1 of 2 changed files you had no commit in before 2025-01-01" "$(jq -r '.[0].reasons[1]' <<<"$out")"
assert "a review thread opened by someone else counts, your reply and its replies do not" \
    "discussed: 1 review thread(s) opened by others" "$(jq -r '.[0].reasons[2]' <<<"$out")"
assert "lockfiles and docs only: routine, scored below zero" "routine: only lockfiles, dependency pins or docs:1" \
    "$(jq -r '.[] | select(.number == 8) | "\(.reasons[-1]):\(if .score < 0 then 1 else 0 end)"' <<<"$out")"
assert "the merge commit is kept for permalinks" "abc7" "$(jq -r '.[0].merge_sha' <<<"$out")"
jq '.[0:2]' "$T/search.json" > "$T/search2.json"; mv "$T/search2.json" "$T/search.json"
bash "$Q/collect.sh" --since 2025-07-05 --org barn --limit 2 >/dev/null 2>"$T/err"
assert "a search that hits --limit says some PRs were left out" "1" "$(grep -c 'hit --limit 2' "$T/err")"
bash "$Q/collect.sh" --since 2025-07-05 --org barn >/dev/null 2>"$T/err"
assert "without QUELANA_KNOWN_BEFORE novelty is skipped, saying how to turn it on" "1" "$(grep -c 'QUELANA_KNOWN_BEFORE is unset' "$T/err")"
QUELANA_KNOWN_BEFORE=2025-01-01 WORKSPACE="$T/empty" bash "$Q/collect.sh" --since 2025-07-05 --org barn >/dev/null 2>"$T/err"
assert "a repo with no clone under WORKSPACE is named once" "1" "$(grep -c 'no clone of barn/roost' "$T/err")"
out=$(bash "$Q/collect.sh" --since 2w --org barn 2>"$T/err"); rc=$?
assert "a --since it can't read: an empty list, exit 0, and why" "[]:0:1" "$(jq -c . <<<"$out"):$rc:$(grep -c 'takes YYYY-MM-DD' "$T/err")"
out=$(bash "$Q/collect.sh" --limit owls 2>/dev/null); rc=$?
assert "a bad --limit: an empty list and exit 0" "[]:0" "$(jq -c . <<<"$out"):$rc"
: > "$T/gh.log"; bash "$Q/collect.sh" --since 10d --org barn >/dev/null 2>&1
assert "Nd counts back that many UTC days" "1" "$(grep -c -- "--merged-at >=$(date -u -d '10 days ago' +%F 2>/dev/null || date -u -v-10d +%F)" "$T/gh.log")"
mkdir -p "$HOME/.config/claude-skills"; printf '| Key | Value |\n|---|---|\n| GitHub org | barn |\n' > "$HOME/.config/claude-skills/services.md"
: > "$T/gh.log"; bash "$Q/collect.sh" --since 3d >/dev/null 2>&1
assert "without --org the org comes from the service catalog" "1" "$(grep -c -- '--owner barn' "$T/gh.log")"
rm "$HOME/.config/claude-skills/services.md"
out=$(bash "$Q/collect.sh" --since 3d 2>"$T/err")
assert "no org anywhere: an empty list and a reason, never a crash" "[]:1" "$(jq -c . <<<"$out"):$(grep -c 'no GitHub org' "$T/err")"

echo "=== cards.sh ==="
export QUELANA_STATE="$T/state"
C() { bash "$Q/cards.sh" "$@"; }
card() { jq -nc --arg id "$1" '{id: $id, pr: "https://github.com/barn/roost/pull/7", question: "What doesn'"'"'t the perch do on a timeout?", options: ["a", "b", "c"], answer: "b", why: "it retries"}' > "$T/card.json"; echo "$T/card.json"; }
C add --file "$(card owl-7)"
assert "a missed card waits a week: not due tomorrow, due in 7 days" "0:1" \
    "$(C due --date "$(date -d tomorrow +%F 2>/dev/null || date -v+1d +%F)" | jq length):$(C due --date "$(date -d '+7 days' +%F 2>/dev/null || date -v+7d +%F)" | jq length)"
f=$(card owl-7); jq '.question = "changed"' "$f" > "$T/c2.json"; msg=$(C add --file "$T/c2.json")
assert "adding it again keeps the waiting card as it was, and says so" "What doesn't the perch do on a timeout?:1" \
    "$(jq -r '.["owl-7"].question' "$T/state/cards.json"):$(grep -c 'already waiting' <<<"$msg")"
C answer owl-7 right --date 2025-07-12
assert "right on the re-ask: box 2, back in a month" "2:2025-08-11" "$(jq -r '.["owl-7"] | "\(.box):\(.due)"' "$T/state/cards.json")"
C answer owl-7 wrong --date 2025-08-11
assert "wrong on a re-ask: back to a week" "1:2025-08-18" "$(jq -r '.["owl-7"] | "\(.box):\(.due)"' "$T/state/cards.json")"
C answer owl-7 right --date 2025-08-18; C answer owl-7 right --date 2025-09-17
assert "right a week and then a month later: retired, never asked again" "2025-09-17:0" \
    "$(jq -r '.["owl-7"].retired' "$T/state/cards.json"):$(C due --date 2030-01-01 | jq length)"
C add --file "$(card owl-7)"
assert "a new miss on a retired card brings it back for a week" "1" "$(jq -r '.["owl-7"].box' "$T/state/cards.json")"
for i in 1 2 3 4; do C add --file "$(card nest-$i)"; done
assert "due returns at most --max cards" "3" "$(C due --date 2030-01-01 --max 3 | jq length)"
echo '{"id": "x"}' > "$T/bad.json"
assert "a card needs an id and a question" "1" "$(C add --file "$T/bad.json" >/dev/null 2>&1; echo $?)"
C session 3 5 --date 2026-01-05; C session 5 5 --date 2025-12-29; C session 2 4 --date 2025-12-22
s=$(C stats --date 2026-01-07)
assert "three weeks in a row make a streak of 3" "3" "$(jq -r .weekly_streak <<<"$s")"
assert "the best session is the highest score" "5/5 on 2025-12-29" "$(jq -r .best <<<"$s")"
assert "a week with no session yet keeps the streak alive until it is over" "3" "$(C stats --date 2026-01-13 | jq -r .weekly_streak)"
assert "a whole week missed ends it" "0" "$(C stats --date 2026-01-20 | jq -r .weekly_streak)"
assert "waiting cards are counted" "5" "$(jq -r '.waiting' <<<"$s")"
assert "the last session's date is its own field" "2026-01-05" "$(jq -r .last_date <<<"$s")"
C session 1 1 --date 2026-01-06; C session 5 5 --date 2026-01-07
s=$(C stats --date 2026-01-07)
assert "a one-question session is no best, and the latest of a tied best is" "5/5 on 2026-01-07:true" "$(jq -r '"\(.best):\(.last_is_best)"' <<<"$s")"
cp "$T/state/cards.json" "$T/cards.keep"; echo '{bad' > "$T/state/cards.json"
out=$(C stats 2>&1); C session 2 3 >/dev/null 2>&1; rc=$?
assert "a broken cards.json is named, and the session still logs" "1:0" "$(grep -c 'is not JSON' <<<"$out"):$rc"
mv "$T/cards.keep" "$T/state/cards.json"

echo "=== verify.sh ==="
# gh contents stub: the perch file at abc7, base64 like the API returns it
printf 'def perch():\n    try:\n        land()\n    except TimeoutError:\n        retry(perch)\n' | base64 -w0 > "$T/perch.b64" 2>/dev/null || printf 'def perch():\n    try:\n        land()\n    except TimeoutError:\n        retry(perch)\n' | base64 > "$T/perch.b64"
cat > "$T/bin/gh" <<'EOF2'
#!/usr/bin/env bash
case "$*" in
    *"contents/roost/perch.py?ref=abc7"*) jq -n --rawfile c "$STUB/perch.b64" '{content: $c}' ;;
    *) echo '{"message": "Not Found"}'; exit 1 ;;
esac
EOF2
chmod +x "$T/bin/gh"
V() { bash "$Q/verify.sh" --repo barn/roost --sha abc7 --path "$1" --quote "$T/quote.txt"; }
printf '    except TimeoutError:\n...\n        retry(perch)\n' > "$T/quote.txt"
assert "quoted lines that are in the file, an elision mark between them: ok" "ok:0" "$(V roost/perch.py):$?"
printf '    except TimeoutError:\n        retry(perch, times=3)\n' > "$T/quote.txt"
out=$(V roost/perch.py); rc=$?
assert "a line the commit doesn't hold is named, exit 1" "missing: retry(perch, times=3):1" "$out:$rc"
out=$(V roost/den.py); rc=$?
assert "a file the commit doesn't have: missing, exit 1" "1:1" "$(grep -c 'is not readable' <<<"$out"):$rc"
: > "$T/quote.txt"
assert "an empty quote is no proof" "1" "$(V roost/perch.py >/dev/null; echo $?)"

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
