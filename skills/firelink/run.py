#!/usr/bin/env python3
"""Runs a /firelink plan: headless claude sessions in parallel lanes, gated by shared test services.

    run.py check  <plan.json>   validate the plan and print what it will run
    run.py launch <plan.json>   start it detached from this terminal, output in <run dir>/runner.out
    run.py start  <plan.json>   run it in the foreground
    run.py status <run dir>     runner state, finished, failed, running and waiting items, one result line per item

done/<id> marks a finished item (ok or skipped) and failed/<id> a failed one, so `start` on the same plan
resumes after a crash or a power cut: it skips finished items and retries failed ones.
"""
import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

MAX_LANES = 3
MAX_FAILURES_IN_A_ROW = 3
POLL_SECS = int(os.environ.get('FIRELINK_POLL_SECS', '30'))
GUARD_SECS = int(os.environ.get('FIRELINK_GUARD_SECS', '300'))
# A cleanup that freed too little would only run again on the same disk, so it waits out an hour between runs
CLEANUP_SECS = int(os.environ.get('FIRELINK_CLEANUP_SECS', '3600'))
CLEANUP_TIMEOUT_SECS = int(os.environ.get('FIRELINK_CLEANUP_TIMEOUT_SECS', '1800'))
ID_PATTERN = re.compile(r'^(?=.*[A-Za-z0-9])[A-Za-z0-9._-]+$')


def main(argv):
    if len(argv) != 3 or argv[1] not in ('check', 'launch', 'start', 'status'):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    command, target = argv[1], Path(argv[2]).expanduser()
    if command == 'status':
        return status(target)
    plan = load_plan(target)
    errors = validate(plan)
    if errors:
        for error in errors:
            print(f'plan error: {error}', file=sys.stderr)
        return 1
    if command == 'check':
        describe(plan)
        return 0
    if command == 'launch':
        return launch(plan, target)
    return start(plan)


def load_plan(path):
    plan = json.loads(path.read_text())
    plan['dir'] = str(Path(plan.get('dir') or path.parent).expanduser())
    plan.setdefault('lanes', 2)
    plan.setdefault('resources', {})
    plan.setdefault('setup', [])
    plan.setdefault('common', '')
    plan.setdefault('min_free_disk_gb', 40)
    plan.setdefault('on_low_disk', '')
    plan.setdefault('min_free_mem_gb', 4)
    plan.setdefault('item_timeout_hours', 6)
    plan['disk_path'] = str(Path(plan.get('disk_path') or '/').expanduser())
    plan['workdir'] = str(Path(plan.get('workdir') or os.getcwd()).expanduser())
    for item in plan.get('items', []):
        item.setdefault('resources', [])
        item.setdefault('after', [])
    return plan


def validate(plan):
    errors = []
    lanes = plan['lanes']
    if not isinstance(lanes, int) or not 1 <= lanes <= MAX_LANES:
        errors.append(f'lanes must be 1 to {MAX_LANES}, got {lanes!r}')
    if not Path(plan['workdir']).is_dir():
        errors.append(f'workdir {plan["workdir"]} is not a directory')
    if not Path(plan['disk_path']).exists():
        errors.append(f'disk_path {plan["disk_path"]} does not exist')
    for key in ('min_free_disk_gb', 'min_free_mem_gb', 'item_timeout_hours'):
        if isinstance(plan[key], bool) or not isinstance(plan[key], (int, float)) or plan[key] < 0:
            errors.append(f'{key} must be a non-negative number, got {plan[key]!r}')
    if not isinstance(plan['on_low_disk'], str):
        errors.append(f'on_low_disk must be a command string, got {plan["on_low_disk"]!r}')
    if not isinstance(plan['setup'], list) or not all(isinstance(c, str) for c in plan['setup']):
        errors.append('setup must be a list of commands')
    if not shutil.which(claude_binary()):
        errors.append(f'{claude_binary()} is not on PATH')
    items = plan.get('items') or []
    if not items:
        errors.append('no items')
    ids = [item.get('id') for item in items]
    for item_id in ids:
        if not item_id or not ID_PATTERN.match(str(item_id)):
            errors.append(f'bad item id {item_id!r}')
    if len(set(ids)) != len(ids):
        errors.append('duplicate item ids')
    for item in items:
        if not item.get('prompt'):
            errors.append(f'{item.get("id")}: no prompt')
        for dep in item['after']:
            if dep not in ids:
                errors.append(f'{item["id"]}: after unknown item {dep}')
        for name in item['resources']:
            if name not in plan['resources']:
                errors.append(f'{item["id"]}: unknown resource {name}')
    if not errors and has_cycle(items):
        errors.append('the after links form a cycle')
    return errors


def claude_binary():
    return os.environ.get('FIRELINK_CLAUDE', 'claude')


