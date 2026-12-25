#!/usr/bin/env bash
# Tests for skills/ornstein: scan, dump, fresh, gen, report and verify, with a stub gh serving fixture files
DIR="$(cd "$(dirname "$0")" && pwd)"
O="$DIR/../skills/ornstein"
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/stub" "$T/round"
pass=0; fail=0
assert() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

# The stub answers by what was asked: the user, a search, a GraphQL query (by repo and number), or a REST path
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
a, S = sys.argv[1:], os.environ['STUB']
open(f'{S}/gh.log', 'a').write(' '.join(a) + '\n')
def show(name):
    if os.path.exists(f'{S}/{name}.fail'):
        sys.exit(1)
    print(open(f'{S}/{name}.json').read() if os.path.exists(f'{S}/{name}.json') else '[]')
if a[:2] == ['api', 'user']:
    print('owl' if '--jq' in a else '{"login": "owl"}')
elif a[:2] == ['search', 'prs']:
    show('search')
elif a[:2] == ['api', 'graphql']:
    q = next(x for x in a if x.startswith('query='))
    kv = dict(x.split('=', 1) for x in a if '=' in x and not x.startswith('query='))
    if 'reviewThreads' in q:
        show('threads')
    elif 'mutation' in q:
        print('{}')
    else:
        show(f"graphql-{kv.get('r')}-{kv.get('n')}")
elif '-X' in a:
    print('{}')
else:
    show(next(x for x in a if x.startswith('repos/')).replace('/', '_').replace('?', '_'))
EOF
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" STUB="$T/stub" GOUGH_STATE="$T/gstate"
S="$T/stub"; mkdir -p "$GOUGH_STATE/reviews"
HEAD=a1b2c3d4e5f60718293a4b5c6d7e8f9012345678

echo "=== scan.py ==="
echo '[{"repository": {"nameWithOwner": "acme/owl"}, "number": 1}, {"repository": {"nameWithOwner": "acme/owl"}, "number": 2}]' > "$S/search.json"
echo '{"acme/nest#3": {"review_id": 30}, "acme/nest#4": {"posted": "empty"}, "acme/nest#5": {"review_id": 50, "outcome_recorded": "2026-01-05"}, "not a key": {"review_id": 1}}' > "$GOUGH_STATE/seen.json"
pend() {  # pend <review id> <commit> <body> <comment bodies as a JSON array> [state]: a PR with your pending review
    jq -n --arg id "$1" --arg c "$2" --arg b "$3" --argjson cs "$4" --arg st "${5:-OPEN}" --arg h "$HEAD" '{data: {repository: {pullRequest: {
        state: $st, headRefOid: $h, reviews: {nodes: [{databaseId: ($id | tonumber), author: {login: "owl"}, commit: {oid: $c}, body: $b,
        comments: {nodes: ($cs | to_entries | map({databaseId: (100 + .key), body: .value}))}}]}}}}}'
}
pend 11 "$HEAD" "<!-- gough:$HEAD -->" '["Swallowed timeout.", "> **gough** - Delete this comment before you submit.\n\n<!-- gough-note -->"]' > "$S/graphql-owl-1.json"
pend 22 "$HEAD" "<!-- gough:$HEAD -->" '["Fixed already."]' > "$S/graphql-owl-2.json"
pend 30 "$HEAD" "" '["Old."]' CLOSED > "$S/graphql-nest-3.json"
echo 22 > "$T/known.txt"
out=$(python3 -B "$O/scan.py" --known "$T/known.txt" --json "$T/scan.json")
assert "a review with a gough note is NEW, a known one with none left is EDITED, a closed PR is left out" \
    "NEW acme/owl#1 review=11@a1b2c3d head=a1b2c3d notes=1 comments=2|EDITED acme/owl#2 review=22@a1b2c3d head=a1b2c3d notes=0 comments=1" \
    "$(paste -sd'|' - <<<"$out")"
assert "seen.json adds gough's PRs whose review is unsubmitted, skips submitted ones, and --json keeps the rows" "1:0:2" \
    "$(grep -c -- '-F r=nest -F n=3' "$S/gh.log"):$(grep -c -- '-F r=nest -F n=5' "$S/gh.log"):$(jq length "$T/scan.json")"
