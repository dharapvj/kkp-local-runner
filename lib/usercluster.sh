#! /bin/bash
# Optional bringyourown user cluster in the existing seed. Meant to be sourced;
# requires lib/common.sh and lib/secrets.sh, and $ROOT (repo root) for templates.
# Findings behind the version logic: docs/spike-usercluster.md.

# valid_cluster_name <name>: lowercase alphanumerics and '-', 1-32 chars, starting
# and ending alphanumeric. The name becomes a container name/hostname, a node name,
# a file name and a YAML scalar, so it is restricted up front.
valid_cluster_name() {
  if [[ "$1" =~ ^[a-z0-9]([-a-z0-9]{0,30}[a-z0-9])?$ ]]; then
    return 0
  fi
  echo "Error: invalid cluster name '${1}': use lowercase letters, digits and '-' (1-32 chars, starting and ending alphanumeric)." >&2
  return 1
}

# cluster_id_for <name>: deterministic 10-char [a-z0-9] KKP cluster id.
cluster_id_for() {
  local hex
  hex="$(printf '%s' "$1" | sha256sum | cut -c1-9)"
  echo "c${hex}"
}

# parse_supported_versions <text>: prints the versions (v-prefixed, one per line)
# from the cluster webhook's `supported values: "1.33.0", "1.33.2", ...` message.
parse_supported_versions() {
  local rest
  rest="${1#*supported values:}"
  [ "$rest" != "$1" ] || return 0
  grep -oE '"[0-9]+\.[0-9]+\.[0-9]+"' <<<"$rest" | tr -d '"' | sed 's/^/v/'
}

# _minor <vX.Y.Z>: prints Y.
_minor() {
  local v="${1#v}"
  v="${v#*.}"
  echo "${v%%.*}"
}

# usercluster_kubectl_hint <name> <admin_kubeconfig_path>: how to use the cluster from where the user is typing.
# On a remote run the file is on the other machine, so it has to be fetched first.
usercluster_kubectl_hint() {
  if [ -n "${KKP_REMOTE_HOST:-}" ]; then
    echo "  User cluster '${1}': $(kkp_cmd fetch), then: kubectl --kubeconfig ./remote/${KKP_REMOTE_HOST}/${1}-admin.kubeconfig get nodes"
  else
    echo "  User cluster '${1}': kubectl --kubeconfig ${2} get nodes"
  fi
}

# offered_minors <versions...>: the distinct "major.minor" values, sorted.
offered_minors() {
  local v
  for v in "$@"; do
    v="${v#v}"
    echo "${v%.*}"
  done | sort -uV
}

# check_skew <kubelet_version> <cluster_version>: the worker's kubelet may not be
# newer than the apiserver and may lag by at most 3 minors.
check_skew() {
  local kubelet="$1" version="$2" km rm
  km="$(_minor "$kubelet")"
  rm="$(_minor "$version")"
  if [ "$rm" -lt "$km" ]; then
    echo "Error: ${version} is older than the kubelet (${kubelet}) the worker will run; it must not be newer than the apiserver." >&2
    return 1
  fi
  if [ "$rm" -gt $((km + 3)) ]; then
    echo "Error: ${version} is more than 3 minors newer than the kubelet (${kubelet})." >&2
    return 1
  fi
}

# pick_k8s_version <kubelet_version> <requested|""> <offered...>: prints the
# Kubernetes version for the cluster. The worker's kubelet may not be newer than
# the apiserver and may lag by at most 3 minors, so
# kubelet_minor <= cluster_minor <= kubelet_minor+3. Without a request: the
# newest offered patch of the kubelet's own minor.
pick_k8s_version() {
  local kubelet="$1" requested="$2" km rm v
  shift 2
  km="$(_minor "$kubelet")"
  if [ -n "$requested" ]; then
    [[ "$requested" == v* ]] || requested="v${requested}"
    if ! printf '%s\n' "$@" | grep -qxF "$requested"; then
      echo "Error: ${requested} is not offered by this KKP (see docs/spike-usercluster.md)." >&2
      return 1
    fi
    check_skew "$kubelet" "$requested" || return 1
    echo "$requested"
    return 0
  fi
  v="$(for c in "$@"; do [ "$(_minor "$c")" = "$km" ] && echo "$c"; done | sort -V | tail -n1)"
  if [ -z "$v" ]; then
    if [ "$#" -eq 0 ]; then
      echo "Error: no versions were read from the cluster webhook, so none can be chosen (see the webhook output above; '$(kkp_cmd usercluster versions)' shows what it says)." >&2
    else
      echo "Error: no offered Kubernetes version has the kubelet's minor (${kubelet}); offered minors: $(offered_minors "$@" | tr '\n' ' ' | sed 's/ $//'). Change KIND_NODE_IMAGE to one of those minors (the worker's kubelet is the node's version), or set USERCLUSTER_K8S_VERSION to an offered version within the skew." >&2
    fi
    return 1
  fi
  echo "$v"
}

