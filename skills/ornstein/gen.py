#!/usr/bin/env python3
"""gen.py <round dir>: the fix and submit scripts for a round, from its plan.json, dumps and drafts.

plan.json: {"prs": [{"pr": "owner/repo#N", "verdict": "APPROVE|COMMENT|REQUEST_CHANGES|HOLD", "reason": "...",
  "delete": [pending comment ids], "rebuild": false, "discard": false,
  "adds": [{"draft": "new-1", "path": "a.py", "line": 12, "start": null, "from": null, "nit": false}],
  "replies": [thread's first comment id]}]}
Drafts: drafts/<owner>_<repo>-<N>/<pending comment id>.md (a rewrite), <draft>.md (an add), reply-<id>.md (a reply).
Every draft the fix script would post must pass voice-gate.sh first (a comment as a lead plus a collapsed evidence
block, a reply short); one failure writes nothing. Writes fix-<round>.sh (edits the pending reviews one PR at a time
under gough's lock for it, stamping each review body and each comment it keeps, rewrites or adds with a hidden
<!-- ornstein:<round> --> line, and submits none),
submit-<round>.sh (one line per verdict, HOLD commented out), summary.json (what happened to each pending comment)
and crossrefs.txt (drafts citing another PR). A rebuild's kept comment with no draft is re-added as it was.
"""
import glob, json, os, re, shlex, subprocess, sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from notes import NOTE

FRESH = os.path.join(HERE, 'fresh.py')
STAMP = re.compile(r'\s*<!-- ornstein:[^>]*-->\s*')
GATE = os.path.join(HERE, '..', 'humanize', 'voice-gate.sh')
q = shlex.quote

FIX_HEADER = r'''#!/usr/bin/env bash
# Edits your pending reviews, one PR at a time under gough's lock for it. Submits none of them.
set -uo pipefail
failed=0
GOUGH_LOCKS="${GOUGH_STATE:-$HOME/.local/state/gough}/locks"
apply() {  # apply <owner/repo#N> <function>: that PR's edits in a subshell that stops at its first error
  local rc
  echo "$1"
  (
    # Gough edits its own drafts too (a refresh after a push): the same lock keeps the two off one draft
    if [ -d "${GOUGH_LOCKS%/locks}" ] && command -v flock >/dev/null; then
      mkdir -p "$GOUGH_LOCKS"; exec 9>"$GOUGH_LOCKS/pr-$(tr '/#' '__' <<<"$1")"
      flock -w 600 9 || { echo "  skipped: gough held this PR's draft for 10 minutes"; exit 3; }
    fi
    set -e
    "$2"
  )
  rc=$?
  [ "$rc" -eq 0 ] || { echo "  FAILED (exit $rc): verify.py shows what landed"; failed=$((failed + 1)); }
}
del() { gh api -X DELETE "repos/$1/pulls/comments/$2" >/dev/null && echo "  deleted $2"; }
discard() { gh api -X DELETE "repos/$1/pulls/$2/reviews/$3" >/dev/null && echo "  discarded pending review $3"; }
update() {
  gh api graphql -F id="$1" -F body=@"$2" -f query='
mutation($id:ID!,$body:String!){updatePullRequestReviewComment(input:{pullRequestReviewCommentId:$id,body:$body}){pullRequestReviewComment{id}}}' \
    --jq '"  rewrote '"$1"'"'
}
body() {
  gh api graphql -F id="$1" -F body=@"$2" -f query='
mutation($id:ID!,$body:String!){updatePullRequestReview(input:{pullRequestReviewId:$id,body:$body}){pullRequestReview{id}}}' \
    --jq '"  set review body"'
}
add() {  # add <review node id> <path> <line> <body file> [start line]
  if [ -n "${5:-}" ]; then
    gh api graphql -F body=@"$4" -f path="$2" -F line="$3" -F start="$5" -f query='
mutation($body:String!,$path:String!,$line:Int!,$start:Int!){addPullRequestReviewThread(input:{pullRequestReviewId:"'"$1"'",path:$path,line:$line,side:RIGHT,startLine:$start,startSide:RIGHT,body:$body}){thread{id}}}' \
      --jq '"  added on '"$2:$5-$3"'"'
  else
    gh api graphql -F body=@"$4" -f path="$2" -F line="$3" -f query='
mutation($body:String!,$path:String!,$line:Int!){addPullRequestReviewThread(input:{pullRequestReviewId:"'"$1"'",path:$path,line:$line,side:RIGHT,body:$body}){thread{id}}}' \
      --jq '"  added on '"$2:$3"'"'
  fi
}
reply() {  # reply <review node id> <thread id> <body file> <owner/repo#N> <thread's first comment id> <dumped at>
  [ $# -eq 6 ] || { echo "  skipped reply on ${2:-?}: reply needs 6 args, got $#"; return 0; }
  local newer rc=0
  newer=$(python3 FRESH_PY thread "$4" "$5" "$6") || rc=$?
  if [ "$rc" -eq 1 ]; then echo "  skipped reply on $2: newer comment since the dump, re-review it: $newer"; return 0; fi
  if [ "$rc" -ne 0 ]; then echo "  skipped reply on $2: freshness check failed (exit $rc)"; return 0; fi
  gh api graphql -F body=@"$3" -f query='
mutation($body:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewId:"'"$1"'",pullRequestReviewThreadId:"'"$2"'",body:$body}){comment{id}}}' \
    --jq '"  replied on '"$2"'"'
}
rebuild() {  # rebuild <owner/repo> <N> <old review id> <PR node id> <head sha> <body file>: prints the new review's node id
  gh api -X DELETE "repos/$1/pulls/$2/reviews/$3" >/dev/null
  gh api graphql -F pr="$4" -F sha="$5" -F body=@"$6" -f query='
mutation($pr:ID!,$sha:GitObjectID!,$body:String!){addPullRequestReview(input:{pullRequestId:$pr,commitOID:$sha,body:$body}){pullRequestReview{id}}}' \
    --jq .data.addPullRequestReview.pullRequestReview.id
}
'''

