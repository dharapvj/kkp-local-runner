#! /bin/bash
#
# Local KKP (2.31+) on kind via kubermatic-installer. See README.md.
#   ./kkp-local.sh up|down|status
#   ./kkp-local.sh usercluster create|join|delete|tunnels <name> ...

# needs_sudo <args>: will this invocation re-execute itself as root? (`prereqs check` only reads the system and
# `remote` only talks to another host, so those run as the invoking user; KKP_SKIP_SUDO is for tests.)
needs_sudo() {
  [ $# -gt 0 ] && [ "$(id -u)" -ne 0 ] && [ -z "${KKP_SKIP_SUDO:-}" ] && [ "$1" != remote ] \
    && [ "$1" != build ] && ! { [ "$1" = prereqs ] && [ "${2:-}" = check ]; }
}

# `--sudo-preauth <args>`: only ask for the sudo password (on the terminal, not through any output filter),
# then exit. scripts/run-logged.sh calls this before it pipes the output through tee and the colour filter,
# which would hold back sudo's newline-less prompt until after the password is typed.
if [ "${1:-}" = --sudo-preauth ]; then
  shift
  if needs_sudo "$@"; then sudo -v || exit 1; fi
  exit 0
fi

set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

for lib in common guard fetch dev registry kind domain secrets install mla memory usercluster worker optional platform prereqs prereqs_install remote deps proxy edition preflight; do
  # shellcheck disable=SC1090
  source "${ROOT}/lib/${lib}.sh"
done

CONFIG_FILE="${KKP_CONFIG_FILE:-${ROOT}/config.env}"
SECRETS_FILE="${KKP_SECRETS_FILE:-${ROOT}/secrets/secrets.env}"
KIND_CLUSTER_NAME="kkp-local"
KUBECONFIG_FILE="${KKP_KUBECONFIG_FILE:-${ROOT}/kkp-local-kubeconfig}"
RENDERED_DIR="${ROOT}/.rendered"
CACHE_DIR="${ROOT}/.cache"

usage() {
  cat >&2 <<EOT
Usage: $0 {up|down|status}
       $0 usercluster versions
       $0 usercluster create|join|delete|kubeconfig <name>
       $0 usercluster tunnels <name> start|stop|status
       $0 registry ui|list|delete [--help]
       $0 prereqs check|install [--yes]
       $0 build [--fork <git-url>] [--ref <git-ref>]
       $0 remote <host> <command...> | attach | fetch | kubectl <args...>
EOT
  exit 1
}

case "${1:-}" in
  up | down | status) [ $# -eq 1 ] || usage ;;
  usercluster)
    case "${2:-}" in
      versions) [ $# -eq 2 ] || usage ;;
      create | join | delete | kubeconfig)
        [ $# -eq 3 ] || usage
        valid_cluster_name "$3" || exit 1
        ;;
      tunnels)
        [ $# -eq 4 ] || usage
        valid_cluster_name "$3" || exit 1
        case "$4" in start | stop | status) ;; *) usage ;; esac
        ;;
      *) usage ;;
    esac
    ;;
  build)
    shift
    BUILD_FORK="" BUILD_REF=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --fork) [ $# -ge 2 ] || usage; BUILD_FORK="$2"; shift 2 ;;
        --ref) [ $# -ge 2 ] || usage; BUILD_REF="$2"; shift 2 ;;
        *) usage ;;
      esac
    done
    [[ -z "$BUILD_REF" || "$BUILD_REF" =~ ^[A-Za-z0-9_][A-Za-z0-9._/@-]*$ ]] || { echo "Error: invalid --ref '${BUILD_REF}'." >&2; exit 1; }
    [[ -z "$BUILD_FORK" || "$BUILD_FORK" =~ ^[A-Za-z0-9_][A-Za-z0-9@:/._~-]*$ ]] || { echo "Error: invalid --fork '${BUILD_FORK}'." >&2; exit 1; }
    [ -z "$BUILD_FORK" ] || [ -n "$BUILD_REF" ] || { echo "Error: --fork needs --ref <branch>." >&2; exit 1; }
    set -- build
    ;;
  prereqs)
    case "${2:-}" in
      check) [ $# -eq 2 ] || usage ;;
      install) { [ $# -eq 2 ] || { [ $# -eq 3 ] && [ "$3" = --yes ]; }; } || usage ;;
      *) usage ;;
    esac
    ;;
  registry)
    case "${2:-}" in ui | list | delete) ;; *) usage ;; esac
    ;;
  remote)
    [ $# -ge 3 ] || usage
    valid_remote_host "$2" || { echo "Error: invalid remote host '${2}'." >&2; exit 1; }
    ;;
  *) usage ;;
