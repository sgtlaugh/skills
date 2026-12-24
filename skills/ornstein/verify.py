#!/usr/bin/env python3
"""verify.py <round dir> [--known <file>]: after the fix script ran, check every pending review the round touched.

A review passes when it sits on the PR's head, holds no gough note and no em dash, its body is the round's stamp
(after gough's marker, if any) and nothing else, every comment carries the stamp, and it holds as many comments as the plan left (a reply the fix
script skipped, or a run cut short, shows here). Writes verify.json beside the plan for the report.
Each passing review id goes into --known at once: a gough re-review made after this point must scan as NEW.
Exit 1 when any review fails, with the reasons.
"""
import argparse, json, os, re, subprocess, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from notes import NOTE
Q = '''query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){headRefOid
  reviews(states:PENDING,first:5){nodes{databaseId author{login} commit{oid} body comments(first:100){nodes{databaseId body}}}}}}}'''


def gh(*args):
    return json.loads(subprocess.run(['gh', *args], capture_output=True, text=True, check=True).stdout)


def check(key, me, expected, stamp):
    (owner, name), n = key.split('#')[0].split('/'), key.split('#')[1]
    pr = gh('api', 'graphql', '-f', f'query={Q}', '-F', f'o={owner}', '-F', f'r={name}', '-F', f'n={n}')['data']['repository']['pullRequest']
    mine = [r for r in pr['reviews']['nodes'] if (r.get('author') or {}).get('login') == me]
    if not mine:
        return None, ['no pending review of yours']
    r, bad = mine[0], []
    if r['commit']['oid'] != pr['headRefOid']:
        bad.append(f"on {r['commit']['oid'][:7]}, head is {pr['headRefOid'][:7]}")
    bodies = [('body', r['body'] or '')] + [(str(c['databaseId']), c['body'] or '') for c in r['comments']['nodes']]
    bad += [f'gough note left in {where}' for where, b in bodies if NOTE.search(b)]
    bad += [f'em dash in {where}' for where, b in bodies if '\u2014' in b]
    bad += [f'comment {where} has no ornstein stamp' for where, b in bodies[1:] if stamp not in b]
    body = (r['body'] or '').strip()
    if stamp not in body:
        bad.append('no ornstein stamp in the review body: the fix script did not reach it')
    elif body.replace(stamp, '').strip() not in ('', f"<!-- gough:{pr['headRefOid']} -->"):
        bad.append('review body holds more than the markers')
    if expected is not None and len(r['comments']['nodes']) != expected:
        bad.append(f"{len(r['comments']['nodes'])} pending comments, the plan left {expected} (a skipped reply or a cut-short fix script)")
    return r['databaseId'], bad


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('round')
    ap.add_argument('--known', default=os.path.expanduser('~/.cache/ornstein/known-ids.txt'))
    a = ap.parse_args()
    w = os.path.expanduser(a.round)
    plan = json.load(open(os.path.join(w, 'plan.json')))
    left = {}
    if os.path.exists(os.path.join(w, 'summary.json')):
        left = {s['pr']: s['kept'] + s['edited'] + s['new'] + s['replies'] for s in json.load(open(os.path.join(w, 'summary.json')))}
    me = gh('api', 'user')['login']
    stamp = f'<!-- ornstein:{os.path.basename(os.path.abspath(w))} -->'
    failed, results = 0, {}
    os.makedirs(os.path.dirname(a.known), exist_ok=True)
    for p in plan['prs']:
        if p.get('discard'):
            continue
        rid, bad = check(p['pr'], me, left.get(p['pr']), stamp)
        results[p['pr']] = '; '.join(bad) if bad else 'ok'
        if bad:
            failed += 1
            print(f"FAIL {p['pr']}: {'; '.join(bad)}")
            continue
        with open(a.known, 'a') as fh:
            fh.write(f'{rid}\n')
        print(f"ok   {p['pr']} review {rid}")
    json.dump(results, open(os.path.join(w, 'verify.json'), 'w'), indent=1)
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
