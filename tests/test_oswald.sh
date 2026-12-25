#!/usr/bin/env bash
# Tests for skills/oswald: gather, deploy, plan, apply, undo and report, against a stub Jira, Sentry and log server and a stub gh
DIR="$(cd "$(dirname "$0")" && pwd)"
O="$DIR/../skills/oswald"
T=$(mktemp -d) || exit 1
mkdir -p "$T/bin" "$T/jira" "$T/gh" "$T/run" "$T/state"
pass=0; fail=0
assert() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

# Stub Jira: GET serves $T/jira/<path with / and ? as _>.json; writes are logged and change the fixtures they touch
cat > "$T/jira.py" <<'EOF'
import json, os, re, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
D = sys.argv[1]
def name(path):
    return re.sub(r'[/?&=,]', '_', path.lstrip('/'))
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body):
        raw = json.dumps(body).encode() if body is not None else b''
        self.send_response(code); self.send_header('Content-Type', 'application/json'); self.end_headers(); self.wfile.write(raw)
    def do_GET(self):
        f = os.path.join(D, name(self.path) + '.json')
        if not os.path.exists(f):
            f = os.path.join(D, name(self.path.split('?')[0]) + '.json')
        return self.send(200, json.load(open(f))) if os.path.exists(f) else self.send(404, {'errorMessages': [self.path]})
    def write(self):
        n = int(self.headers.get('Content-Length') or 0)
        body = json.loads(self.rfile.read(n) or b'null') if n else None
        open(os.path.join(D, 'writes.log'), 'a').write(json.dumps({'method': self.command, 'path': self.path, 'body': body}) + '\n')
        if self.path.endswith('/_plugins/_ppl'):
            f = os.path.join(D, 'ppl.json')
            return self.send(200, json.load(open(f))) if os.path.exists(f) else self.send(500, {'error': 'no ppl'})
        m = re.match(r'/rest/api/3/issue/([A-Z]+-\d+)$', self.path)
        if m and self.command == 'PUT':
            issue = os.path.join(D, f'rest_api_3_issue_{m.group(1)}.json')
            j = json.load(open(issue))
            for field, ops in (body.get('update') or {}).items():
                cur = j['fields'].get(field) or []
                for op in ops:
                    if 'add' in op: cur.append(op['add'])
                    if 'remove' in op: cur = [u for u in cur if u['accountId'] != op['remove']['accountId']]
                j['fields'][field] = cur
            json.dump(j, open(issue, 'w'))
        m = re.match(r'/rest/api/3/issue/([A-Z]+-\d+)/transitions$', self.path)
        if m:
            to = json.load(open(os.path.join(D, 'moves.json')))[body['transition']['id']]
            issue = os.path.join(D, f'rest_api_3_issue_{m.group(1)}.json')
            j = json.load(open(issue)); j['fields']['status'] = {'name': to}; json.dump(j, open(issue, 'w'))
            return self.send(204, None)
        if re.match(r'/rest/api/3/issue/[A-Z]+-\d+/comment$', self.path):
            if os.path.exists(os.path.join(D, 'comment-fails')):
                return self.send(500, {'errorMessages': ['comment down']})
            return self.send(201, {'id': '9001'})
        return self.send(204, None)
    do_PUT = do_POST = do_DELETE = write
s = HTTPServer(('127.0.0.1', 0), H)
open(os.path.join(D, 'port'), 'w').write(str(s.server_port))
s.serve_forever()
EOF
python3 "$T/jira.py" "$T/jira" & JP=$!
trap 'kill $JP 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do [ -s "$T/jira/port" ] && break; sleep 0.1; done
J="$T/jira"
U="http://127.0.0.1:$(cat "$J/port")"
jq -n --arg u "$U" '{jiraBaseUrl: $u, jiraEmail: "owl@barn.test", jiraApiToken: "hoot", sentryAuthToken: "squawk", sentryOrg: "barn", sentryApiBase: "\($u)/sentry"}' > "$T/creds.json"
echo '{"org": "acme", "jira": {"board": 7}}' > "$T/work.json"
export CLAUDE_SKILLS_CREDENTIALS="$T/creds.json" CLAUDE_SKILLS_WORK="$T/work.json" OSWALD_STATE="$T/state" OSWALD_CATALOG="$T/none.md" OSWALD_RETRY_SECONDS=0

# Stub gh: the user, a search by quoted key, a PR, its reviews, and pr view for an open PR's health
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, re, sys
a, D = sys.argv[1:], os.environ['GHSTUB']
def show(n):
    f = os.path.join(D, n + '.json')
    print(open(f).read() if os.path.exists(f) else '[]')
