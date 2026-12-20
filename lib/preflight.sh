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
  if [ "$(classify_version "$VERSION")" = dev ] && [ "${EDITION:-ce}" != ee ]; then
    echo "Error: a local build (VERSION=${VERSION}) is an Enterprise Edition build; set EDITION=ee (and see secrets/imagepullsecret.json.example)." >&2
    return 1
  fi
  # The dashboard has its own repository and its own image tags. A release tag's operator knows the matching
  # dashboard tag; a commit sha's does not necessarily, so the dashboard commit must be named (it becomes
  # spec.ui.dockerTag).
  if [ "$(classify_version "$VERSION")" = sha ] && [ -z "${DASHBOARD_VERSION:-}" ]; then
    echo "Error: VERSION is a commit sha, so DASHBOARD_VERSION must name the dashboard image too (the full 40-char commit sha of a quay.io/kubermatic/dashboard[-ee] image built by the dashboard CI, e.g. the head of its main branch)." >&2
    return 1
  fi
  if [ -n "${DASHBOARD_VERSION:-}" ]; then
    local dk
    dk="$(classify_version "$DASHBOARD_VERSION" 2>/dev/null)" || dk=""
    if [ "$dk" = tag ] || { [ "$dk" = sha ] && [ "${#DASHBOARD_VERSION}" -eq 40 ]; }; then :; else
      echo "Error: DASHBOARD_VERSION '${DASHBOARD_VERSION}' must be a dashboard release tag (v2.31.0) or a full 40-char commit sha." >&2
      return 1
    fi
  fi
  if [ -n "${EDITION:-}" ] && ! valid_edition "$EDITION"; then
    echo "Error: EDITION must be ce or ee, got '${EDITION}'." >&2
    return 1
  fi
  local pv http="${HOST_HTTP_PORT:-80}" https="${HOST_HTTPS_PORT:-443}"
  for pv in HOST_HTTP_PORT HOST_HTTPS_PORT; do
    if [ -n "${!pv:-}" ] && ! valid_port "${!pv}"; then
      echo "Error: ${pv} must be a port number between 1 and 65535, got '${!pv}'." >&2
      return 1
    fi
  done
  if [ "$http" = "$https" ]; then
    echo "Error: HOST_HTTP_PORT and HOST_HTTPS_PORT must be different (both are ${http})." >&2
    return 1
  fi
  if ! ports_are_default "$http" "$https" && [ -z "${DOMAIN:-}" ]; then
    echo "Error: non-default HOST_HTTP_PORT/HOST_HTTPS_PORT need DOMAIN set to the public hostname your reverse proxy serves on 443 (the dashboard URLs carry no port, so the auto-detected nip.io name would not work)." >&2
    return 1
  fi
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
  check_required_secrets || return 1
  check_second_user
}

# preflight_host: the shared prerequisite checks (lib/prereqs.sh); a FAIL stops `up`,
# WARNs are shown and the run continues.
preflight_host() {
  local out rc=0
  out="$(prereqs_check)" || rc=$?
  grep -E '^(WARN|FAIL)' <<<"$out" || true
  return "$rc"
}
