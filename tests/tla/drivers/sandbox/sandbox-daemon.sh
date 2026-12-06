#!/bin/sh
spool=$1
echo $$ > "$spool/daemon.pid"

stop_tree() {
  for child in $(pgrep -P "$1" 2>/dev/null); do stop_tree "$child"; done
  kill -TERM "$1" 2>/dev/null
}
while :; do
  for request in "$spool"/job-*.cmd; do
    [ -e "$request" ] || continue
    job=${request%.cmd}
    [ -e "$job.started" ] && continue
    : > "$job.started"
    cwd=$(cat "$job.cwd")
    [ "$cwd" = - ] && cwd=./-
    command=$(cat "$request")
    ( CDPATH='' cd -- "$cwd" && exec perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' sh -c 'echo $$ > "$1"; sh -c "$2"; status=$?; echo $status > "$3"; exit $status' fxjob "$job.pid" "$command" "$job.status" ) &
  done
  for kill_request in "$spool"/job-*.kill; do
    [ -e "$kill_request" ] || continue
    job=${kill_request%.kill}
    [ -e "$job.killed" ] && continue
    : > "$job.killed"
    wrapper=$(cat "$job.pid" 2>/dev/null)
    [ -n "$wrapper" ] || continue
    for child in $(pgrep -P "$wrapper" 2>/dev/null); do stop_tree "$child"; done
  done
  sleep 0.05
done
