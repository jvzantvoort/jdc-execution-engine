#!/usr/bin/env python3
"""Verify the spans of a run that failed or was interrupted.

Usage: verify_interrupted.py SPANS_FILE ROOT_STATUS [SPAN=STATUS ...]

  ROOT_STATUS  expected status of the root span: OK, ERROR or ERROR:<description>
  SPAN=STATUS  a span with this name and status must exist (same STATUS syntax)

All spans must be in one trace, with one root span and no span exported twice.
"""
import json
import sys


def status_matches(span, want):
    code, _, description = want.partition(":")
    status = span.get("status", {})
    return status.get("status_code") == code and (not description or status.get("description") == description)


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[0], encoding="utf-8") as fh:
        spans = json.load(fh)["spans"]
    for span in spans:
        print(f"  - {span['name']}: {span.get('status')}")
    problems = []
    if len({s["context"]["trace_id"] for s in spans}) != 1:
        problems.append("expected all spans in a single trace")
    if len({s["context"]["span_id"] for s in spans}) != len(spans) or len({s["name"] for s in spans}) != len(spans):
        problems.append("a span was exported twice")
    ids = {s["context"]["span_id"] for s in spans}
    roots = [s for s in spans if s.get("parent_id") not in ids]
    if len(roots) != 1:
        problems.append(f"expected one root span, got {[s['name'] for s in roots]}")
    elif not status_matches(roots[0], argv[1]):
        problems.append(f"root span {roots[0]['name']!r}: expected status {argv[1]}")
    for item in argv[2:]:
        name, want = item.rsplit("=", 1)
        if not any(s["name"] == name and status_matches(s, want) for s in spans):
            problems.append(f"no span {name!r} with status {want}")
    # Privacy defaults: no task args or results. Upstream does record a failed task's
    # error message as an "exception" event, which is what you need to see why it failed.
    if any(any(e.get("name") != "exception" for e in s.get("events", []))
           or any(k.startswith("ansible.task.args") for k in s.get("attributes", {})) for s in spans):
        problems.append("task args/results leaked into spans")
    for problem in problems:
        print(f"FAIL: {problem}", file=sys.stderr)
    if not problems:
        print(f"OK: {len(spans)} spans exported")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