if a[:2] == ['api', 'user']: print('{"login": "owl"}')
elif a[:2] == ['search', 'prs']:
    limited = os.path.join(D, 'ratelimit')
    left = int(open(limited).read() or 0) if os.path.exists(limited) else 0
    if left > 0:
        open(limited, 'w').write(str(left - 1))
        sys.exit(print('HTTP 403: API rate limit exceeded for user', file=sys.stderr) or 1)
    open(os.path.join(D, 'searches.log'), 'a').write(a[2] + '\n')
    hits = []
    for key in re.findall(r'[A-Z]+-\d+', a[2]):
        f = os.path.join(D, f'search-{key}.json')
        hits += json.load(open(f)) if os.path.exists(f) else []
    print(json.dumps(hits))
elif a[:2] == ['pr', 'view']: show('view-' + re.sub(r'\W', '_', a[2]))
elif a[:2] == ['run', 'list']: show('runs')
elif a[0] == 'api': show(re.sub(r'[/?=&]', '_', next(x for x in a if x.startswith('repos/'))))
EOF
chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH" GHSTUB="$T/gh"
G="$T/gh"

# The sprint holds owl's OWL-1 (Code Review, merged, hawk reviewed), OWL-2 (Product Review) and OWL-3 (open PR).
# Hawk's OWL-4 is one owl reviewed, and wren's OWL-5 has a PR only a bot reviewed.
echo '{"accountId": "acc-owl", "displayName": "Owl"}' > "$J/rest_api_3_myself.json"
echo '[{"id": "customfield_1", "name": "Code Reviewers"}, {"id": "summary", "name": "Summary"}]' > "$J/rest_api_3_field.json"
echo '{"values": [{"id": 42, "name": "Barn Sprint 9"}]}' > "$J/rest_agile_1.0_board_7_sprint_state_active.json"
issue() {  # issue <key> <status> <assignee id> <name> [code reviewer ids, comma separated]
    jq -n --arg k "$1" --arg s "$2" --arg a "$3" --arg n "$4" --arg cr "${5:-}" '{key: $k, id: ($k | ltrimstr("OWL-")), fields: {summary: "Hoot \($k)", status: {name: $s},
        assignee: {accountId: $a, displayName: $n}, issuetype: {name: "Task"}, labels: [],
        customfield_1: ($cr | split(",") | map(select(length > 0)) | map({accountId: .}))}}'
}
{ issue OWL-1 "Code Review" acc-owl Owl; issue OWL-2 "Product Review" acc-owl Owl; issue OWL-3 "In Progress" acc-owl Owl
  issue OWL-4 "Code Review" acc-hawk Hawk; issue OWL-5 "In Progress" acc-wren Wren; } | jq -s '{issues: ., total: length}' > "$J/rest_agile_1.0_sprint_42_issue.json"
for k in 1 2 3 4 5; do jq --arg k "OWL-$k" '.issues[] | select(.key == $k)' "$J/rest_agile_1.0_sprint_42_issue.json" > "$J/rest_api_3_issue_OWL-$k.json"; done
pr() {  # pr <n> <state open|closed> <merged true|false> <author> <title> <branch>
    jq -n --argjson n "$1" --arg s "$2" --argjson m "$3" --arg a "$4" --arg t "$5" --arg b "$6" '{html_url: "https://github.com/acme/barn/pull/\($n)", number: $n,
        state: $s, merged: $m, draft: false, user: {login: $a, type: "User"}, title: $t, head: {ref: $b}, merge_commit_sha: "sha\($n)", merged_at: "2026-12-20T10:00:00Z"}' > "$G/repos_acme_barn_pulls_$1.json"
}
review() {  # review <pr n> <login> [type]
    jq -n --arg l "$2" --arg t "${3:-User}" '[{user: {login: $l, type: $t}, state: "APPROVED"}]' > "$G/repos_acme_barn_pulls_$1_reviews_per_page_100.json"
}
pr 11 closed true owl "OWL-1: Count the owls" owl-1-count; review 11 hawk
pr 12 closed true owl "OWL-2: Feed the owls" owl-2-feed
pr 13 open false owl "OWL-3: Warm the nest" owl-3-nest; review 13 hawk
pr 14 closed true hawk "OWL-4: Perch math" owl-4-perch; review 14 owl
pr 15 open false wren "OWL-5: Wren work" owl-5-wren; review 15 dependabot Bot
pr 16 closed true owl "OWL-12: a different ticket" owl-12
for k in 2 3 4 5; do echo "[{\"url\": \"https://github.com/acme/barn/pull/1$k\"}]" > "$G/search-OWL-$k.json"; done
echo '[{"url": "https://github.com/acme/barn/pull/11"}, {"url": "https://github.com/acme/barn/pull/16"}]' > "$G/search-OWL-1.json"
echo '{"reviewDecision": "CHANGES_REQUESTED", "mergeable": "MERGEABLE", "statusCheckRollup": [{"conclusion": "SUCCESS"}]}' > "$G/view-https___github_com_acme_barn_pull_13.json"
echo '{"reviewDecision": "", "mergeable": "CONFLICTING", "statusCheckRollup": [{"conclusion": "FAILURE"}]}' > "$G/view-https___github_com_acme_barn_pull_15.json"
echo '{"summary": {"pullrequest": {"byInstanceType": {}}}}' > "$J/rest_dev-status_latest_issue_summary.json"

