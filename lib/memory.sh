#! /bin/bash
# Low-memory warning for the optional stacks. Meant to be sourced.

# memory_estimate_mb [switches...]: MiB the enabled parts need (docs/memory-budget.md:
# measured working sets plus ~20% margin). The user-cluster figure is an estimate.
memory_estimate_mb() {
  local total=2600 sw
  for sw in "$@"; do
    case "$sw" in
      SEED_MLA) total=$((total + 1500)) ;;
      USERCLUSTER_MLA) total=$((total + 1400)) ;;
      USERCLUSTER) total=$((total + 2500)) ;;
    esac
  done
  echo "$total"
}

# memory_available_mb: MemAvailable in MiB (KKP_MEMINFO overrides the source, for tests).
memory_available_mb() {
  awk '/^MemAvailable:/ {print int($2/1024)}' "${KKP_MEMINFO:-/proc/meminfo}"
}

# memory_needed_mb <default_mb> (the estimate for the enabled switches): KKP_MEM_NEEDED_MB when set and non-empty, else the default.
memory_needed_mb() {
  echo "${KKP_MEM_NEEDED_MB:-$1}"
}

# memory_warning <available_mb> <needed_mb> <enabled_switches>: prints a warning
# naming the switches to turn off when memory is short; always returns 0.
memory_warning() {
  local avail="$1" needed="$2" switches="$3"
  if [ "$avail" -lt "$needed" ]; then
    echodate "WARNING: only ${avail} MiB memory available, the enabled stack(s) need about ${needed} MiB."
    echodate "  Enabled: ${switches}. Turn some off in config.env (SEED_MLA, USERCLUSTER_MLA, USERCLUSTER) or free memory (.wslconfig, stop other workloads)."
  fi
  return 0
}
