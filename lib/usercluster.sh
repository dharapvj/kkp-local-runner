#! /bin/bash
# Optional bringyourown user cluster in the existing seed. Meant to be sourced;
# requires lib/common.sh and lib/secrets.sh, and $ROOT (repo root) for templates.
# Findings behind the version logic: docs/spike-usercluster.md.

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
    rm="$(_minor "$requested")"
    if [ "$rm" -lt "$km" ]; then
      echo "Error: ${requested} is older than the kubelet (${kubelet}) the worker will run; it must not be newer than the apiserver." >&2
      return 1
    fi
    if [ "$rm" -gt $((km + 3)) ]; then
      echo "Error: ${requested} is more than 3 minors newer than the kubelet (${kubelet})." >&2
      return 1
    fi
    echo "$requested"
    return 0
  fi
  v="$(for c in "$@"; do [ "$(_minor "$c")" = "$km" ] && echo "$c"; done | sort -V | tail -n1)"
  if [ -z "$v" ]; then
    echo "Error: no offered Kubernetes version has the kubelet's minor (${kubelet}); set USERCLUSTER_K8S_VERSION." >&2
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
    render_templates "${ROOT}/templates/2.31/usercluster" "$out"
  )
}

# offered_versions <kubeconfig> <name>: the versions the cluster webhook accepts,
# learned from the rejection of a deliberately invalid one (server-side dry run).
offered_versions() {
  local kubeconfig="$1" name="$2" probe out
  probe="$(mktemp -d)"
  usercluster_render "$name" v0.0.1 "$probe" || { rm -rf "$probe"; return 1; }
  out="$(kubectl --kubeconfig "$kubeconfig" apply --dry-run=server -f "${probe}/usercluster.yaml" 2>&1 || true)"
  rm -rf "$probe"
  parse_supported_versions "$out"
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

# usercluster_create <kubeconfig> <name>
usercluster_create() {
  local kubeconfig="$1" name="$2" kubelet version out id
  local -a offered
  kubelet="$(kubectl --kubeconfig "$kubeconfig" get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')" || return 1
  mapfile -t offered < <(offered_versions "$kubeconfig" "$name")
  version="$(pick_k8s_version "$kubelet" "${USERCLUSTER_K8S_VERSION:-}" "${offered[@]}")" || return 1
  id="$(cluster_id_for "$name")"
  out="$(mktemp -d)"
  usercluster_render "$name" "$version" "$out" || { rm -rf "$out"; return 1; }
  echodate "Creating user cluster '${name}' (id ${id}, Kubernetes ${version}, kubelet ${kubelet})."
  kubectl --kubeconfig "$kubeconfig" apply -f "${out}/usercluster.yaml" || { rm -rf "$out"; return 1; }
  rm -rf "$out"
  wait_cluster_running "$kubeconfig" "$id" "${USERCLUSTER_TIMEOUT_SECONDS:-900}"
}

# usercluster_delete <kubeconfig> <name>: worker and tunnels first (when the
# join functions are loaded), then the Cluster; the Project is kept.
usercluster_delete() {
  local kubeconfig="$1" name="$2"
  if declare -F tunnels_stop >/dev/null; then tunnels_stop "$kubeconfig" "$name" || true; fi
  if declare -F worker_remove >/dev/null; then worker_remove "$name" || true; fi
  kubectl --kubeconfig "$kubeconfig" delete cluster "$(cluster_id_for "$name")" --ignore-not-found --timeout=10m
}