# usercluster_render <name> <version> <out_dir>: Project, binding and Cluster
# manifests into <out_dir>/usercluster.yaml.
usercluster_render() {
  local name="$1" version="$2" out="$3"
  (
    export USERCLUSTER_NAME="$name" USERCLUSTER_ID
    USERCLUSTER_ID="$(cluster_id_for "$name")"
    export USERCLUSTER_VERSION="$version"
    # USERCLUSTER_RENDER_MLA overrides USERCLUSTER_MLA for this render only (see usercluster_create)
    USERCLUSTER_MLA="${USERCLUSTER_RENDER_MLA:-${USERCLUSTER_MLA:-false}}"
    render_templates "${ROOT}/templates/2.31/usercluster" "$out"
  )
}

# offered_versions <kubeconfig> <name>: the versions the cluster webhook accepts,
# learned from the rejection of a deliberately invalid one (server-side dry run).
offered_versions() {
  local kubeconfig="$1" name="$2" probe out versions="" attempt=1
  local max="${USERCLUSTER_PROBE_ATTEMPTS:-12}"
  probe="$(mktemp -d)"
  # A throwaway name keeps the probe on the webhook's CREATE path even when the
  # real cluster already exists (an update would be validated differently).
  # The probe only needs a manifest the webhook can parse: no real email (so no secrets) required.
  DASHBOARD_LOGIN_EMAIL="${DASHBOARD_LOGIN_EMAIL:-probe@example.invalid}" usercluster_render kkp-probe v0.0.1 "$probe" || { rm -rf "$probe"; return 1; }
  # Right after an install the cluster webhook may not be serving yet, and then it answers with
  # an error instead of the list: wait and ask again (otherwise "nothing offered" is misreported).
  while :; do
    out="$(kubectl --kubeconfig "$kubeconfig" apply --dry-run=server -f "${probe}/usercluster.yaml" 2>&1 || true)"
    versions="$(parse_supported_versions "$out")"
    [ -z "$versions" ] || break
    [ "$attempt" -lt "$max" ] || break
    echodate "The cluster webhook did not list versions yet (attempt ${attempt}/${max}); waiting." >&2
    sleep "${USERCLUSTER_PROBE_SLEEP:-10}"
    attempt=$((attempt + 1))
  done
  rm -rf "$probe"
  if [ -z "$versions" ]; then
    echodate "Error: could not read the supported versions from the cluster webhook after ${attempt} attempt(s); it said: ${out}" >&2
    return 0
  fi
  echo "$versions"
}

# wait_cluster_running <kubeconfig> <cluster_id> <timeout_seconds>
wait_cluster_running() {
  local kubeconfig="$1" id="$2" timeout="$3" waited=0 phase
  while [ "$waited" -lt "$timeout" ]; do
    phase="$(kubectl --kubeconfig "$kubeconfig" get cluster "$id" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [ "$phase" = Running ] && return 0
    sleep 10
    waited=$((waited + 10))
  done
  echodate "Error: cluster ${id} did not reach Running within ${timeout}s (phase: ${phase:-unknown})."
  return 1
}

# usercluster_versions <kubeconfig>: what this KKP offers, next to the kubelet that will join.
usercluster_versions() {
  local kubeconfig="$1" kubelet
  local -a offered
  kubelet="$(kubectl --kubeconfig "$kubeconfig" get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')" || return 1
  mapfile -t offered < <(offered_versions "$kubeconfig" kkp-probe)
  echo "kubelet of the worker (kind node): ${kubelet}"
  if [ "${#offered[@]}" -eq 0 ]; then
    echo "offered by this KKP: nothing could be read (see the webhook output above)"
    return 1
  fi
  echo "offered minors: $(offered_minors "${offered[@]}" | tr '\n' ' ' | sed 's/ $//')"
  echo "offered versions: $(printf '%s\n' "${offered[@]}" | sort -V | tr '\n' ' ' | sed 's/ $//')"
}