def has_cycle(items):
    graph = {item['id']: item['after'] for item in items}
    state = {}

    def visit(node):
        if state.get(node) == 'open':
            return True
        if state.get(node) == 'closed':
            return False
        state[node] = 'open'
        if any(visit(dep) for dep in graph[node]):
            return True
        state[node] = 'closed'
        return False

    return any(visit(node) for node in graph)


def describe(plan):
    print(f'lanes: {plan["lanes"]}  run dir: {plan["dir"]}')
    for name in plan['resources']:
        print(f'resource {name}: {capacity(plan, name)} at a time')
    finished = marker_states(Path(plan['dir']))
    for item in plan['items']:
        mark = finished.get(item['id'], 'todo')
        uses = ','.join(item['resources']) or '-'
        after = ','.join(item['after']) or '-'
        print(f'{mark}\t{item["id"]}\tuses={uses}\tafter={after}')


def capacity(plan, name):
    # A service that gives each lane its own copy by env serves every lane at once
    return plan['lanes'] if plan['resources'][name].get('lane_env') else 1


def marker_states(run_dir):
    """item id -> ok | skipped (from done/) or failed (from failed/)."""
    states = {}
    failed = run_dir / 'failed'
    if failed.is_dir():
        states.update({p.name: 'failed' for p in failed.iterdir()})
    done = run_dir / 'done'
    if done.is_dir():
        for p in done.iterdir():
            states[p.name] = 'skipped' if p.read_text().startswith('skipped') else 'ok'
    return states


def launch(plan, plan_path):
    run_dir = Path(plan['dir'])
    run_dir.mkdir(parents=True, exist_ok=True)
    if runner_alive(run_dir):
        print('already running', file=sys.stderr)
        return 1
    with open(run_dir / 'runner.out', 'a') as out:
        proc = subprocess.Popen([sys.executable, '-I', os.path.abspath(__file__), 'start', str(plan_path)],
                                stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT,
                                start_new_session=True)
    print(f'launched pid {proc.pid}, run dir {run_dir}')
    return 0


