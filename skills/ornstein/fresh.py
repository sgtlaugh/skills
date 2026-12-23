#!/usr/bin/env python3
"""Read-only staleness checks against GitHub; exit 2 on any failure, since 1 means "stale" to the fix script.

fresh.py thread <owner/repo#N> <thread's first comment id> <since ISO time>
    Exit 1 and print the comment when a person posted in that thread after <since>, else exit 0.
fresh.py pending <owner/repo#N>
    Print one line per thread your pending review replies in where a person posted after your pending reply.
"""
import json, subprocess, sys
from datetime import datetime

PENDING_Q = '''query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  reviews(states:PENDING,first:5){nodes{author{login} comments(first:100){nodes{createdAt replyTo{databaseId}}}}}}}}'''


def gh(*args):
    return json.loads(subprocess.run(['gh', *args], capture_output=True, text=True, check=True).stdout)


def comments(key):
    repo, n = key.split('#')
    out = subprocess.run(['gh', 'api', '--paginate', '--slurp', f'repos/{repo}/pulls/{n}/comments?per_page=100'],
                         capture_output=True, text=True, check=True).stdout
    return [c for page in json.loads(out) for c in page]


def is_person(login, me):
    return login != me and not login.endswith('[bot]') and login != 'Copilot'


def newer(every, first, since, me):
    return [c for c in every if (c['id'] == first or c.get('in_reply_to_id') == first)
            and is_person(c['user']['login'], me) and parse(c['created_at']) > since]


def parse(s):
    return datetime.fromisoformat(s.replace('Z', '+00:00'))


def stale_pending(key, me):
    (owner, name), n = key.split('#')[0].split('/'), key.split('#')[1]
    reviews = gh('api', 'graphql', '-f', f'query={PENDING_Q}', '-F', f'o={owner}', '-F', f'r={name}', '-F', f'n={n}')[
        'data']['repository']['pullRequest']['reviews']['nodes']
    replies = [(c['replyTo']['databaseId'], parse(c['createdAt'])) for r in reviews if (r.get('author') or {}).get('login') == me
               for c in r['comments']['nodes'] if c['replyTo']]
    if not replies:
        return []
    every = comments(key)
    by_id = {c['id']: c for c in every}
    lines = []
    for reply_to, created in replies:
        first = by_id.get(reply_to, {}).get('in_reply_to_id') or reply_to
        lines += [f"{key} thread {first}: {c['user']['login']} posted at {c['created_at']}, after your pending reply"
                  for c in newer(every, first, created, me)]
    return lines


def main():
    mode, key = sys.argv[1], sys.argv[2]
    me = gh('api', 'user')['login']
    if mode == 'thread':
        found = newer(comments(key), int(sys.argv[3]), parse(sys.argv[4]), me)
        for c in found:
            print(f"{c['user']['login']} at {c['created_at']}: {c['body'][:100]!r}")
        sys.exit(1 if found else 0)
    if mode == 'pending':
        print('\n'.join(stale_pending(key, me)))
        return
    print(f'fresh.py: unknown mode {mode}', file=sys.stderr)
    sys.exit(2)


if __name__ == '__main__':
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:
        print(f'fresh.py failed: {e}', file=sys.stderr)
        sys.exit(2)
