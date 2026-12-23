#!/usr/bin/env python3
"""scan.py [--known <file>] [--seen <gough seen.json>] [--json <out>]

Lists every open PR that holds your pending review, one line each:
  NEW|EDITED owner/repo#N review=<id>@<commit7> head=<head7> notes=<k> comments=<c>
NEW needs a full check; EDITED is a review whose id is in --known (one you already fixed) with no gough notes left.
Candidates: open PRs requesting your review or that you reviewed, plus every PR in gough's seen.json with a review
not yet submitted. A PR whose lookup failed is named on stderr as ERROR, never dropped quietly.
--json also writes the rows for the later steps.
"""
import argparse, json, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from notes import NOTE
Q = '''query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  state headRefOid reviews(states:PENDING,first:5){nodes{databaseId author{login} commit{oid} body
  comments(first:100){nodes{body}}}}}}}'''


def gh(*args):
    out = subprocess.run(['gh', *args], capture_output=True, text=True)
    if out.returncode:
        raise RuntimeError(f'gh {" ".join(args[:2])}: {out.stderr.strip()[:200]}')
    return json.loads(out.stdout or 'null')


def candidates(seen):
    keys = set()
    if seen and os.path.exists(seen):
        for k, v in json.load(open(seen)).items():
            # Gough records an outcome once you submit: those PRs hold no pending review to check
            if re.fullmatch(r'[\w.-]+/[\w.-]+#\d+', k) and (v or {}).get('review_id') and not v.get('outcome_recorded'):
                keys.add(k)
    # Reviewed-by finds a pending review on a PR whose request to you was already answered once
    for who in ('--review-requested=@me', '--reviewed-by=@me'):
        for p in gh('search', 'prs', who, '--state', 'open', '--limit', '200', '--json', 'repository,number'):
            keys.add(f'{p["repository"]["nameWithOwner"]}#{p["number"]}')
    return sorted(keys)


def check(key, me, known):
    repo, n = key.split('#')
    owner, name = repo.split('/')
    try:
        pr = gh('api', 'graphql', '-f', f'query={Q}', '-F', f'o={owner}', '-F', f'r={name}', '-F', f'n={n}')['data']['repository']['pullRequest']
    except (RuntimeError, TypeError, KeyError) as e:
        print(f'ERROR {key}: {e}', file=sys.stderr)
        return None
    if not pr or pr['state'] != 'OPEN':
        return None
    for r in pr['reviews']['nodes']:
        if (r.get('author') or {}).get('login') != me:
            continue
        notes = sum(bool(NOTE.search(b or '')) for b in [r['body']] + [c['body'] for c in r['comments']['nodes']])
        rid = str(r['databaseId'])
        return {'status': 'EDITED' if rid in known and notes == 0 else 'NEW', 'pr': key, 'review_id': int(rid),
                'commit': r['commit']['oid'], 'head': pr['headRefOid'], 'notes': notes, 'comments': len(r['comments']['nodes'])}
    return None


def main():
    state = os.environ.get('GOUGH_STATE') or os.path.expanduser('~/.local/state/gough')
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--known', default=os.path.expanduser('~/.cache/ornstein/known-ids.txt'))
    ap.add_argument('--seen', default=os.path.join(state, 'seen.json'))
    ap.add_argument('--json')
    a = ap.parse_args()
    try:
        me = gh('api', 'user')['login']
        keys = candidates(a.seen)
    except RuntimeError as e:
        sys.exit(f'scan: {e}')
    known = set(open(a.known).read().split()) if os.path.exists(a.known) else set()
    with ThreadPoolExecutor(8) as ex:
        rows = [r for r in ex.map(lambda k: check(k, me, known), keys) if r]
    rows.sort(key=lambda r: (r['status'] != 'NEW', r['pr']))
    for r in rows:
        print(f"{r['status']} {r['pr']} review={r['review_id']}@{r['commit'][:7]} head={r['head'][:7]} notes={r['notes']} comments={r['comments']}")
    if a.json:
        json.dump(rows, open(a.json, 'w'), indent=1)


if __name__ == '__main__':
    main()
