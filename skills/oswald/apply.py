#!/usr/bin/env python3
"""apply.py <run dir> --apply [--note]: makes plan.json's Jira writes and records each in changes.json for undo.py.

--apply must be given here too: without it apply.py writes nothing, so a plan-only run cannot write by a slip.

Each write reads the ticket again first and skips what is already true or what moved since the plan (status no longer
the plan's from), so a rerun changes nothing new. Code Reviewers grow through an update add, never a fields PUT, so
nobody already listed is dropped. A move to Done follows the workflow: the direct transition when there is one, else
through Product Review. --note posts each Done move's note as a comment, only when plan.py found it voice-gate clean.
The new GitHub-to-Jira pairs gather learned are saved to the state dir's people.json.
"""
import json, os, subprocess, sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import jira

STATE = os.path.expanduser(os.environ.get('OSWALD_STATE') or '~/.local/state/oswald')
MD2ADF = os.path.join(HERE, '..', 'jira', 'md2adf.py')


def now():
    return datetime.now(timezone.utc).isoformat(timespec='seconds')


def reviewers(key, field):
    return [u['accountId'] for u in (jira.get(f'/rest/api/3/issue/{key}', fields=field)['fields'].get(field) or [])]


def status(key):
    return jira.get(f'/rest/api/3/issue/{key}', fields='status')['fields']['status']['name']


def move(key, to):
    """Transitions the ticket to the status named `to`; False when no transition leads there from where it is."""
    for t in jira.get(f'/rest/api/3/issue/{key}/transitions').get('transitions', []):
        if (t.get('to') or {}).get('name') == to:
            jira.call('POST', f'/rest/api/3/issue/{key}/transitions', {'transition': {'id': t['id']}})
            return True
    return False


def note(key, md, base):
    adf = subprocess.run(['python3', MD2ADF, '--base-url', base], input=md, capture_output=True, text=True, check=True).stdout
    return jira.call('POST', f'/rest/api/3/issue/{key}/comment', {'body': json.loads(adf)})['id']


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    run = os.path.abspath(os.path.expanduser(sys.argv[1]))
    if '--apply' not in sys.argv[2:]:
        sys.exit('apply: give --apply to make the Jira writes; nothing written')
    with_note = '--note' in sys.argv[2:]
    facts = json.load(open(os.path.join(run, 'facts.json')))
    plan = json.load(open(os.path.join(run, 'plan.json')))
    field, statuses = facts['field'], facts['statuses']
    log_path = os.path.join(run, 'changes.json')
    log = json.load(open(log_path)) if os.path.exists(log_path) else []
    base = jira._creds()[0]
    failed, results = 0, []
    for a in plan['actions']:
        key = a['key']
        done = lambda result, detail: results.append({'key': key, 'kind': a['kind'], 'result': result, 'detail': detail})
        try:
            if a['kind'] == 'add_reviewers':
                before = reviewers(key, field)
                todo = [x for x in a['account_ids'] if x not in before]
                if not todo:
                    print(f'  {key}: Code Reviewers already hold {", ".join(a["names"])}')
                    done('already', 'already in Code Reviewers')
                    continue
                jira.call('PUT', f'/rest/api/3/issue/{key}', {'update': {field: [{'add': {'accountId': x}} for x in todo]}})
                log.append({'key': key, 'kind': 'add_reviewers', 'added': todo, 'at': now()})
                print(f'  {key}: added {", ".join(n for x, n in zip(a["account_ids"], a["names"]) if x in todo)} to Code Reviewers')
                done('applied', ', '.join(n for x, n in zip(a['account_ids'], a['names']) if x in todo))
            elif a['kind'] == 'transition':
                was = status(key)
                if was == a['to']:
                    print(f'  {key}: already in {a["to"]}')
                    done('already', f'already in {a["to"]}')
                    continue
                if was != a['from']:
                    print(f'  {key}: skipped, it moved to {was} since the plan')
                    done('moved', f'moved to {was} since the plan')
                    continue
                path = [a['to']] if move(key, a['to']) else []
                if not path and a['to'] == statuses['done'] and move(key, statuses['product_review']):
                    path = [statuses['product_review']] + ([a['to']] if move(key, a['to']) else [])
                if not path:
                    failed += 1
                    print(f'  {key}: FAILED, no transition from {was} to {a["to"]}')
                    done('failed', f'no transition from {was} to {a["to"]}')
                    continue
                entry = {'key': key, 'kind': 'transition', 'from': was, 'path': path, 'at': now()}
                if path[-1] != a['to']:
                    failed += 1
                    print(f'  {key}: moved to {path[-1]} only, no transition from there to {a["to"]}')
                    done('failed', f'moved to {path[-1]} only, no transition from there to {a["to"]}')
                else:
                    print(f'  {key}: {was} -> {" -> ".join(path)}')
                    done('applied', ' -> '.join([was] + path))
                # The move is on record before the comment is tried, so a failed comment never hides it from undo
                log.append(entry)
                json.dump(log, open(log_path, 'w'), indent=1)
                commented = lambda result, detail: results.append({'key': key, 'kind': 'note', 'result': result, 'detail': detail})
                if with_note and path[-1] == statuses['done'] and a.get('note_gate') != 'clean':
                    why = 'the note is missing' if a.get('note_gate') == 'missing' else 'the note failed the voice gate'
                    print(f'  {key}: no evidence comment, {why}')
                    commented('skipped', why)
                elif with_note and path[-1] == statuses['done']:
                    try:
                        entry['comment'] = note(key, a['note'], base)
                        print(f'  {key}: noted the evidence in a comment')
                        commented('posted', '')
                    except (jira.JiraError, subprocess.CalledProcessError, ValueError) as e:
                        failed += 1
                        print(f'  {key}: moved, but the evidence comment FAILED, {e}')
                        commented('failed', str(e)[:200])
        except (jira.JiraError, subprocess.CalledProcessError, KeyError, ValueError) as e:
            failed += 1
            print(f'  {key}: FAILED, {e}')
            done('failed', str(e)[:200])
        json.dump(log, open(log_path, 'w'), indent=1)
        json.dump(results, open(os.path.join(run, 'results.json'), 'w'), indent=1)
    json.dump(results, open(os.path.join(run, 'results.json'), 'w'), indent=1)
    new = {login: {'account_id': v['account_id'], 'name': v['name']} for login, v in facts['people'].items() if v.get('new')}
    if new:
        os.makedirs(STATE, exist_ok=True)
        path = os.path.join(STATE, 'people.json')
        saved = json.load(open(path)) if os.path.exists(path) else {}
        saved.update(new)
        json.dump(saved, open(path, 'w'), indent=1)
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