touch "$S/graphql-owl-2.fail"
err=$(python3 -B "$O/scan.py" --known "$T/known.txt" 2>&1 >/dev/null); rm "$S/graphql-owl-2.fail"
assert "a PR whose lookup fails is named on stderr, never dropped quietly" "1" "$(grep -c '^ERROR acme/owl#2:' <<<"$err")"
assert "PRs you reviewed are searched too, not only the ones requesting you" "1" "$(grep -c -- '--reviewed-by=@me' "$S/gh.log" | sed 's/[2-9]/1/')"
touch "$S/search.fail"
assert "a failed search stops with gh's error" "1" "$(python3 -B "$O/scan.py" --known "$T/known.txt" 2>&1 >/dev/null | grep -c '^scan: gh search')"
rm "$S/search.fail"

echo "=== dump.py ==="
jq -n --arg h "$HEAD" '[{title: "Count the owls", user: {login: "hoothoot"}, head: {sha: $h}, base: {ref: "main"}, mergeable_state: "clean",
    additions: 12, deletions: 3, changed_files: 2, node_id: "PR_kwOwl1", body: "Counts owls per perch."}]' > "$S/repos_acme_owl_pulls_1.json"
echo '[[{"sha": "abc1234567", "commit": {"author": {"date": "2026-01-05T09:00:00Z"}, "message": "Count owls\n\nbody"}}]]' > "$S/repos_acme_owl_pulls_1_commits_per_page=100.json"
echo '[[{"id": 501, "node_id": "PRR_a", "user": {"login": "hawk"}, "state": "COMMENTED", "commit_id": "abc1234567", "submitted_at": "2026-01-05T10:00:00Z", "body": "Looks close."}]]' > "$S/repos_acme_owl_pulls_1_reviews_per_page=100.json"
echo '[[{"id": 900, "node_id": "PRRC_old", "user": {"login": "owl"}, "path": "owl.py", "line": 12, "original_commit_id": "abc1234567", "in_reply_to_id": null, "created_at": "2026-01-04T10:00:00Z", "body": "Your earlier point."}, {"id": 101, "node_id": "PRRC_p", "user": {"login": "owl"}, "path": "owl.py", "line": 20, "original_commit_id": "abc1234567", "created_at": "2026-01-05T10:00:00Z", "body": "pending, not repeated"}]]' > "$S/repos_acme_owl_pulls_1_comments_per_page=100.json"
echo '[[{"id": 700, "user": {"login": "ci-bot[bot]"}, "created_at": "2026-01-05T11:00:00Z", "body": "Build green."}]]' > "$S/repos_acme_owl_issues_1_comments_per_page=100.json"
jq -n --arg h "$HEAD" '{data: {repository: {pullRequest: {reviews: {nodes: [{id: "PRR_mine", databaseId: 11, author: {login: "owl"}, commit: {oid: $h},
    body: "<!-- gough:old -->\nSummary that never reaches the author.", comments: {nodes: [
    {id: "PRRC_a", databaseId: 100, path: "owl.py", line: 12, startLine: null, originalLine: 12, outdated: false, body: "Swallowed timeout.", commit: {oid: $h}, originalCommit: {oid: $h}, replyTo: null},
    {id: "PRRC_b", databaseId: 101, path: "owl.py", line: 20, startLine: 18, originalLine: 20, outdated: false, body: "Retry counts twice.", commit: {oid: $h}, originalCommit: {oid: $h}, replyTo: null},
    {id: "PRRC_c", databaseId: 102, path: "owl.py", line: 30, startLine: null, originalLine: 30, outdated: false, body: "> **gough** - this review needs you first. Delete this comment before you submit.\n\n<!-- gough-note -->", commit: {oid: $h}, originalCommit: {oid: $h}, replyTo: null}]}},
    {id: "PRR_theirs", databaseId: 12, author: {login: "hawk"}, commit: {oid: $h}, body: "", comments: {nodes: []}}]}}}}}' > "$S/graphql-owl-1.json"