esac

# config.env supplies defaults; variables already set in the environment win.
if [ -f "$CONFIG_FILE" ]; then
  env_overrides="$(for v in VERSION DOMAIN RECREATE_CLUSTER SEED_MLA USERCLUSTER_MLA USERCLUSTER USERCLUSTER_K8S_VERSION KIND_CPUS KIND_NODE_IMAGE REMOTE_DIR REMOTE_SSH_OPTS REMOTE_TMUX_SESSION PARALLEL_INSTALL INSTALL_RETRIES INSTALL_RETRY_SLEEP INSTALLER_BUILD_DEPS HOST_HTTP_PORT HOST_HTTPS_PORT EDITION ALLOW_EDITION_CHANGE KKP_SRC DEV_UI_TAG DASHBOARD_VERSION; do
    if [ -n "${!v+x}" ]; then printf '%s=%q\n' "$v" "${!v}"; fi
  done)"
  set -a
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  # shellcheck disable=SC1090
  source <(printf '%s' "$env_overrides")
  set +a
fi
RECREATE_CLUSTER="${RECREATE_CLUSTER:-false}"
# The Seed resource name (templates/2.31/seed.yaml.tmpl). The dashboard builds the user-cluster MLA
# URLs as <prefix>.<seed name>.<domain>, so the templates use it in those hostnames.
SEED_NAME=kubermatic
export SEED_NAME
# the kind node publishes these host ports (default 80/443; see README: reverse proxy)
export KKP_HOST_HTTP_PORT="${HOST_HTTP_PORT:-${KKP_HOST_HTTP_PORT:-80}}"
export KKP_HOST_HTTPS_PORT="${HOST_HTTPS_PORT:-${KKP_HOST_HTTPS_PORT:-443}}"
EDITION="${EDITION:-ce}"
PULL_SECRET_FILE="${KKP_PULL_SECRET_FILE:-${ROOT}/secrets/imagepullsecret.json}"
OVERLAY_FILE="${KKP_OVERLAY_FILE:-${ROOT}/secrets/kubermatic-overlay.yaml}"
SEED_MLA="${SEED_MLA:-false}"
USERCLUSTER_MLA="${USERCLUSTER_MLA:-false}"
USERCLUSTER="${USERCLUSTER:-}"

# Rootful podman is required (cilium in user clusters needs the host's initial
# user namespace; see the old kind-install/HANDOFF.md). KKP_SKIP_SUDO is for tests.
# `prereqs check` only reads the system, and `remote` only talks to another host,
# so those run as the invoking user.
if [ "$(id -u)" -ne 0 ] && [ -z "${KKP_SKIP_SUDO:-}" ] && [ "$1" != remote ] && [ "$1" != build ] && ! { [ "$1" = prereqs ] && [ "$2" = check ]; }; then
  echo "Re-executing as root (rootful podman needed)."
  # sudo's secure_path would drop user-local tool dirs, so pass PATH explicitly;
  # HOME=/root keeps helm/kind state out of the invoking user's home.
  # KKP_REMOTE_HOST is passed through `env` like PATH, so it does not depend on what sudo lets through
  extra_env=()
  [ -z "${KKP_REMOTE_HOST:-}" ] || extra_env+=("KKP_REMOTE_HOST=${KKP_REMOTE_HOST}")
  exec sudo -E env PATH="$PATH" HOME=/root ${extra_env[@]+"${extra_env[@]}"} "${ROOT}/kkp-local.sh" "$@"
