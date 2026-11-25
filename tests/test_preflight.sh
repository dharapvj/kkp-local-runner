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

# memory warning appears only when a switch is on and memory is short
mem="$(mktemp)"; printf 'MemAvailable: 1048576 kB\n' >"$mem"
# shellcheck disable=SC2016
run_pf() { PATH="$stubs:$PATH" KKP_CONTAINERS_CONF=/nonexistent KKP_MEMINFO="$mem" bash -c '
  set -euo pipefail
  for l in common memory preflight; do source "'"$root"'/lib/$l.sh"; done
  preflight_host' 2>&1; }
assert_contains "$(SEED_MLA=true run_pf)" "only 1024 MiB" "low-memory warning when SEED_MLA is on"
assert_eq "0" "$(SEED_MLA=false run_pf | grep -c 'MiB memory')" "no memory warning with all switches off"
rm -f "$mem"

rm -rf "$stubs"
finish