printf '**Verified**: 1 claims via darkmoon - 1 upheld, 0 weak, 0 can'"'"'t-determine, 0 refuted\n\n---\n\n**Findings summary**\n\n✏️  #3  owl.py:30\n    Typo in the perch count\n\n---\n\n✏️  **#3 · nit · Naming · owl.py:30**\n\n`perch_cuont` is misspelled.\n\n*Confirmed - read owl.py:30.* (verified)\n\n---\n\n**Recommendation:** Approve\n**Confidence:** High - read the whole diff.\n' > "$T/review.md"
jq -n --rawfile r "$T/review.md" --arg h "$HEAD" '{head: $h, review: $r, recommendation: {action: "comment"},
    not_drafted: [{finding: 3, title: "#3 nit Naming owl.py:30", where: "owl.py:30"}]}' > "$GOUGH_STATE/reviews/acme_owl_1.json"
jq --arg f "$GOUGH_STATE/reviews/acme_owl_1.json" '. + {"acme/owl#1": {review_id: 11, findings: $f}}' "$GOUGH_STATE/seen.json" > "$T/s.json" && mv "$T/s.json" "$GOUGH_STATE/seen.json"
(cd "$T/round" && python3 -B "$O/dump.py" acme/owl#1 >/dev/null)
D="$T/round/acme_owl-1.txt"
assert "the dump names the PR, its head and node, and every section the agents read" "1:1:1:1:1:1" \
    "$(grep -c "^### acme/owl#1 Count the owls by hoothoot head=$HEAD base=main" "$D"):$(grep -c 'node=PR_kwOwl1' "$D"):$(grep -c '^##### SUBMITTED COMMENTS' "$D"):$(grep -c '^##### ISSUE COMMENTS' "$D"):$(grep -c "^review 11 node=PRR_mine commit=$HEAD" "$D"):$(grep -c '^##### GOUGH' "$D")"
assert "a submitted comment that is also pending appears once, under the pending review, and only your pending review is dumped" "0:1:0" \
    "$(grep -c 'pending, not repeated' "$D"):$(grep -c '^\[101\] node=PRRC_b owl.py:18-20' "$D"):$(grep -c 'PRR_theirs' "$D")"
assert "gough's held nit comes with its finding text from the saved review" "1:1" \
    "$(grep -c '^\[nit 3\] owl.py:30 #3 nit Naming owl.py:30' "$D"):$(grep -c 'perch_cuont' "$D")"
first=$(sed -n 's/^first_dumped_at=//p' "$D"); sleep 1; (cd "$T/round" && python3 -B "$O/dump.py" https://github.com/acme/owl/pull/1 >/dev/null)
assert "a re-dump, given the PR's URL, keeps the time the agents first read the PR" "$first" "$(sed -n 's/^first_dumped_at=//p' "$D")"

echo "=== fresh.py ==="
echo '[[{"id": 900, "user": {"login": "owl"}, "created_at": "2026-01-04T10:00:00Z"}, {"id": 901, "in_reply_to_id": 900, "user": {"login": "hawk"}, "created_at": "2026-01-06T10:00:00Z", "body": "Done in abc."}, {"id": 902, "in_reply_to_id": 900, "user": {"login": "Copilot"}, "created_at": "2026-01-07T10:00:00Z", "body": "bot"}]]' > "$S/repos_acme_owl_pulls_1_comments_per_page=100.json"
python3 -B "$O/fresh.py" thread acme/owl#1 900 2026-01-05T00:00:00+00:00 >/dev/null; r1=$?
python3 -B "$O/fresh.py" thread acme/owl#1 900 2026-01-06T12:00:00+00:00 >/dev/null; r2=$?
assert "a person's reply after the dump is stale (1); only a bot's is not (0)" "1:0" "$r1:$r2"
touch "$S/repos_acme_owl_pulls_1_comments_per_page=100.fail"
python3 -B "$O/fresh.py" thread acme/owl#1 900 2026-01-05T00:00:00+00:00 >/dev/null 2>&1; r3=$?
python3 -B "$O/fresh.py" sideways acme/owl#1 >/dev/null 2>&1; r4=$?
rm "$S/repos_acme_owl_pulls_1_comments_per_page=100.fail"
assert "a failed lookup or an unknown mode exits 2, never 1 (stale)" "2:2" "$r3:$r4"

echo "=== gen.py ==="
mkdir -p "$T/round/drafts/acme_owl-1"
echo "Swallowed timeout." > "$T/round/drafts/acme_owl-1/100.md"
echo "Does the retry count an owl twice when the first write times out?" > "$T/round/drafts/acme_owl-1/101.md"
echo '**Minor nit:** `perch_cuont` is misspelled.' > "$T/round/drafts/acme_owl-1/new-1.md"
echo "The timeout is still swallowed at head, so a slow perch read shows no owls." > "$T/round/drafts/acme_owl-1/reply-900.md"
echo '{"data": {"repository": {"pullRequest": {"reviewThreads": {"nodes": [{"id": "PRRT_900", "comments": {"nodes": [{"databaseId": 900}]}}]}}}}}' > "$S/threads.json"
jq -n '{prs: [{pr: "acme/owl#1", verdict: "COMMENT", reason: "the retry can double-count", delete: [102],
    adds: [{draft: "new-1", path: "owl.py", line: 30, start: null, from: null, nit: true}], replies: [900]}]}' > "$T/round/plan.json"
(cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null); rc=$?
F="$T/round/fix-round.sh"
assert "the fix script deletes the gough note, rewrites the changed comment, stamps the kept one, resets the body" "0:1:1:1:1" \
    "$rc:$(grep -c '^  del acme/owl 102$' "$F"):$(grep -c "^  update PRRC_b $T/round/drafts/acme_owl-1/post/101.md$" "$F"):$(grep -c "^  update PRRC_a $T/round/drafts/acme_owl-1/post/100-kept.md$" "$F"):$(grep -c "^  body PRR_mine $T/round/drafts/acme_owl-1/marker.md$" "$F")"
assert "it adds the nit on its line and replies on the thread with the freshness args" "1:1" \
    "$(grep -c "^  add PRR_mine owl.py 30 $T/round/drafts/acme_owl-1/post/new-1.md$" "$F"):$(grep -cF "  reply PRR_mine PRRT_900 $T/round/drafts/acme_owl-1/post/reply-900.md 'acme/owl#1' 900 $first" "$F")"
assert "each posted copy is the text plus the round's hidden stamp, so a comment's edit box shows it" "Does the retry count an owl twice when the first write times out?||<!-- ornstein:round -->" \
    "$(paste -sd'|' - < "$T/round/drafts/acme_owl-1/post/101.md")"
assert "the body becomes gough's marker plus the round's stamp, and the fix script never submits" "<!-- gough:$HEAD -->|<!-- ornstein:round -->:0" \
    "$(paste -sd'|' - < "$T/round/drafts/acme_owl-1/marker.md"):$(grep -c '/events' "$F")"
assert "summary counts kept, edited, deleted, the gough note apart, a new nit and a reply" "1:1:0:1:1:1:1" \
    "$(jq -r '.[0] | [.kept, .edited, .deleted, .notes_deleted, .new, .nits, .replies] | map(tostring) | join(":")' "$T/round/summary.json")"
assert "the submit script files the PR under its verdict" "1" "$(sed -n '/^# Comment$/,/^$/p' "$T/round/submit-round.sh" | grep -c '^submit acme/owl 1 COMMENT$')"
bash -n "$F" && bash -n "$T/round/submit-round.sh"; assert "both scripts parse" "0" "$?"
assert "each PR's edits run as their own function through apply, and the script ends on the failure count" "1:1:1" \
    "$(grep -c '^pr_1() {$' "$F"):$(grep -c "^apply 'acme/owl#1' pr_1$" "$F"):$(grep -c '^\[ "\$failed" -eq 0 \]' "$F")"
