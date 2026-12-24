#!/usr/bin/env python3
"""undo.py <run dir> [KEY ...]: reverts what apply.py recorded in the run's changes.json, newest first.

Removes the Code Reviewers it added (an update remove: anyone added since stays), walks each status move back the way
it came where the workflow has a transition, and deletes the comment --note added. A move with no way back is named
for you to undo in Jira. Exit 1 when anything could not be reverted.
"""
import json, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import jira
from apply import move, status


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    run = os.path.abspath(os.path.expanduser(sys.argv[1]))
    only = set(sys.argv[2:])
    field = json.load(open(os.path.join(run, 'facts.json')))['field']
    log_path = os.path.join(run, 'changes.json')
    log = json.load(open(log_path)) if os.path.exists(log_path) else []
    left, kept = [], []
    for e in reversed(log):
        if only and e['key'] not in only:
            kept.append(e)
            continue
        key = e['key']
        try:
            if e['kind'] == 'add_reviewers':
                jira.call('PUT', f'/rest/api/3/issue/{key}', {'update': {field: [{'remove': {'accountId': x}} for x in e['added']]}})
                print(f'  {key}: removed the Code Reviewers this run added')
            elif e['kind'] == 'transition':
                now = status(key)
                if now != e['path'][-1]:
                    left.append(f"{key}: now in {now}, not {e['path'][-1]}; left as it is")
                    kept.append(e)
                    continue
                if e.get('comment'):
                    jira.call('DELETE', f"/rest/api/3/issue/{key}/comment/{e.pop('comment')}")
                    print(f'  {key}: deleted the evidence comment')
                back = list(reversed([e['from']] + e['path'][:-1]))
                for step in back:
                    if not move(key, step):
                        raise jira.JiraError(f'no transition back to {step}')
                print(f"  {key}: back in {e['from']}")
        except jira.JiraError as err:
            left.append(f'{key}: {err}')
            kept.append(e)
    json.dump(list(reversed(kept)), open(log_path, 'w'), indent=1)
    for line in left:
        print(f'by hand: {line}')
    sys.exit(1 if left else 0)


if __name__ == '__main__':
    main()
