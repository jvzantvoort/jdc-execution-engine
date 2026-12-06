#!/bin/sh
# Runs that don't reach the end of the playbook must still export their trace:
# a failing task, SIGTERM and SIGINT during a hung task (with and without
# streaming), and a fatal error after the first play. The exit code must be
# the same as without tracing. Runs inside the image (see `make test`).
set -eu
P=/runner/project
SPANS=/tmp/spans.json
export ANSIBLE_OPENTELEMETRY_STORE_SPANS_IN_FILE=$SPANS
verify() { python3.12 $P/verify_interrupted.py $SPANS "$@"; }

# expect_rc NAME WANT GOT
expect_rc() {
    [ "$3" -eq "$2" ] || { cat /tmp/out; echo "FAIL: $1: exit code $3, expected $2"; exit 1; }
}

echo "== failing task: the trace is exported at the end of the run as usual"
rm -f $SPANS
rc=0; ansible-playbook $P/fail.yml > /tmp/out 2>&1 || rc=$?
expect_rc fail 2 $rc
verify ERROR "Task before the failure=OK" "Failing task=ERROR"

# signal SIGNAL EXPECTED_RC: hang in stream.yml, send SIGNAL, check the trace so far
signal() {
    rm -f $SPANS
    ansible-playbook $P/stream.yml > /tmp/out 2>&1 &
    pid=$!
    i=0
    until grep -q "TASK \[Hang\]" /tmp/out; do
        i=$((i + 1)); [ $i -le 60 ] || { cat /tmp/out; echo "FAIL: SIG$1: hang not reached"; exit 1; }
        sleep 0.5
    done
    sleep 1
    kill -s "$1" $pid
    rc=0; wait $pid || rc=$?
    expect_rc "SIG$1" "$2" $rc
    verify "ERROR:interrupted by SIG$1" "Quick task before the hang=OK" \
        "Hang=ERROR:task did not finish: interrupted by SIG$1"
}
for stream in false true; do
    export ANSIBLE_OPENTELEMETRY_STREAM_SPANS=$stream
    echo "== SIGTERM during a hung task (streaming: $stream)"
    signal TERM 143
    echo "== SIGINT during a hung task (streaming: $stream)"
    signal INT 99
done
unset ANSIBLE_OPENTELEMETRY_STREAM_SPANS

echo "== fatal error after the first play"
rm -f $SPANS
rc=0; ansible-playbook $P/fatal.yml > /tmp/out 2>&1 || rc=$?
expect_rc fatal 4 $rc
verify "ERROR:ansible-playbook exited before the end of the playbook" "Task before the fatal error=OK"

echo "OK: failed and interrupted runs export their trace"
