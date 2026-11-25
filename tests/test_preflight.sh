#! /bin/bash
# shellcheck disable=SC2317
source "$(dirname "$0")/lib.sh"
root="$(cd "$(dirname "$0")/.." && pwd)"

load() {
  for l in common platform memory prereqs preflight; do
    # shellcheck disable=SC1090
    source "${root}/lib/${l}.sh"
  done
}
load

# preflight_host shows only WARN/FAIL lines and passes the verdict through
prereqs_check() { printf 'ok: a - fine\nWARN: b - fix it\n'; return 0; }
out="$(preflight_host)"; rc=$?
assert_eq "0" "$rc" "WARN alone: preflight_host succeeds"
assert_contains "$out" "WARN: b - fix it" "WARN line shown"
assert_eq "0" "$(grep -c '^ok:' <<<"$out")" "ok lines hidden"

prereqs_check() { printf 'FAIL: kind - missing\nok: a - fine\n'; return 1; }
out="$(preflight_host)"; rc=$?
assert_eq "1" "$rc" "FAIL: preflight_host fails"
assert_contains "$out" "FAIL: kind - missing" "FAIL line shown"

# survives strict mode when there is nothing to print (phase 1 bug: a failing grep killed the script)
prereqs_check() { printf 'ok: a - fine\n'; return 0; }
out="$(bash -c "set -euo pipefail; $(declare -f prereqs_check); source '${root}/lib/preflight.sh'; preflight_host; echo reached-end" 2>&1)"
assert_contains "$out" "reached-end" "preflight_host survives set -euo pipefail with nothing to report"
finish