def start(plan):
    run_dir = Path(plan['dir'])
    for sub in ('done', 'failed', 'logs', 'reports'):
        (run_dir / sub).mkdir(parents=True, exist_ok=True)
    lock = open(run_dir / 'runner.lock', 'w')
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print('already running', file=sys.stderr)
        return 1
    log(run_dir, f'start lanes={plan["lanes"]} items={len(plan["items"])}')
    for command in plan['setup']:
        result = subprocess.run(command, shell=True, cwd=plan['workdir'], capture_output=True, text=True)
        log(run_dir, f'setup exit={result.returncode}: {command}')
        if result.returncode != 0:
            log(run_dir, f'stopped: setup failed: {result.stderr.strip()[:300]}')
            return 1
    scheduler = Scheduler(plan)
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, scheduler.stop)
    threads = [threading.Thread(target=scheduler.lane, args=(n,)) for n in range(1, plan['lanes'] + 1)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    scheduler.report_blocked()
    log(run_dir, f'stopped: {scheduler.halted}' if scheduler.halted else 'done')
    return 1 if scheduler.halted else 0


class Scheduler:
    def __init__(self, plan):
        self.plan = plan
        self.run_dir = Path(plan['dir'])
        self.lock = threading.Lock()
        self.state = {k: v for k, v in marker_states(self.run_dir).items() if v != 'failed'}
        self.running = set()
        self.in_use = {name: 0 for name in plan['resources']}
        self.lanes_set_up = set()
        self.sessions = set()
        self.failures_in_a_row = 0
        self.halted = ''
        self.cleaned_at = float('-inf')

    def stop(self, signum, _frame):
        """Stop starting items and end the running sessions, so a resume never runs one twice."""
        with self.lock:
            self.halted = f'signal {signum}'
            sessions = list(self.sessions)
        for proc in sessions:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                pass

    def lane(self, lane):
        while True:
            item = self.claim()
            if item is None:
                return
            if item == 'wait':
                time.sleep(POLL_SECS)
                continue
            try:
                outcome = self.run(item, lane)
            except Exception as error:  # noqa: BLE001 - one bad item must not kill the lane
                outcome = 'failed'
                log(self.run_dir, f'lane {lane} end {item["id"]} crashed: {error}')
                self.record(item, lane, 'failed', 0, f'runner error: {error}')
            with self.lock:
                self.running.discard(item['id'])
                for name in item['resources']:
                    self.in_use[name] -= 1
                self.failures_in_a_row = self.failures_in_a_row + 1 if outcome == 'failed' else 0
                if self.failures_in_a_row >= MAX_FAILURES_IN_A_ROW and not self.halted:
                    self.halted = 'too many failures in a row'

    def claim(self):
        with self.lock:
            if self.halted:
                return None
            pending = [i for i in self.plan['items'] if i['id'] not in self.state and i['id'] not in self.running]
            if not any(self.ready(i) for i in pending):
                # With nothing running, nothing can change: what is left is blocked or finished
                return 'wait' if self.running else None
        if not self.resources_ok():
            return 'wait'
        with self.lock:
            if self.halted:
                return None
            for item in self.plan['items']:
                if item['id'] in self.state or item['id'] in self.running or not self.ready(item):
                    continue
                self.running.add(item['id'])
                for name in item['resources']:
                    self.in_use[name] += 1
                return item
            return 'wait'

    def ready(self, item):
        if not all(self.state.get(dep) == 'ok' for dep in item['after']):
            return False
        return all(self.in_use[n] < capacity(self.plan, n) for n in item['resources'])

    def resources_ok(self):
        free_disk = shutil.disk_usage(self.plan['disk_path']).free / 2**30
        if free_disk < self.plan['min_free_disk_gb'] and self.plan['on_low_disk']:
            # Every lane checks at once on a start, and only one of them may run the cleanup
            with self.lock:
                due = time.monotonic() - self.cleaned_at >= CLEANUP_SECS
                if due:
                    self.cleaned_at = time.monotonic()
            if due:
                free_disk = self.free_up_disk(free_disk)
        free_mem = available_memory_gb()
        low_mem = free_mem is not None and free_mem < self.plan['min_free_mem_gb']
        if free_disk < self.plan['min_free_disk_gb'] or low_mem:
            mem_text = 'unknown' if free_mem is None else f'{free_mem} GB'
            log(self.run_dir, f'paused: free disk {free_disk:.0f} GB, free memory {mem_text}')
            time.sleep(GUARD_SECS)
            return False
        return True

    def free_up_disk(self, before):
        with open(self.run_dir / 'logs' / 'on_low_disk.log', 'a') as out:
            out.write(f'--- {datetime.now():%Y-%m-%d %H:%M:%S} {self.plan["on_low_disk"]}\n')
            out.flush()
            # Its own process group, as a session's: a timeout or stop() then ends everything the command started
            proc = subprocess.Popen(self.plan['on_low_disk'], shell=True, cwd=self.plan['workdir'], stdin=subprocess.DEVNULL,
                                    stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
            with self.lock:
                self.sessions.add(proc)
            try:
                code = proc.wait(timeout=CLEANUP_TIMEOUT_SECS)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait()
                code = 'timeout'
            finally:
                with self.lock:
                    self.sessions.discard(proc)
        after = shutil.disk_usage(self.plan['disk_path']).free / 2**30
        log(self.run_dir, f'on_low_disk exit={code}, free disk {before:.0f} -> {after:.0f} GB')
        return after

    def run(self, item, lane):
        env = dict(os.environ)
        for name in item['resources']:
            spec = self.plan['resources'][name]
            for key, value in (spec.get('lane_env') or {}).items():
                env[key] = str(value).replace('{lane}', str(lane))
            setup = spec.get('lane_setup')
            if setup and (name, lane) not in self.lanes_set_up:
                result = subprocess.run(setup.replace('{lane}', str(lane)), shell=True, env=env,
                                        cwd=self.plan['workdir'], capture_output=True, text=True)
                log(self.run_dir, f'lane {lane} setup {name} exit={result.returncode}')
                if result.returncode != 0:
                    self.record(item, lane, 'failed', 0, f'lane setup for {name} failed')
                    return 'failed'
                self.lanes_set_up.add((name, lane))
        prompt = item['prompt'] + ('\n' + self.plan['common'] if self.plan['common'] else '')
        log_path = self.run_dir / 'logs' / f'{item["id"]}.log'
        log(self.run_dir, f'lane {lane} start {item["id"]}')
        started = time.time()
        timed_out = False
        with open(log_path, 'w') as out:
            proc = subprocess.Popen([claude_binary(), '-p', prompt, '--dangerously-skip-permissions'], env=env,
                                    cwd=self.plan['workdir'], stdin=subprocess.DEVNULL, stdout=out,
                                    stderr=subprocess.STDOUT, start_new_session=True)
            with self.lock:
                self.sessions.add(proc)
            try:
                code = proc.wait(timeout=self.plan['item_timeout_hours'] * 3600 or None)
            except subprocess.TimeoutExpired:
                timed_out = True
                os.killpg(proc.pid, signal.SIGTERM)
                code = proc.wait()
            finally:
                with self.lock:
                    self.sessions.discard(proc)
        text = log_path.read_text(errors='replace')
        skipped = re.search(r'SKIPPED:.*', text)
        outcome = 'failed' if code != 0 or timed_out else 'skipped' if skipped else 'ok'
        log(self.run_dir, f'lane {lane} end {item["id"]} exit={code} {outcome}')
        summary = f'timed out after {self.plan["item_timeout_hours"]}h' if timed_out else summarize(text, code, skipped)
        self.record(item, lane, outcome, (time.time() - started) / 60, summary)
        return outcome

    def record(self, item, lane, outcome, minutes, summary):
        with self.lock:
            with open(self.run_dir / 'notes.md', 'a') as notes:
                notes.write(f'- **{item["id"]}** {outcome} (lane {lane}, {minutes:.0f}m): {summary}\n')
            if outcome == 'failed':
                (self.run_dir / 'failed' / item['id']).write_text(f'failed lane={lane}\n')
            else:
                (self.run_dir / 'done' / item['id']).write_text(f'{outcome} lane={lane}\n')
                (self.run_dir / 'failed' / item['id']).unlink(missing_ok=True)
            self.state[item['id']] = outcome

    def report_blocked(self):
        blocked = [i['id'] for i in self.plan['items'] if i['id'] not in self.state]
        if blocked:
            with open(self.run_dir / 'notes.md', 'a') as notes:
                for item_id in blocked:
                    notes.write(f'- **{item_id}** not run: a dependency did not finish ok, or the run stopped\n')


def summarize(text, code, skipped):
    if skipped:
        return skipped.group(0)[:300]
    # A finished item can still leave asks for you (siegmeyer flags what it didn't act on)
    flagged = re.search(r'FLAGGED:.*', text)
    tail = f' · {flagged.group(0)[:300]}' if flagged else ''
    links = sorted(set(re.findall(r'https://github\.com/[\w.-]+/[\w.-]+/pull/\d+', text)))
    if links:
        return f'exit={code}, PR links: ' + ' '.join(links) + tail
    return f'exit={code}, no PR link or SKIPPED line in the log' + tail


def available_memory_gb():
    meminfo = Path('/proc/meminfo')
    if meminfo.exists():
        for line in meminfo.read_text().splitlines():
            if line.startswith('MemAvailable:'):
                return round(int(line.split()[1]) / 2**20, 1)
        return None
    try:
        out = subprocess.run(['vm_stat'], capture_output=True, text=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    page = re.search(r'page size of (\d+) bytes', out)
    counts = {m.group(1): int(m.group(2)) for m in re.finditer(r'Pages (free|inactive|speculative):\s+(\d+)', out)}
    if not page or not counts:
        return None
    return round(sum(counts.values()) * int(page.group(1)) / 2**30, 1)


def runner_alive(run_dir):
    lock_path = run_dir / 'runner.lock'
    if not lock_path.exists():
        return False
    with open(lock_path, 'w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return True
        fcntl.flock(lock, fcntl.LOCK_UN)
    return False


def log(run_dir, message):
    with open(run_dir / 'run.log', 'a') as out:
        out.write(f'{datetime.now():%Y-%m-%d %H:%M:%S} {message}\n')


def status(run_dir):
    plan_path = run_dir / 'plan.json'
    if not plan_path.exists():
        print(f'no plan.json in {run_dir}', file=sys.stderr)
        return 1
    plan = load_plan(plan_path)
    states = marker_states(run_dir)
    alive = runner_alive(run_dir)
    running = set()
    if alive and (run_dir / 'run.log').exists():
        lines = (run_dir / 'run.log').read_text().splitlines()
        last_start = max((n for n, line in enumerate(lines) if ' start lanes=' in line), default=0)
        for line in lines[last_start:]:
            match = re.search(r' lane \d+ start (\S+)$', line)
            if match:
                running.add(match.group(1))
            match = re.search(r' lane \d+ end (\S+) ', line)
            if match:
                running.discard(match.group(1))
    ids = [item['id'] for item in plan['items']]
    finished = [i for i in ids if states.get(i) in ('ok', 'skipped')]
    failed = [i for i in ids if states.get(i) == 'failed']
    waiting = [i for i in ids if i not in states and i not in running]
    print(f'runner: {"running" if alive else "stopped"}  finished {len(finished)}/{len(ids)}'
          f'  failed: {",".join(failed) or "-"}  running: {",".join(sorted(running)) or "-"}'
          f'  waiting: {len(waiting)}')
    if not alive and len(finished) < len(ids):
        print('not finished: launch the same plan again to resume; failed items are retried')
    notes = run_dir / 'notes.md'
    if notes.exists():
        latest = {}
        for line in notes.read_text().splitlines():
            match = re.match(r'- \*\*(\S+)\*\*', line)
            if match:
                latest[match.group(1)] = line
        for item_id in ids:
            if item_id in latest:
                print(latest[item_id])
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
