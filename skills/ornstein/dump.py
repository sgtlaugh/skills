#!/usr/bin/env python3
"""dump.py <owner/repo#N | PR URL> [--seen <gough seen.json>]

Writes <owner>_<repo>-<N>.txt in the current directory: what an agent needs to verify the pending review. The PR,
its commits, every review, every submitted review comment (authors, ids, reply chains), the issue comments, your
PENDING review with its comments, and gough's held nits with their full finding text when gough drafted the review.
A re-dump keeps first_dumped_at, the time the agents read it, so a reply's freshness check starts there.
"""
import argparse, json, os, re, subprocess, sys
from datetime import datetime, timezone
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
PARSE = os.path.join(HERE, '..', 'aristarchus', 'parse-findings.sh')
PENDING_Q = '''query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  reviews(states:PENDING,first:5){nodes{id databaseId author{login} commit{oid} body
  comments(first:100){nodes{id databaseId path line startLine originalLine outdated body commit{oid} originalCommit{oid}
  replyTo{databaseId}}}}}}}}'''


def api(path):
    out = subprocess.run(['gh', 'api', '--paginate', '--slurp', path], check=True, capture_output=True, text=True).stdout
    return [x for page in json.loads(out) for x in (page if isinstance(page, list) else [page])]


def gql(query, **kw):
    args = ['gh', 'api', 'graphql', '-f', f'query={query}'] + [a for k, v in kw.items() for a in ('-F', f'{k}={v}')]
    return json.loads(subprocess.run(args, check=True, capture_output=True, text=True).stdout)['data']


def first_dumped_at(path):
    if not path.exists():
        return datetime.now(timezone.utc).isoformat(timespec='seconds')
    m = re.search(r'^first_dumped_at=(\S+)', path.read_text(), re.M)
    return m.group(1) if m else datetime.fromtimestamp(path.stat().st_mtime, timezone.utc).isoformat(timespec='seconds')


def gough_section(key, seen):
    """Gough's recommendation and the nits it held back, each with the finding's full text from its review."""
    try:
        entry = json.load(open(seen)).get(key) or {}
        f = entry.get('findings') or ''
        if f and not os.path.exists(f):
            f = os.path.join(os.path.dirname(seen), 'reviews', os.path.basename(f))
        draft = json.load(open(f))
    except (OSError, ValueError):
        return []
    out = ['##### GOUGH', f"recommendation={(draft.get('recommendation') or {}).get('action', '')} drafted_head={draft.get('head', '')}"]
    nits = draft.get('not_drafted') or []
    if nits:
        texts = {}
        try:
            parsed = subprocess.run(['bash', PARSE], input=draft.get('review') or '', capture_output=True, text=True).stdout
            texts = {b['n']: b.get('text', '') for b in json.loads(parsed or '[]')}
        except (OSError, ValueError):
            pass
        out.append('HELD NITS (gough found these and did not draft them):')
        for nit in nits:
            out.append(f"[nit {nit.get('finding')}] {nit.get('where', '')} {nit.get('title', '')}\n{texts.get(nit.get('finding'), '(finding text not found)')}\n")
    return out


def main():
    state = os.environ.get('GOUGH_STATE') or os.path.expanduser('~/.local/state/gough')
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('pr')
    ap.add_argument('--seen', default=os.path.join(state, 'seen.json'))
    a = ap.parse_args()
    m = re.fullmatch(r'([\w.-]+)/([\w.-]+)#(\d+)', a.pr) or re.fullmatch(r'https://github\.com/([\w.-]+)/([\w.-]+)/pull/(\d+)\S*', a.pr)
    if not m:
        sys.exit('dump: give the PR as owner/repo#N or its URL')
    owner, repo, n = m.groups()
    me = json.loads(subprocess.run(['gh', 'api', 'user'], check=True, capture_output=True, text=True).stdout)['login']
    base = f'repos/{owner}/{repo}'
    pr = api(f'{base}/pulls/{n}')[0]
    commits = api(f'{base}/pulls/{n}/commits?per_page=100')
    reviews = api(f'{base}/pulls/{n}/reviews?per_page=100')
    comments = api(f'{base}/pulls/{n}/comments?per_page=100')
    issue = api(f'{base}/issues/{n}/comments?per_page=100')
    pend = gql(PENDING_Q, o=owner, r=repo, n=n)['repository']['pullRequest']['reviews']['nodes']
    pend_ids = {c['databaseId'] for r in pend for c in r['comments']['nodes']}
    out_path = Path.cwd() / f'{owner}_{repo}-{n}.txt'
    o = [f"dumped_at={datetime.now(timezone.utc).isoformat(timespec='seconds')}", f'first_dumped_at={first_dumped_at(out_path)}',
         f"### {owner}/{repo}#{n} {pr['title']} by {pr['user']['login']} head={pr['head']['sha']} base={pr['base']['ref']} "
         f"mergeable={pr.get('mergeable_state')} +{pr['additions']}/-{pr['deletions']} files={pr['changed_files']} node={pr['node_id']}",
         pr.get('body') or '', '##### COMMITS']
    o += [f"{c['sha'][:9]} {c['commit']['author']['date'][:16]} {c['commit']['message'].splitlines()[0]}" for c in commits]
    o.append('##### REVIEWS')
    o += [f"{r['id']} {r['node_id']} {r['user']['login']} {r['state']} {(r.get('commit_id') or '')[:7]} "
          f"{(r.get('submitted_at') or '-')[:16]} {r.get('body') or ''}" for r in reviews]
    o.append('##### SUBMITTED COMMENTS')
    o += [f"[{c['id']}] {c['node_id']} {c['user']['login']} {c['path']}:{c.get('line') or c.get('original_line')} "
          f"c={c['original_commit_id'][:7]} reply_to={c.get('in_reply_to_id') or '-'} {c['created_at'][:16]}\n{c['body']}\n"
          for c in comments if c['id'] not in pend_ids]
    o.append('##### ISSUE COMMENTS')
    o += [f"[{c['id']}] {c['user']['login']} {c['created_at'][:16]}\n{c['body']}\n" for c in issue]
    o.append('##### PENDING REVIEW')
    for r in pend:
        if (r.get('author') or {}).get('login') != me:
            continue
        o.append(f"review {r['databaseId']} node={r['id']} commit={r['commit']['oid']}\nBODY:\n{r['body']}\n")
        o += [f"[{c['databaseId']}] node={c['id']} {c['path']}:{c['startLine'] or ''}-{c['line']} orig={c['originalLine']} "
              f"outdated={c['outdated']} origCommit={c['originalCommit']['oid'][:7]} "
              f"reply_to={(c['replyTo'] or {}).get('databaseId', '-')}\n{c['body']}\n" for c in r['comments']['nodes']]
    o += gough_section(f'{owner}/{repo}#{n}', a.seen)
    out_path.write_text('\n'.join(o))
    print(out_path, len(o))


if __name__ == '__main__':
    main()
