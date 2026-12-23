#!/usr/bin/env python3
"""undo.py <round dir> [owner/repo#N ...]: put each pending review the round edited back the way the dump found it.

Per PR, under gough's lock for it: deletes the comments the round added, restores each rewritten comment's text,
re-adds each deleted comment at its old path and line, and restores the review body. A reply the round deleted, or a
comment whose old line is gone from the diff (a rebuilt review), cannot be re-added; it is named for you to do by hand.
Submits nothing. Exit 1 when anything could not be restored.
"""
import fcntl, json, os, re, subprocess, sys, time

Q = '''query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  reviews(states:PENDING,first:5){nodes{id author{login} body comments(first:100){nodes{id databaseId body}}}}}}}'''
UPDATE = 'mutation($id:ID!,$body:String!){updatePullRequestReviewComment(input:{pullRequestReviewCommentId:$id,body:$body}){pullRequestReviewComment{id}}}'
BODY = 'mutation($id:ID!,$body:String!){updatePullRequestReview(input:{pullRequestReviewId:$id,body:$body}){pullRequestReview{id}}}'
ADD = ('mutation($rv:ID!,$body:String!,$path:String!,$line:Int!){addPullRequestReviewThread(input:{pullRequestReviewId:$rv,'
       'path:$path,line:$line,side:RIGHT,body:$body}){thread{id}}}')


def gh(*args):
    out = subprocess.run(['gh', *args], capture_output=True, text=True)
    if out.returncode:
        raise RuntimeError(out.stderr.strip()[:200] or 'gh failed')
    return json.loads(out.stdout or 'null')


def originals(w, key):
    """The review body and {comment id: (path, line, body, is reply)} as the dump found them."""
    owner, rest = key.split('/', 1)
    repo, n = rest.split('#')
    d = open(f'{w}/{owner}_{repo}-{n}.txt').read()
    pending = d.split('##### PENDING REVIEW', 1)[1].split('\n##### GOUGH', 1)[0]
    body = pending.split('\nBODY:\n', 1)[1].split('\n[', 1)[0].strip()
    out = {}
    for i, path, line, orig, reply, text in re.findall(
            r'^\[(\d+)\] node=\S+ (\S+?):\d*-(\w+) orig=(\w+) .*?reply_to=(\S+)\n(.*?)(?=^\[\d+\] node=|\Z)', pending, re.M | re.S):
        at = line if line.isdigit() else orig
        out[int(i)] = (path, int(at) if at.isdigit() else None, text.strip(), reply != '-')
    return body, out


def lock(key):
    """Gough's lock for this PR, held until the process ends; None when gough's state is not on this machine."""
    state = os.environ.get('GOUGH_STATE') or os.path.expanduser('~/.local/state/gough')
    if not os.path.isdir(state):
        return None
    os.makedirs(f'{state}/locks', exist_ok=True)
    fh = open(f"{state}/locks/pr-{key.replace('/', '_').replace('#', '_')}", 'w')
    for _ in range(600):
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fh
        except BlockingIOError:
            time.sleep(1)
    raise RuntimeError('gough held this PR for 10 minutes')


def undo(w, key, me):
    body, orig = originals(w, key)
    (owner, name), n = key.split('#')[0].split('/'), key.split('#')[1]
    held = lock(key)
    reviews = gh('api', 'graphql', '-f', f'query={Q}', '-F', f'o={owner}', '-F', f'r={name}', '-F', f'n={n}')['data']['repository']['pullRequest']['reviews']['nodes']
    mine = [r for r in reviews if (r.get('author') or {}).get('login') == me]
    if not mine:
        return [f'{key}: no pending review of yours to restore']
    r, left = mine[0], []
    now = {c['databaseId']: c for c in r['comments']['nodes']}
    for i, c in now.items():
        if i not in orig:
            gh('api', '-X', 'DELETE', f'repos/{owner}/{name}/pulls/comments/{i}')
            print(f'  removed {i}, added by the round')
    for i, (path, line, text, reply) in orig.items():
        if i in now:
            if now[i]['body'].strip() != text:
                gh('api', 'graphql', '-f', f"id={now[i]['id']}", '-f', f'body={text}', '-f', f'query={UPDATE}')
                print(f'  restored {i}')
        elif reply or line is None:
            left.append(f'{key}: comment {i} on {path} ({"a reply" if reply else "no line"}) cannot be re-added; its text is in the dump')
        else:
            try:
                gh('api', 'graphql', '-f', f"rv={r['id']}", '-f', f'body={text}', '-f', f'path={path}', '-F', f'line={line}', '-f', f'query={ADD}')
                print(f'  re-added {i} on {path}:{line}')
            except RuntimeError as e:
                left.append(f'{key}: comment {i} could not go back on {path}:{line} ({e}); its text is in the dump')
    if (r['body'] or '').strip() != body:
        gh('api', 'graphql', '-f', f"id={r['id']}", '-f', f'body={body}', '-f', f'query={BODY}')
        print('  restored the review body')
    if held:
        held.close()
    return left


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    w = os.path.abspath(os.path.expanduser(sys.argv[1]))
    keys = sys.argv[2:] or [p['pr'] for p in json.load(open(f'{w}/plan.json'))['prs'] if not p.get('discard')]
    me = gh('api', 'user')['login']
    left = []
    for key in keys:
        print(key)
        try:
            left += undo(w, key, me)
        except (RuntimeError, OSError, KeyError, IndexError) as e:
            left.append(f'{key}: stopped ({e})')
    for line in left:
        print(f'by hand: {line}')
    sys.exit(1 if left else 0)


if __name__ == '__main__':
    main()