SUBMIT_HEADER = r'''#!/usr/bin/env bash
# Submits each pending review with its body, via the review events endpoint.
# Change a verdict below before running, or comment out a line to skip that PR.
set -uo pipefail
submit() {  # submit <owner/repo> <N> <APPROVE|COMMENT|REQUEST_CHANGES>
  local repo=$1 n=$2 event=$3 rid tmp stale rc=0 me
  if [ -z "${FORCE:-}" ]; then
    stale=$(python3 FRESH_PY pending "$repo#$n") || rc=$?
    if [ "$rc" -ne 0 ]; then echo "$repo#$n: freshness check failed (exit $rc), skipped; FORCE=1 to submit anyway"; return; fi
    if [ -n "$stale" ]; then printf '%s\n' "$stale"; echo "$repo#$n: skipped, re-check those threads; FORCE=1 to submit anyway"; return; fi
  fi
  me=$(gh api user --jq .login)
  rid=$(gh api "repos/$repo/pulls/$n/reviews?per_page=100" --jq "[.[]|select(.user.login==\"$me\" and .state==\"PENDING\")][0].id // empty")
  if [ -z "$rid" ]; then echo "$repo#$n: no pending review, skipped"; return; fi
  tmp=$(mktemp)
  gh api "repos/$repo/pulls/$n/reviews/$rid" --jq '.body' > "$tmp"
  # GitHub needs a body for COMMENT and REQUEST_CHANGES
  [ -s "$tmp" ] || printf ' ' > "$tmp"
  gh api -X POST "repos/$repo/pulls/$n/reviews/$rid/events" -f event="$event" -F body=@"$tmp" \
    --jq '"'"$repo#$n"': \(.state)"' || echo "$repo#$n: FAILED"
  rm -f "$tmp"
}
'''
VERDICTS = (('APPROVE', 'Approve'), ('COMMENT', 'Comment'), ('REQUEST_CHANGES', 'Request changes'))


