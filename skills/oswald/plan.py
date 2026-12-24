#!/usr/bin/env python3
"""plan.py <run dir> [--candidates]: oswald's rules over facts.json (and done-check.json) into plan.json.

--candidates prints the keys that need the Done check first: your tickets in Code Review or Product Review with at
least one PR merged and none open. Otherwise it writes plan.json:
  R1 your ticket: teammates who reviewed any of its PRs join Code Reviewers (bots, Copilot and the PR's author never)
  R2 your ticket in Code Review, at least one PR merged and none open: Done when the Done check said done, else
     Product Review
  R3 your ticket in Product Review: Done when the Done check said done, waiting for deploy when it found the merge not
     deployed (a product owner cannot fix that), else flagged for its product owner
  R4 a teammate's ticket where you reviewed a PR: you join its Code Reviewers
  needs_you: your open PRs with changes requested, failing checks or a conflict, each with its /siegmeyer command
  waiting_deploy: a candidate whose merged commits the Done check found not deployed yet
done-check.json: {"KEY": {"verdict": "done" | "po" | "not_deployed", "why": "...", "evidence": ["..."]}}
"""
import json, os, sys


def candidates(f):
    s = f['statuses']
    out = []
    for t in mine(f):
        merged = [p for p in t['prs'] if p['state'] == 'merged']
        opened = [p for p in t['prs'] if p['state'] == 'open']
        if t['status'] in (s['code_review'], s['product_review']) and merged and not opened:
            out.append(t['key'])
    return out


def mine(f):
    return [t for t in f['tickets'] if t['assignee'] and t['assignee']['account_id'] == f['me']['account_id']]


def build(f, checks):
    s, me, by_login = f['statuses'], f['me'], f['people']
    plan = {'actions': [], 'po': [], 'needs_you': [], 'waiting_deploy': [], 'unpaired_reviewers': [],
            'new_people': sorted(f"{login} = {v['name']}" for login, v in by_login.items() if v.get('new')),
            'unpaired_teammates': f.get('unpaired', [])}
    cands = set(candidates(f))
    for t in mine(f):
        reviewers = sorted({r for p in t['prs'] for r in p['reviewers'] if r != me['login']})
        add, names, missing = [], [], []
        for login in reviewers:
            v = by_login.get(login)
            if not v:
                missing.append(login)
            elif v['account_id'] not in t['code_reviewers'] and v['account_id'] not in add:
                add.append(v['account_id'])
                names.append(v['name'])
        if add:
            added = {login for login in reviewers if by_login.get(login, {}).get('account_id') in add}
            urls = sorted({p['url'] for p in t['prs'] if added & set(p['reviewers'])})
            plan['actions'].append({'key': t['key'], 'kind': 'add_reviewers', 'account_ids': add, 'names': names,
                                    'why': 'reviewed ' + ', '.join(urls)})
        plan['unpaired_reviewers'] += [f"{t['key']}: {login}" for login in missing]
        for p in t['prs']:
            if p['state'] != 'open':
                continue
            why = [w for w, hit in (('changes requested', p.get('decision') == 'CHANGES_REQUESTED'), ('failing checks', p.get('ci') == 'FAILURE'),
                                    ('a merge conflict', p.get('mergeable') == 'CONFLICTING')) if hit]
            if why:
                # One row a PR: a PR shared by several tickets is one thing to fix
                row = next((r for r in plan['needs_you'] if r['pr'] == p['url']), None)
                if row:
                    row['key'] += f", {t['key']}"
                else:
                    plan['needs_you'].append({'key': t['key'], 'pr': p['url'], 'why': ', '.join(why), 'command': f"/siegmeyer {p['url']}"})
        if t['key'] not in cands:
            continue
        c = checks.get(t['key']) or {}
        verdict = c.get('verdict')
        if verdict == 'done':
            plan['actions'].append({'key': t['key'], 'kind': 'transition', 'from': t['status'], 'to': s['done'],
                                    'why': c.get('why', ''), 'evidence': c.get('evidence', [])})
            continue
        if t['status'] == s['code_review']:
            plan['actions'].append({'key': t['key'], 'kind': 'transition', 'from': t['status'], 'to': s['product_review'],
                                    'why': 'every PR is merged: ' + ', '.join(p['url'] for p in t['prs'] if p['state'] == 'merged')})
        if verdict == 'not_deployed':
            plan['waiting_deploy'].append({'key': t['key'], 'why': c.get('why', 'merged, not deployed yet')})
        else:
            plan['po'].append({'key': t['key'], 'summary': t['summary'], 'why': c.get('why') or 'the Done check did not run'})
    for t in f['tickets']:
        if (t['assignee'] or {}).get('account_id') == me['account_id'] or me['account_id'] in t['code_reviewers']:
            continue
        mine_reviewed = [p['url'] for p in t['prs'] if me['login'] in p['reviewers']]
        if mine_reviewed:
            plan['actions'].append({'key': t['key'], 'kind': 'add_reviewers', 'account_ids': [me['account_id']], 'names': [me['name']],
                                    'why': 'you reviewed ' + ', '.join(mine_reviewed), 'peer': True})
    return plan


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    run = os.path.abspath(os.path.expanduser(sys.argv[1]))
    f = json.load(open(os.path.join(run, 'facts.json')))
    if '--candidates' in sys.argv[2:]:
        print('\n'.join(candidates(f)))
        return
    checks_path = os.path.join(run, 'done-check.json')
    checks = json.load(open(checks_path)) if os.path.exists(checks_path) else {}
    plan = build(f, checks)
    json.dump(plan, open(os.path.join(run, 'plan.json'), 'w'), indent=1)
    print(f"{len(plan['actions'])} writes planned, {len(plan['po'])} for a product owner, {len(plan['needs_you'])} PRs need you")


if __name__ == '__main__':
    main()