echo "=== gather.py ==="
out=$(python3 -B "$O/gather.py" "$T/run" 2>&1); rc=$?
F="$T/run/facts.json"
assert "gather finds you, the one active sprint, its tickets and their PRs" "0:acc-owl:owl:Barn Sprint 9:5:customfield_1" \
    "$rc:$(jq -r .me.account_id "$F"):$(jq -r .me.login "$F"):$(jq -r .sprint.name "$F"):$(jq '.tickets | length' "$F"):$(jq -r .field "$F")"
assert "a search hit for OWL-12 is not OWL-1's PR: the key must stand in the title or branch" "1:https://github.com/acme/barn/pull/11" \
    "$(jq '.tickets[] | select(.key == "OWL-1") | .prs | length' "$F"):$(jq -r '.tickets[] | select(.key == "OWL-1") | .prs[0].url' "$F")"
assert "a merged PR reads merged, reviewers leave out bots and the author, an open PR carries its health" "merged:hawk:CHANGES_REQUESTED:0" \
    "$(jq -r '.tickets[0].prs[0].state' "$F"):$(jq -r '.tickets[0].prs[0].reviewers | join(",")' "$F"):$(jq -r '.tickets[2].prs[0].decision' "$F"):$(jq '.tickets[4].prs[0].reviewers | length' "$F")"
assert "teammates are paired with the one login that authored their PRs, you with your own login" "acc-hawk:true:acc-wren:acc-owl" \
    "$(jq -r '.people.hawk.account_id' "$F"):$(jq -r '.people.hawk.new' "$F"):$(jq -r '.people.wren.account_id' "$F"):$(jq -r '.people.owl.account_id' "$F")"
assert "one search covers up to six tickets: GitHub allows five ORs in a query" "1:\"OWL-1\" OR \"OWL-2\" OR \"OWL-3\" OR \"OWL-4\" OR \"OWL-5\"" \
    "$(grep -c . "$G/searches.log"):$(head -1 "$G/searches.log")"
echo 2 > "$G/ratelimit"; rm -f "$G/searches.log"
python3 -B "$O/gather.py" "$T/run4" >/dev/null 2>&1; rc=$?
assert "a search refused for the rate limit waits and tries again" "0:1:0" "$rc:$(grep -c . "$G/searches.log"):$(cat "$G/ratelimit")"
echo '{"values": [{"id": 42}, {"id": 43}]}' > "$J/rest_agile_1.0_board_7_sprint_state_active.json"
assert "two active sprints stop gather with why" "1" "$(python3 -B "$O/gather.py" "$T/run2" 2>&1 | grep -c 'has 2 active sprints, oswald needs exactly one')"
echo '{"values": [{"id": 42, "name": "Barn Sprint 9"}]}' > "$J/rest_agile_1.0_board_7_sprint_state_active.json"


echo "=== deploy.py ==="
cp "$T/run/facts.json" "$T/facts.bak"
deploy() { OSWALD_CATALOG="$T/catalog.md" python3 -B "$O/deploy.py" "$T/run" 2>&1; }
states() { jq -r '[.tickets | to_entries[] | "\(.key):\(.value.state)"] | join("|")' "$T/run/deploy.json"; }
: > "$T/catalog.md"; out=$(deploy)
assert "a repo with no source in the catalog leaves its tickets unverified and is named" "OWL-1:unverified|OWL-2:unverified:barn" \
    "$(states):$(jq -r '.no_source | join(",")' "$T/run/deploy.json")"
echo '{"default_branch": "main"}' > "$G/repos_acme_barn.json"
echo '[{"headSha": "dep1"}]' > "$G/runs.json"
echo '{"status": "ahead"}' > "$G/repos_acme_barn_compare_sha11...dep1.json"
echo '{"status": "behind"}' > "$G/repos_acme_barn_compare_sha12...dep1.json"
printf '| Repo | Production deploy workflow |\n|---|---|\n| `barn` | `ship it` |\n' > "$T/catalog.md"; out=$(deploy)
assert "a deploy workflow's latest successful run decides: a merge in its head is deployed, one past it is not" \
    "OWL-1:deployed|OWL-2:not_deployed:sha12 is not in the latest successful ship it run dep1" "$(states):$(jq -r '.tickets["OWL-2"].why' "$T/run/deploy.json")"
