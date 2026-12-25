#!/usr/bin/env python3
"""plan.py <run dir> [--candidates]: oswald's rules over facts.json, deploy.json and done-check.json into plan.json.

--candidates prints the keys the Done check agents read: your tickets in Code Review or Product Review with at least one
PR merged and none open, whose merged PRs deploy.py found in production. Otherwise it writes plan.json:
  R1 your ticket: teammates who reviewed any of its PRs join Code Reviewers (bots, Copilot and the PR's author never)
  R2 your ticket in Code Review, at least one PR merged and none open: Done when the Done check said done, no move when
     it found a criterion failing (not_met: still your work), else Product Review with why it is not Done
  R3 your ticket in Product Review: Done when the Done check said done, else listed by why: not finished (not_met),
     waiting for deploy (not_deployed), unverified (no deploy source answered) or for its product owner (po)
  R4 a teammate's ticket where you reviewed a PR: you join its Code Reviewers
  needs_you: your open PRs with changes requested, failing checks or a conflict, each with its /siegmeyer command
A ticket appears once: one moved to Product Review carries its why there, not again in a list below.
deploy.json: {"off_vpn": [KEY], "no_source": [repo], "tickets": {"KEY": {"state": "deployed" | "not_deployed" | "unverified", "why": "..."}}}
done-check.json: {"KEY": {"verdict": "done" | "po" | "not_met", "why": "...", "evidence": ["..."], "note": "<Markdown>"}}
A done verdict's note is the comment --note posts; the humanize voice gate checks it here, and only a clean one is posted.
"""
import json, os, re, subprocess, sys

VOICE_GATE = os.path.join(os.path.dirname(os.path.realpath(__file__)), '..', 'humanize', 'voice-gate.sh')

OUT_OF_DONE = {'po': ('po', 'for a product owner'), 'not_deployed': ('waiting_deploy', 'waiting for deploy'),
               'unverified': ('unverified', 'unverified')}


def candidates(f):
    s = f['statuses']
    out = []
    for t in mine(f):
        merged = [p for p in t['prs'] if p['state'] == 'merged']
        opened = [p for p in t['prs'] if p['state'] == 'open']
        if t['status'] in (s['code_review'], s['product_review']) and merged and not opened:
            out.append(t['key'])
    return out


def verdict_of(key, checks, deploys):
    """(verdict, why, evidence): deploy.py's answer unless it found the ticket deployed, then the Done check's."""
    d = deploys.get('tickets', {}).get(key) or {'state': 'unverified', 'why': 'deploy.py did not run'}
    if d['state'] != 'deployed':
        return d['state'], d['why'], []
    c = checks.get(key) or {'verdict': 'po', 'why': 'the Done check did not run'}
    verdict = c.get('verdict') if c.get('verdict') in ('done', 'not_met') else 'po'
    return verdict, c.get('why', ''), c.get('evidence', [])


def gate(note):
    """'clean', 'missing', or the voice gate's violations joined by '; '."""
    if not (note or '').strip():
        return 'missing'
    # The gate accepts GitHub's owner/repo#N autolink, which Jira renders as plain text
    if re.search(r'(?<![\w/])[\w.-]+/[\w.-]+#\d+\b', re.sub(r'\[[^\]]*\]\([^)]*\)', '', note)):
        return 'PR shorthand owner/repo#N is not a link in Jira - link the full PR URL'
    out = subprocess.run(['bash', VOICE_GATE], input=note, capture_output=True, text=True)
    if out.returncode == 0:
        return 'clean'
    return '; '.join(l.removeprefix('comment: ') for l in out.stdout.splitlines() if l.strip()) or out.stderr.strip() or f'exit {out.returncode}'


def mine(f):
    return [t for t in f['tickets'] if t['assignee'] and t['assignee']['account_id'] == f['me']['account_id']]


def build(f, checks, deploys):
    s, me, by_login = f['statuses'], f['me'], f['people']
    plan = {'actions': [], 'not_met': [], 'po': [], 'needs_you': [], 'waiting_deploy': [], 'unverified': [],
            'unpaired_reviewers': [], 'new_people': sorted(f"{login} = {v['name']}" for login, v in by_login.items() if v.get('new')),
            'unpaired_teammates': f.get('unpaired', []), 'off_vpn': deploys.get('off_vpn', []), 'no_source': deploys.get('no_source', [])}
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
        verdict, why, evidence = verdict_of(t['key'], checks, deploys)
        if verdict == 'done':
            note = (checks.get(t['key']) or {}).get('note', '')
            plan['actions'].append({'key': t['key'], 'kind': 'transition', 'from': t['status'], 'to': s['done'], 'why': why, 'evidence': evidence,
                                    'note': note, 'note_gate': gate(note)})
        elif verdict == 'not_met':
            plan['not_met'].append({'key': t['key'], 'why': why})
        elif t['status'] == s['code_review']:
            plan['actions'].append({'key': t['key'], 'kind': 'transition', 'from': t['status'], 'to': s['product_review'],
                                    'why': f'{OUT_OF_DONE[verdict][1]}: {why}'})
        else:
            plan[OUT_OF_DONE[verdict][0]].append({'key': t['key'], 'why': why})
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
    deploy_path = os.path.join(run, 'deploy.json')
    if not os.path.exists(deploy_path):
        sys.exit('plan: run deploy.py first')
    deploys = json.load(open(deploy_path))
    if '--candidates' in sys.argv[2:]:
        print('\n'.join(k for k in candidates(f) if deploys['tickets'].get(k, {}).get('state') == 'deployed'))
        return
    checks_path = os.path.join(run, 'done-check.json')
    checks = json.load(open(checks_path)) if os.path.exists(checks_path) else {}
    plan = build(f, checks, deploys)
    json.dump(plan, open(os.path.join(run, 'plan.json'), 'w'), indent=1)
    print(f"{len(plan['actions'])} writes planned, {len(plan['not_met'])} not finished, {len(plan['po'])} for a product owner, "
          f"{len(plan['unverified'])} unverified, {len(plan['needs_you'])} PRs need you")


if __name__ == '__main__':
    main()
