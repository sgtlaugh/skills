#!/usr/bin/env python3
"""report.py <run dir>: what oswald plans (before --apply) or did (after), grouped for reading at a glance.

Before apply.py runs it reads plan.json alone; after, results.json says what each write did. Sections with nothing
in them are left out; a Done move's evidence follows its table as bullets, with whether its --note comment passed the voice
gate; the run dir and the undo command close it.
"""
import json, os, sys


def table(head, rows):
    if not rows:
        return []
    out = ['| ' + ' | '.join(head) + ' |', '|' + '---|' * len(head)]
    return out + ['| ' + ' | '.join(str(c).replace('|', '\\|').replace('\n', ' ') for c in r) + ' |' for r in rows] + ['']


def main():
    run = os.path.abspath(os.path.expanduser(sys.argv[1]))
    facts = json.load(open(os.path.join(run, 'facts.json')))
    plan = json.load(open(os.path.join(run, 'plan.json')))
    res_path = os.path.join(run, 'results.json')
    results = {(r['key'], r['kind']): r for r in json.load(open(res_path))} if os.path.exists(res_path) else None
    tickets = {t['key']: t for t in facts['tickets']}
    s = facts['statuses']
    link = lambda key: f'{key} {tickets.get(key, {}).get("summary", "")}'.strip()

    def state(a):
        if results is None:
            return 'planned'
        r = results.get((a['key'], a['kind']))
        return {'applied': 'done', 'already': 'already so', 'moved': 'skipped: ' + (r or {}).get('detail', ''),
                'failed': 'FAILED: ' + (r or {}).get('detail', '')}.get((r or {}).get('result'), 'not run')

    mine_n = sum(1 for t in facts['tickets'] if t['assignee'] and t['assignee']['account_id'] == facts['me']['account_id'])
    print(f"## oswald - {facts['sprint']['name']}: {mine_n} of your tickets, {len(facts['tickets']) - mine_n} of your teammates'")
    print('Planned only: run again with --apply to make these writes.\n' if results is None else '')
    moves = [a for a in plan['actions'] if a['kind'] == 'transition']
    done = [a for a in moves if a['to'] == s['done']]
    review = [a for a in moves if a['to'] != s['done']]
    if plan.get('off_vpn'):
        print(f"**Off VPN:** {len(plan['off_vpn'])} tickets could not be checked for a deploy ({', '.join(plan['off_vpn'])}); "
              'connect and run /oswald again for them.\n')
    reviewers = [a for a in plan['actions'] if a['kind'] == 'add_reviewers']
    sections = [
        (f'Moved to Done ({len(done)})', ['Ticket', 'From', 'Why', 'Result'], [[link(a['key']), a['from'], a['why'], state(a)] for a in done]),
        (f"Moved to {s['product_review']} ({len(review)})", ['Ticket', 'Not Done because', 'Result'],
         [[link(a['key']), a['why'], state(a)] for a in review]),
        (f"Not finished, yours ({len(plan.get('not_met', []))})", ['Ticket', 'What fails'], [[link(n['key']), n['why']] for n in plan.get('not_met', [])]),
        (f'Code Reviewers added ({len(reviewers)})', ['Ticket', 'Added', 'Why', 'Result'],
         [[link(a['key']), ', '.join(a['names']) + (' (you, on a teammate\'s ticket)' if a.get('peer') else ''), a['why'], state(a)] for a in reviewers]),
        (f"For a product owner ({len(plan['po'])})", ['Ticket', 'What is missing'], [[link(p['key']), p['why']] for p in plan['po']]),
        (f"Unverified ({len(plan.get('unverified', []))})", ['Ticket', 'Why'], [[link(u['key']), u['why']] for u in plan.get('unverified', [])]),
        (f"Waiting for deploy ({len(plan['waiting_deploy'])})", ['Ticket', 'Why'], [[link(w['key']), w['why']] for w in plan['waiting_deploy']]),
        (f"Needs you ({len(plan['needs_you'])})", ['Ticket', 'PR', 'Why', 'Run'],
         [[n['key'], n['pr'], n['why'], f"`{n['command']}`"] for n in plan['needs_you']]),
    ]
    for title, head, rows in sections:
        if not rows:
            continue
        print(f'### {title}\n')
        print('\n'.join(table(head, rows)))
        if title.startswith('Moved to Done'):
            for a in done:
                print(f"**{a['key']}** evidence:\n" + '\n'.join(f'- {e}' for e in a.get('evidence') or ['none given']))
                r = (results or {}).get((a['key'], 'note'))
                g = a.get('note_gate', 'missing')
                if r:
                    print({'posted': '- Comment: posted'}.get(r['result'], f"- Comment: {r['result']}, {r['detail']}") + '\n')
                elif results is not None:
                    print('- Comment: none posted this run\n')
                else:
                    print({'clean': '- Comment for --note: voice gate clean', 'missing': '- Comment for --note: none written, so none is posted'}.get(
                        g, f'- Comment for --note: not posted, the voice gate found {g}') + '\n')
        if title.startswith('Needs you') and len(plan['needs_you']) > 1:
            print('All at once: `/firelink ' + ' '.join(n['pr'] for n in plan['needs_you']) + '`\n')
    people = [f'New pairs ({"saved" if results is not None else "saved on --apply"}): ' + ', '.join(plan['new_people'])] if plan['new_people'] else []
    if plan['unpaired_reviewers']:
        people.append('Reviewers with no Jira pair (add them to jira.people in work.json): ' + ', '.join(plan['unpaired_reviewers']))
    if facts.get('unreadable'):
        people.append('PRs it could not read (left out): ' + '; '.join(facts['unreadable']))
    if plan['unpaired_teammates']:
        people.append('Teammates with no GitHub login yet: ' + ', '.join(plan['unpaired_teammates']))
    if plan.get('no_source'):
        people.append('Repos with no deploy source in the services catalog (add a Deploys workflow row, a Sentry project or a log service): '
                      + ', '.join(plan['no_source']))
    if people:
        print('### People and setup\n')
        print('\n'.join(f'- {p}' for p in people) + '\n')
    if not any(plan.get(k) for k in ('actions', 'not_met', 'po', 'unverified', 'needs_you', 'waiting_deploy')):
        print('Nothing to change: every ticket is where its PRs and reviews say it should be.\n')
    print(f'Run: `{run}`' + ('' if results is None else f' - undo: `python3 ~/.claude/skills/oswald/undo.py {run}`'))


if __name__ == '__main__':
    main()
