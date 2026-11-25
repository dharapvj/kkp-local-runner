#! /bin/bash
#
# Persistent pull-through-cache registries so recreating the kind cluster
# doesn't re-pull images from the internet. Each is a plain `registry:2`
# container in proxy mode against one upstream, backed by a named podman
# volume. `down` never removes them. Meant to be sourced.

# name -> upstream registry URL.
declare -A REGISTRY_MIRRORS=(
  [docker]="https://registry-1.docker.io"
  [quay]="https://quay.io"
  [registryk8s]="https://registry.k8s.io"
  [ghcr]="https://ghcr.io"
)

# name -> hostname images reference (containerd's registry.mirrors key).
declare -A REGISTRY_MIRROR_HOSTS=(
  [docker]="docker.io"
  [quay]="quay.io"
  [registryk8s]="registry.k8s.io"
  [ghcr]="ghcr.io"
)

# Prints the containerd config.toml mirror stanzas for all mirrors, in a
# stable order.
registry_containerd_patch() {
  local name
  for name in $(printf '%s\n' "${!REGISTRY_MIRRORS[@]}" | sort); do
    cat <<EOT
[plugins."io.containerd.grpc.v1.cri".registry.mirrors."${REGISTRY_MIRROR_HOSTS[$name]}"]
  endpoint = ["http://kind-registry-${name}:5000"]
EOT
  done
}

# ensure_registry_mirror <name> <upstream_url>
# The quay mirror authenticates to quay.io with KKP_QUAY_PROXY_USER / KKP_QUAY_PROXY_PASS when they
# are set (EDITION=ee: the private EE images then pull through the cache). The password goes to
# podman through its environment (`-e VAR` with no value), never on a command line; a fingerprint
# label (sha256 of user:password) detects a change, which recreates the container while the cache
# volume is kept. Without credentials (CE) a mirror that has them is recreated without.
ensure_registry_mirror() {
  local name="$1" upstream="$2" container="kind-registry-${1}"
  local user="" pass="" want="" have
  local -a cred_args=()
  if [ "$name" = quay ]; then
    user="${KKP_QUAY_PROXY_USER:-}"
    pass="${KKP_QUAY_PROXY_PASS:-}"
  fi
  if [ -n "$user" ]; then
    want="$(printf '%s:%s' "$user" "$pass" | sha256sum | cut -d' ' -f1)"
    cred_args=(-e REGISTRY_PROXY_USERNAME -e REGISTRY_PROXY_PASSWORD)
  fi
  if podman container inspect "$container" >/dev/null 2>&1; then
    have="$(podman inspect -f '{{index .Config.Labels "kkp-local.proxy-cred"}}' "$container" 2>/dev/null || true)"
    [ "$have" != "<no value>" ] || have=""
    if [ "$have" = "$want" ]; then
      if [ "$(podman inspect -f '{{.State.Running}}' "$container")" != "true" ]; then
        echodate "Starting existing (stopped) registry mirror '${container}'."
        podman start "$container" >/dev/null
      fi
      return
    fi
    echodate "Recreating registry mirror '${container}' (its upstream credentials changed; the cache volume is kept)."
    podman rm -f "$container" >/dev/null
  fi
  echodate "Creating registry mirror '${container}' (upstream: ${upstream})."
  # REGISTRY_PROXY_TTL=0s: registry:2 evicts cached blobs after 7d by
  # default; this is meant to be a permanent cache.
  REGISTRY_PROXY_USERNAME="$user" REGISTRY_PROXY_PASSWORD="$pass" \
    podman run -d --restart=always --name "$container" --network kind \
    --label "kkp-local.proxy-cred=${want}" \
    -v "${container}-data:/var/lib/registry" \
    -e REGISTRY_PROXY_REMOTEURL="$upstream" \
    -e REGISTRY_PROXY_TTL=0s \
    "${cred_args[@]}" \
    registry:2 >/dev/null
}

ensure_registry_mirrors() {
  local name
  # The "kind" network is normally created by kind itself; create it up front
  # so mirrors can attach before the first cluster exists.
  podman network exists kind 2>/dev/null || podman network create kind >/dev/null
  for name in "${!REGISTRY_MIRRORS[@]}"; do
    ensure_registry_mirror "$name" "${REGISTRY_MIRRORS[$name]}"
  done
}

# Idempotent; safe after every cluster (re)creation.
connect_registry_mirrors_to_kind_network() {
  local name
  for name in "${!REGISTRY_MIRRORS[@]}"; do
    podman network connect kind "kind-registry-${name}" 2>/dev/null || true
  done
}
