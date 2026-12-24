#!/usr/bin/env bash
# Tests for skills/firelink/run.py with a fake claude that records when each item starts and ends
DIR="$(cd "$(dirname "$0")" && pwd)"
RUN="$DIR/../skills/firelink/run.py"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
assert() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }
# macOS has neither GNU timeout nor date +%N, so both come from perl and python
with_timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }

# Fake claude: logs start/end with ms and the lane env, then succeeds, skips or fails by item id
mkdir -p "$T/bin"
cat > "$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
now() { python3 -c 'import time; print(int(time.time() * 1000))'; }
id=$(sed -n 's/^ITEM=\([A-Za-z0-9-]*\).*/\1/p' <<<"$2")
echo "start $id $(now) ${OWL_SLOT:-none}" >> "$TRACE"
grep -q 'be kind to owls' <<<"$2" && echo "rules $id" >> "$TRACE"
sleep "${NAP:-0.4}"
echo "end $id $(now)" >> "$TRACE"
case "$id" in
    SKIP-*) echo "SKIPPED: needs decision. Which perch?" ;;
    FAIL-*) echo "auth expired"; exit 1 ;;
    *) echo "opened https://github.com/barn/roost/pull/${id##*-}" ;;
esac
EOF
chmod +x "$T/bin/claude"
export FIRELINK_CLAUDE="$T/bin/claude" FIRELINK_POLL_SECS=0 FIRELINK_GUARD_SECS=1 TRACE="$T/trace"

plan() {  # plan <dir> <lanes> <min_free_disk_gb> [setup command]; items from stdin as a JSON array
    jq -n --arg dir "$1" --argjson lanes "$2" --argjson disk "$3" --arg setup "${4:-true}" --argjson items "$(cat)" \
        '{dir: $dir, lanes: $lanes, min_free_disk_gb: $disk, min_free_mem_gb: 0, workdir: $dir, setup: [$setup],
          common: "Rules: be kind to owls.",
          resources: {barn: {}, roost: {lane_env: {OWL_SLOT: "slot{lane}"}}},
          items: $items}' > "$1/plan.json"
}
ms() { awk -v e="$1" -v id="$2" '$1==e && $2==id {print $3}' "$TRACE"; }
overlap() { [ "$(ms start "$1")" -lt "$(ms end "$2")" ] && [ "$(ms start "$2")" -lt "$(ms end "$1")" ] && echo yes || echo no; }

echo "=== firelink run.py ==="

# --- validation ---
mkdir -p "$T/bad"
check_bad() { python3 -I "$RUN" check "$T/bad/plan.json" 2>"$T/err"; echo $?; }
echo '[{"id":"A-1","prompt":"ITEM=A-1"}]' | plan "$T/bad" 4 0
assert "four lanes is refused" 1 "$(check_bad)"
assert "the error names the lane limit" 1 "$(grep -c 'lanes must be 1 to 3' "$T/err")"
echo '[{"id":"A-1","prompt":"ITEM=A-1","after":["B-2"]},{"id":"B-2","prompt":"ITEM=B-2","after":["A-1"]}]' | plan "$T/bad" 2 0
assert "a dependency cycle is refused" 1 "$(check_bad)"
echo '[{"id":"A-1","prompt":"ITEM=A-1","resources":["silo"]}]' | plan "$T/bad" 2 0
assert "an unknown resource is refused" 1 "$(check_bad)"
echo '[{"id":"..","prompt":"x"}]' | plan "$T/bad" 2 0
assert "an id of dots is refused" 1 "$(check_bad)"
echo '[{"id":"A-1","prompt":"ITEM=A-1"}]' | plan "$T/bad" 2 0
jq '.workdir = "/no/such/barn"' "$T/bad/plan.json" > "$T/bad/p2" && mv "$T/bad/p2" "$T/bad/plan.json"
assert "a missing workdir is refused" 1 "$(check_bad)"
echo '[{"id":"A-1","prompt":"ITEM=A-1"}]' | plan "$T/bad" 2 0
assert "a missing claude binary is refused" 1 "$(FIRELINK_CLAUDE=no-such-owl check_bad)"
jq '.disk_path = "/no/such/mount"' "$T/bad/plan.json" > "$T/bad/p2" && mv "$T/bad/p2" "$T/bad/plan.json"
assert "a missing disk_path is refused" 1 "$(check_bad)"
echo '[{"id":"A-1","prompt":"ITEM=A-1"}]' | plan "$T/bad" 2 0
jq '.on_low_disk = 7' "$T/bad/plan.json" > "$T/bad/p2" && mv "$T/bad/p2" "$T/bad/plan.json"
assert "an on_low_disk that is not a command string is refused" 1 "$(check_bad)"
echo '[{"id":"A-1","prompt":"ITEM=A-1"}]' | plan "$T/bad" 2 0
jq '.min_free_disk_gb = "lots"' "$T/bad/plan.json" > "$T/bad/p2" && mv "$T/bad/p2" "$T/bad/plan.json"
assert "a non-number floor is refused" 1 "$(check_bad)"

