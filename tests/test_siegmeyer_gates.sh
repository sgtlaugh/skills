#!/usr/bin/env bash
# Tests for siegmeyer/gates.sh: the PR lock andre shares, the stale-image check and the secret scan
DIR="$(cd "$(dirname "$0")" && pwd)"
G="$DIR/../skills/siegmeyer/gates.sh"
pass=0; fail=0
T=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT

assert() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then echo "  PASS: $desc"; pass=$((pass+1))
    else echo "  FAIL: $desc (expected '$expected', got '$actual')"; fail=$((fail+1)); fi
}

echo "=== siegmeyer gates ==="
export ANDRE_STATE="$T/andre"
LOCK="$T/andre/locks/acme_owl_7"
# free <file>: 0 when nothing holds the flock(2) lock andre takes; Python's, since macOS has no flock(1)
free() { python3 -c 'import fcntl, os, sys; fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT); fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$1" 2>/dev/null; }
sleep 300 & A=$!; sleep 300 & B=$!
lk() { SIEGMEYER_OWNER=$1 bash "$G" "$2" acme/owl 7; }
lk "$A" lock >/dev/null; rc=$?; o=$(lk "$A" lock); rc2=$?
assert "a free PR locks; the same session locking again keeps its hold" "0:0:1" "$rc:$rc2:$(grep -c 'already locked by this session' <<<"$o")"
assert "the lock is the file andre's watch takes: andre can't take it meanwhile" "1" "$(free "$LOCK"; echo $?)"
o=$(lk "$B" lock); rc=$?
assert "another session is refused, told which holder to kill if that run is gone" "1:1" "$rc:$(grep -c 'locked by another siegmeyer run (holder [0-9]*; kill' <<<"$o")"
lk "$B" unlock >/dev/null
assert "a refused session's unlock leaves the holder's lock alone" "1" "$(free "$LOCK"; echo $?)"
lk "$A" unlock >/dev/null
assert "the holder's own unlock frees it for andre" "0" "$(free "$LOCK"; echo $?)"
python3 -c 'import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_WRONLY); fcntl.flock(fd, fcntl.LOCK_EX); time.sleep(30)' "$LOCK" & ANDRE=$!; sleep 1
o=$(lk "$A" lock); rc=$?; kill "$ANDRE"; wait "$ANDRE" 2>/dev/null
assert "a PR andre holds is refused, and says it is andre" "1:1" "$rc:$(grep -c "andre's watch or andre open is on it" <<<"$o")"
lk "$A" lock >/dev/null; kill "$A"; wait "$A" 2>/dev/null
for _ in $(seq 20); do free "$LOCK" && break; sleep 0.5; done
assert "a session that dies without unlocking frees the lock within seconds" "0" "$(free "$LOCK"; echo $?)"
sleep 300 & C=$!; A2=$C
env -u SIEGMEYER_OWNER CLAUDE_PID="$C" bash -c "( bash '$G' lock acme/owl 7 >/dev/null )"; sleep 3
assert "a lock taken under a wrapper belongs to the session, so it outlives the call" "1" "$(free "$LOCK"; echo $?)"
SIEGMEYER_OWNER="$C" bash "$G" unlock acme/owl 7 >/dev/null; kill "$B" "$C" 2>/dev/null
mkdir -p "$T/badpy"; printf '#!/bin/sh\necho "pyenv: version 3.10.22 is not installed" >&2; exit 1\n' > "$T/badpy/python3"; chmod +x "$T/badpy/python3"
o=$(SIEGMEYER_OWNER="$A2" PATH="$T/badpy:$PATH" bash "$G" lock acme/owl 8); rc=$?
assert "a holder that can't start is a setup problem naming why, never reported as andre's lock" "2:1:0" "$rc:$(grep -c 'could not start: pyenv: version 3.10.22 is not installed' <<<"$o"):$(grep -c andre <<<"$o")"
assert "with no session to tie it to, lock is a setup problem, never a hold" "2" "$(env -u SIEGMEYER_OWNER -u CLAUDE_PID bash "$G" lock acme/owl 7 >/dev/null; echo $?)"

R="$T/nest"; git init -q "$R"
g() { git -C "$R" -c user.email=owl@nest.test -c user.name=owl "$@"; }
printf 'hoot\n' > "$R/owl.py"; g add . && g commit -qm "feat: hoot"; BASE=$(g rev-parse HEAD)
printf 'hoot\nswoop\n' > "$R/owl.py"; g commit -qam "feat: swoop"
assert "a clean change passes the secret scan" "0" "$(bash "$G" secrets "$R" "$BASE" >/dev/null; echo $?)"
token="eyJ$(printf 'a%.0s' $(seq 12)).eyJ$(printf 'b%.0s' $(seq 12))"
printf 'fixture = "%s"\n' "$token" > "$R/fixture.py"; printf 'hoot\nswoop\ndive\n' > "$R/owl.py"; g add . && g commit -qm "test: fixture"
o=$(bash "$G" secrets "$R" "$BASE"); rc=$?
assert "an added token-shaped line stops the push, named by file and line, never quoted" "1:1:0" "$rc:$(grep -c 'fixture.py:1' <<<"$o"):$(grep -c "$token" <<<"$o")"
MID=$(g rev-parse HEAD); printf 'hoot\nswoop\nkey = "%s"\ndive\n' "$token" > "$R/owl.py"; g commit -qam "feat: key"
assert "a token inserted mid-file is named at its line" "owl.py:3" "$(bash "$G" secrets "$R" "$MID" | grep -oE 'owl\.py:[0-9]+')"
CLR=$(g rev-parse HEAD); printf 'hoot\nswoop\nkey = "%s"\n++ nest = "%s"\ndive\n' "$token" "$token" > "$R/owl.py"; g commit -qam "feat: nest"
o=$(g config color.diff always; g config diff.noprefix true; bash "$G" secrets "$R" "$CLR")
g config --unset color.diff; g config --unset diff.noprefix
assert "color, noprefix and an added line that reads like a file header change nothing" "owl.py:4" "$(grep -oE 'owl\.py:[0-9]+' <<<"$o" | tr '\n' ' ' | sed 's/ $//')"
SP=$(g rev-parse HEAD); printf 'nest = 1\n\nkey = "%s"\n' "$token" > "$R/my nést.py"; g add . && g commit -qm "feat: nest"
o=$(g config diff.suppressBlankEmpty true; bash "$G" secrets "$R" "$SP"); g config --unset diff.suppressBlankEmpty
assert "a path with a space or non-ASCII, after a blank line, is named right" "1" "$(grep -c 'my nést.py:3' <<<"$o")"
assert "only lines added since the base count" "0" "$(bash "$G" secrets "$R" HEAD >/dev/null; echo $?)"

E="$T/perch"; git init -q "$E"; e() { git -C "$E" -c user.email=owl@nest.test -c user.name=owl "$@"; }
seq 40 | sed 's/^/feather /' > "$E/owl.py"; printf 'nest\n' > "$E/hawk.py"; e add . && e commit -qm "feat: feathers"; EB=$(e rev-parse HEAD)
sed -i.bak 's/^feather 30$/feather thirty/' "$E/owl.py" && rm "$E/owl.py.bak"; e commit -qam "fix: thirty"
assert "a flagged ask far from every fix is independent" "0" "$(bash "$G" entangled "$E" "$EB" owl.py:5 hawk.py:1 >/dev/null; echo $?)"
o=$(bash "$G" entangled "$E" "$EB" owl.py:5 owl.py:22); rc=$?
assert "a flagged ask within 10 lines of a fix is entangled, and named" "1:1:0" "$rc:$(grep -c 'owl.py:22' <<<"$o"):$(grep -c 'owl.py:5' <<<"$o")"
EQ=$(e rev-parse HEAD); printf 'select 1;\n-- drop me\n' > "$E/q.sql"; seq 60 | sed 's/^/row /' >> "$E/q.sql"; e add . && e commit -qm "feat: rows"; EQ=$(e rev-parse HEAD)
sed -i.bak -e '/^-- drop me$/d' -e 's/^row 50$/row fifty/' "$E/q.sql" && rm "$E/q.sql.bak"; e commit -qam "fix: fifty"
assert "a deleted '-- ' line is no file header: a fix after it still counts" "1" "$(bash "$G" entangled "$E" "$EQ" q.sql:52 >/dev/null; echo $?)"
assert "a flagged ask with no line can't be placed: a setup problem, not independent" "2" "$(bash "$G" entangled "$E" "$EB" owl.py >/dev/null; echo $?)"

mkdir -p "$T/bin"; printf '#!/bin/sh\ncat "%s/freeze"\n' "$T" > "$T/bin/docker"; chmod +x "$T/bin/docker"
printf 'Flask==3.0.0\nweasy_print==62.3\nargparse==1.4.0 # backport\n' > "$R/requirements.txt"
printf 'flask==3.0.0\nweasy-print==61.0\n' > "$T/freeze"
o=$(PATH="$T/bin:$PATH" bash "$G" stale "$R" owl-image); rc=$?
assert "an image behind requirements.txt stops the tests, naming the package" "1:1" "$rc:$(grep -c 'owl-image differs from requirements.txt (weasy-print)' <<<"$o")"
printf 'Flask==3.0.0\nweasy_print==61.0\n' > "$R/requirements.txt"; git -C "$R" add requirements.txt; g commit -qm "chore: pins"; PINNED=$(g rev-parse HEAD)
printf 'Flask==3.0.0\nweasy_print==60.0\n' > "$R/requirements.txt"
o=$(PATH="$T/bin:$PATH" bash "$G" stale "$R" owl-image "$PINNED"); rc=$?
assert "a branch only behind a base the image matches passes, and says the post-rebase check decides" "0:1" "$rc:$(grep -c 'behind .*, which owl-image matches' <<<"$o")"
printf 'flask==3.0.0\nweasy-print==59.0\n' > "$T/freeze"
assert "an image behind both the branch and the base still stops" "1" "$(PATH="$T/bin:$PATH" bash "$G" stale "$R" owl-image "$PINNED" >/dev/null; echo $?)"
printf 'Flask==3.0.0\nweasy_print==62.3\nargparse==1.4.0 # backport\n' > "$R/requirements.txt"
printf 'flask==3.0.0\nweasy-print==62.3\n' > "$T/freeze"
assert "a matching image passes; names are compared normalized, a stdlib backport skipped" "0" "$(PATH="$T/bin:$PATH" bash "$G" stale "$R" owl-image >/dev/null; echo $?)"
rm "$R/requirements.txt"
assert "a repo with no requirements.txt has nothing to compare" "0" "$(PATH="$T/bin:$PATH" bash "$G" stale "$R" owl-image >/dev/null; echo $?)"
printf '#!/bin/sh\nexit 125\n' > "$T/bin/docker"; printf 'x==1\n' > "$R/requirements.txt"
assert "an image docker can't run is a setup problem, not a pass" "2" "$(PATH="$T/bin:$PATH" bash "$G" stale "$R" owl-image >/dev/null; echo $?)"

echo "  --- $pass passed, $fail failed ---"
[ "$fail" -eq 0 ]
