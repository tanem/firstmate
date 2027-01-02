#!/bin/bash
# Live driver: runs the real bin/fm-remote-job-worker.sh from a disposable code
# copy against a disposable account home and queue.
# usage: takeover-driver.sh <label> <code-tree> <work-dir> <scenario>
set -u
LABEL=$1 CODE=$2 W=$3 SCENARIO=$4
mkdir -p "$W"; W=$(cd "$W" && pwd -P)
ROOT=$W/root; ACCT=$W/account; RHOME=$W/home; STATE=$W/queue; SHIM=$W/shim
mkdir -p "$ROOT/bin" "$ACCT" "$RHOME" "$SHIM"; chmod 700 "$ACCT"
cp "$CODE"/bin/fm-remote-job-lib.sh "$CODE"/bin/fm-remote-job-worker.sh "$ROOT/bin/"
echo fixture > "$ROOT/AGENTS.md"
cat > "$ROOT/bin/fm-demo-job.sh" <<'SH'
#!/bin/bash
echo started > "$1"; sleep "$2"; echo finished > "$1"; echo "job output ok"
SH
chmod +x "$ROOT/bin/"*.sh
git -C "$ROOT" init -q -b main
git -C "$ROOT" add . && git -C "$ROOT" -c user.email=t@example.com -c user.name=t commit -qm fixture
export FM_REMOTE_JOB_STATE_ROOT=$STATE FM_ROOT_OVERRIDE=$ROOT FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux
. "$ROOT/bin/fm-remote-job-lib.sh"
LOCK=$STATE/worker.lock
PIDS=()
say() { printf '[%s] %s\n' "$LABEL" "$*"; }
start() { # <name> [path-prefix]; sets STARTED
  HOME=$ACCT PATH="${2:+$2:}$PATH" "$ROOT/bin/fm-remote-job-worker.sh" --serve >"$W/$1.log" 2>&1 &
  STARTED=$!; PIDS+=("$STARTED")
}
# Keep finished children reaped so liveness means a running process.
alive() { local s; s=$(/bin/ps -p "$1" -o state= 2>/dev/null) && [ -n "$s" ] && [[ "$s" != *Z* ]]; }
owner() { cat "$LOCK/pid" 2>/dev/null || echo none; }
wait_for() { # <tries of 0.05s> <command...>
  local n=$1; shift
  while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 0.05; n=$((n-1)); done; return 1
}
serving() { [ "$(owner)" = "$1" ] && [ "$(cat "$STATE/worker.pid" 2>/dev/null)" = "$1" ] && [ -f "$STATE/worker.ready" ]; }
any_serving() { local o; o=$(owner); [ "$o" != none ] && alive "$o" && serving "$o"; }
age_lock() { touch -c -t 200001010000 "$LOCK"; [ ! -f "$STATE/worker.ready" ] || touch -t 200001010000 "$STATE/worker.ready"; }
stage() { # <marker> <seconds>; sets JOB
  fm_remote_job_stage "$ACCT" "$ROOT" "$RHOME" fm-demo-job.sh "$1" "$2" </dev/null >/dev/null || { say "stage failed: $FM_REMOTE_JOB_ERROR"; exit 2; }
  JOB=$FM_REMOTE_JOB_ID
}
crash_worker() { # start a real worker, prove it serves, SIGKILL it
  start crashed; CRASHED=$STARTED
  wait_for 400 serving "$CRASHED" || { say "initial worker never served: $(cat "$W/crashed.log")"; exit 2; }
  kill -KILL "$CRASHED"; wait "$CRASHED" 2>/dev/null
  sleep 1.5   # its heartbeat process notices and stops
  age_lock    # stands in for waiting out the 10 s freshness window
  say "worker $CRASHED SIGKILLed; abandoned lock left behind naming pid $(owner)"
}
finish() {
  local p
  for p in "${PIDS[@]}"; do alive "$p" && kill -TERM "$p" 2>/dev/null; done
  sleep 1
  for p in "${PIDS[@]}"; do alive "$p" && kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
}
trap finish EXIT
live_list() { local p out=; for p in "$@"; do alive "$p" && out="$out $p"; done; echo ${out:-none}; }
hold_shim() { # <tool>: block the first call touching the worker lock while hold exists
  local real; real=$(command -v "$1")
  cat > "$SHIM/$1" <<SH
#!/bin/bash
case "\$*" in *worker.lock/pid*|*worker.lock)
  if [ -e '$W/hold' ]; then : > '$W/held'; while [ -e '$W/hold' ]; do sleep 0.05; done; fi ;;
esac
exec '$real' "\$@"
SH
  chmod +x "$SHIM/$1"; : > "$W/hold"
}
job_result() { # <timeout-s>
  local code
  FM_REMOTE_JOB_EXIT=
  fm_remote_job_wait "$ACCT" "$JOB" >/dev/null 2>"$W/wait.err"; code=$?
  say "job $JOB finished: wait=$code exit=${FM_REMOTE_JOB_EXIT:-?}"
  [ "${FM_REMOTE_JOB_EXIT:-}" = 0 ]
}
leftovers() { ls -A "$STATE" | grep '^worker\.takeover' || true; }
verdict() { if [ "$1" -eq 0 ]; then say "RESULT: OK - $2"; else say "RESULT: VIOLATION - $2"; fi; }