def slug(key):
    owner, rest = key.split('/', 1)
    repo, n = rest.split('#')
    return f'{owner}_{repo}-{n}'


def info(w, key):
    """head, PR node, review id, review node, review commit, body, {comment id: (node, body)} from a PR's dump."""
    d = open(f'{w}/{slug(key)}.txt').read()
    head = re.search(r' head=(\w+) ', d).group(1)
    prnode = re.search(r' node=(PR_\S+)', d).group(1)
    pending = d.split('##### PENDING REVIEW', 1)[1].split('\n##### GOUGH', 1)[0]
    m = re.search(r'^review (\d+) node=(\S+) commit=(\w+)', pending, re.M)
    if not m:
        sys.exit(f'{key}: the dump holds no pending review of yours')
    rid, rnode, rsha = m.groups()
    body = pending.split('\nBODY:\n', 1)[1].split('\n[', 1)[0].strip()
    cm = {int(i): (node, text.strip()) for i, node, text in
          re.findall(r'^\[(\d+)\] node=(PRRC_\S+) .*?\n(.*?)(?=^\[\d+\] node=|\Z)', pending, re.M | re.S)}
    return head, prnode, rid, rnode, rsha, body, cm


def dumped_at(w, key):
    path = f'{w}/{slug(key)}.txt'
    m = re.search(r'^first_dumped_at=(\S+)', open(path).read(), re.M)
    return m.group(1) if m else datetime.fromtimestamp(os.path.getmtime(path), timezone.utc).isoformat(timespec='seconds')


def thread_id(key, first):
    (owner, name), n = key.split('#')[0].split('/'), key.split('#')[1]
    q = ('{repository(owner:"%s",name:"%s"){pullRequest(number:%s){reviewThreads(first:100)'
         '{nodes{id comments(first:1){nodes{databaseId}}}}}}}' % (owner, name, n))
    data = json.loads(subprocess.check_output(['gh', 'api', 'graphql', '-f', 'query=' + q], text=True))['data']
    for t in data['repository']['pullRequest']['reviewThreads']['nodes']:
        if t['comments']['nodes'] and t['comments']['nodes'][0]['databaseId'] == first:
            return t['id']
    sys.exit(f'{key}: no thread starting at comment {first}')


def stamped(drafts, name, text, stamp):
    """The file the fix script posts: the text with its old stamp off and this round's on, so the edit box shows it."""
    os.makedirs(f'{drafts}/post', exist_ok=True)
    path = f'{drafts}/post/{name}.md'
    open(path, 'w').write(STAMP.sub('\n', text).strip() + f'\n\n{stamp}\n')
    return path