iso=$(GOUGH_STATE="$GOUGH_STATE" bash -c 'eval "$(sed -n "/^failed=0$/,/^}$/p" "$1")"; pr_bad() { false; echo after; }; pr_ok() { echo did; }
    apply a/b#1 pr_bad; apply a/b#2 pr_ok; echo "failed=$failed"' _ "$F" 2>&1)
assert "a PR that fails stops at its first error and leaves the next PR to run" "0:1:1:failed=1" \
    "$(grep -c '^after$' <<<"$iso"):$(grep -c 'FAILED (exit 1)' <<<"$iso"):$(grep -c '^did$' <<<"$iso"):$(tail -1 <<<"$iso")"
if command -v flock >/dev/null; then
    assert "it takes gough's lock for the PR, by the file name gough uses" "1" "$([ -e "$GOUGH_STATE/locks/pr-a_b_2" ] && echo 1)"
fi
printf 'Swallowed timeout, see [the owl PR](https://github.com/acme/owl/pull/1).\n\n<!-- ornstein:r0 -->\n' > "$T/round/drafts/acme_owl-1/100.md"
(cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null)
assert "an earlier round's stamp is replaced, never stacked, and a link to the PR itself is no cross-reference" "1:0:0" \
    "$(grep -c 'ornstein:round' "$T/round/drafts/acme_owl-1/post/100.md"):$(grep -c 'ornstein:r0' "$T/round/drafts/acme_owl-1/post/100.md"):$(grep -c . "$T/round/crossrefs.txt")"
echo "Swallowed timeout." > "$T/round/drafts/acme_owl-1/100.md"; (cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null)
cp "$F" "$T/fix.ok"; printf 'Long dash here \xe2\x80\x94 and more.\n' > "$T/round/drafts/acme_owl-1/new-1.md"
err=$(cd "$T" && python3 -B "$O/gen.py" "$T/round" 2>&1); rc=$?
assert "a draft that fails the voice gate stops gen, names the file and the gate's reason, and writes no script" "1:1:1:same" \
    "$rc:$(grep -c 'new-1.md: ' <<<"$err"):$(grep -c 'em dash' <<<"$err"):$(cmp -s "$F" "$T/fix.ok" && echo same || echo changed)"
echo '**Minor nit:** `perch_cuont` is misspelled.' > "$T/round/drafts/acme_owl-1/new-1.md"
jq '.prs[0].adds[0].path = "docs/owl notes $(touch pwned).md"' "$T/round/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/round/plan.json"
(cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null)
assert "an agent-written path is quoted, so a space or a \$( ) stays one inert argument" "1" "$(grep -cF "  add PRR_mine 'docs/owl notes \$(touch pwned).md' 30 " "$F")"
jq '.prs[0].adds[0].path = "owl.py"' "$T/round/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/round/plan.json"
jq '.prs[0].verdict = "HOLD" | .prs[0].reason = "could not run the migration\nrm -rf ~"' "$T/round/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/round/plan.json"
(cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null)
assert "a held PR gets no submit line, only its reason as one comment line, a newline in it flattened" "0:1" \
    "$(grep -c '^submit acme/owl' "$T/round/submit-round.sh"):$(grep -c '^# acme/owl#1: could not run the migration rm -rf ~$' "$T/round/submit-round.sh")"
rm "$T/round/drafts/acme_owl-1/100.md"
jq '.prs[0] += {rebuild: true, adds: [{draft: "101", path: "owl.py", line: 22, start: 20, from: 101}, {draft: "100", path: "owl.py", line: 14, from: 100}]} | .prs[0].delete = [] | .prs[0].replies = []' "$T/round/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/round/plan.json"
(cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null)
assert "a rebuild recreates the review at head and re-adds what it keeps, a kept comment with no draft as it was" "1:1:1:1:1:1:Swallowed timeout." \
    "$(grep -c "^  R=\$(rebuild acme/owl 1 11 PR_kwOwl1 $HEAD " "$F"):$(grep -c '^  add "$R" owl.py 22 .*101.md 20$' "$F"):$(jq -r '.[0].edited' "$T/round/summary.json"):$(jq -r '.[0].kept' "$T/round/summary.json"):$(jq -r '.[0].notes_deleted' "$T/round/summary.json"):$(jq -r '.[0].rebuilt' "$T/round/summary.json" | grep -c true):$(cat "$T/round/drafts/acme_owl-1/100.md")"
cp "$D" "$T/d.bak"; sed -i.x "s/^review 11 node=PRR_mine commit=$HEAD/review 11 node=PRR_mine commit=0ldc0mmit/" "$D"
jq '.prs[0].rebuild = false' "$T/round/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/round/plan.json"
err=$(cd "$T" && python3 -B "$O/gen.py" "$T/round" 2>&1); rc=$?
assert "a pending review off the head without rebuild stops gen with why" "1:1" "$rc:$(grep -c 'sits on 0ldc0mm but the head is a1b2c3d: set rebuild' <<<"$err")"
cp "$T/d.bak" "$D"
sed -i.x 's/^<!-- gough:old -->$/A summary of your own./' "$D"; sed -i.x '/^Summary that never reaches the author.$/d' "$D"
jq '.prs[0].rebuild = false | .prs[0].adds = [] | .prs[0].delete = [102]' "$T/round/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/round/plan.json"
(cd "$T" && python3 -B "$O/gen.py" "$T/round" >/dev/null)
assert "a review body of your own is replaced by the stamp alone, since the submit script posts the body" "1:<!-- ornstein:round -->" \
    "$(grep -c '^  body PRR_mine ' "$F"):$(cat "$T/round/drafts/acme_owl-1/marker.md")"
cp "$T/d.bak" "$D"

long=$(printf 'The perch lock is never renewed once a forced run passes its first hour, so two runs trim at once. %.0s' 1 2 3)
mkdir -p "$T/g/drafts/x/post"; printf '%s\n\n<!-- ornstein:round -->\n' "$long" | tee "$T/g/drafts/x/post/5-kept.md" > "$T/g/drafts/x/post/5.md"
gk=$(cd "$O" && python3 -B -c 'import sys, gen; print(len(gen.gate(sys.argv[1:])))' "  update N $T/g/drafts/x/post/5-kept.md" "  update N $T/g/drafts/x/post/5.md")
assert "a kept comment of gough's is posted as it was, not judged again; the same text as a rewrite is" "1" "$gk"

echo "=== report.py ==="
jq -n '[{pr: "acme/owl#1", verdict: "REQUEST_CHANGES", reason: "the retry double-counts", kept: 1, edited: 2, deleted: 1, notes_deleted: 1, new: 1, nits: 1, replies: 0, rebuilt: false},
    {pr: "acme/owl#2", verdict: "APPROVE", reason: "nothing left", kept: 0, edited: 0, deleted: 2, notes_deleted: 0, new: 0, nits: 0, replies: 0, rebuilt: false},
    {pr: "acme/owl#3", verdict: "APPROVE", reason: "one nit", kept: 0, edited: 0, deleted: 0, notes_deleted: 0, new: 1, nits: 1, replies: 0, rebuilt: false},
    {pr: "acme/owl#4", verdict: "HOLD", reason: "could not verify the cache claim", kept: 1, edited: 0, deleted: 0, notes_deleted: 0, new: 0, nits: 0, replies: 1, rebuilt: true}]' > "$T/round/summary.json"
r=$(python3 -B "$O/report.py" "$T/round")
assert "a PR with no dump shows its link alone, with no dangling by" "1" "$(grep -c '^| \[acme/owl#3\](https://github.com/acme/owl/pull/3) | ' <<<"$r")"
assert "PRs fall under request changes, approve with comments, approve and held, in that order" "Request changes (1)|Approve with comments (1)|Approve (1)|Held for you (1)" \
    "$(grep '^### ' <<<"$r" | sed 's/^### //' | paste -sd'|' -)"
assert "each row links the PR, its title and author, and counts gough's comments and what was added" "1:1" \
    "$(grep -c '^| \[acme/owl#1\](https://github.com/acme/owl/pull/1) Count the owls by hoothoot | kept 1 · edited 2 · deleted 1 (+1 gough note) | 1 new (1 nit) | not run | the retry double-counts |$' <<<"$r"):$(grep -c 'kept 1 · edited 0 · deleted 0 (review rebuilt at head) | 1 reply |' <<<"$r")"
assert "the totals close the report in plain singular and plural, with no em dash anywhere" "1:0" "$(grep -c "^\*\*Gough's comments:\*\* 2 kept, 2 edited, 3 deleted, plus 1 gough note removed. \*\*Added:\*\* 2 new (2 nits), 1 reply.$" <<<"$r"):$(grep -c $'\xe2\x80\x94' <<<"$r")"

echo "=== verify.py ==="
jq -n '{prs: [{pr: "acme/owl#1"}, {pr: "acme/owl#2"}, {pr: "acme/owl#5", discard: true}]}' > "$T/round/plan.json"
jq -n '[{pr: "acme/owl#1", kept: 1, edited: 0, new: 0, replies: 0}, {pr: "acme/owl#2", kept: 1, edited: 1, new: 1, replies: 0}]' > "$T/round/summary.json"
pend 11 "$HEAD" "<!-- gough:$HEAD -->
<!-- ornstein:round -->" '["Clean comment.\n\n<!-- ornstein:round -->"]' > "$S/graphql-owl-1.json"
pend 22 "0ldc0mmit" "<!-- gough:$HEAD -->\nleft-over summary" '["Has a dash \u2014 here.", "> **gough** - Delete this comment before you submit."]' > "$S/graphql-owl-2.json"
: > "$T/known2.txt"
out=$(python3 -B "$O/verify.py" "$T/round" --known "$T/known2.txt"); rc=$?
assert "a clean review passes and is recorded; one off head, with a note, a dash and a body fails with every reason" "1:ok   acme/owl#1 review 11:11" \
    "$rc:$(grep '^ok' <<<"$out"):$(cat "$T/known2.txt")"
assert "the failure names each problem, the plan's comment count among them, and a discarded PR is not checked" "1:1:1:1:1:0" \
    "$(grep -c '2 pending comments, the plan left 3' <<<"$out"):$(grep -c 'FAIL acme/owl#2: on 0ldc0mm, head is a1b2c3d' <<<"$out"):$(grep -c 'em dash in 100' <<<"$out"):$(grep -c 'gough note left in 101' <<<"$out"):$(grep -c 'no ornstein stamp in the review body' <<<"$out"):$(grep -c 'owl#5' <<<"$out")"
r=$(python3 -B "$O/report.py" "$T/round" 2>/dev/null || true)
assert "a comment without the round's stamp fails verify by its id" "1" "$(grep -c 'comment 100 has no ornstein stamp' <<<"$out")"
assert "verify.json records each PR's result for the report" "ok:1" \
    "$(jq -r '.["acme/owl#1"]' "$T/round/verify.json"):$(jq -r '.["acme/owl#2"]' "$T/round/verify.json" | grep -c 'no ornstein stamp')"

jq -n '[{pr: "acme/owl#1", verdict: "APPROVE", reason: "clean", kept: 1, edited: 0, deleted: 0, notes_deleted: 0, new: 0, nits: 0, replies: 0, rebuilt: false},
    {pr: "acme/owl#2", verdict: "COMMENT", reason: "one ask", kept: 1, edited: 1, deleted: 0, notes_deleted: 0, new: 1, nits: 0, replies: 0, rebuilt: false}]' > "$T/round/summary.json"