echo '{"slug": "barn-api", "id": "11"}' > "$J/sentry_projects_barn_barn-api_.json"
echo '[{"version": "abc1234"}]' > "$J/sentry_organizations_barn_releases__project_11_environment_production_per_page_1.json"
echo '{"status": "identical"}' > "$G/repos_acme_barn_compare_sha11...abc1234.json"
echo '{"status": "diverged"}' > "$G/repos_acme_barn_compare_sha12...abc1234.json"
printf '| Sentry project(s) | Repo | Log service |\n|---|---|---|\n| `barn-api` | `barn` | `barn` |\n' > "$T/catalog.md"; out=$(deploy)
assert "with no workflow, the Sentry project's latest production release decides" "OWL-1:deployed|OWL-2:not_deployed" "$(states)"
echo '[]' > "$J/sentry_organizations_barn_releases__project_11_environment_production_per_page_1.json"
jq -n '{schema: [{name: "c"}, {name: "kubernetes.container_image"}], datarows: [[5, "reg/production/barn:abc1234"], [2, "reg/barn:def5678"], [9, "reg/production/barnyard:0000000"], [4, "reg/staging/barn:1111111"]]}' > "$J/ppl.json"
echo '{"status": "behind"}' > "$G/repos_acme_barn_compare_sha11...def5678.json"
printf '| Key | Value |\n|---|---|\n| Log search URL | `%s` |\n| Log search PPL login | `reader:pw` |\n| VPN probe | `%s/vpn` |\n\n' "$U" "$U" > "$T/catalog.md"
printf '| Sentry project(s) | Repo | Log service |\n|---|---|---|\n| `barn-api` | `barn` | `barn` |\n' >> "$T/catalog.md"
: > "$J/writes.log"; out=$(deploy)
assert "with no production release, every image the logs ran decides: one stack still on an older image is not deployed" \
    "OWL-1:not_deployed:1:sha11 is not in production image tags in the logs def5678" "$(states | cut -d'|' -f1):$(grep -c 'barn-\*-k8s' "$J/writes.log"):$(jq -r '.tickets["OWL-1"].why' "$T/run/deploy.json")"
echo '{"status": "ahead"}' > "$G/repos_acme_barn_compare_sha11...def5678.json"; out=$(deploy)
assert "a merge in every running image is deployed; another repo's or a staging image never counts" "OWL-1:deployed" "$(states | cut -d'|' -f1)"
printf '| Key | Value |\n|---|---|\n| Log search URL | `%s` |\n| Log search PPL login | `reader:pw` |\n| VPN probe | `http://127.0.0.1:1/` |\n\n' "$U" > "$T/catalog.md"
printf '| Sentry project(s) | Repo | Log service |\n|---|---|---|\n| `barn-api` | `barn` | `barn` |\n' >> "$T/catalog.md"
out=$(deploy)
assert "off VPN the logs are skipped, the tickets stay unverified and are named up front" "OWL-1:unverified|OWL-2:unverified:OWL-1,OWL-2:1" \
    "$(states):$(jq -r '.off_vpn | join(",")' "$T/run/deploy.json"):$(grep -c 'Off VPN: the log source was skipped for OWL-1, OWL-2' <<<"$out")"

echo "=== plan.py ==="
# Both candidates deployed, so the Done check's verdict decides
jq -n '{off_vpn: [], no_source: [], tickets: {"OWL-1": {state: "deployed", why: "", prs: []}, "OWL-2": {state: "deployed", why: "", prs: []}}}' > "$T/run/deploy.json"
assert "the Done check runs for the Code Review ticket with every PR merged and the Product Review one" "OWL-1|OWL-2" \
    "$(python3 -B "$O/plan.py" "$T/run" --candidates | paste -sd'|' -)"
NOTE='The feeder fix is live in production, and every owl gets breakfast now.