case "$SCENARIO" in
single)   # one replacement after a crash serves the queue
  crash_worker; start repl; R=$STARTED
  wait_for 600 serving "$R"; rc=$?
  say "lock owner now $(owner), replacement is $R"
  stage "$W/marker" 1; job_result || rc=1
  [ -z "$(leftovers)" ] || { say "mutex leftovers: $(leftovers)"; rc=1; }
  verdict $rc "single replacement takes over and runs a job" ;;
paused)   # A is paused at the instant it starts removing; B arrives
  crash_worker; hold_shim rm
  start A "$SHIM"; A=$STARTED
  wait_for 600 test -e "$W/held" || { say "A never reached removal"; exit 2; }
  say "worker A=$A paused just before deleting the abandoned lock"
  start B; B=$STARTED
  if wait_for 100 serving "$B"; then
    say "worker B=$B took the lock while A was paused mid-removal"
    stage "$W/marker" 12; wait_for 200 test -e "$W/marker"; say "B started job $JOB"
  else say "worker B=$B is still waiting for A (lock pid $(owner))"; JOB=; fi
  rm -f "$W/hold"; say "A released"
  wait_for 600 any_serving; sleep 4
  L=$(live_list "$A" "$B"); say "workers running after release: $L; lock owner: $(owner)"
  rc=0; [ "$(echo $L | wc -w | tr -d ' ')" = 1 ] && [ "$L" = "$(owner)" ] || rc=1
  [ -n "$JOB" ] || stage "$W/marker" 2
  job_result || rc=1
  verdict $rc "exactly one worker serves and the job completes" ;;
killed)   # A dies holding the mutex mid-removal; B must still recover
  crash_worker; hold_shim rmdir
  start A "$SHIM"; A=$STARTED
  wait_for 600 test -e "$W/held" || { say "A never reached removal"; exit 2; }
  say "A=$A paused between deleting the owner record and the lock directory; mutex: $(leftovers | tr '\n' ' ')"
  kill -KILL "$A" $(pgrep -P "$A"); wait "$A" 2>/dev/null; rm -f "$W/hold"; sleep 0.5   # its paused rmdir dies with it
  say "abandoned lock still present: $(ls -ld "$LOCK" | cut -c1-10), files: $(ls -A "$LOCK" | wc -l | tr -d ' ')"
  age_lock
  say "A SIGKILLed while holding the mutex; left: $(leftovers | tr '\n' ' ')"
  start B; B=$STARTED
  wait_for 800 serving "$B"; rc=$?
  say "lock owner $(owner), B=$B, log: $(cat "$W/B.log")"
  stage "$W/marker" 1; job_result || rc=1
  say "mutex leftovers after recovery: $(leftovers | tr '\n' ' ')"
  verdict $rc "replacement recovers from a worker that died holding the mutex" ;;
quarantine) # an unresolved quarantine with live recorded work is never removed
  start Q; Q=$STARTED; wait_for 400 serving "$Q"
  stage "$W/marker" 40; wait_for 200 test -e "$W/marker"
  kill -KILL "$Q"; wait "$Q" 2>/dev/null; sleep 1.5
  (umask 077; echo 'active execution could not be confirmed stopped' > "$LOCK/quarantine"); age_lock
  say "crashed worker's job still running, lock quarantined"
  start B; B=$STARTED; wait "$B"; rc=$?
  say "replacement exit=$rc: $(cat "$W/B.log")"
  ok=0; [ "$rc" = 75 ] && [ -f "$LOCK/quarantine" ] || ok=1
  for f in supervisor group; do p=$(cat "$STATE/jobs/$JOB/.claim/$f" 2>/dev/null); [ "$f" = group ] && p=-$p; kill -KILL -- "$p" 2>/dev/null; done
  verdict $ok "quarantined lock left in place" ;;
stampede) # many replacements at once, no instrumentation
  rounds=${5:-8}; n=${6:-6}; bad=0
  for r in $(seq 1 "$rounds"); do
    crash_worker >/dev/null; WS=()
    for i in $(seq 1 "$n"); do start "r$r-$i"; WS+=("$STARTED"); done
    wait_for 800 any_serving; stage "$W/marker-$r" 3
    job_result > "$W/jr"; jr=$?
    L=$(live_list "${WS[@]}"); cnt=0; [ "$L" = none ] || cnt=$(echo $L | wc -w | tr -d ' ')
    err=$(cat "$W"/r$r-*.log | sort | uniq -c | tr '\n' ';')
    s=ok; { [ "$cnt" = 1 ] && [ "$L" = "$(owner)" ] && [ "$jr" = 0 ]; } || { s=BAD; bad=$((bad+1)); }
    say "round $r: $n replacements -> running: $L; owner $(owner); $(sed 's/.*finished: //' "$W/jr"); $s ${err:+stderr: $err}"
    for p in "${WS[@]}"; do alive "$p" && kill -TERM "$p"; done
    for p in "${WS[@]}"; do wait "$p" 2>/dev/null; done
  done
  say "mutex leftovers: $(leftovers | tr '\n' ' ')"
  verdict "$bad" "$bad of $rounds rounds broke single ownership" ;;
esac
