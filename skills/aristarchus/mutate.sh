#!/usr/bin/env bash
# Mutation check for aristarchus Step 6d: flip the conditions a PR adds, one at a time, and run the
# PR's tests. A mutant the tests stay green on marks a condition no test pins down.
#
# usage: mutate.sh --worktree <dir> --base <sha> --test '<cmd with {files} or {dirs}>'
#                  [--setup '<cmd>'] [--max 12] [--budget 480]
#
# --budget is a hard deadline in seconds for the whole run, setup included; keep it under the caller's
# own timeout so cleanup always runs.
#
# Then, for a pytest command, imports each changed module of a Python package in an interpreter of its own, through
# the test command so the conftest applies; a failure is rerun at base, in the same scratch worktree, to mark old ones.
# That check gets at most a third of --budget, and prints `imports:` with an `IMPORT FAILED` line per broken import.
#
# Never edits <dir>: mutants run in a scratch worktree of its state, removed on exit.
# Uncommitted work in <dir> counts as changed too, so a caller can check tests it has not committed yet. Always exits 0
# and prints one `mutation:` summary line - a check that can't run reports why and never blocks a review.
#
# Runs from /tmp: a pyenv shim inside a repo whose .python-version names an uninstalled Python fails.
export MUTATE_CALLER_PWD="$PWD"
cd /tmp && exec python3 -I - "$@" <<'PY'
import argparse, json, os, re, shlex, shutil, signal, subprocess, sys, tempfile, time

TEST_RE = re.compile(r'(^|/)(TEST|tests?|__tests__)/|\.(spec|test)\.[cm]?[jt]sx?$|(^|/)test_[^/]*\.py$|_test\.py$')
SOURCE_RE = re.compile(r'\.(py|[cm]?[jt]sx?)$')
OPS_JS = [(r'&&', '||'), (r'\|\|', '&&'), (r'!==', '==='), (r'===', '!=='),
          (r'\breturn true\b', 'return false'), (r'\breturn false\b', 'return true'),
          (r'(?<![!=])!(?=[A-Za-z_$(])', '')]
OPS_PY = [(r' and ', ' or '), (r' or ', ' and '), (r'!=', '=='), (r'(?<![=!<>])==(?!=)', '!='),
          (r'\breturn True\b', 'return False'), (r'\breturn False\b', 'return True'), (r'\bnot ', ''),
          (r'<=', '>'), (r'>=', '<')]
SKIP_LINE = ('//', '#', '*', '/*', 'import ', 'from ', 'export {', 'require(')
# Flipping text inside a string literal never changes logic, so those matches are skipped - and with them
# any condition inside a template literal's ${} or an f-string's {}, a gap left to the lenses.
STRING_RE = re.compile(r"'(?:\\.|[^'\\])*'|\"(?:\\.|[^\"\\])*\"|`(?:\\.|[^`\\])*`")

p = argparse.ArgumentParser(prog='mutate.sh')
p.add_argument('--worktree', required=True)
p.add_argument('--base', required=True)
p.add_argument('--test', required=True)
p.add_argument('--setup', default='')
p.add_argument('--max', type=int, default=12)
p.add_argument('--budget', type=int, default=480)
a = p.parse_args()
t0 = time.time()
deadline = t0 + a.budget


def done(msg, lines=()):
    print(f'mutation: {msg} | {int(time.time() - t0)}s')
    for line in lines:
        print(line)
    sys.exit(0)


def git(*args, cwd):
    return subprocess.run(['git', *args], cwd=cwd, capture_output=True, text=True, stdin=subprocess.DEVNULL)


