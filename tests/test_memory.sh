#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/memory.sh"

tmp="$(mktemp)"
printf 'MemTotal:       12136448 kB\nMemFree:          100000 kB\nMemAvailable:    4194304 kB\n' >"$tmp"
assert_eq "4096" "$(KKP_MEMINFO="$tmp" memory_available_mb)" "MemAvailable converted to MiB"

out="$(memory_warning 3000 6000 "SEED_MLA USERCLUSTER_MLA")"; rc=$?
assert_eq "0" "$rc" "warning returns 0"
assert_contains "$out" "SEED_MLA" "names SEED_MLA"
assert_contains "$out" "USERCLUSTER_MLA" "names USERCLUSTER_MLA"
assert_contains "$out" "3000" "shows available"
out="$(memory_warning 8000 6000 "SEED_MLA")"; rc=$?
assert_eq "0" "$rc" "enough memory returns 0"
assert_eq "" "$out" "enough memory prints nothing"
assert_eq "6144" "$(KKP_MEM_NEEDED_MB="" memory_needed_mb 6144)" "needed falls back to the given default"
assert_eq "7000" "$(KKP_MEM_NEEDED_MB=7000 memory_needed_mb 6144)" "KKP_MEM_NEEDED_MB overrides"
# estimates (docs/memory-budget.md): base cluster + per-switch
assert_eq "2600" "$(memory_estimate_mb)" "base cluster only"
assert_eq "4100" "$(memory_estimate_mb SEED_MLA)" "base + seed MLA"
assert_eq "4000" "$(memory_estimate_mb USERCLUSTER_MLA)" "base + user-cluster MLA"
assert_eq "5100" "$(memory_estimate_mb USERCLUSTER)" "base + user cluster"
assert_eq "8000" "$(memory_estimate_mb SEED_MLA USERCLUSTER_MLA USERCLUSTER)" "everything"
rm -f "$tmp"
finish