def build(w, plan):
    out, summary = [FIX_HEADER.replace('FRESH_PY', FRESH)], []
    stamp = f'<!-- ornstein:{os.path.basename(w)} -->'
    for k, p in enumerate(plan['prs']):
        key, repo, n = p['pr'], p['pr'].split('#')[0], p['pr'].split('#')[1]
        head, prnode, rid, rnode, rsha, body, cm = info(w, key)
        drafts = f'{w}/drafts/{slug(key)}'
        os.makedirs(drafts, exist_ok=True)
        # The submit script posts the review body, so it holds only markers, and points belong inline. The stamp tells
        # gough this draft was checked and is yours now, so its refresh after a push leaves it alone
        marker_text = (f'<!-- gough:{head} -->\n' if '<!-- gough:' in body else '') + stamp
        marker = f'{drafts}/marker.md'
        open(marker, 'w').write(marker_text)
        s = {'pr': key, 'verdict': p.get('verdict', 'HOLD'), 'reason': p.get('reason', ''), 'kept': 0, 'edited': 0, 'deleted': 0,
             'notes_deleted': 0, 'new': 0, 'nits': 0, 'replies': len(p.get('replies', [])), 'rebuilt': bool(p.get('rebuild'))}
        fn, out_all, out = f'pr_{k + 1}', out, []
        if p.get('discard'):
            out.append(f'discard {q(repo)} {n} {rid}')
            for i, (_, text) in cm.items():
                s['notes_deleted' if NOTE.search(text) else 'deleted'] += 1
            summary.append(s)
            out_all += [f'{fn}() {{'] + [f'  {line}' for line in out] + ['}', f'apply {q(key)} {fn}']
            out = out_all
            continue
        froms = {a['from']: a for a in p.get('adds', []) if a.get('from')}
        if p.get('rebuild'):
            out += [f'R=$(rebuild {q(repo)} {n} {rid} {q(prnode)} {head} {q(marker)})', f'echo "  rebuilt at {head[:7]}"']
            rn = '"$R"'
            for i, (_, text) in cm.items():
                if i in froms:
                    f = f"{drafts}/{froms[i]['draft']}.md"
                    if not os.path.exists(f):
                        open(f, 'w').write(text + '\n')
                    new = open(f).read().strip()
                    s['edited' if STAMP.sub('', new) != STAMP.sub('', text) else 'kept'] += 1
                else:
                    s['notes_deleted' if NOTE.search(text) else 'deleted'] += 1
        else:
            if rsha != head:
                sys.exit(f'{key}: the pending review sits on {rsha[:7]} but the head is {head[:7]}: set rebuild')
            rn = rnode
            dels = set(p.get('delete', []))
            for c in sorted(dels):
                if c not in cm:
                    sys.exit(f'{key}: {c} is not a pending comment')
                out.append(f'del {q(repo)} {c}')
                s['notes_deleted' if NOTE.search(cm[c][1]) else 'deleted'] += 1
            for i, (node, text) in sorted(cm.items()):
                if i in dels:
                    continue
                f = f'{drafts}/{i}.md'
                new = open(f).read().strip() if os.path.exists(f) else text
                if STAMP.sub('', new) != STAMP.sub('', text):
                    s['edited'] += 1
                    out.append(f"update {q(node)} {q(stamped(drafts, str(i), new, stamp))}")
                else:
                    s['kept'] += 1
                    out.append(f"update {q(node)} {q(stamped(drafts, f'{i}-kept', text, stamp))}")
            for f in glob.glob(f'{drafts}/[0-9]*.md'):
                if int(os.path.basename(f)[:-3]) not in cm:
                    sys.exit(f'{key}: draft {os.path.basename(f)} is for a comment no longer pending')
            if body != marker_text:
                out.append(f'body {q(rnode)} {q(marker)}')
        review = rn if p.get('rebuild') else q(rn)
        for a in p.get('adds', []):
            text = open(f"{drafts}/{a['draft']}.md").read()
            kept = a.get('from') and a['from'] in cm and STAMP.sub('', text.strip()) == STAMP.sub('', cm[a['from']][1])
            body_file = q(stamped(drafts, f"{a['draft']}-kept" if kept else a['draft'], text, stamp))
            start = f" {int(a['start'])}" if a.get('start') else ''
            out.append(f"add {review} {q(a['path'])} {int(a['line'])} {body_file}{start}")
            if not a.get('from'):
                s['new'] += 1
                s['nits'] += bool(a.get('nit'))
        for first in p.get('replies', []):
            reply_file = q(stamped(drafts, f'reply-{first}', open(f'{drafts}/reply-{first}.md').read(), stamp))
            out.append(f"reply {review} {q(thread_id(key, int(first)))} {reply_file} {q(key)} {int(first)} {q(dumped_at(w, key))}")
        summary.append(s)
        out_all += [f'{fn}() {{'] + [f'  {line}' for line in out] + ['}', f'apply {q(key)} {fn}']
        out = out_all
    out.append('[ "$failed" -eq 0 ] || { echo "$failed PR(s) failed"; exit 1; }')
    return out, summary


