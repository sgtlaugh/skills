#!/usr/bin/env bash
# siegmeyer's checks that stop a run by exit code: 0 pass, 1 stop (the reason printed), 2 usage or setup problem.
set -uo pipefail

LOCKS="${ANDRE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/andre}/locks"
# The token shapes of SECRET_RE in andre's pr-common/common.sh, which its push scan uses
SECRET_RE='gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{35}|-----BEGIN [A-Z ]*PRIVATE KEY|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}|ATATT[A-Za-z0-9_=-]{20,}|sntry[su]_[A-Za-z0-9_=+/-]{20,}|npm_[A-Za-z0-9]{36}'

usage() {
    cat >&2 <<'U'
usage: gates.sh lock <owner/repo> <n>          hold the PR's lock (andre's watch takes the same one) while this session lives
       gates.sh unlock <owner/repo> <n>        release this session's hold
       gates.sh stale <dir> <image> [<base>]    the image's Python packages against <dir>/requirements.txt;
                                                one only behind <base>, whose pins the image matches, passes
       gates.sh secrets <dir> <base>            lines added since <base> that look like a secret, as file:line
       gates.sh entangled <dir> <base> <path:line>...
                                                each flagged ask's path:line (as at <base>) the commits since <base>
                                                change within 10 lines of
U
    exit 2
}
lock_file() { local k="$1#$2"; printf '%s/%s' "$LOCKS" "${k//[\/#]/_}"; }
# The Claude session behind this call, which outlives each tool call; a wrapper (timeout, a subshell) hides it from $PPID.
OWNER="${SIEGMEYER_OWNER:-${CLAUDE_PID:-}}"
# held <file>: "<pid> <owner>" of a live holder of <file>; a reused pid runs something else
held() {
    local p o; read -r p o 2>/dev/null < "$1.holder" || return 0
    # macOS python3 runs as .../Python.app/Contents/MacOS/Python, so a lowercase python3 match misses a live holder
    case "$(ps -ww -o args= -p "$p" 2>/dev/null)" in *[Pp]ython*"$1"*) echo "$p $o" ;; esac
}

