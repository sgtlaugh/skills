#!/usr/bin/env python3
"""deploy.py <run dir>: whether each Done candidate's merged PRs run in production, into deploy.json.

A repo's deployed production SHAs come from the first source in the services catalog that answers: its production
deploy workflow (a Deploys table row; the latest successful run on the default branch), its Sentry projects' latest
production release, else the image tags its log service ran in the last 30 minutes (Global rows Log search URL, Log
search PPL login and VPN probe). A merge commit is deployed only when GitHub's compare finds it in every deployed SHA.
A ticket is deployed when each of its merged PRs is, not_deployed when any is not, and unverified when a PR's repo had
no source that answered, with why. Reads only.
"""
import base64, json, os, re, sys, urllib.error, urllib.parse, urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gather, jira, plan

SHA = re.compile(r'^[0-9a-f]{7,40}$')
COMPARED = {}


def ancestor(repo, merge, sha):
    if (repo, merge, sha) not in COMPARED:
        status = gather.gh('api', f'repos/{repo}/compare/{merge}...{sha}', '--jq', '{status}')['status']
        COMPARED[(repo, merge, sha)] = status in ('ahead', 'identical')
    return COMPARED[(repo, merge, sha)]


def catalog():
    """The catalog's Global values and its table rows, each row a {header: cell} dict."""
    try:
        text = open(gather.CATALOG).read()
    except OSError:
        return {}, []
    rows, head = [], None
    for line in text.splitlines():
        if not line.startswith('|'):
            head = None
            continue
        cells = [c.strip() for c in line.strip().strip('|').split('|')]
        if head is None:
            head = cells
        elif not set(''.join(cells)) <= set('-: '):
            rows.append(dict(zip(head, cells)))
    glob = {r['Key']: r['Value'].strip('`') for r in rows if 'Key' in r and 'Value' in r}
    return glob, rows


def names(cell):
    return [n for n in re.findall(r'`([^`]+)`', cell or '') if re.fullmatch(r'[\w.-]+', n)]


class Sources:
    """Deployed SHAs per owner/repo, each read once; a source that cannot answer leaves its reason."""

    def __init__(self):
        self.glob, self.rows = catalog()
        self.memo, self.no_source, self.vpn_blocked, self.vpn = {}, set(), set(), None

    def deployed(self, full):
        """(source, [sha]) for an owner/repo from the first source that answers, else (None, [reasons])."""
        repo = full.split('/')[1]
        if full not in self.memo:
            reasons = []
            for read in (self.workflow, self.sentry, self.logs):
                try:
                    got = read(full) if read == self.workflow else read(repo)
                except (RuntimeError, OSError, ValueError, KeyError, TypeError) as e:
                    got = f'{read.__name__} failed: {str(e)[:120]}'
                if isinstance(got, tuple):
                    self.memo[full] = got
                    break
                if got:
                    reasons.append(got)
            else:
                if not reasons:
                    self.no_source.add(repo)
                self.memo[full] = (None, reasons or ['no deploy workflow, Sentry project or log service in the catalog'])
        return self.memo[full]

    def logs(self, repo):
        services = [n for r in self.rows if repo in names(r.get('Repo')) for n in names(r.get('Log service'))]
        url, login = self.glob.get('Log search URL'), self.glob.get('Log search PPL login')
        if not services:
            return None
        if not url or not login:
            return 'logs: no Log search URL or Log search PPL login row in the catalog'
        if not self.online():
            self.vpn_blocked.add(repo)
            return 'logs: off VPN (the VPN probe did not answer)'
        shas = set()
        for svc in services:
            q = (f'source={svc}-*-k8s | where `@timestamp` >= DATE_SUB(NOW(), INTERVAL 30 MINUTE) '
                 '| stats count() as c by kubernetes.container_image')
            req = urllib.request.Request(url.rstrip('/') + '/_plugins/_ppl', data=json.dumps({'query': q}).encode(),
                                         headers={'Content-Type': 'application/json',
                                                  'Authorization': 'Basic ' + base64.b64encode(login.encode()).decode()})
            with urllib.request.urlopen(req, timeout=60) as r:
                body = json.load(r)
            col = [s['name'] for s in body['schema']].index('kubernetes.container_image')
            # Some images carry no production/ segment; anything else between registry and repo (staging/) never counts
            own = re.compile(rf'^[^/]+/(?:production/)?{re.escape(repo)}:([0-9a-f]{{7,40}})$')
            shas |= {m.group(1) for row in body['datarows'] if (m := own.search(str(row[col])))}
        return ('production image tags in the logs', sorted(shas)) if shas else f'logs: no production image of {repo} in the last 30 minutes'

    def online(self):
        if self.vpn is None:
            probe = self.glob.get('VPN probe')
            try:
                urllib.request.urlopen(probe, timeout=8) if probe else None
                self.vpn = True
            except urllib.error.HTTPError:
                self.vpn = True
            except (urllib.error.URLError, OSError):
                self.vpn = False
        return self.vpn

    def sentry(self, repo):
        projects = [n for r in self.rows if repo in names(r.get('Repo')) for n in names(r.get('Sentry project(s)'))]
        if not projects:
            return None
        c = json.load(open(jira.CREDENTIALS))
        if not c.get('sentryAuthToken') or not c.get('sentryOrg'):
            return 'Sentry: no sentryAuthToken or sentryOrg in the credentials file'
        base, org = (c.get('sentryApiBase') or 'https://sentry.io/api/0').rstrip('/'), c['sentryOrg']

        def get(path, **params):
            req = urllib.request.Request(f'{base}{path}?{urllib.parse.urlencode(params)}',
                                         headers={'Authorization': f"Bearer {c['sentryAuthToken']}"})
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        shas = []
        for slug in projects:
            try:
                pid = get(f'/projects/{org}/{slug}/')['id']
            except urllib.error.HTTPError as e:
                if e.code == 404:
                    return f'Sentry: no project {slug}'
                raise
            releases = get(f'/organizations/{org}/releases/', project=pid, environment='production', per_page=1)
            if not releases:
                return f'Sentry: {slug} has no production release'
            if not SHA.match(releases[0]['version']):
                return f"Sentry: {slug}'s release {releases[0]['version']} is not a commit"
            shas.append(releases[0]['version'])
        return 'the latest Sentry production release', sorted(set(shas))

    def workflow(self, full):
        flows = [r['Production deploy workflow'].strip('`') for r in self.rows
                 if full.split('/')[1] in names(r.get('Repo')) and r.get('Production deploy workflow')]
        if not flows:
            return None
        branch = gather.gh('api', f'repos/{full}')['default_branch']
        runs = gather.gh('run', 'list', '-R', full, '--workflow', flows[0], '--status', 'success',
                         '--branch', branch, '--limit', '1', '--json', 'headSha')
        if not runs:
            return f'workflow: no successful {flows[0]} run on {branch}'
        return f'the latest successful {flows[0]} run', [runs[0]['headSha']]


