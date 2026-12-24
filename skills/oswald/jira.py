"""A small Jira Cloud client for oswald's scripts, authenticated from the /jira skill's credentials file."""
import base64, json, os, urllib.error, urllib.parse, urllib.request

WORK = os.path.expanduser(os.environ.get('CLAUDE_SKILLS_WORK') or '~/.config/claude-skills/work.json')
CREDENTIALS = os.path.expanduser(os.environ.get('CLAUDE_SKILLS_CREDENTIALS') or '~/.config/claude-skills/credentials.json')


class JiraError(RuntimeError):
    pass


def _creds():
    path = CREDENTIALS
    try:
        c = json.load(open(path))
        return c['jiraBaseUrl'].rstrip('/'), base64.b64encode(f"{c['jiraEmail']}:{c['jiraApiToken']}".encode()).decode()
    except (OSError, ValueError, KeyError) as e:
        raise JiraError(f'jiraBaseUrl, jiraEmail and jiraApiToken must be set in {path} ({e})')


def call(method, path, body=None):
    base, auth = _creds()
    req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={'Authorization': f'Basic {auth}', 'Content-Type': 'application/json', 'Accept': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raise JiraError(f'{method} {path}: HTTP {e.code} {e.read()[:300].decode(errors="replace")}')
    except urllib.error.URLError as e:
        raise JiraError(f'{method} {path}: {e.reason}')


def get(path, **params):
    return call('GET', path + ('?' + urllib.parse.urlencode(params) if params else ''))


def work():
    """The jira section of work.json, with oswald's defaults filled in."""
    try:
        j = json.load(open(WORK)).get('jira') or {}
    except (OSError, ValueError):
        j = {}
    # ludleth's review_status names the same status, so one setting serves both skills
    statuses = {'code_review': j.get('review_status') or 'Code Review', 'product_review': 'Product Review', 'done': 'Done'}
    statuses.update(j.get('statuses') or {})
    return {'board': j.get('board'), 'statuses': statuses, 'people': j.get('people') or {},
            'code_reviewers_field': j.get('code_reviewers_field') or 'Code Reviewers'}