r=$(python3 -B "$O/report.py" "$T/round")
assert "after verify the report says which PRs' edits landed and why one did not" "1:1" \
    "$(grep -c '^| \[acme/owl#1\].* | yes | clean |$' <<<"$r"):$(grep -c '^| \[acme/owl#2\].* | FAILED: .*no ornstein stamp.* | one ask |$' <<<"$r")"

echo "=== undo.py ==="
jq -n '{prs: [{pr: "acme/owl#1"}]}' > "$T/round/plan.json"
jq -n '{data: {repository: {pullRequest: {reviews: {nodes: [{id: "PRR_mine", author: {login: "owl"}, body: "<!-- gough:x -->\n<!-- ornstein:round -->",
    comments: {nodes: [{id: "PRRC_a", databaseId: 100, body: "A rewrite of the timeout comment."}, {id: "PRRC_new", databaseId: 103, body: "Added by the round."}]}}]}}}}}' > "$S/graphql-owl-1.json"
sed -i.x 's/^\[102\] node=PRRC_c owl.py:-30 orig=30 outdated=False origCommit=a1b2c3d reply_to=-$/[102] node=PRRC_c owl.py:-30 orig=30 outdated=False origCommit=a1b2c3d reply_to=900/' "$D"
: > "$S/gh.log"; out=$(python3 -B "$O/undo.py" "$T/round" 2>&1); rc=$?
assert "undo removes what the round added, restores a rewrite and the body, and re-adds a deleted comment at its line" "1:1:1:1" \
    "$(grep -c 'DELETE repos/acme/owl/pulls/comments/103' "$S/gh.log"):$(grep -c 'id=PRRC_a -f body=Swallowed timeout\.' "$S/gh.log"):$(grep -c 'path=owl.py -F line=20' "$S/gh.log"):$(grep -c 'updatePullRequestReview(' "$S/gh.log")"
assert "a reply it cannot re-add is named for you, and the run says it left work" "1:1" \
    "$rc:$(grep -c '^by hand: acme/owl#1: comment 102 on owl.py (a reply) cannot be re-added' <<<"$out")"

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
