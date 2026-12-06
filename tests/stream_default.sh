#!/bin/sh
# Streaming defaults to on for AWX jobs (JOB_ID and AWX_HOST set) and off
# elsewhere; an explicit ANSIBLE_OPENTELEMETRY_STREAM_SPANS wins either way.
# The trace must look the same as without streaming. Runs inside the image
# (see `make test`).
set -eu
P=/runner/project
SPANS=/tmp/spans.json
export ANSIBLE_OPENTELEMETRY_STORE_SPANS_IN_FILE=$SPANS
AWX="JOB_ID=4242 AWX_HOST=https://awx.example.com"

# case NAME WANT(on|off) [VAR=value ...]
case_() {
    name=$1 want=$2
    shift 2
    rm -f $SPANS /tmp/jdc_traceparent
    if ! env "$@" ansible-playbook -vvv $P/test.yml > /tmp/out 2>&1; then
        cat /tmp/out; echo "FAIL: $name: playbook failed"; exit 1
    fi
    if grep -q "jdc_opentelemetry: streaming task spans" /tmp/out; then got=on; else got=off; fi
    [ "$got" = "$want" ] || { echo "FAIL: $name: streaming $got, expected $want"; exit 1; }
    python3.12 $P/verify_spans.py $SPANS --no-parent --outbound /tmp/jdc_traceparent > /tmp/verify || {
        cat /tmp/verify; echo "FAIL: $name: spans"; exit 1; }
    echo "OK: $name: streaming $got"
}

case_ "not AWX, default" off
# shellcheck disable=SC2086
case_ "AWX job, default" on $AWX
# shellcheck disable=SC2086
case_ "AWX job, explicitly off" off $AWX ANSIBLE_OPENTELEMETRY_STREAM_SPANS=false
case_ "not AWX, explicitly on" on ANSIBLE_OPENTELEMETRY_STREAM_SPANS=yes
# shellcheck disable=SC2086
case_ "AWX job, explicit auto" on $AWX ANSIBLE_OPENTELEMETRY_STREAM_SPANS=auto
case_ "not AWX, invalid value falls back to auto" off ANSIBLE_OPENTELEMETRY_STREAM_SPANS=maybe
grep -q "invalid stream_spans 'maybe'" /tmp/out || { cat /tmp/out; echo "FAIL: no warning for an invalid value"; exit 1; }

echo "OK: streaming on by default for AWX jobs only"
