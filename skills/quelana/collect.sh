#!/usr/bin/env bash
# collect.sh [--since <YYYY-MM-DD | Nd>] [--org <org>] [--limit 60]: the PRs you merged in a window, scored, as JSON.
# Runs from /tmp: a pyenv shim inside a repo whose .python-version names an uninstalled Python fails.
cd /tmp && exec python3 -I - "$@" <<'PY'
"""Each PR you merged since --since (a UTC date, or N days back), with its title, ticket, merge commit, files, lines,
review threads by people, and a score with its reasons (no model involved):

  new to you  files you had no commit in before QUELANA_KNOWN_BEFORE, read from your clone under $WORKSPACE/<repo>.
              Set it to the day agents began committing as you: later history is theirs. Unset, novelty is skipped.
              A file the PR adds has no history, so it never counts; a renamed one is checked under its old path.
  on-call     added lines that touch failure handling, migrations, auth, config, queues or deletes
  discussed   review threads opened by a person other than you (bots left out)
  routine     only lockfiles, dependency pins or docs: scored down, and their lines never feed the scores above

The org comes from --org, else the "GitHub org" row of the service catalog. Always exits 0 with a JSON array;
a problem is reported on stderr.
"""
import argparse, concurrent.futures, datetime, json, os, re, subprocess, sys


def warn(msg):
    print(f'collect: {msg}', file=sys.stderr)


def give_up(msg):
    warn(msg)
    print('[]')
    sys.exit(0)


ap = argparse.ArgumentParser(prog='collect.sh')
ap.error = give_up
ap.add_argument('--since', default='7d')
ap.add_argument('--org')
ap.add_argument('--limit', type=int, default=60)
a = ap.parse_args()


