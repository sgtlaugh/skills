#!/usr/bin/env python3
"""report.py <round dir>: the round's PRs grouped by verdict, with what happened to gough's pending comments.

Reads summary.json (gen.py), verify.json (verify.py: whether the edits landed) and the dumps for each PR's title
and author. Approve splits by whether any comment is left to post. Held PRs need you before anything is submitted.
"""
import json, os, re, sys

GROUPS = (('REQUEST_CHANGES', 'Request changes'), ('COMMENT', 'Comment'), ('APPROVE_WITH', 'Approve with comments'),
          ('APPROVE', 'Approve'), ('HOLD', 'Held for you'))


def title(w, key):
    owner, rest = key.split('/', 1)
    repo, n = rest.split('#')
    try:
        head = open(f'{w}/{owner}_{repo}-{n}.txt').read().split('\n', 3)[2]
        m = re.match(r'### \S+ (.*) by (\S+) head=', head)
        return (m.group(1), m.group(2)) if m else ('', '')
    except OSError:
        return '', ''


def counts(s):
    gough = f"kept {s['kept']} · edited {s['edited']} · deleted {s['deleted']}"
    if s['notes_deleted']:
        gough += f" (+{s['notes_deleted']} gough note{'s' if s['notes_deleted'] > 1 else ''})"
    added = []
    if s['new']:
        added.append(f"{s['new']} new" + (f" ({s['nits']} nit{'s' if s['nits'] > 1 else ''})" if s['nits'] else ''))
    if s['replies']:
        added.append(f"{s['replies']} repl{'ies' if s['replies'] > 1 else 'y'}")
    return gough, ', '.join(added) or '-'


def main():
    w = os.path.abspath(os.path.expanduser(sys.argv[1]))
    summary = json.load(open(f'{w}/summary.json'))
    landed = json.load(open(f'{w}/verify.json')) if os.path.exists(f'{w}/verify.json') else {}
    groups = {g: [] for g, _ in GROUPS}
    for s in summary:
        left = s['kept'] + s['edited'] + s['new'] + s['replies']
        g = s['verdict'] if s['verdict'] in ('REQUEST_CHANGES', 'COMMENT', 'APPROVE') else 'HOLD'
        groups['APPROVE_WITH' if g == 'APPROVE' and left else g].append(s)
    print(f'## ornstein - {os.path.basename(w)}: {len(summary)} PRs\n')
    for g, label in GROUPS:
        if not groups[g]:
            continue
        print(f'### {label} ({len(groups[g])})\n')
        print("| PR | Gough's comments | Added | Applied | Why |")
        print('|---|---|---|---|---|')
        for s in groups[g]:
            t, author = title(w, s['pr'])
            repo, n = s['pr'].split('#')
            gough, added = counts(s)
            note = ' (review rebuilt at head)' if s.get('rebuilt') else ''
            who = f' {t} by {author}' if t and author else ''
            applied = landed.get(s['pr'], 'not run')
            applied = 'yes' if applied == 'ok' else applied if applied == 'not run' else f'FAILED: {applied}'
            print(f"| [{s['pr']}](https://github.com/{repo}/pull/{n}){who} | {gough}{note} | {added} | {applied} | {s['reason']} |")
        print()
    tot = {k: sum(s[k] for s in summary) for k in ('kept', 'edited', 'deleted', 'notes_deleted', 'new', 'nits', 'replies')}
    many = lambda n, one, more: f'{n} {one if n == 1 else more}'
    print(f"**Gough's comments:** {tot['kept']} kept, {tot['edited']} edited, {tot['deleted']} deleted, plus {many(tot['notes_deleted'], 'gough note', 'gough notes')} removed. "
          f"**Added:** {tot['new']} new ({many(tot['nits'], 'nit', 'nits')}), {many(tot['replies'], 'reply', 'replies')}.")


if __name__ == '__main__':
    main()