fi
# Colour the output (errors red, warnings yellow) when it goes to a terminal: run this script again with
# its output piped through scripts/colorize.sh. Prompts are written to /dev/tty so the line filter cannot
# hold them back (lib/prereqs_install.sh). This sits AFTER the sudo re-exec on purpose: sudo's password prompt
# (no trailing newline) is written by the unfiltered outer process, so the line filter can never hold it back. KKP_COLOR=never / NO_COLOR turn it off, KKP_COLOR=always forces it.
# `remote` is never piped: its output is the remote machine's, already coloured there over the ssh terminal, and
# the remote sudo prompt travels through it.
if [ -z "${KKP_COLORIZED:-}" ] && [ -z "${NO_COLOR:-}" ] && [ "${KKP_COLOR:-auto}" != never ] && [ "${1:-}" != remote ] \
  && { [ -t 1 ] || [ "${KKP_COLOR:-}" = always ]; }; then
  export KKP_COLORIZED=1
  bash "${BASH_SOURCE[0]}" "$@" 2>&1 | bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/colorize.sh"
  exit "${PIPESTATUS[0]}"
fi

# Every kubectl call below passes --kubeconfig explicitly.
unset KUBECONFIG

hand_back_files() {
  hand_back_ownership "${SUDO_USER:-}" "$KUBECONFIG_FILE" "$RENDERED_DIR" "$CACHE_DIR" "${ROOT}"/*-admin.kubeconfig
}

cmd_up() {
  # also on failure: the user needs the kubeconfig to debug a half-installed cluster
  trap hand_back_files EXIT
  preflight_config
  # EE: the pull secret is checked before anything is touched, then injected into the config
  EDITION_EE=false
  if [ "$EDITION" = ee ]; then
    pull_secret_check "$PULL_SECRET_FILE"
    IMAGE_PULL_SECRET_JSON="$(pull_secret_compact "$PULL_SECRET_FILE")"
    EDITION_EE=true
    export IMAGE_PULL_SECRET_JSON
    # the quay pull-through mirror logs in with the same robot account, so the private EE
    # images can be pulled through (and cached by) it
    mapfile -t quay_creds < <(pull_secret_quay_credentials "$PULL_SECRET_FILE")
    if [ -z "${quay_creds[0]:-}" ] || [ -z "${quay_creds[1]:-}" ]; then
      echo "Error: no usable quay.io credentials (user and token) in ${PULL_SECRET_FILE}." >&2
      return 1
    fi
    export KKP_QUAY_PROXY_USER="${quay_creds[0]}" KKP_QUAY_PROXY_PASS="${quay_creds[1]}"
  else
    unset KKP_QUAY_PROXY_USER KKP_QUAY_PROXY_PASS
  fi
  export EDITION_EE
  preflight_secrets "$ROOT" "$SECRETS_FILE"
  KKP_DOMAIN="$(detect_domain)"
  export KKP_DOMAIN
  preflight_host
  # cilium's eBPF maps need more locked memory than the default hard limit.
  ulimit -H -l unlimited 2>/dev/null || true
  export KIND_EXPERIMENTAL_PROVIDER=podman

  echodate "Installing KKP ${VERSION} at https://${KKP_DOMAIN}"
  # a reused cluster must already run the wanted edition: checked BEFORE the mirrors or the
  # fetch change anything (switching editions changes the quay mirror's credentials)
  edition_guard_existing "$KIND_CLUSTER_NAME" "$EDITION" "$RECREATE_CLUSTER"
  ensure_registry_mirrors
  local kkp_dir
  kkp_dir="$(fetch_kkp "$VERSION" "$CACHE_DIR" "$EDITION" "$PULL_SECRET_FILE")"
  # the chart dependency archives ship inside the image; only a gap is ever downloaded
  ensure_chart_dependencies "${kkp_dir}/charts"
  if [ "$RECREATE_CLUSTER" != false ]; then
    teardown_user_clusters
  fi
  create_kind_cluster "$KIND_CLUSTER_NAME" "$KUBECONFIG_FILE" "$RECREATE_CLUSTER"
  edition_guard "$KUBECONFIG_FILE" "$EDITION"
  if [ "$(classify_version "$VERSION")" = dev ]; then
    dev_load_images "$KIND_CLUSTER_NAME" "${kkp_dir}/images.tar"
  fi
  apply_cpu_limit "${KIND_CLUSTER_NAME}-control-plane" "${KIND_CPUS:-}"
  # hand the kubeconfig back right away (not only at exit), so it can be used
  # for debugging while a long install is still running
  hand_back_files

  if [ "$(classify_version "$VERSION")" = dev ] && [ -z "${DASHBOARD_VERSION:-}" ]; then
    DASHBOARD_VERSION="$(dev_dashboard_tag "$kkp_dir")" || { echo "Error: ${kkp_dir} has no dashboard-tag; rebuild with ./kkp-local.sh build." >&2; return 1; }
  fi
  DASHBOARD_PIN=false
  [ -z "${DASHBOARD_VERSION:-}" ] || DASHBOARD_PIN=true
  export DASHBOARD_PIN DASHBOARD_VERSION="${DASHBOARD_VERSION:-}"
  rm -rf "$RENDERED_DIR"
  render_templates "${ROOT}/templates/2.31" "$RENDERED_DIR"
  # secret-bearing overlay (optional), superimposed on the KubermaticConfiguration last
  ee_pull_secret=""
  [ "$EDITION_EE" != true ] || ee_pull_secret="$IMAGE_PULL_SECRET_JSON"
  kubermatic_overlay_apply "${RENDERED_DIR}/kubermatic.yaml" "$OVERLAY_FILE" "$ee_pull_secret"
  # optional user overlay (gitignored): custom/*.yaml are extra helm values,
  # custom/*.yaml.tmpl may use __KKP_DOMAIN__ / __SECRET_*__ tokens
  if [ -d "${ROOT}/custom" ]; then
    render_templates "${ROOT}/custom" "${RENDERED_DIR}/custom"
  fi

  # The installer blocks at Gateway readiness until the CA issuer exists.
  install_issuers_when_ready "$KUBECONFIG_FILE" "$RENDERED_DIR" &
  ISSUER_PID=$!
  hand_back_files
  trap 'kill "$ISSUER_PID" 2>/dev/null || true; hand_back_files' EXIT
  if ! deploy_master "${kkp_dir}/kubermatic-installer" "${kkp_dir}/charts" "$KUBECONFIG_FILE" "$RENDERED_DIR" "${RENDERED_DIR}/custom"; then
    return 1
  fi
  if ! wait "$ISSUER_PID"; then
    echodate "Error: CA issuer setup failed (see messages above); the Gateway certificate cannot be issued."
    return 1
  fi

  # the operator decides every component's image: it must be the wanted edition's
  verify_edition_running "$KUBECONFIG_FILE" "$EDITION"

  patch_coredns_for_domain "$KUBECONFIG_FILE" "$KKP_DOMAIN"
  apply_seed "${kkp_dir}/kubermatic-installer" "$KUBECONFIG_FILE" "$RENDERED_DIR"
  wait_seed_healthy "$KUBECONFIG_FILE" 10m
  verify_version_running "$KUBECONFIG_FILE" "$VERSION" "${DASHBOARD_VERSION:-}"

  install_optional_parts "${kkp_dir}/kubermatic-installer" "${kkp_dir}/charts" "$KUBECONFIG_FILE" "$RENDERED_DIR" "${RENDERED_DIR}/custom"

  local dash_note="(self-signed CA: accept the warning)"
  ports_are_default "$KKP_HOST_HTTP_PORT" "$KKP_HOST_HTTPS_PORT" || dash_note="(through your reverse proxy, see below)"
  cat <<EOT

KKP ${VERSION} is up.
  Dashboard : https://${KKP_DOMAIN}   ${dash_note}
  Login     : ${DASHBOARD_LOGIN_EMAIL} / the password you hashed into secrets.env
  Kubeconfig: ${KUBECONFIG_FILE}
EOT
  if [ "${DEX_USER2:-false}" = true ]; then
    echo "  Login 2   : ${DASHBOARD_USER2_EMAIL} (non-admin; log in with ${DASHBOARD_LOGIN_EMAIL} first, the first login becomes admin)"
  fi
  if ! ports_are_default "$KKP_HOST_HTTP_PORT" "$KKP_HOST_HTTPS_PORT"; then
    proxy_hint "$KKP_DOMAIN" "$KKP_HOST_HTTP_PORT" "$KKP_HOST_HTTPS_PORT" "$(detect_ip)" "$SEED_MLA" "$USERCLUSTER_MLA" "$SEED_NAME"
  fi
  if [ -n "$USERCLUSTER" ]; then
    usercluster_kubectl_hint "$USERCLUSTER" "${ROOT}/${USERCLUSTER}-admin.kubeconfig"
  fi
}

# build: images, installer and charts of the kubermatic checkout (KKP_SRC), optionally moved to a fork's branch
# first. Runs as the invoking user (see lib/dev.sh); the tag to put into VERSION is printed at the end.
cmd_build() {
  local src tag
  src="$(dev_src_dir)"
  if [ -n "$BUILD_REF" ]; then
    dev_checkout "$src" "$BUILD_REF" "$BUILD_FORK" || return 1
  fi
  tag="$(dev_build "$src" "$CACHE_DIR")" || return 1
  cat <<EOT

Built ${tag} (EE) from $(git -C "$src" log -1 --format='%h %s' HEAD).
Install it with, in config.env or the environment:
  VERSION=${tag}
  EDITION=ee
then: ./kkp-local.sh up        (remote: ./kkp-local.sh remote <host> up, which copies the build to the host)
EOT
}

cmd_down() {
  export KIND_EXPERIMENTAL_PROVIDER=podman
  teardown_user_clusters
  delete_kind_cluster "$KIND_CLUSTER_NAME"
  rm -rf "$KUBECONFIG_FILE" "$RENDERED_DIR" "${ROOT}"/*-admin.kubeconfig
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

require_cluster() {
  if [ ! -f "$KUBECONFIG_FILE" ]; then
    echo "Error: no cluster found (${KUBECONFIG_FILE} missing); run '$(kkp_cmd up)' first." >&2
    return 1
  fi
}

cmd_usercluster_create() {
  require_cluster
  # the owner binding needs DASHBOARD_LOGIN_EMAIL from the secrets file
  preflight_secrets "$ROOT" "$SECRETS_FILE"
  trap hand_back_files EXIT
  # A new cluster is created WITHOUT MLA and gets it once the project's Grafana org exists (enabling it
  # earlier can stall KKP's MLA controller for good); an existing cluster keeps what it has.
  USERCLUSTER_RENDER_MLA=false usercluster_create "$KUBECONFIG_FILE" "$1" || return 1
  if [ "$USERCLUSTER_MLA" = true ]; then
    usercluster_enable_mla "$KUBECONFIG_FILE" "$1"
  fi
}
cmd_usercluster_join() {
  require_cluster
  trap hand_back_files EXIT
  usercluster_join "$KUBECONFIG_FILE" "$1"
}

cmd_usercluster_tunnels() {
  require_cluster
  "tunnels_$2" "$KUBECONFIG_FILE" "$1"
}
# writes <name>-admin.kubeconfig (private) next to the seed kubeconfig and prints its path
cmd_usercluster_kubeconfig() {
  require_cluster
  trap hand_back_files EXIT
  usercluster_admin_kubeconfig "$KUBECONFIG_FILE" "$1" "${ROOT}/${1}-admin.kubeconfig" || return 1
  echo "${ROOT}/${1}-admin.kubeconfig"
}

cmd_usercluster_versions() {
  require_cluster
  usercluster_versions "$KUBECONFIG_FILE"
}

cmd_usercluster_delete() {
  require_cluster
  usercluster_delete "$KUBECONFIG_FILE" "$1"
}

# web page / list / delete for the images cached in the registry mirrors
cmd_registry() { python3 "${ROOT}/scripts/registry_images.py" "$@"; }

cmd_prereqs_check() { prereqs_check; }
cmd_prereqs_install() { prereqs_install "$@"; }

if [ "$1" = remote ]; then
  remote_run "${@:2}"
elif [ "$1" = usercluster ] || [ "$1" = prereqs ]; then
  "cmd_${1}_$2" "${@:3}"
elif [ "$1" = registry ]; then
  cmd_registry "${@:2}"
else
  "cmd_$1"
fi
