#!/usr/bin/env bash
# verify.sh --repo <owner/repo> --sha <commit> --path <file> --quote <quote file>: every quoted line is in the file there.
# Exit 0 and "ok", or exit 1 and each line it couldn't find: a reveal may only show code the commit really holds.
exec python3 -I - "$@" <<'PY'
import argparse, base64, json, subprocess, sys

ap = argparse.ArgumentParser(prog='verify.sh')
for name in ('repo', 'sha', 'path', 'quote'):
    ap.add_argument('--' + name, required=True)
a = ap.parse_args()
r = subprocess.run(['gh', 'api', f'repos/{a.repo}/contents/{a.path}?ref={a.sha}'], capture_output=True, text=True,
                   stdin=subprocess.DEVNULL)
try:
    src = base64.b64decode(json.loads(r.stdout)['content']).decode('utf-8', 'replace')
except (ValueError, KeyError, TypeError):
    print(f'missing: {a.path} at {a.sha[:7]} is not readable in {a.repo}')
    sys.exit(1)
have = {l.strip() for l in src.split('\n')}
# An elision mark is the only line a quote may hold that the file doesn't
quoted = [l.strip() for l in open(a.quote).read().split('\n') if l.strip() and l.strip() not in ('...', '…')]
missing = [l for l in quoted if l not in have]
if not quoted:
    print('missing: the quote is empty')
    sys.exit(1)
if missing:
    for l in missing:
        print(f'missing: {l}')
    sys.exit(1)
print('ok')
PY
