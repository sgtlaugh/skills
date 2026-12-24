#!/usr/bin/env python3
"""gather.py <run dir>: writes facts.json - your active sprint, its tickets and each ticket's PRs, reviews and health.

You come from Jira's /myself, the sprint from the board in work.json's jira.board (exactly one active sprint), your
teammates from the sprint's assignees. A ticket's PRs are the ones Jira's development panel links plus a GitHub search
for the key in the org (the panel misses some), kept when the key stands in the PR's title or branch. GitHub logins map
to Jira people through work.json's jira.people overrides, the pairs already learned in the state dir's people.json, and
new pairs learned from the sprint: a teammate's login is whoever (bots aside) authored most of the PRs on their own
tickets, a tie or a login already held leaving them unpaired. A new pair is marked new and saved only when apply.py
runs. A PR it cannot read is listed as unreadable. The org is the catalog's GitHub org row, else work.json's org. Reads
only.
"""
import json, os, re, subprocess, sys, time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import jira

STATE = os.path.expanduser(os.environ.get('OSWALD_STATE') or '~/.local/state/oswald')
CATALOG = os.path.expanduser(os.environ.get('OSWALD_CATALOG') or '~/.config/claude-skills/services.md')


def gh(*args):
    # GitHub's search allows about 30 calls a minute: a rate-limit answer waits and tries again, 4 tries in all
    for attempt in range(4):
        out = subprocess.run(['gh', *args], capture_output=True, text=True)
        if out.returncode == 0:
            return json.loads(out.stdout or 'null')
        if 'rate limit' not in out.stderr.lower() or attempt == 3:
            raise RuntimeError(f'gh {" ".join(args[:3])}: {out.stderr.strip()[:200]}')
        time.sleep(float(os.environ.get('OSWALD_RETRY_SECONDS', '60')) * (attempt + 1))


def bot(user):
    login = (user or {}).get('login') or ''
    return not login or (user or {}).get('type') == 'Bot' or login.endswith('[bot]') or login == 'Copilot'


def org():
    try:
        m = re.search(r'^\|\s*GitHub org\s*\|\s*`?([\w.-]+)`?\s*\|', open(CATALOG).read(), re.M)
        if m:
            return m.group(1)
    except OSError:
        pass
    try:
        return json.load(open(jira.WORK)).get('org')
    except (OSError, ValueError):
        return None


def sprint_issues(board, field):
    sprints = (jira.get(f'/rest/agile/1.0/board/{board}/sprint', state='active') or {}).get('values') or []
    if len(sprints) != 1:
        raise jira.JiraError(f'board {board} has {len(sprints)} active sprints, oswald needs exactly one')
    issues, start = [], 0
    while True:
        page = jira.get(f"/rest/agile/1.0/sprint/{sprints[0]['id']}/issue", startAt=start, maxResults=100,
                        fields=f'summary,status,assignee,issuetype,labels,{field}')
        issues += page.get('issues') or []
        start += len(page.get('issues') or [])
        if not page.get('issues') or start >= page.get('total', 0):
            return sprints[0], issues


def linked_prs(issue_id):
    """PR URLs Jira's development panel links to the ticket; empty when the integration knows none or the call fails."""
    try:
        summary = jira.get('/rest/dev-status/latest/issue/summary', issueId=issue_id)
        apps = list((summary.get('summary', {}).get('pullrequest', {}).get('byInstanceType') or {}).keys())
        urls = []
        for app in apps:
            detail = jira.get('/rest/dev-status/latest/issue/detail', issueId=issue_id, applicationType=app, dataType='pullrequest')
            urls += [p['url'] for d in detail.get('detail', []) for p in d.get('pullRequests', [])]
        return urls
    except (jira.JiraError, AttributeError, KeyError, TypeError):
        return []


def mentions(key, pr):
    """Whether the key stands in the PR's title or branch as itself, so OWL-1 never matches OWL-12."""
    own = re.compile(rf'(?<![A-Z0-9]){re.escape(key)}(?!\d)', re.I)
    return bool(own.search(pr['title']) or own.search(pr['branch']))


def pr_facts(url):
    try:
        return read_pr(url)
    except (RuntimeError, ValueError, KeyError, AttributeError, TypeError) as e:
        # A PR in a repo you cannot read (the panel links it) is named, never a reason to stop the whole sweep
        return {'url': url, 'unreadable': str(e)[:160]}


def read_pr(url):
    m = re.match(r'https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)', url)
    if not m:
        return None
    repo, n = m.groups()
    p = gh('api', f'repos/{repo}/pulls/{n}')
    if not isinstance(p, dict) or 'html_url' not in p:
        raise RuntimeError('GitHub gave no pull request for it')
    reviews = gh('api', '--paginate', f'repos/{repo}/pulls/{n}/reviews?per_page=100')
    state = 'merged' if p.get('merged') else p.get('state')
    f = {'url': p['html_url'], 'repo': repo, 'number': int(n), 'state': state, 'draft': bool(p.get('draft')), 'author_bot': bot(p.get('user')),
         'title': p.get('title') or '', 'branch': (p.get('head') or {}).get('ref') or '',
         'author': (p.get('user') or {}).get('login'), 'merge_sha': p.get('merge_commit_sha') if state == 'merged' else None,
         'merged_at': p.get('merged_at'),
         'reviewers': sorted({r['user']['login'] for r in reviews if not bot(r.get('user')) and r.get('state') != 'PENDING'
                              and r['user']['login'] != (p.get('user') or {}).get('login')})}
    if state == 'open':
        v = gh('pr', 'view', f['url'], '--json', 'reviewDecision,mergeable,statusCheckRollup')
        v = v if isinstance(v, dict) else {}
        checks = [c.get('conclusion') or c.get('state') for c in v.get('statusCheckRollup') or []]
        f.update(decision=v.get('reviewDecision') or '', mergeable=v.get('mergeable') or '',
                 ci='FAILURE' if any(c in ('FAILURE', 'ERROR', 'TIMED_OUT', 'CANCELLED') for c in checks) else
                 ('PENDING' if any(c in ('PENDING', 'IN_PROGRESS', 'QUEUED', 'EXPECTED') for c in checks) else 'SUCCESS'))
    return f


