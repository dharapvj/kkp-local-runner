#! /bin/bash
# Checks run before any cluster is touched. Meant to be sourced; requires
# lib/common.sh, lib/fetch.sh, lib/guard.sh, lib/secrets.sh.

# preflight_config: VERSION must be a release tag or commit sha.
preflight_config() {
  if [ -z "${VERSION:-}" ]; then
    echo "Error: VERSION is not set (config.env or environment), e.g. VERSION=v2.31.4." >&2
    return 1
  fi
  classify_version "$VERSION" >/dev/null || return 1
  if [ -n "${KIND_CPUS:-}" ] && ! cpu_limit_valid "$KIND_CPUS"; then
    echo "Error: KIND_CPUS must be a positive number (e.g. 8 or 4.5), got '${KIND_CPUS}'." >&2
    return 1
  fi
  if [ -n "${USERCLUSTER:-}" ]; then
    valid_cluster_name "$USERCLUSTER" || { echo "Error: USERCLUSTER is not a valid cluster name." >&2; return 1; }
  fi
}

# preflight_secrets <root> <secrets_file>: secret-bearing paths must be
# gitignored and the secrets file complete.
preflight_secrets() {
  local root="$1" file="$2"
  assert_gitignored "$root" secrets/secrets.env .rendered/x .cache/x config.env kkp-local-kubeconfig || return 1
  load_secrets "$file" || return 1
  check_required_secrets
}

# preflight_host: required binaries (fatal) and host tuning (warnings with the
# exact fix, see the old kind-install/HANDOFF.md).
preflight_host() {
  require_bins kind helm kubectl podman curl || return 1
  if ! mountpoint -q /sys/fs/bpf 2>/dev/null; then
    echodate "WARNING: /sys/fs/bpf is not mounted; fix: sudo mount -t bpf bpf /sys/fs/bpf"
  fi
  local switches=""
  if [ "${SEED_MLA:-false}" = true ]; then switches+="SEED_MLA "; fi
  if [ "${USERCLUSTER_MLA:-false}" = true ]; then switches+="USERCLUSTER_MLA "; fi
  if [ -n "${USERCLUSTER:-}" ]; then switches+="USERCLUSTER "; fi
  if [ -n "$switches" ] && declare -F memory_warning >/dev/null; then
    # shellcheck disable=SC2086  # word-splitting the switch list is intended
    memory_warning "$(memory_available_mb)" "$(memory_needed_mb "$(memory_estimate_mb $switches)")" "${switches% }"
  fi
  local pids conf="${KKP_CONTAINERS_CONF:-/etc/containers/containers.conf}"
  # `|| true`: absent conf files make grep fail, which must not abort `up`.
  pids="$(grep -hs '^pids_limit' "$conf" "${conf%.conf}.conf.d"/*.conf 2>/dev/null | tail -n1 | tr -dc '0-9' || true)"
  if [ -z "$pids" ] || [ "$pids" -lt 16384 ]; then
    echodate "WARNING: podman pids_limit < 16384; fix: set 'pids_limit = 16384' under [containers] in /etc/containers/containers.conf"
  fi
}