def snapshot(wt):
    # The working state as a commit no ref points to, so the diff and the scratch worktree see uncommitted work
    if not git('status', '--porcelain', cwd=wt).stdout.strip():
        return 'HEAD'
    idx = os.path.join(tempfile.mkdtemp(prefix='aristarchus-mutate-index-'), 'index')
    env = dict(os.environ, GIT_INDEX_FILE=idx, GIT_AUTHOR_NAME='mutate', GIT_AUTHOR_EMAIL='mutate@localhost',
               GIT_COMMITTER_NAME='mutate', GIT_COMMITTER_EMAIL='mutate@localhost')

    def g(*args):
        return subprocess.run(['git', *args], cwd=wt, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    try:
        g('read-tree', 'HEAD')
        g('add', '-A')
        new = [f for f in g('diff', '--cached', '--name-only', '--diff-filter=A', 'HEAD').stdout.split('\n') if f]
        # A new symlink is a worktree setup link (node_modules); the caller's --setup recreates it
        links = [l.split('\t', 1)[1] for l in g('ls-files', '-s', '--', *new).stdout.splitlines()
                 if l.startswith('120000')] if new else []
        if links:
            g('rm', '--cached', '-q', '--', *links)
        tree = g('write-tree').stdout.strip()
        return g('commit-tree', tree, '-p', 'HEAD', '-m', 'mutate snapshot').stdout.strip() or 'HEAD'
    finally:
        shutil.rmtree(os.path.dirname(idx), ignore_errors=True)


def added_lines(wt):
    out = git('diff', '-U0', '--no-color', '--no-ext-diff', f'{a.base}...{head}', cwd=wt).stdout
    res, f, n = [], None, 0
    for line in out.split('\n'):
        if line.startswith('+++ '):
            f = line[6:] if line.startswith('+++ b/') else None
        elif line.startswith('@@'):
            n = int(re.search(r'\+(\d+)', line).group(1))
        elif line.startswith('+') and f:
            res.append((f, n, line[1:]))
            n += 1
    return res


running = []


def touch_later(path):
    # Python's bytecode cache keys on size and whole-second mtime, so a same-length flip (== to !=) can run stale code.
    # A later mtime forces the recompile.
    t = max(time.time(), os.stat(path).st_mtime) + 1
    os.utime(path, (t, t))


def run(cmd, wt, timeout):
    # Own process group, so a timeout kills the test runner's children too (docker, mocha workers).
    env = dict(os.environ, PWD=wt)
    proc = subprocess.Popen(cmd, shell=True, cwd=wt, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    running[:] = [proc]
    try:
        out = proc.communicate(timeout=timeout)[0]
        return proc.returncode, out.decode(errors='replace')
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        return None, ''
    finally:
        running.clear()


def modules_of(changed, wt):
    # A file outside any package is a script or setup.py more often than a module, and importing one runs it
    mods = []
    for f in changed:
        if not f.endswith('.py') or TEST_RE.search(f) or not os.path.exists(os.path.join(wt, f)):
            continue
        d, parts = os.path.dirname(f), [os.path.basename(f)[:-3]]
        while d and os.path.exists(os.path.join(wt, d, '__init__.py')):
            parts.insert(0, os.path.basename(d))
            d = os.path.dirname(d)
        if len(parts) == 1:
            continue
        if parts[-1] == '__init__':
            parts.pop()
        names = ['.'.join(parts[:i]) for i in range(len(parts), 0, -1)]
        mods += [(n, d) for n in names if n and (n, d) not in mods]
    return mods


def fresh_imports(wt, mods, tests, test_cmd_tpl, until, base):
    # A test process has the app imported already, so an import cycle passes there and crashes a cold worker
    over = len(mods) - 20
    mods = mods[:20]
    here = os.path.dirname(tests[0]) if tests else ('tests' if os.path.isdir(os.path.join(wt, 'tests')) else '')
    results = import_probe(wt, mods, here, test_cmd_tpl, until)
    if isinstance(results, str):
        return [f'imports: n/a - the import check did not run ({results})']
    failed = [(m, r) for m, r in mods if results.get(m, (1,))[0]]
    old = set()
    head_sha = git('rev-parse', 'HEAD', cwd=wt).stdout.strip()
    if failed and not git('checkout', '-q', '--detach', base, cwd=wt).returncode:
        # The nearest module that exists at base stands in for a new one: its import is what the new one runs first
        stand_in = {m: next((p for p in ('.'.join(m.split('.')[:i]) for i in range(m.count('.') + 1, 0, -1))
                             if os.path.exists(os.path.join(wt, r, *p.split('.')) + '.py')
                             or os.path.exists(os.path.join(wt, r, *p.split('.'), '__init__.py'))), None) for m, r in failed}
        roots = dict(failed)
        probe = sorted({(p, roots[m]) for m, p in stand_in.items() if p})
        at_base = import_probe(wt, probe, here, test_cmd_tpl, until) if probe else {}
        if git('checkout', '-q', '--detach', head_sha, cwd=wt).returncode:
            done('skipped - could not return the scratch worktree to the PR head after the base import check')
        if isinstance(at_base, dict):
            old = {m for m, p in stand_in.items() if p and at_base.get(p, (0,))[0]}
    lines = []
    for m, _ in sorted(failed, key=lambda f: f[0] in old):
        rc, err = results.get(m, (None, None))
        what = (err or ['no message'])[0][:240] if rc else 'the probe test ended before this import finished'
        lines.append(f'IMPORT {"FAILED" if rc else "UNCHECKED"}{" (also fails at base)" if m in old else ""} {m}: {what}')
    cap = f', {over} more over the 20-module cap' if over > 0 else ''
    if not failed:
        return [f'imports: {len(mods)} fresh imports clean{cap}']
    return [f'imports: {len(failed) - len(old)} of {len(mods)} fresh imports failed or unchecked, '
            f'{len(old)} more also fail at base{cap}'] + lines


def import_probe(wt, mods, here, test_cmd_tpl, until):
    # {module: (exit code, last stderr line)} for each import that finished, else why the run produced none
    up = len([x for x in here.split('/') if x])
    probe = os.path.join(here, 'test_aristarchus_fresh_imports.py')
    os.makedirs(os.path.join(wt, here), exist_ok=True)
    open(os.path.join(wt, probe), 'w').write(f'''import json, os, subprocess, sys
import pytest
BASE = os.path.abspath(os.path.join(os.path.dirname(__file__), *[".."] * {up}))
CODE = "import importlib, sys; sys.path.insert(0, sys.argv[2]); importlib.import_module(sys.argv[1])"
@pytest.mark.parametrize("mod,root", {mods!r})
def test_aristarchus_fresh_imports(mod, root):
    r = subprocess.run([sys.executable, "-c", CODE, mod, os.path.join(BASE, root)], capture_output=True, text=True, timeout=90)
    with open(os.path.join(BASE, ".aristarchus-imports.json"), "a") as fh:
        fh.write(json.dumps([mod, r.returncode, (r.stderr or "").strip().splitlines()[-1:]]) + "\\n")
''')
    # One test per module: pytest-timeout limits each test, and a cold import of a big app takes seconds
    code, out = run(test_cmd_tpl.replace('{files}', shlex.quote(probe)).replace('{dirs}', shlex.quote(probe)), wt,
                    max(1, until - time.time()))
    res = os.path.join(wt, '.aristarchus-imports.json')
    # Gone before the PR's own tests run: a {dirs} run would collect the probe again
    os.remove(os.path.join(wt, probe))
    if not os.path.exists(res):
        tail = ' / '.join(l.strip() for l in (out or '').strip().split('\n')[-2:])[:200]
        return f'{"timed out" if code is None else f"exit {code}"}: {tail}'
    results = {m: (rc, err) for m, rc, err in (json.loads(l) for l in open(res) if l.strip())}
    os.remove(res)
    return results

worktree = os.path.abspath(os.path.join(os.environ.get('MUTATE_CALLER_PWD', '/'), a.worktree))
if git('rev-parse', '--git-dir', cwd=worktree).returncode:
    done(f'skipped - {worktree} is not a git worktree')
if git('cat-file', '-e', f'{a.base}^{{commit}}', cwd=worktree).returncode:
    done(f'skipped - base {a.base} is not in the repo (fetch it first)')
if '{files}' not in a.test and '{dirs}' not in a.test:
    done('skipped - the test command has no {files} or {dirs} placeholder')

head = snapshot(worktree)
changed = git('diff', '--name-only', '--no-renames', '--diff-filter=AM', f'{a.base}...{head}', cwd=worktree).stdout.split()
tests = sorted(f for f in changed if TEST_RE.search(f) and SOURCE_RE.search(f))
mods = modules_of(changed, worktree) if re.search(r'\bpy\.?test\b', a.test) else []
if not tests and not mods:
    done('skipped - the PR changes no test files, so there are no tests to run its mutants against')
targets = sorted({os.path.dirname(f) + '/' for f in tests}) if '{dirs}' in a.test else tests
# The command runs in a shell, and a file name is the PR author's text
quoted = ' '.join(shlex.quote(t) for t in targets)
test_cmd = a.test.replace('{files}', quoted).replace('{dirs}', quoted)

mutants = []
for f, n, text in added_lines(worktree):
    if TEST_RE.search(f) or not SOURCE_RE.search(f) or text.strip().startswith(SKIP_LINE):
        continue
    strings = [m.span() for m in STRING_RE.finditer(text)]
    for pat, rep in (OPS_PY if f.endswith('.py') else OPS_JS):
        for m in re.finditer(pat, text):
            if not any(a0 <= m.start() < a1 for a0, a1 in strings):
                mutants.append((f, n, text, m.start(), m.end(), rep))
if not mutants and not mods:
    done('skipped - the PR adds no conditions to mutate')
capped = len(mutants) - a.max
mutants = mutants[:a.max]

scratch = tempfile.mkdtemp(prefix='aristarchus-mutate-')
wt = os.path.join(scratch, 'wt')


def cleanup(*_):
    for proc in running:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    git('worktree', 'remove', '--force', wt, cwd=worktree)
    shutil.rmtree(scratch, ignore_errors=True)


signal.signal(signal.SIGTERM, lambda *_: (cleanup(), done('stopped - terminated')))
try:
    if git('worktree', 'add', '--detach', wt, head, cwd=worktree).returncode:
        done('skipped - could not create the scratch worktree')
    if a.setup:
        code, out = run(a.setup, wt, max(1, min(120, deadline - time.time())))
        if code != 0:
            done(f'skipped - setup failed: {out.strip()[-200:]}')
    imports = fresh_imports(wt, mods, tests, a.test, min(deadline, time.time() + a.budget / 3), a.base) if mods else []
    if not tests:
        done('skipped - the PR changes no test files, so there are no tests to run its mutants against', imports)
    if not mutants:
        done('skipped - the PR adds no conditions to mutate', imports)
    start = time.time()
    code, out = run(test_cmd, wt, max(1, deadline - start))
    base_secs = time.time() - start
    if code is None:
        done(f'skipped - the PR\'s tests did not finish within the {a.budget}s budget | tests: {" ".join(targets)}', imports)
    if code != 0:
        # The error line first: a stack trace's last lines name the file it passed through, not what failed
        lines = [l.strip() for l in out.strip().split('\n') if l.strip()]
        # Not Python's 'Traceback (most recent call last):' opener, nor a passing test whose title says Error
        err = next((l for l in lines if re.search(r'(?i)\b(error|exception)\b|cannot find|no module named', l)
                    and not re.match(r'(Traceback \(most recent|[\u2713\u2714])', l)), None)
        tail = ' / '.join(([err] if err else []) + [l for l in lines[-3:] if l != err])[:300]
        done(f'skipped - the PR\'s tests already fail before any mutation (exit {code}): {tail} | tests: {" ".join(targets)}', imports)

    results = []
    for f, n, text, s, e, rep in mutants:
        left = deadline - time.time()
        # A mutant run takes about as long as the baseline; one that runs far longer is stuck in a loop the
        # mutation created, which counts as caught.
        if left < base_secs:
            results.append('not run')
            continue
        cap = min(left, 3 * base_secs + 30)
        path = os.path.join(wt, f)
        orig = open(path, encoding='utf-8').read()
        lines = orig.split('\n')
        if n > len(lines) or lines[n - 1] != text:
            results.append('not run')
            continue
        lines[n - 1] = text[:s] + rep + text[e:]
        open(path, 'w', encoding='utf-8').write('\n'.join(lines))
        touch_later(path)
        try:
            code, _ = run(test_cmd, wt, cap)
        finally:
            open(path, 'w', encoding='utf-8').write(orig)
            touch_later(path)
        results.append(('timed out' if cap < left else 'not run') if code is None else 'killed' if code else 'SURVIVED')

    counts = {k: results.count(k) for k in ('killed', 'SURVIVED', 'timed out', 'not run')}
    summary = f'{len(results)} mutant{"" if len(results) == 1 else "s"}: {counts["killed"]} killed, {counts["SURVIVED"]} survived'
    for k in ('timed out', 'not run'):
        if counts[k]:
            summary += f', {counts[k]} {k}' + (' (time budget)' if k == 'not run' else '')
    if capped > 0:
        summary += f', {capped} more over the --max {a.max} cap'
    survivors = [f'SURVIVED {f}:{n} `{text[s:e].strip()}` -> `{rep.strip() or "(removed)"}` | {text.strip()[:140]}'
                 for (f, n, text, s, e, rep), r in zip(mutants, results) if r == 'SURVIVED']
    done(f'{summary} | tests: {" ".join(targets)} | baseline {int(base_secs)}s', imports + survivors)
finally:
    cleanup()
PY