def search(keys, owner):
    """PR URLs that mention any of the keys, six keys a search: GitHub allows five ORs in one query."""
    urls = set()
    for i in range(0, len(keys), 6):
        q = ' OR '.join(f'"{k}"' for k in keys[i:i + 6])
        urls |= {p['url'] for p in gh('search', 'prs', q, '--owner', owner, '--limit', '200', '--json', 'url')}
    return urls


def people(tickets, me, overrides):
    """{login: {account_id, name, new}} for everyone it can pair, and the logins and teammates it could not."""
    pairs = {}
    path = os.path.join(STATE, 'people.json')
    try:
        for login, v in json.load(open(path)).items():
            pairs[login] = {**v, 'new': False}
    except (OSError, ValueError):
        pass
    names = {t['assignee']['account_id']: t['assignee']['name'] for t in tickets if t['assignee']}
    for login, aid in overrides.items():
        pairs[login] = {'account_id': aid, 'name': names.get(aid, login), 'new': False}
    pairs[me['login']] = {'account_id': me['account_id'], 'name': me['name'], 'new': False}
    known = {v['account_id'] for v in pairs.values()}
    claimed = Counter()
    guesses = {}
    for aid, name in names.items():
        if aid in known:
            continue
        logins = Counter(p['author'] for t in tickets if t['assignee'] and t['assignee']['account_id'] == aid
                         for p in t['prs'] if p['author'] and not p.get('author_bot'))
        top = logins.most_common(2)
        if top and (len(top) == 1 or top[0][1] > top[1][1]) and top[0][0] not in pairs:
            guesses[aid] = top[0][0]
            claimed[top[0][0]] += 1
    for aid, login in guesses.items():
        if claimed[login] == 1:
            pairs[login] = {'account_id': aid, 'name': names[aid], 'new': True}
    mapped = {v['account_id'] for v in pairs.values()}
    unpaired = sorted(names[a] for a in names if a not in mapped)
    return pairs, unpaired


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    run = os.path.abspath(os.path.expanduser(sys.argv[1]))
    os.makedirs(run, exist_ok=True)
    cfg = jira.work()
    if not cfg['board']:
        sys.exit('gather: set jira.board (your sprint board id) in work.json')
    try:
        mine = jira.get('/rest/api/3/myself')
        me = {'account_id': mine['accountId'], 'name': mine.get('displayName', ''), 'login': gh('api', 'user')['login']}
        fields = jira.get('/rest/api/3/field')
        field = next((f['id'] for f in fields if f.get('name') == cfg['code_reviewers_field']), None)
        if not field:
            sys.exit(f"gather: no Jira field named {cfg['code_reviewers_field']!r}")
        sprint, issues = sprint_issues(cfg['board'], field)
        owner = org()
        with ThreadPoolExecutor(6) as ex:
            linked = dict(zip((i['key'] for i in issues), ex.map(lambda i: set(linked_prs(i['id'])), issues)))
        found = search([i['key'] for i in issues], owner) if owner else set()
        urls = sorted(found | set().union(*linked.values()))
        with ThreadPoolExecutor(6) as ex:
            facts_by_url = {u: f for u, f in zip(urls, ex.map(pr_facts, urls)) if f}
        unreadable = sorted(f"{u}: {f['unreadable']}" for u, f in facts_by_url.items() if 'unreadable' in f)
        facts_by_url = {u: f for u, f in facts_by_url.items() if 'unreadable' not in f}
        if not owner:
            print('gather: no GitHub org in the services catalog or work.json, so PRs come from Jira alone', file=sys.stderr)
        prs = [[f for u, f in sorted(facts_by_url.items()) if u in linked[i['key']] or (u in found and mentions(i['key'], f))]
               for i in issues]
    except (jira.JiraError, RuntimeError) as e:
        sys.exit(f'gather: {e}')
    tickets = []
    for i, p in zip(issues, prs):
        fl = i['fields']
        a = fl.get('assignee')
        tickets.append({'key': i['key'], 'id': i['id'], 'summary': fl.get('summary', ''), 'status': (fl.get('status') or {}).get('name', ''),
                        'type': (fl.get('issuetype') or {}).get('name', ''), 'labels': fl.get('labels') or [],
                        'assignee': {'account_id': a['accountId'], 'name': a.get('displayName', '')} if a else None,
                        'code_reviewers': [u['accountId'] for u in fl.get(field) or []], 'prs': p})
    pairs, unpaired = people(tickets, me, cfg['people'])
    facts = {'me': me, 'sprint': {'id': sprint['id'], 'name': sprint.get('name', '')}, 'field': field, 'statuses': cfg['statuses'],
             'tickets': tickets, 'people': pairs, 'unpaired': unpaired, 'unreadable': unreadable}
    json.dump(facts, open(os.path.join(run, 'facts.json'), 'w'), indent=1)
    print(f"{sprint.get('name', '')}: {len(tickets)} tickets, {sum(len(t['prs']) for t in tickets)} PRs, "
          f"{len(pairs)} people paired, {len(unpaired)} not")


if __name__ == '__main__':
    main()