# usercluster_create <kubeconfig> <name>
usercluster_create() {
  local kubeconfig="$1" name="$2" kubelet version out id existing
  local -a offered
  kubelet="$(kubectl --kubeconfig "$kubeconfig" get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')" || return 1
  id="$(cluster_id_for "$name")"
  # A re-run must not reset a cluster that was upgraded (e.g. from the dashboard):
  # keep its version unless one was requested explicitly.
  existing="$(kubectl --kubeconfig "$kubeconfig" get cluster "$id" -o jsonpath='{.spec.version}' 2>/dev/null || true)"
  if [ -n "$existing" ] && [ -z "${USERCLUSTER_K8S_VERSION:-}" ]; then
    check_skew "$kubelet" "$existing" || return 1
    version="$existing"
  else
    mapfile -t offered < <(offered_versions "$kubeconfig" "$name")
    version="$(pick_k8s_version "$kubelet" "${USERCLUSTER_K8S_VERSION:-}" "${offered[@]}")" || return 1
  fi
  out="$(mktemp -d)"
  # USERCLUSTER_RENDER_MLA=false defers MLA while the stacks are still installing; it only
  # applies to a NEW cluster (re-applying a manifest without the block would switch MLA off).
  local render_mla="${USERCLUSTER_RENDER_MLA:-}"
  [ -z "$existing" ] || render_mla=""
  USERCLUSTER_RENDER_MLA="$render_mla" usercluster_render "$name" "$version" "$out" || { rm -rf "$out"; return 1; }
  echodate "Creating user cluster '${name}' (id ${id}, Kubernetes ${version}, kubelet ${kubelet})."
  kubectl --kubeconfig "$kubeconfig" apply -f "${out}/usercluster.yaml" || { rm -rf "$out"; return 1; }
  rm -rf "$out"
  wait_cluster_running "$kubeconfig" "$id" "${USERCLUSTER_TIMEOUT_SECONDS:-900}"
}

# The project all user clusters of this tool live in (templates/2.31/usercluster/usercluster.yaml.tmpl).
KKP_PROJECT_ID=kkplocalp1

# usercluster_wait_mla_org <kubeconfig>: waits until the project has the annotation mla.k8c.io/organization,
# which KKP's org controller sets once Grafana has created the project's org. KKP's datasource controller
# looks that annotation up when MLA is enabled on a cluster; if it is missing it returns WITHOUT retrying
# (it does not watch Projects), so mla-gateway-ext is never created and the cluster stalls. Enabling MLA has
# to wait for it.
usercluster_wait_mla_org() {
  local kubeconfig="$1" i org max="${MLA_ORG_WAIT_ATTEMPTS:-60}"
  for ((i = 1; i <= max; i++)); do
    org="$(kubectl --kubeconfig "$kubeconfig" get project "$KKP_PROJECT_ID" \
      -o jsonpath='{.metadata.annotations.mla\.k8c\.io/organization}' 2>/dev/null || true)"
    [ -z "$org" ] || return 0
    [ "$i" -ne 1 ] || echodate "Waiting for project ${KKP_PROJECT_ID} to get its Grafana org (annotation mla.k8c.io/organization) before enabling MLA."
    sleep "${MLA_ORG_WAIT_SLEEP:-10}"
  done
  echodate "Error: project ${KKP_PROJECT_ID} never got the annotation mla.k8c.io/organization (Grafana of the user-cluster MLA is not ready); not enabling MLA on the cluster, which would stall it. Check: kubectl -n mla get pods" >&2
  return 1
}

# usercluster_enable_mla <kubeconfig> <name>: switches MLA on for an existing cluster (used when
# it was created while the MLA stacks were still installing), once the project's Grafana org exists.
usercluster_enable_mla() {
  usercluster_wait_mla_org "$1" || return 1
  echodate "Enabling MLA on user cluster '${2}'."
  kubectl --kubeconfig "$1" patch cluster "$(cluster_id_for "$2")" --type merge \
    -p '{"spec":{"mla":{"loggingEnabled":true,"monitoringEnabled":true}}}'
}

# usercluster_delete <kubeconfig> <name>: worker and tunnels first (when the
# join functions are loaded), then the Cluster; the Project is kept.
usercluster_delete() {
  local kubeconfig="$1" name="$2"
  if declare -F tunnels_stop >/dev/null; then tunnels_stop "$kubeconfig" "$name" || true; fi
  if declare -F worker_remove >/dev/null; then worker_remove "$name" || true; fi
  kubectl --kubeconfig "$kubeconfig" delete cluster "$(cluster_id_for "$name")" --ignore-not-found --timeout=10m
}