def check(f, src):
    """{KEY: {state, why, prs}} for every Done candidate."""
    out = {}
    tickets = {t['key']: t for t in f['tickets']}
    for key in plan.candidates(f):
        prs = []
        for p in tickets[key]['prs']:
            if p['state'] != 'merged':
                continue
            repo, merge = p['repo'], p['merge_sha'] or ''
            source, shas = src.deployed(repo)
            row = {'url': p['url'], 'merge_sha': p['merge_sha'], 'source': source, 'deployed': shas if source else []}
            if not source:
                row.update(state='unverified', why=f"{repo}: {'; '.join(shas)}")
            else:
                try:
                    missing = [s for s in shas if not ancestor(repo, merge, s)]
                except (RuntimeError, KeyError, TypeError) as e:
                    row.update(state='unverified', why=f"{repo}: GitHub could not compare {merge[:10]} with {source}: {str(e)[:120]}")
                    prs.append(row)
                    continue
                row.update(state='not_deployed' if missing else 'deployed',
                           why=f"{merge[:10]} is {'not ' if missing else ''}in {source} {', '.join(s[:10] for s in missing or shas)}")
            prs.append(row)
        state = next((s for s in ('not_deployed', 'unverified') if any(r['state'] == s for r in prs)), 'deployed')
        why = '; '.join(dict.fromkeys(r['why'] for r in prs if r['state'] == state))
        out[key] = {'state': state, 'why': why, 'prs': prs}
    return out


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    run = os.path.abspath(os.path.expanduser(sys.argv[1]))
    f = json.load(open(os.path.join(run, 'facts.json')))
    src = Sources()
    tickets = check(f, src)
    off_vpn = sorted(k for k, t in tickets.items() if t['state'] == 'unverified'
                     and any(r['state'] == 'unverified' and r['url'].split('/')[4] in src.vpn_blocked for r in t['prs']))
    json.dump({'off_vpn': off_vpn, 'no_source': sorted(src.no_source), 'tickets': tickets},
              open(os.path.join(run, 'deploy.json'), 'w'), indent=1)
    n = {s: sum(1 for t in tickets.values() if t['state'] == s) for s in ('deployed', 'not_deployed', 'unverified')}
    print(f"{n['deployed']} deployed, {n['not_deployed']} not deployed, {n['unverified']} unverified")
    if off_vpn:
        print(f"Off VPN: the log source was skipped for {', '.join(off_vpn)}; connect and rerun for them.")


if __name__ == '__main__':
    main()
