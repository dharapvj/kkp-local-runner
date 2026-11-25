#! /bin/bash
#
# Local KKP (2.31+) on kind via kubermatic-installer. See README.md.
#   ./kkp-local.sh up|down|status

set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

for lib in common guard fetch registry kind domain secrets install preflight; do
  # shellcheck disable=SC1090
  source "${ROOT}/lib/${lib}.sh"
done

CONFIG_FILE="${KKP_CONFIG_FILE:-${ROOT}/config.env}"
SECRETS_FILE="${KKP_SECRETS_FILE:-${ROOT}/secrets/secrets.env}"
KIND_CLUSTER_NAME="kkp-local"
KUBECONFIG_FILE="${ROOT}/kkp-local-kubeconfig"
RENDERED_DIR="${ROOT}/.rendered"
CACHE_DIR="${ROOT}/.cache"

usage() {
  echo "Usage: $0 {up|down|status}" >&2
  exit 1
}

[ $# -eq 1 ] || usage
case "$1" in up | down | status) ;; *) usage ;; esac

if [ -f "$CONFIG_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  set +a
fi
RECREATE_CLUSTER="${RECREATE_CLUSTER:-true}"

# Rootful podman is required (cilium in user clusters needs the host's initial
# user namespace; see the old kind-install/HANDOFF.md). KKP_SKIP_SUDO is for tests.
if [ "$(id -u)" -ne 0 ] && [ -z "${KKP_SKIP_SUDO:-}" ]; then
  echo "Re-executing as root (rootful podman needed)."
  exec sudo -E "$0" "$@"
fi

hand_back_kubeconfig() {
  if [ -n "${SUDO_USER:-}" ] && [ -f "$KUBECONFIG_FILE" ]; then
    chown "$SUDO_USER" "$KUBECONFIG_FILE"
  fi
}

cmd_up() {
  preflight_config
  preflight_secrets "$ROOT" "$SECRETS_FILE"
  KKP_DOMAIN="$(detect_domain)"
  export KKP_DOMAIN
  preflight_host
  # cilium's eBPF maps need more locked memory than the default hard limit.
  ulimit -H -l unlimited 2>/dev/null || true
  export KIND_EXPERIMENTAL_PROVIDER=podman

  echodate "Installing KKP ${VERSION} at https://${KKP_DOMAIN}"
  ensure_registry_mirrors
  local kkp_dir
  kkp_dir="$(fetch_kkp "$VERSION" "$CACHE_DIR")"
  create_kind_cluster "$KIND_CLUSTER_NAME" "$KUBECONFIG_FILE" "$RECREATE_CLUSTER"

  rm -rf "$RENDERED_DIR"
  render_templates "${ROOT}/templates/2.31" "$RENDERED_DIR"

  # The installer blocks at Gateway readiness until the CA issuer exists.
  install_issuers_when_ready "$KUBECONFIG_FILE" "$RENDERED_DIR" &
  local issuer_pid=$!
  if ! deploy_master "${kkp_dir}/kubermatic-installer" "${kkp_dir}/charts" "$KUBECONFIG_FILE" "$RENDERED_DIR"; then
    kill "$issuer_pid" 2>/dev/null || true
    return 1
  fi
  wait "$issuer_pid"

  patch_coredns_for_domain "$KUBECONFIG_FILE" "$KKP_DOMAIN"
  apply_seed "${kkp_dir}/kubermatic-installer" "$KUBECONFIG_FILE" "$RENDERED_DIR"
  wait_seed_healthy "$KUBECONFIG_FILE" 10m
  hand_back_kubeconfig

  cat <<EOT

KKP ${VERSION} is up.
  Dashboard : https://${KKP_DOMAIN}   (self-signed CA: accept the warning)
  Login     : ${DASHBOARD_LOGIN_EMAIL} / the password you hashed into secrets.env
  Kubeconfig: ${KUBECONFIG_FILE}
EOT
}

cmd_down() {
  export KIND_EXPERIMENTAL_PROVIDER=podman
  delete_kind_cluster "$KIND_CLUSTER_NAME"
  rm -rf "$KUBECONFIG_FILE" "$RENDERED_DIR"
  echodate "Cluster removed. Registry mirrors are kept (remove with: podman rm -f kind-registry-{docker,quay,registryk8s,ghcr})."
}

cmd_status() {
  if [ ! -f "$KUBECONFIG_FILE" ]; then
    echo "No cluster (${KUBECONFIG_FILE} missing)."
    return 0
  fi
  echo "Domain : $(detect_domain 2>/dev/null || echo unknown)"
  kubectl --kubeconfig "$KUBECONFIG_FILE" get seed -n kubermatic 2>&1 || true
  kubectl --kubeconfig "$KUBECONFIG_FILE" get pods -A --no-headers 2>/dev/null | grep -vcE ' (Running|Completed) ' | sed 's/^/Pods not Running\/Completed: /' || true
}

"cmd_$1"
