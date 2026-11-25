#! /bin/bash
source "$(dirname "$0")/lib.sh"
root="$(cd "$(dirname "$0")/.." && pwd)"

stubs="$(mktemp -d)"
for b in kind helm kubectl podman curl; do
  printf '#!/bin/sh\nexit 0\n' >"$stubs/$b"
  chmod +x "$stubs/$b"
done

# preflight_host must survive strict mode when the podman conf files are absent
# (a failing grep inside the pids_limit probe used to kill the whole script).
out="$(PATH="$stubs:$PATH" KKP_CONTAINERS_CONF=/nonexistent bash -c '
  set -euo pipefail
  source "'"$root"'/lib/common.sh"; source "'"$root"'/lib/preflight.sh"
  preflight_host; echo reached-end' 2>&1)"
assert_contains "$out" "reached-end" "preflight_host survives set -euo pipefail without conf files"
assert_contains "$out" "pids_limit" "missing pids_limit warns"

rm -rf "$stubs"
finish
