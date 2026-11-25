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

# preflight_host: the shared prerequisite checks (lib/prereqs.sh); a FAIL stops `up`,
# WARNs are shown and the run continues.
preflight_host() {
  local out rc=0
  out="$(prereqs_check)" || rc=$?
  grep -E '^(WARN|FAIL)' <<<"$out" || true
  return "$rc"
}