def build_submit(summary):
    lines = [SUBMIT_HEADER.replace('FRESH_PY', FRESH)]
    for event, title in VERDICTS:
        lines.append(f'# {title}')
        lines += [f"submit {q(s['pr'].split('#')[0])} {int(s['pr'].split('#')[1])} {event}" for s in summary if s['verdict'] == event]
        lines.append('')
    held = [s for s in summary if s['verdict'] not in dict(VERDICTS)]
    if held:
        lines.append('# Held for you: look first, then move a line up with its verdict')
        lines += ['# ' + f"{s['pr']}: {s['reason']}".replace('\n', ' ').replace('\r', ' ') for s in held]
    return '\n'.join(lines) + '\n'


def cross_refs(fix):
    """One line per posted draft that links to a PR other than its own, with that PR's state and head now."""
    lines, heads = [], {}
    for draft in sorted({t for line in fix for t in line.split() if t.endswith('.md') and '/drafts/' in t and not t.endswith('marker.md')}):
        folder = os.path.dirname(draft)
        own = os.path.basename(os.path.dirname(folder) if os.path.basename(folder) == 'post' else folder)
        for owner, repo, n in sorted(set(re.findall(r'github\.com/([\w.-]+)/([\w.-]+)/pull/(\d+)', open(draft).read()))):
            if f'{owner}_{repo}-{n}' == own:
                continue
            if (owner, repo, n) not in heads:
                got = subprocess.run(['gh', 'api', f'repos/{owner}/{repo}/pulls/{n}'], capture_output=True, text=True)
                pr = json.loads(got.stdout) if got.returncode == 0 else None
                heads[(owner, repo, n)] = (f"{'merged' if pr.get('merged') else pr['state']} at {pr['head']['sha'][:7]}"
                                           if pr else 'lookup failed, check it by hand')
            lines.append(f'{own}/{os.path.basename(draft)} cites {owner}/{repo}#{n} ({heads[(owner, repo, n)]})')
    return lines


def gate(fix):
    """The drafts the fix script posts that fail the voice gate, each with what the gate said; a kept comment is
    gough's text as it was, so it is not judged again."""
    bad = []
    for line in (x.strip() for x in fix):
        for t in shlex.split(line, comments=False) if line and not line.startswith(('#', 'R=', 'echo', 'apply')) else []:
            if '/drafts/' not in t or not t.endswith('.md') or t.endswith(('marker.md', '-kept.md')):
                continue
            flags = ['--max-chars', '200', '--max-sentences', '2'] if os.path.basename(t).startswith('reply-') else \
                ['--max-chars', '200', '--max-sentences', '3', '--evidence-max', '600']
            # The stamp is an HTML comment nobody reads, so it counts toward no limit
            r = subprocess.run(['bash', GATE, *flags], input=STAMP.sub('\n', open(t).read()).strip(), capture_output=True, text=True)
            if r.returncode:
                bad.append(f"{t}: {r.stdout.strip() or r.stderr.strip()}")
    return bad


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    w = os.path.abspath(os.path.expanduser(sys.argv[1]))
    name = os.path.basename(w)
    plan = json.load(open(f'{w}/plan.json'))
    fix, summary = build(w, plan)
    bad = gate(fix)
    if bad:
        sys.exit('drafts that fail the voice gate, fix them and run gen.py again:\n' + '\n'.join(bad))
    open(f'{w}/fix-{name}.sh', 'w').write('\n'.join(fix) + '\n')
    open(f'{w}/submit-{name}.sh', 'w').write(build_submit(summary))
    json.dump(summary, open(f'{w}/summary.json', 'w'), indent=1)
    refs = cross_refs(fix)
    open(f'{w}/crossrefs.txt', 'w').write(''.join(f'{r}\n' for r in refs))
    print(f'fix-{name}.sh: {len(fix) - 1} lines; submit-{name}.sh: {len(summary)} PRs; {len(refs)} drafts cite another PR')


if __name__ == '__main__':
    main()
