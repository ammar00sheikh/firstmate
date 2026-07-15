#!/usr/bin/env bash
# Compatibility source for real-Herdr tests.
# The production owner of the isolation, refuse-default, teardown, and
# fleet-state tripwire contract is bin/fm-herdr-lab.sh.
set -u

HERDR_TEST_SAFETY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=bin/fm-herdr-lab.sh
. "$HERDR_TEST_SAFETY_DIR/bin/fm-herdr-lab.sh"

# Every real-Herdr test gates on `command -v herdr`, but an INSTALLED herdr is not a
# USABLE one: bin/fm-herdr-lab.sh's fleet-state tripwire requires a running `default`
# session, and refuses to prepare a lab without it ("fleet-state tripwire requires
# exactly one running default session"). With the herdr server down - the normal state
# on a machine where herdr was installed but never started - that refusal made every
# one of these suites FAIL rather than skip.
#
# CONTRIBUTING's contract is that a test needing a real optional backend "skips itself
# and prints the tool or environment gate needed to enable it, so the run-all loop is
# always safe". An installed-but-not-running herdr is exactly such an environment gate,
# so it is gated here, once, for every suite that sources this file. jq is required to
# read the state at all; without it the herdr adapter cannot run either.
if ! command -v jq >/dev/null 2>&1; then
  echo "skip: jq not found (required to read herdr session state)"
  exit 0
fi
if ! herdr session list --json 2>/dev/null \
  | jq -e '[.sessions[]? | select(.default == true and .running == true and .name == "default")] | length == 1' >/dev/null 2>&1; then
  echo "skip: herdr is installed but has no running 'default' session (start the herdr server to enable these tests)"
  exit 0
fi

herdr_refuse_if_default() { # <session>
  fm_herdr_lab_refuse_if_default "$1"
}

herdr_safe_stop_and_delete() { # <session>
  fm_herdr_lab_teardown "$1"
}
