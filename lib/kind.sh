#! /bin/bash
# kind cluster lifecycle (rootful podman provider). Meant to be sourced;
# requires lib/common.sh and lib/registry.sh.

export KIND_EXPERIMENTAL_PROVIDER=podman

# render_kind_config <out_file>: single control-plane node. Host ports
# 80/443 map to the fixed NodePorts 30080/30443 that the Envoy Gateway
# Service is pinned to (templates/2.31/helm-values.yaml.tmpl). The Gateway
# listens on fixed 80/443, so host ports match (rootful podman can bind them).
render_kind_config() {
  local out="$1"
  {
    cat <<'EOF_HEAD'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
- |-
EOF_HEAD
    registry_containerd_patch | sed 's/^/  /'
    cat <<EOF_TAIL
nodes:
- role: control-plane
  extraPortMappings:
  - containerPort: 30080
    hostPort: ${KKP_HOST_HTTP_PORT:-80}
    protocol: TCP
  - containerPort: 30443
    hostPort: ${KKP_HOST_HTTPS_PORT:-443}
    protocol: TCP
EOF_TAIL
  } >"$out"
}

# create_kind_cluster <name> <kubeconfig_path> <recreate:true|false>
create_kind_cluster() {
  local name="$1" kubeconfig="$2" recreate="$3" cfg
  if [ "$recreate" = "false" ] && kind get clusters 2>/dev/null | grep -qx "$name"; then
    echodate "Reusing existing kind cluster '${name}'."
    kind get kubeconfig --name "$name" >"$kubeconfig"
  else
    echodate "(Re)creating kind cluster '${name}'."
    kind delete cluster --name "$name" || true
    cfg="$(mktemp)"
    render_kind_config "$cfg"
    kind create cluster --name "$name" --config "$cfg" --kubeconfig "$kubeconfig"
    rm -f "$cfg"
  fi
  connect_registry_mirrors_to_kind_network
}

delete_kind_cluster() {
  kind delete cluster --name "$1" || true
}