# Python's flock is flock(2), the lock andre's flock(1) takes, and macOS ships no flock(1).
# The holder exits when its owner does, or after 3 hours, so a crashed session never strands the lock.
HOLD=$(cat <<'PY'
import fcntl, os, sys, time
f, owner = sys.argv[1], int(sys.argv[2])
fd = os.open(f, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(3)
with open(f + '.holder', 'w') as h:
    h.write(f'{os.getpid()} {owner}\n')
end = time.time() + 3 * 3600
try:
    while time.time() < end:
        try:
            os.kill(owner, 0)
        except ProcessLookupError:
            break
        except PermissionError:
            pass
        time.sleep(2)
finally:
    os.unlink(f + '.holder')
PY
)

PIP_DIFF=$(cat <<'PY'
import re, sys
norm = lambda n: re.sub(r'[_.]', '-', re.sub(r'\[.*\]', '', n).lower())
pins = {}
for line in open(sys.argv[1]):
    m = re.match(r'^([A-Za-z0-9_.\-\[\]]+)==([^\s;#]+)', line)
    if m:
        pins[norm(m.group(1))] = m.group(2)
have = {norm(n): v for n, v in (l.split('==', 1) for l in sys.stdin.read().splitlines() if '==' in l)}
# A stdlib backport pinned in requirements (argparse) never shows in pip freeze
stdlib = getattr(sys, 'stdlib_module_names', {'argparse'})
diff = sorted(n for n, v in pins.items() if have.get(n) != v and n not in stdlib)
if diff:
    more = f' and {len(diff) - 5} more' if len(diff) > 5 else ''
    print(f"gates: {sys.argv[2]} differs from requirements.txt ({', '.join(diff[:5])}{more}) - rebuild the image before testing")
    sys.exit(1)
print('gates: the image matches requirements.txt')
PY
)

case "${1:-}" in
    lock)
        [ $# -ge 3 ] || usage
        [ -n "$OWNER" ] || { echo "gates: no CLAUDE_PID - can't tell which session holds the lock"; exit 2; }
        command -v python3 >/dev/null || { echo "gates: python3 not found"; exit 2; }
        f=$(lock_file "$2" "$3"); mkdir -p "$LOCKS" || exit 2
        h=$(held "$f")
        [ -n "$h" ] && [ "${h#* }" = "$OWNER" ] && { echo "gates: $2#$3 already locked by this session"; exit 0; }
        # From /, since pyenv picks python3 by the current directory's .python-version, which may name one not installed
        (cd / && exec nohup python3 -I -c "$HOLD" "$f" "$OWNER" >/dev/null 2>"$f.err") &
        pid=$!
        # A holder writes its file only after it has the flock, so waiting for this pid's file never reports a lock it lost
        for _ in $(seq 150); do
            [ "$(held "$f")" = "$pid $OWNER" ] && { echo "gates: locked $2#$3"; exit 0; }
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rc=$?
        h=$(held "$f")
        if [ "$rc" -ne 3 ] && [ -z "$h" ]; then
            echo "gates: the lock holder could not start: $(tail -1 "$f.err" 2>/dev/null)"; exit 2
        elif [ -n "$h" ]; then echo "gates: $2#$3 is locked by another siegmeyer run (holder ${h% *}; kill ${h% *} if that run is gone)"
        else echo "gates: $2#$3 is locked: andre's watch or andre open is on it"; fi
        exit 1 ;;
    unlock)
        [ $# -ge 3 ] || usage
        f=$(lock_file "$2" "$3"); h=$(held "$f")
        [ -n "$h" ] || { echo "gates: $2#$3 is not held by any siegmeyer run"; exit 0; }
        [ "${h#* }" = "$OWNER" ] || { echo "gates: $2#$3 is held by another session - left alone"; exit 0; }
        kill "${h% *}" 2>/dev/null; echo "gates: unlocked $2#$3" ;;
    stale)
        [ $# -ge 3 ] || usage
        [ -f "$2/requirements.txt" ] || { echo "gates: no requirements.txt - nothing to compare"; exit 0; }
        frozen=$(docker run --rm --entrypoint python3 "$3" -m pip freeze 2>/dev/null) || { echo "gates: could not read pip freeze in $3"; exit 2; }
        req=$(cd "$2" && pwd)/requirements.txt
        why=$( (cd / && python3 -I -c "$PIP_DIFF" "$req" "$3") <<<"$frozen") && { echo "$why"; exit 0; }
        # A branch behind its base pins what the base used to: the rebase brings the base's pins, and the check after it decides
        if [ -n "${4:-}" ] && git -C "$2" show "$4:requirements.txt" > "$req.base" 2>/dev/null \
            && (cd / && python3 -I -c "$PIP_DIFF" "$req.base" "$3") <<<"$frozen" >/dev/null; then
            rm -f "$req.base"; echo "gates: requirements.txt is behind $4, which $3 matches - the check after the rebase decides"; exit 0
        fi
        rm -f "$req.base"; echo "$why"; exit 1 ;;
    secrets)
        [ $# -ge 3 ] || usage
        # Fixed flags: a user's color, noprefix or diff driver setting would hide lines or garble names
        d=$(git -c core.quotePath=false -c diff.suppressBlankEmpty=false -C "$2" diff --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/ "$3" HEAD) \
            || { echo "gates: can't diff $3..HEAD in $2"; exit 2; }
        # awk counts each hunk out, so an added "++ x" line is never read as a file header.
        # grep does the matching, since mawk has no {n} intervals.
        hits=$(awk 'o == 0 && n == 0 && /^\+\+\+ / { f = substr($0, 7); sub(/\t$/, "", f); next }
            /^@@/ { split($2, a, ","); o = (2 in a) ? a[2] : 1; split($3, b, ","); n = (2 in b) ? b[2] : 1; l = substr(b[1], 2) - 1; next }
            o == 0 && n == 0 { next }
            /^\+/ { n--; l++; print f ":" l "\t" substr($0, 2); next } /^-/ { o--; next } /^ / { o--; n--; l++ }' <<<"$d" \
            | grep -E "$SECRET_RE" | cut -f1)
        [ -z "$hits" ] || { echo "gates: lines that look like a secret: $(tr '\n' ' ' <<<"$hits")"; exit 1; }
        echo "gates: no secret-shaped line added" ;;
    entangled)
        [ $# -ge 3 ] || usage
        dir="$2" base="$3"; shift 3
        [ $# -gt 0 ] || { echo "gates: no flagged ask to check"; exit 0; }
        d=$(git -c core.quotePath=false -C "$dir" diff --no-color --no-ext-diff --no-textconv -U0 --src-prefix=a/ --dst-prefix=b/ "$base" HEAD) \
            || { echo "gates: can't diff $base..HEAD in $dir"; exit 2; }
        # Each changed range as "path<TAB>first<TAB>last" in <base>'s line numbers, where the flagged asks were placed
        # A "--- " line is a file header only before a file's first hunk: a deleted "-- comment" line reads the same
        ranges=$(awk '/^diff --git / { h = 1; next } h && /^--- / { f = substr($0, 7); sub(/\t$/, "", f); next }
            /^@@/ { h = 0; split($2, a, ","); s = substr(a[1], 2); c = (2 in a) ? a[2] : 1; print f "\t" s "\t" (c > 0 ? s + c - 1 : s) }' <<<"$d")
        hits=""
        for at in "$@"; do
            p=${at%:*} l=${at##*:}
            [[ "$l" =~ ^[0-9]+$ ]] || { echo "gates: $at has no line number"; exit 2; }
            awk -F'\t' -v p="$p" -v l="$l" '$1 == p && l >= $2 - 10 && l <= $3 + 10 { found = 1 } END { exit !found }' <<<"$ranges" \
                && hits+="$at "
        done
        [ -z "$hits" ] || { echo "gates: this run's fixes change code next to flagged asks: $hits"; exit 1; }
        echo "gates: no flagged ask sits next to this run's fixes" ;;
    *) usage ;;
esac