def run(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    except OSError as e:
        return subprocess.CompletedProcess(cmd, 127, '', str(e))


def gh(*args):
    r = run(['gh', *args])
    if r.returncode:
        warn(f'gh {" ".join(args[:3])} failed: {r.stderr.strip()[:200]}')
        return None
    try:
        return json.loads(r.stdout or 'null')
    except json.JSONDecodeError:
        return None


today = datetime.datetime.now(datetime.timezone.utc).date()
m = re.fullmatch(r'(\d+)d', a.since)
try:
    since = today - datetime.timedelta(days=int(m.group(1))) if m else datetime.date.fromisoformat(a.since)
except ValueError:
    give_up(f'--since takes YYYY-MM-DD or a number of days like 7d, not {a.since!r}')
known_before = os.environ.get('QUELANA_KNOWN_BEFORE', '')

org = a.org
if not org:
    catalog = os.path.expanduser(os.environ.get('QUELANA_CATALOG', '~/.config/claude-skills/services.md'))
    if os.path.exists(catalog):
        hit = re.search(r'^\|\s*GitHub org\s*\|\s*`?([\w.-]+)`?\s*\|', open(catalog).read(), re.M)
        org = hit.group(1) if hit else None
if not org:
    give_up('no GitHub org: pass --org or add a "GitHub org" row to the service catalog')

found = gh('search', 'prs', '--author=@me', '--owner', org, '--merged', '--merged-at', f'>={since}',
           '--json', 'url,title,number,repository', '--limit', str(a.limit)) or []
if len(found) >= a.limit:
    # The search ranks by relevance, so what the cap cuts is arbitrary, not the oldest
    warn(f'{len(found)} PRs hit --limit {a.limit}: some were left out; raise --limit or narrow --since')
me = (gh('api', 'user') or {}).get('login', '')
workspace = os.environ.get('WORKSPACE', '')
if not known_before:
    warn('QUELANA_KNOWN_BEFORE is unset, so "new to you" is skipped: set it to the day agents began committing as you')
elif not workspace:
    warn('WORKSPACE is unset, so "new to you" is skipped: point it at the directory holding your clones')

ONCALL = re.compile(r'\b(retry|retries|backoff|timeout|except|catch|throw|raise|rollback|transaction|lock|migration|alembic|'
                    r'auth|token|secret|permission|password|cron|queue|celery|delete|drop|truncate|config|limit|cache)\b', re.I)
ROUTINE = re.compile(r'(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|poetry\.lock|Pipfile\.lock|requirements[^/]*\.txt|'
                     r'go\.sum|CHANGELOG[^/]*|[^/]*\.md)$', re.I)
TICKET = re.compile(r'\b([A-Z][A-Z0-9]+)-\d+\b')
# Standards and hashes look like ticket keys
NOT_TICKETS = {'UTF', 'SHA', 'ISO', 'RFC', 'MD', 'AES', 'TLS', 'SSL', 'HTTP', 'IPV', 'CVE', 'COVID', 'X'}
known = {}


def known_files(repo):
    # One log per repo for every path you touched before the cutoff, instead of a walk of the history per file
    if repo in known:
        return known[repo]
    known[repo] = None
    clone = os.path.join(workspace, repo.split('/')[-1])
    if not (known_before and workspace):
        return None
    if not os.path.isdir(os.path.join(clone, '.git')):
        warn(f'no clone of {repo} under $WORKSPACE, so its PRs get no "new to you" score')
        return None
    email = run(['git', '-C', clone, 'config', 'user.email']).stdout.strip()
    if not email:
        warn(f'{clone} has no user.email, so its PRs get no "new to you" score')
        return None
    log = run(['git', '-C', clone, 'log', f'--before={known_before}', f'--author={email}', '--format=', '--name-only'])
    known[repo] = {l for l in log.stdout.split('\n') if l}
    return known[repo]


def ticket_of(*texts):
    for t in texts:
        for mt in TICKET.finditer(t or ''):
            if mt.group(1) not in NOT_TICKETS:
                return mt.group(0)
    return None


def fetch(p):
    repo, n = (p.get('repository') or {}).get('nameWithOwner') or '', p.get('number')
    return p, repo, n, gh('api', f'repos/{repo}/pulls/{n}') or {}, gh('api', f'repos/{repo}/pulls/{n}/files', '--paginate') or [], \
        gh('api', f'repos/{repo}/pulls/{n}/comments', '--paginate') or []


out = []
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
    fetched = list(pool.map(fetch, found))
for p, repo, n, detail, files, threads in fetched:
    names = [f.get('filename', '') for f in files]
    work = [f for f in files if not ROUTINE.search(f.get('filename', ''))]
    added = [l[1:] for f in work for l in (f.get('patch') or '').split('\n') if l.startswith('+') and not l.startswith('+++')]
    reasons, score = [], 0.0
    oncall = sorted({w.lower() for l in added for w in ONCALL.findall(l)})
    if oncall:
        score += min(len(oncall), 4)
        reasons.append('on-call: touches ' + ', '.join(oncall[:6]))
    no_patch = sum(1 for f in work if not f.get('patch'))
    if no_patch:
        reasons.append(f'{no_patch} file(s) too large for GitHub to show a diff, not scored')
    seen = known_files(repo)
    old = [f.get('previous_filename') or f.get('filename') for f in work if f.get('status') != 'added']
    if seen is not None and old:
        new = [f for f in old if f not in seen]
        if new:
            score += 3 * len(new) / len(old)
            reasons.append(f'new to you: {len(new)} of {len(old)} changed files you had no commit in before {known_before}')
    people = [t for t in threads if not t.get('in_reply_to_id') and (t.get('user') or {}).get('type') != 'Bot'
              and not ((t.get('user') or {}).get('login') or '').endswith('[bot]')]
    by_others = [t for t in people if me and (t.get('user') or {}).get('login') != me]
    if by_others:
        score += min(len(by_others), 5) * 0.5
        reasons.append(f'discussed: {len(by_others)} review thread(s) opened by others')
    if names and not work:
        score -= 5
        reasons.append('routine: only lockfiles, dependency pins or docs')
    lines = (detail.get('additions') or 0) + (detail.get('deletions') or 0)
    score += min(lines / 200, 1.5)
    out.append({'url': p.get('url'), 'repo': repo, 'number': n, 'title': p.get('title'),
                'ticket': ticket_of((detail.get('head') or {}).get('ref'), p.get('title')),
                'merged_at': detail.get('merged_at'), 'merge_sha': detail.get('merge_commit_sha'), 'files': names,
                'lines': lines, 'score': round(score, 2), 'reasons': reasons})
out.sort(key=lambda x: -x['score'])
print(json.dumps(out, indent=1))
PY