# --- a two-lane run ---
mkdir -p "$T/ok"
cat <<'EOF' | plan "$T/ok" 2 0
[{"id":"FREE-4","prompt":"ITEM=FREE-4","after":["BARN-1"]},
 {"id":"BARN-1","prompt":"ITEM=BARN-1","resources":["barn"]},
 {"id":"BARN-2","prompt":"ITEM=BARN-2","resources":["barn"]},
 {"id":"ROOST-3","prompt":"ITEM=ROOST-3","resources":["roost"]},
 {"id":"SKIP-1","prompt":"ITEM=SKIP-1"},
 {"id":"AFTER-6","prompt":"ITEM=AFTER-6","after":["SKIP-1"]}]
EOF
python3 -I "$RUN" check "$T/ok/plan.json" > "$T/check"; assert "a good plan passes check" 0 "$?"
assert "check lists every item as todo" 6 "$(grep -c '^todo' "$T/check")"
assert "a lane-isolated resource serves both lanes" 1 "$(grep -c 'resource roost: 2 at a time' "$T/check")"
python3 -I "$RUN" start "$T/ok/plan.json"; assert "start exits 0" 0 "$?"
assert "five items finish (one stays blocked)" 5 "$(ls "$T/ok/done" | wc -l | tr -d ' ')"
assert "the two barn items never overlap" no "$(overlap BARN-1 BARN-2)"
assert "FREE-4 starts only after BARN-1 ends" yes "$([ "$(ms start FREE-4)" -ge "$(ms end BARN-1)" ] && echo yes || echo no)"
max_parallel=$(sort -k3 -n "$TRACE" | awk '$1=="start"{n++} $1=="end"{n--} n>m{m=n} END{print m}')
assert "two lanes really run at once" 2 "$max_parallel"
assert "the roost item gets its lane's env" 1 "$(grep -cE '^start ROOST-3 [0-9]+ slot[12]$' "$TRACE")"
assert "the barn items get no lane env" 2 "$(grep -cE '^start BARN-[12] [0-9]+ none$' "$TRACE")"
assert "the common rules reach every session's prompt" 5 "$(grep -c '^rules ' "$TRACE")"
assert "a dependent of a skipped item never runs" 0 "$(grep -c '^start AFTER-6' "$TRACE")"
assert "notes say it was blocked" 1 "$(grep -c 'AFTER-6.*not run' "$T/ok/notes.md")"
assert "notes record the PR link" 1 "$(grep -c 'BARN-1.* ok .*PR links: https://github.com/barn/roost/pull/1' "$T/ok/notes.md")"
assert "notes record the SKIPPED question" 1 "$(grep -c 'SKIP-1.* skipped .*SKIPPED: needs decision' "$T/ok/notes.md")"
flag=$(python3 -I -c 'import importlib.util as u, sys; s = u.spec_from_file_location("run", sys.argv[1]); m = u.module_from_spec(s); s.loader.exec_module(m)
print(m.summarize("pushed https://github.com/barn/roost/pull/9\nFLAGGED: 2 asks wait on you - which perch?", 0, None))' "$RUN")
assert "a finished item that flagged asks keeps the FLAGGED line beside its PR link" 1 "$(grep -c 'PR links: https://github.com/barn/roost/pull/9 · FLAGGED: 2 asks wait on you' <<<"$flag")"
assert "check marks a skipped item skipped" 1 "$(python3 -I "$RUN" check "$T/ok/plan.json" | grep -c '^skipped	SKIP-1')"
python3 -I "$RUN" status "$T/ok" > "$T/status"
assert "status shows 5 of 6 finished" 1 "$(grep -c 'finished 5/6' "$T/status")"

# --- resume: a rerun skips finished items ---
: > "$TRACE"
rm "$T/ok/done/ROOST-3"
python3 -I "$RUN" start "$T/ok/plan.json"
assert "a rerun runs only the unfinished item" 1 "$(grep -c '^start' "$TRACE")"
assert "and it is the unfinished one" 1 "$(grep -c '^start ROOST-3' "$TRACE")"

# --- failures: a failed item is not done, blocks dependents, is retried on resume; three in a row stop the run ---
mkdir -p "$T/fail"
cat <<'EOF' | plan "$T/fail" 1 0
[{"id":"FAIL-1","prompt":"ITEM=FAIL-1"},
 {"id":"NEXT-2","prompt":"ITEM=NEXT-2","after":["FAIL-1"]},
 {"id":"FAIL-3","prompt":"ITEM=FAIL-3"},
 {"id":"FAIL-4","prompt":"ITEM=FAIL-4"},
 {"id":"LATE-5","prompt":"ITEM=LATE-5"}]
EOF
: > "$TRACE"
NAP=0 python3 -I "$RUN" start "$T/fail/plan.json"; assert "a halted run exits non-zero" 1 "$?"
assert "a failed item gets no done marker" no "$([ -e "$T/fail/done/FAIL-1" ] && echo yes || echo no)"
assert "it gets a failed marker" yes "$([ -e "$T/fail/failed/FAIL-1" ] && echo yes || echo no)"
assert "its dependent never runs" 0 "$(grep -c '^start NEXT-2' "$TRACE")"
assert "three failures in a row stop the run before the next item" 0 "$(grep -c '^start LATE-5' "$TRACE")"
assert "the stop is logged" 1 "$(grep -c 'stopped: too many failures in a row' "$T/fail/run.log")"
: > "$TRACE"
NAP=0 python3 -I "$RUN" start "$T/fail/plan.json"
assert "resume retries the failed items" 1 "$(grep -c '^start FAIL-1' "$TRACE")"

# --- after a resume, status shows each item's latest result once, and a success clears the failed marker ---
mkdir -p "$T/again"
echo '[{"id":"FAIL-11","prompt":"ITEM=FAIL-11"}]' | plan "$T/again" 1 0
NAP=0 python3 -I "$RUN" start "$T/again/plan.json"
jq '.items[0].prompt = "ITEM=OKAY-11"' "$T/again/plan.json" > "$T/again/p2" && mv "$T/again/p2" "$T/again/plan.json"
NAP=0 python3 -I "$RUN" start "$T/again/plan.json"
python3 -I "$RUN" status "$T/again" > "$T/status2"
assert "status prints one result line for the item" 1 "$(grep -c 'FAIL-11' "$T/status2")"
assert "and it is the latest one" 1 "$(grep -c 'FAIL-11\*\* ok' "$T/status2")"
assert "the success cleared the failed marker" no "$([ -e "$T/again/failed/FAIL-11" ] && echo yes || echo no)"

# --- a session past item_timeout_hours is killed and counts as failed ---
mkdir -p "$T/slow"
echo '[{"id":"SLOW-12","prompt":"ITEM=SLOW-12"}]' | plan "$T/slow" 1 0
jq '.item_timeout_hours = 0.0003' "$T/slow/plan.json" > "$T/slow/p2" && mv "$T/slow/p2" "$T/slow/plan.json"
NAP=5 python3 -I "$RUN" start "$T/slow/plan.json"
assert "a timed-out item is failed" yes "$([ -e "$T/slow/failed/SLOW-12" ] && echo yes || echo no)"
assert "notes say it timed out" 1 "$(grep -c 'SLOW-12.*timed out' "$T/slow/notes.md")"

# --- a failed setup stops the run before any item ---
mkdir -p "$T/setup"
echo '[{"id":"BARN-7","prompt":"ITEM=BARN-7"}]' | plan "$T/setup" 1 0 "exit 3"
: > "$TRACE"
python3 -I "$RUN" start "$T/setup/plan.json"; assert "a failed setup exits non-zero" 1 "$?"
assert "no item runs after a failed setup" 0 "$(grep -c '^start' "$TRACE")"

# --- disk guard: no item starts while free disk is under the floor ---
mkdir -p "$T/full"
echo '[{"id":"FULL-9","prompt":"ITEM=FULL-9"}]' | plan "$T/full" 1 999999
: > "$TRACE"
{ with_timeout 3 python3 -I "$RUN" start "$T/full/plan.json"; } 2>/dev/null
assert "nothing runs below the disk floor" 0 "$(grep -c '^start' "$TRACE")"
assert "the pause is logged" yes "$([ "$(grep -c 'paused: free disk' "$T/full/run.log")" -ge 1 ] && echo yes || echo no)"

# --- on_low_disk: the guard runs it before pausing, once per cooldown, and pauses still when it frees too little ---
mkdir -p "$T/sweep"
echo '[{"id":"SWEEP-3","prompt":"ITEM=SWEEP-3"}]' | plan "$T/sweep" 1 999999
jq --arg c "echo swept owl pellets | tee -a $T/sweeps; exit 4" '.on_low_disk = $c' "$T/sweep/plan.json" > "$T/sweep/p2" && mv "$T/sweep/p2" "$T/sweep/plan.json"
: > "$TRACE"; : > "$T/sweeps"
{ with_timeout 4 python3 -I "$RUN" start "$T/sweep/plan.json"; } 2>/dev/null
assert "the low-disk command runs once per cooldown, not every guard cycle" 1 "$(grep -c swept "$T/sweeps")"
assert "its exit and the free disk before and after are logged" 1 "$(grep -cE 'on_low_disk exit=4, free disk [0-9]+ -> [0-9]+ GB' "$T/sweep/run.log")"
assert "its output goes to its own log" 1 "$(grep -c '^swept owl pellets$' "$T/sweep/logs/on_low_disk.log")"
assert "a cleanup that frees too little leaves the run paused" 0 "$(grep -c '^start' "$TRACE")"
: > "$T/sweeps"
{ FIRELINK_CLEANUP_SECS=0 with_timeout 4 python3 -I "$RUN" start "$T/sweep/plan.json"; } 2>/dev/null
assert "past the cooldown it runs again" yes "$([ "$(grep -c swept "$T/sweeps")" -ge 2 ] && echo yes || echo no)"

# A cleanup that frees enough lets the item start: a 2G file holds the disk 1G under the floor until the cleanup deletes it
mkdir -p "$T/freed"
dd if=/dev/zero of="$T/freed/pellets.bin" bs=1048576 count=2048 2>/dev/null
floor=$(python3 -c "import shutil; print(int(shutil.disk_usage('$T').free / 2**30) + 1)")
echo '[{"id":"FREED-4","prompt":"ITEM=FREED-4"}]' | plan "$T/freed" 1 "$floor"
jq --arg c "rm $T/freed/pellets.bin" '.on_low_disk = $c' "$T/freed/plan.json" > "$T/freed/p2" && mv "$T/freed/p2" "$T/freed/plan.json"
: > "$TRACE"
{ with_timeout 10 python3 -I "$RUN" start "$T/freed/plan.json"; } 2>/dev/null
assert "the item starts once the cleanup frees enough" 1 "$(grep -c '^start FREED-4' "$TRACE")"
assert "no pause follows a cleanup that freed enough" 0 "$(grep -c 'paused:' "$T/freed/run.log")"

# A cleanup past its timeout dies with everything it started, and a stop signal ends a running cleanup
mkdir -p "$T/slow"
echo '[{"id":"SLOW-5","prompt":"ITEM=SLOW-5"}]' | plan "$T/slow" 1 999999
jq --arg c "sleep 30 & echo \$! > $T/slow/child; wait" '.on_low_disk = $c' "$T/slow/plan.json" > "$T/slow/p2" && mv "$T/slow/p2" "$T/slow/plan.json"
{ FIRELINK_CLEANUP_TIMEOUT_SECS=1 with_timeout 4 python3 -I "$RUN" start "$T/slow/plan.json"; } 2>/dev/null
assert "a timed-out cleanup's children die with it" no "$(kill -0 "$(cat "$T/slow/child")" 2>/dev/null && echo yes || echo no)"
assert "the timeout is logged" 1 "$(grep -c 'on_low_disk exit=timeout' "$T/slow/run.log")"
rm -f "$T/slow/child"
pid=$(python3 -I "$RUN" launch "$T/slow/plan.json" | sed -n 's/^launched pid \([0-9]*\).*/\1/p')
for _ in $(seq 1 40); do [ -s "$T/slow/child" ] && break; sleep 0.25; done
kill -TERM "$pid"
for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
assert "a stop signal ends the runner mid-cleanup" no "$(kill -0 "$pid" 2>/dev/null && echo yes || echo no)"
assert "and the cleanup with it" no "$(kill -0 "$(cat "$T/slow/child")" 2>/dev/null && echo yes || echo no)"

# --- launch: detached, and a second launch while it runs is refused ---
mkdir -p "$T/bg"
echo '[{"id":"BG-8","prompt":"ITEM=BG-8"}]' | plan "$T/bg" 1 0
: > "$TRACE"
NAP=1 python3 -I "$RUN" launch "$T/bg/plan.json" > /dev/null; assert "launch returns at once" 0 "$?"
sleep 0.5
NAP=1 python3 -I "$RUN" launch "$T/bg/plan.json" 2>/dev/null; assert "a second launch while running is refused" 1 "$?"
assert "status sees the runner running" 1 "$(python3 -I "$RUN" status "$T/bg" | grep -c 'runner: running')"
for _ in $(seq 1 40); do [ -e "$T/bg/done/BG-8" ] && break; sleep 0.25; done
assert "the launched run finishes on its own" yes "$([ -e "$T/bg/done/BG-8" ] && echo yes || echo no)"

# --- stopping the runner ends its running session, so a resume never runs it twice ---
mkdir -p "$T/term"
echo '[{"id":"TERM-13","prompt":"ITEM=TERM-13"}]' | plan "$T/term" 1 0
: > "$TRACE"
pid=$(NAP=5 python3 -I "$RUN" launch "$T/term/plan.json" | sed -n 's/^launched pid \([0-9]*\).*/\1/p')
for _ in $(seq 1 40); do grep -q '^start TERM-13' "$TRACE" && break; sleep 0.25; done
kill -TERM "$pid"
for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
sleep 6
assert "the session never finished after the stop" 0 "$(grep -c '^end TERM-13' "$TRACE")"
assert "the stopped item is failed, so a resume retries it" yes "$([ -e "$T/term/failed/TERM-13" ] && echo yes || echo no)"

echo "  --- $pass passed, $fail failed ---"
[ "$fail" -eq 0 ]