- [`feed.py:12`](https://github.com/acme/barn/blob/abc1234def/feed.py#L12) fills the feeder before dawn.'
jq -n --arg n "$NOTE" '{"OWL-2": {verdict: "done", why: "deployed and verified", evidence: ["sha12 is in production image abc", "no OwlError in logs since"], note: $n}}' > "$T/run/done-check.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null; P="$T/run/plan.json"
assert "R1: hawk joins OWL-1's and OWL-3's Code Reviewers (any PR he reviewed); R4: you join hawk's OWL-4; never the bot" "OWL-1:Hawk|OWL-3:Hawk|OWL-4:Owl:true" \
    "$(jq -r '[.actions[] | select(.kind == "add_reviewers") | "\(.key):\(.names | join(","))\(if .peer then ":true" else "" end)"] | join("|")' "$P")"
assert "R2: OWL-1 with no Done verdict moves to Product Review saying why, listed nowhere else; R3: OWL-2 goes to Done" \
    "OWL-1:Product Review|OWL-2:Done:0:for a product owner: the Done check did not run" \
    "$(jq -r '[.actions[] | select(.kind == "transition") | "\(.key):\(.to)"] | join("|")' "$P"):$(jq '.po | length' "$P"):$(jq -r '.actions[] | select(.key == "OWL-1" and .kind == "transition") | .why' "$P")"
assert "needs you: your PR with changes requested, with its siegmeyer command; a teammate's failing PR is theirs" "OWL-3:changes requested:/siegmeyer https://github.com/acme/barn/pull/13" \
    "$(jq -r '.needs_you[] | "\(.key):\(.why):\(.command)"' "$P")"
jq '.tickets[1].prs += [.tickets[2].prs[0]]' "$T/run/facts.json" > "$T/f.json" && cp "$T/run/facts.json" "$T/f.bak" && mv "$T/f.json" "$T/run/facts.json"
jq '.tickets[1].status = "In Progress"' "$T/run/facts.json" > "$T/f.json" && mv "$T/f.json" "$T/run/facts.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "a PR shared by two of your tickets needing you is one row naming both" "1:OWL-2, OWL-3" "$(jq '.needs_you | length' "$P"):$(jq -r '.needs_you[0].key' "$P")"
mv "$T/f.bak" "$T/run/facts.json"
jq -n '{"OWL-1": {verdict: "not_met", why: "criterion 2 fails: owls still uncounted"}, "OWL-2": {verdict: "not_met", why: "feeder still empty"}}' > "$T/d.json"
cp "$T/run/done-check.json" "$T/d.bak"; mv "$T/d.json" "$T/run/done-check.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "a criterion found failing keeps the ticket where it is, listed as yours to finish" "0:OWL-1,OWL-2" \
    "$(jq '[.actions[] | select(.kind == "transition")] | length' "$P"):$(jq -r '[.not_met[].key] | join(",")' "$P")"
mv "$T/d.bak" "$T/run/done-check.json"
jq '.tickets["OWL-1"] = {state: "not_deployed", why: "sha11 is not in production yet", prs: []} | .tickets["OWL-2"] = {state: "unverified", why: "barn: off VPN", prs: []}' "$T/run/deploy.json" > "$T/d.json" && mv "$T/d.json" "$T/run/deploy.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "deploy.py's answer beats a done verdict: a Code Review ticket moves to Product Review waiting for deploy, a Product Review one is listed unverified" \
    "OWL-1:Product Review:waiting for deploy: sha11 is not in production yet:OWL-2:0" \
    "$(jq -r '.actions[] | select(.kind == "transition") | "\(.key):\(.to):\(.why)"' "$P"):$(jq -r '[.unverified[].key] | join(",")' "$P"):$(jq '.waiting_deploy | length' "$P")"
assert "only deployed candidates go to the Done check agents" "" "$(python3 -B "$O/plan.py" "$T/run" --candidates)"
jq '.tickets["OWL-2"] = {state: "not_deployed", why: "sha12 is not in production yet", prs: []} | .off_vpn = ["OWL-2"]' "$T/run/deploy.json" > "$T/d.json" && mv "$T/d.json" "$T/run/deploy.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "a Product Review ticket not deployed waits for deploy" "OWL-2" "$(jq -r '[.waiting_deploy[].key] | join(",")' "$P")"

echo "=== report.py (plan) ==="
r=$(python3 -B "$O/report.py" "$T/run")
assert "the plan says nothing is written yet and groups each kind" "1:1:1:1:1" \
    "$(grep -c 'Planned only: run again with --apply' <<<"$r"):$(grep -c '^### Moved to Product Review (1)' <<<"$r"):$(grep -c '^### Code Reviewers added (3)' <<<"$r"):$(grep -c '^### Needs you (1)' <<<"$r"):$(grep -c '^### Waiting for deploy (1)' <<<"$r")"
assert "the tickets the VPN kept from a deploy check are named up front" "1" "$(grep -c '^\*\*Off VPN:\*\* 1 tickets could not be checked for a deploy (OWL-2)' <<<"$r")"
jq -n '{off_vpn: [], no_source: ["barn"], tickets: {"OWL-1": {state: "deployed", why: "", prs: []}, "OWL-2": {state: "deployed", why: "", prs: []}}}' > "$T/run/deploy.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null; r=$(python3 -B "$O/report.py" "$T/run")
assert "a Done move's evidence follows its table as bullets, and a repo with no deploy source is named" "1:1:1:1" \
    "$(grep -c '^### Moved to Done (1)' <<<"$r"):$(grep -c '^\*\*OWL-2\*\* evidence:' <<<"$r"):$(grep -c '^- no OwlError in logs since$' <<<"$r"):$(grep -c 'no deploy source in the services catalog.*: barn' <<<"$r")"
assert "new people pairs are shown before they are saved" "1" "$(grep -c 'New pairs (saved on --apply): hawk = Hawk' <<<"$r")"

assert "the plan carries a Done move's note with the voice gate's verdict" "clean" "$(jq -r '.actions[] | select(.key == "OWL-2" and .kind == "transition") | .note_gate' "$P")"
jq '.["OWL-2"].note = "Moved to Done:\n\n- feed.py:12 fills it"' "$T/run/done-check.json" > "$T/d.json"
cp "$T/run/done-check.json" "$T/d.bak"; mv "$T/d.json" "$T/run/done-check.json"; python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "a note the voice gate rejects carries its violations, and the report says it won't be posted" "1:1" \
    "$(jq -r '.actions[] | select(.key == "OWL-2" and .kind == "transition") | .note_gate' "$P" | grep -c 'is not a link')":"$(python3 -B "$O/report.py" "$T/run" | grep -c 'Comment for --note: not posted, the voice gate found')"
jq 'del(.["OWL-2"].note)' "$T/d.bak" > "$T/run/done-check.json"; python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "a Done verdict with no note plans no comment" "missing" "$(jq -r '.actions[] | select(.key == "OWL-2" and .kind == "transition") | .note_gate' "$P")"
jq '.["OWL-2"].note = "The feeder fix shipped in acme/barn#15 and runs in production."' "$T/d.bak" > "$T/run/done-check.json"; python3 -B "$O/plan.py" "$T/run" >/dev/null
assert "a PR written as owner/repo#N is rejected: Jira renders it as plain text" "1" "$(jq -r '.actions[] | select(.key == "OWL-2" and .kind == "transition") | .note_gate' "$P" | grep -c 'PR shorthand')"
mv "$T/d.bak" "$T/run/done-check.json"; python3 -B "$O/plan.py" "$T/run" >/dev/null
jq '.needs_you += [{key: "OWL-5", pr: "https://github.com/acme/barn/pull/15", why: "a merge conflict", command: "/siegmeyer https://github.com/acme/barn/pull/15"}]' "$T/run/plan.json" > "$T/p.json"
cp "$T/run/plan.json" "$T/p.bak"; mv "$T/p.json" "$T/run/plan.json"
assert "two or more PRs needing you get one firelink line for all of them" "1" \
    "$(python3 -B "$O/report.py" "$T/run" | grep -c '^All at once: `/firelink https://github.com/acme/barn/pull/13 https://github.com/acme/barn/pull/15`$')"
mv "$T/p.bak" "$T/run/plan.json"

echo "=== apply.py ==="
: > "$J/writes.log"; out=$(python3 -B "$O/apply.py" "$T/run" 2>&1); rc=$?
assert "apply.py without its own --apply writes nothing, so a plan-only run cannot write by a slip" "1:0:1" \
    "$rc:$(grep -c . "$J/writes.log"):$(grep -c 'give --apply to make the Jira writes' <<<"$out")"
echo '{"t-pr": "Product Review", "t-done": "Done", "t-cr": "Code Review"}' > "$J/moves.json"
echo '{"transitions": [{"id": "t-pr", "to": {"name": "Product Review"}}, {"id": "t-cr", "to": {"name": "Code Review"}}]}' > "$J/rest_api_3_issue_OWL-1_transitions.json"
echo '{"transitions": [{"id": "t-done", "to": {"name": "Done"}}, {"id": "t-pr", "to": {"name": "Product Review"}}]}' > "$J/rest_api_3_issue_OWL-2_transitions.json"
: > "$J/writes.log"
out=$(python3 -B "$O/apply.py" "$T/run" --apply --note 2>&1); rc=$?
assert "apply grows Code Reviewers with an update add, never a fields PUT" "3:0" \
    "$(grep -c '"add": {"accountId"' "$J/writes.log"):$(grep -c '"fields"' "$J/writes.log")"
assert "it moves each ticket by its transition and posts Done's gated note as the comment" "0:Product Review:Done:1:1" \
    "$rc:$(jq -r .fields.status.name "$J/rest_api_3_issue_OWL-1.json"):$(jq -r .fields.status.name "$J/rest_api_3_issue_OWL-2.json"):$(grep -c 'issue/OWL-2/comment' "$J/writes.log"):$(grep 'issue/OWL-2/comment' "$J/writes.log" | grep -c 'abc1234def/feed.py#L12')"
assert "changes.json records every write for undo, and people.json keeps the new pair" "5:acc-hawk" \
    "$(jq length "$T/run/changes.json"):$(jq -r '.hawk.account_id' "$T/state/people.json")"
: > "$J/writes.log"; out=$(python3 -B "$O/apply.py" "$T/run" --apply 2>&1)
assert "a rerun writes nothing: each write sees it is already true" "0:5" "$(grep -c . "$J/writes.log"):$(jq '[.[] | select(.result == "already")] | length' "$T/run/results.json")"

echo "=== report.py (applied) ==="
r=$(python3 -B "$O/report.py" "$T/run")
assert "after apply the report says the comment went up, not just that it passed the gate" "0:1" \
    "$(grep -c 'Comment for --note' <<<"$r"):$(grep -c '^- Comment: none posted this run$' <<<"$r")"
assert "after apply each row says what happened, and the undo command closes the report" "0:1" \
    "$(grep -c 'Planned only' <<<"$r"):$(grep -c 'undo: `python3 ~/.claude/skills/oswald/undo.py' <<<"$r")"

echo "=== undo.py ==="
: > "$J/writes.log"
python3 -B "$O/undo.py" "$T/run" >/dev/null 2>&1; rc=$?
assert "undo removes the added reviewers, deletes the comment and walks the moves back" "0:3:1:Code Review:Product Review" \
    "$rc:$(grep -c '"remove": {"accountId"' "$J/writes.log"):$(grep -c '"DELETE"' "$J/writes.log"):$(jq -r .fields.status.name "$J/rest_api_3_issue_OWL-1.json"):$(jq -r .fields.status.name "$J/rest_api_3_issue_OWL-2.json")"

echo "=== edge cases ==="
# Code Review straight to Done when the workflow only goes through Product Review
jq '.fields.status.name = "Code Review"' "$J/rest_api_3_issue_OWL-1.json" > "$T/i.json" && mv "$T/i.json" "$J/rest_api_3_issue_OWL-1.json"
jq -n '{"OWL-1": {verdict: "done", why: "backend fix verified", evidence: ["sha11 is in production"]}}' > "$T/run/done-check.json"
python3 -B "$O/plan.py" "$T/run" >/dev/null; rm -f "$T/run/changes.json"
echo '{"transitions": [{"id": "t-pr", "to": {"name": "Product Review"}}]}' > "$J/rest_api_3_issue_OWL-1_transitions.json"
out=$(python3 -B "$O/apply.py" "$T/run" --apply 2>&1)
assert "with no direct transition, Done goes through Product Review and stops there, said why" "1:Product Review" \
    "$(grep -c 'moved to Product Review only, no transition from there to Done' <<<"$out"):$(jq -r .fields.status.name "$J/rest_api_3_issue_OWL-1.json")"
jq '.fields.status.name = "In Progress"' "$J/rest_api_3_issue_OWL-1.json" > "$T/i.json" && mv "$T/i.json" "$J/rest_api_3_issue_OWL-1.json"
out=$(python3 -B "$O/apply.py" "$T/run" --apply 2>&1)
assert "a ticket that moved since the plan is skipped, not forced" "1" "$(grep -c 'OWL-1: skipped, it moved to In Progress since the plan' <<<"$out")"
# Wren authored one PR and robin another on wren's tickets: a tie is no pair
pr 17 closed true robin "OWL-5: Wren helper" owl-5-help
echo '[{"url": "https://github.com/acme/barn/pull/15"}, {"url": "https://github.com/acme/barn/pull/17"}]' > "$G/search-OWL-5.json"
rm -f "$T/state/people.json"; python3 -B "$O/gather.py" "$T/run3" >/dev/null 2>&1
assert "a teammate whose PRs have two authors equally often stays unpaired, never guessed" "null:Wren" \
    "$(jq -r '.people.wren // .people.robin // null' "$T/run3/facts.json"):$(jq -r '.unpaired | join(",")' "$T/run3/facts.json")"
echo '{"org": "acme", "jira": {"board": 7, "people": {"wren": "acc-wren"}}}' > "$T/work.json"
python3 -B "$O/gather.py" "$T/run3" >/dev/null 2>&1
assert "a pair in work.json's jira.people settles it" "acc-wren:false" "$(jq -r '"\(.people.wren.account_id):\(.people.wren.new)"' "$T/run3/facts.json")"
# Undo leaves a ticket someone else moved since alone
jq -n '[{key: "OWL-4", kind: "transition", from: "Code Review", path: ["Product Review"], at: "x"}]' > "$T/run/changes.json"
out=$(python3 -B "$O/undo.py" "$T/run" 2>&1); rc=$?
assert "undo leaves a ticket that moved on since alone, and says so" "1:1" "$rc:$(grep -c 'by hand: OWL-4: now in Code Review, not Product Review; left as it is' <<<"$out")"

echo "=== review fixes ==="
# A failed evidence comment never hides the Done move from undo
echo '{"key": "OWL-2", "id": "2", "fields": {"summary": "Hoot OWL-2", "status": {"name": "Product Review"}, "assignee": {"accountId": "acc-owl", "displayName": "Owl"}, "issuetype": {"name": "Task"}, "labels": [], "customfield_1": []}}' > "$J/rest_api_3_issue_OWL-2.json"
jq -n '{actions: [{key: "OWL-2", kind: "transition", from: "Product Review", to: "Done", why: "x", evidence: ["sha12 deployed"], note: "Fed.", note_gate: "clean"}], po: [], needs_you: [], waiting_deploy: [], unpaired_reviewers: [], new_people: [], unpaired_teammates: []}' > "$T/run/plan.json"
rm -f "$T/run/changes.json"; touch "$J/comment-fails"
out=$(python3 -B "$O/apply.py" "$T/run" --apply --note 2>&1); rc=$?; rm "$J/comment-fails"
assert "a failed evidence comment keeps the Done move on record for undo, and fails the run" "1:Done:1:1" \
    "$rc:$(jq -r .fields.status.name "$J/rest_api_3_issue_OWL-2.json"):$(jq '[.[] | select(.key == "OWL-2" and .kind == "transition")] | length' "$T/run/changes.json"):$(grep -c 'moved, but the evidence comment FAILED' <<<"$out")"
# A note the gate rejected is never posted, and the report says so after apply
jq '.fields.status.name = "Product Review"' "$J/rest_api_3_issue_OWL-2.json" > "$T/i.json" && mv "$T/i.json" "$J/rest_api_3_issue_OWL-2.json"
jq '.actions[0].note_gate = "ticket \"OWL-9\" is not a link"' "$T/run/plan.json" > "$T/p.json" && mv "$T/p.json" "$T/run/plan.json"
rm -f "$T/run/changes.json"; : > "$J/writes.log"
out=$(python3 -B "$O/apply.py" "$T/run" --apply --note 2>&1)
assert "a note the voice gate rejected is never posted, and apply says why" "0:1:1" \
    "$(grep -c 'issue/OWL-2/comment' "$J/writes.log"):$(grep -c 'OWL-2: no evidence comment, the note failed the voice gate' <<<"$out"):$(python3 -B "$O/report.py" "$T/run" | grep -c '^- Comment: skipped, the note failed the voice gate$')"
# Undo of a ticket that moved since keeps its comment for a later undo
jq -n '[{key: "OWL-2", kind: "transition", from: "Product Review", path: ["Done"], comment: "9001", at: "x"}]' > "$T/run/changes.json"
jq '.fields.status.name = "In Progress"' "$J/rest_api_3_issue_OWL-2.json" > "$T/i.json" && mv "$T/i.json" "$J/rest_api_3_issue_OWL-2.json"
: > "$J/writes.log"; python3 -B "$O/undo.py" "$T/run" >/dev/null 2>&1
assert "undo checks the status before deleting the comment, and keeps the entry whole" "0:9001" "$(grep -c DELETE "$J/writes.log"):$(jq -r '.[0].comment' "$T/run/changes.json")"
# Bots never win a teammate's pairing; a Product Review ticket with an open PR is no Done candidate
pr 18 open false Copilot "OWL-5: Copilot fix" owl-5-bot
jq '.user.type = "Bot"' "$G/repos_acme_barn_pulls_18.json" > "$T/p.json" && mv "$T/p.json" "$G/repos_acme_barn_pulls_18.json"
echo '[{"url": "https://github.com/acme/barn/pull/18"}, {"url": "https://github.com/acme/barn/pull/18"}]' > "$G/search-OWL-5.json"
echo '[{"url": "https://github.com/acme/barn/pull/12"}, {"url": "https://github.com/acme/barn/pull/19"}]' > "$G/search-OWL-2.json"
pr 19 open false owl "OWL-2: follow-up" owl-2-more
echo '{"org": "acme", "jira": {"board": 7}}' > "$T/work.json"; rm -f "$T/state/people.json"
python3 -B "$O/gather.py" "$T/run5" >/dev/null 2>&1
jq -n '{off_vpn: [], no_source: [], tickets: {"OWL-2": {state: "deployed", why: "", prs: []}}}' > "$T/run5/deploy.json"
assert "a bot's PRs never pair it with a teammate" "null:1" "$(jq -r '.people.Copilot // null' "$T/run5/facts.json"):$(jq -r '.unpaired | index("Wren") | if . == null then 0 else 1 end' "$T/run5/facts.json")"
assert "a Product Review ticket with an open follow-up PR is no Done candidate" "0" "$(python3 -B "$O/plan.py" "$T/run5" --candidates | grep -c OWL-2)"
# A PR the panel links in a repo you cannot read is listed, and the sweep goes on
echo '{"summary": {"pullrequest": {"byInstanceType": {"gh": {}}}}}' > "$J/rest_dev-status_latest_issue_summary.json"
echo '{"detail": [{"pullRequests": [{"url": "https://github.com/secret/vault/pull/1"}]}]}' > "$J/rest_dev-status_latest_issue_detail.json"
printf '#!/usr/bin/env bash\ncase "$*" in *secret/vault*) echo "HTTP 404: Not Found" >&2; exit 1;; esac\nexec python3 %s "$@"\n' "$T/bin/gh.real" > "$T/bin/gh.wrap"
mv "$T/bin/gh" "$T/bin/gh.real"; mv "$T/bin/gh.wrap" "$T/bin/gh"; chmod +x "$T/bin/gh"
python3 -B "$O/gather.py" "$T/run6" >/dev/null 2>&1; rc=$?
assert "an unreadable PR is listed with why, never a stop" "0:1" "$rc:$(jq '[.unreadable[] | select(test("secret/vault/pull/1: .*404"))] | length' "$T/run6/facts.json")"
echo '{"summary": {"pullrequest": {"byInstanceType": {}}}}' > "$J/rest_dev-status_latest_issue_summary.json"
# The org comes from the catalog row even with the value in backticks
printf '| Key | Value |\n|---|---|\n| GitHub org | `acme` |\n' > "$T/services.md"; echo '{"jira": {"board": 7}}' > "$T/work.json"
OSWALD_CATALOG="$T/services.md" python3 -B "$O/gather.py" "$T/run7" >/dev/null 2>&1
assert "a backticked GitHub org in the catalog still drives the search" "1" "$(jq '[.tickets[] | select(.key == "OWL-1") | .prs[]] | length' "$T/run7/facts.json")"

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
