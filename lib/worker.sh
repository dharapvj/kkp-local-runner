#! /bin/bash
# Joining a bringyourown worker node to a user cluster, and the background
# tunnels it needs. Port of the earlier kind-install/join-usercluster-node.sh and
# manage-usercluster-tunnels.sh. Meant to be sourced; requires lib/common.sh,
# lib/registry.sh and lib/usercluster.sh, $ROOT, and rootful podman.
#
# How it works: the worker is a privileged `kindest/base` container (systemd +
# containerd) on the `kind` podman network. kubeadm/kubelet/kubectl are copied from
# the kind node so there is no network dependency and the versions match. The
# user cluster's apiserver and konnectivity NodePorts are only reachable inside the
# seed, so they are exposed on the host with kubectl port-forward (the
# admin kubeconfig already points at <host-ip>:<nodeport>).

KKP_SEED_NODE="${KKP_SEED_NODE:-kkp-local-control-plane}"
KKP_WORKER_BASE_IMAGE="${KKP_WORKER_BASE_IMAGE:-docker.io/kindest/base:v20260601-995e8fa5}"

worker_name() { echo "kkp-worker-$1"; }

# tunnel_state_dir <name>: PID/log files. /run is a root-only tmpfs, cleared at boot:
# nothing survives a reboot (by design); `usercluster tunnels <name> start`
# recreates them, and stale PIDs from before a restart can never be reused.
tunnel_state_root() { echo "${KKP_STATE_DIR:-/run/kkp-local-tunnels}"; }
tunnel_state_dir() { echo "$(tunnel_state_root)/$1"; }

# ensure_state_dir <name>: creates the state dir 700 and refuses one that belongs to
# someone else or is group/world accessible (root writes logs and kills PIDs from it).
ensure_state_dir() {
  local dir
  dir="$(tunnel_state_dir "$1")"
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir" && chmod 700 "$dir" || return 1
  fi
  if [ "$(stat -c %u "$dir")" != "$(id -u)" ] || [ "$(stat -c %a "$dir")" != 700 ]; then
    echodate "Error: ${dir} must be owned by $(id -un) with mode 700; refusing to use it." >&2
    return 1
  fi
}

# Same mirror config as the kind node: the worker never goes through
# `kind create cluster`, so it would otherwise pull straight from the internet.
worker_containerd_config() { registry_containerd_patch; }

# --fail-swap-on=false: swap is host-wide. KubeletInUserNamespace: kernel-flag
# writes (vm/overcommit_memory, kernel/panic) are denied inside the nested container.
worker_kubelet_args() { echo 'KUBELET_EXTRA_ARGS=--fail-swap-on=false --feature-gates=KubeletInUserNamespace=true'; }

# worker_run_args <container> <image>: the `podman run` arguments, one per line.
# bpffs bind-mounted and memlock unlimited because cilium's eBPF datapath needs both.
worker_run_args() {
  local name="$1" image="$2"
  if [ -n "${KIND_CPUS:-}" ]; then printf '%s\n' --cpus "$KIND_CPUS"; fi
  printf '%s\n' -d --name "$name" --hostname "$name" \
    --privileged --tmpfs /tmp --tmpfs /run \
    --volume "${name}-var:/var:suid,exec,dev" \
    --volume /lib/modules:/lib/modules:ro \
    --volume /sys/fs/bpf:/sys/fs/bpf \
    --net kind --cgroupns=private --device /dev/fuse \
    --ulimit memlock=-1:-1 --tty -e container=podman \
    "$image"
}

# _pidfile_alive <pidfile>: the PID exists AND is one of our port-forwards, so a
# reused PID (after a restart, or an unrelated process) is never reported alive
# and never signalled.
# worker_join_command <join_cmd>: the `kubeadm join ...` line plus --ignore-preflight-errors=
# SystemVerification. That check reads the kernel config (/proc/config.gz, /boot/config-*,
# /lib/modules/*/build/.config), none of which exists inside the container on a stock distro
# kernel, and then fails on `modprobe configs`; kind skips it for its nodes for the same reason.
# (The WSL kernel exposes /proc/config.gz, which is why it passed there.)
worker_join_command() {
  case "$1" in
    *--ignore-preflight-errors=*) echo "$1" ;;
    *) echo "$1 --ignore-preflight-errors=SystemVerification" ;;
  esac
}

_pidfile_alive() {
  local pid
  [ -f "$1" ] || return 1
  pid="$(cat "$1")"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null | grep -q 'port-forward'
}

# tunnel_cleanup_stale <state_dir>: removes PID files whose process is gone.
tunnel_cleanup_stale() {
  local f
  for f in "$1"/*.pid; do
    [ -f "$f" ] || continue
    _pidfile_alive "$f" || rm -f "$f"
  done
}

# tunnels_status_dir <state_dir>: one line per PID file.
tunnels_status_dir() {
  local f name
  for f in "$1"/*.pid; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .pid)"
    if _pidfile_alive "$f"; then
      echo "${name}: RUNNING (pid $(cat "$f"))"
    else
      echo "${name}: STALE"
    fi
  done
}

# _start_tunnel <kubeconfig> <namespace> <state_dir> <tunnel> <service> <local_port> <service_port>
_start_tunnel() {
  local kubeconfig="$1" ns="$2" dir="$3" tunnel="$4" svc="$5" lport="$6" sport="$7"
  local pidfile="${dir}/${tunnel}.pid"
  if _pidfile_alive "$pidfile"; then
    echodate "${tunnel}: already running (pid $(cat "$pidfile"))."
    return 0
  fi
  echodate "${tunnel}: 0.0.0.0:${lport} -> svc/${svc}:${sport}"
  setsid kubectl --kubeconfig "$kubeconfig" port-forward -n "$ns" "svc/${svc}" --address 0.0.0.0 \
    "${lport}:${sport}" >"${dir}/${tunnel}.log" 2>&1 </dev/null &
  echo $! >"$pidfile"
  disown
  sleep 1
  if ! _pidfile_alive "$pidfile"; then
    echodate "${tunnel}: failed to start:"
    tail -n 20 "${dir}/${tunnel}.log" || true
    rm -f "$pidfile"
    return 1
  fi
}

# tunnels_start <kubeconfig> <name>: apiserver-external, konnectivity-server and (when MLA is
# enabled on the cluster) mla-gateway-ext, detached and tracked by PID files; stale PID files are
# cleaned first. The agents of the user cluster push metrics/logs to
# <cluster>.<seed>.<domain>:<nodeport of mla-gateway-ext> (TLS with client certs, passed through
# untouched), a NodePort that exists only inside the seed, so it needs a tunnel like the others.
tunnels_start() {
  local kubeconfig="$1" name="$2" id ns dir apiport konport mlaport
  id="$(cluster_id_for "$name")"
  ns="cluster-${id}"
  ensure_state_dir "$name" || return 1
  dir="$(tunnel_state_dir "$name")"
  tunnel_cleanup_stale "$dir"
  apiport="$(kubectl --kubeconfig "$kubeconfig" get cluster "$id" -o jsonpath='{.status.address.port}')"
  konport="$(kubectl --kubeconfig "$kubeconfig" get svc konnectivity-server -n "$ns" -o jsonpath='{.spec.ports[0].nodePort}')"
  if [ -z "$apiport" ] || [ -z "$konport" ]; then
    echodate "Error: cluster '${name}' has no apiserver/konnectivity port yet; is it Running?"
    return 1
  fi
  _start_tunnel "$kubeconfig" "$ns" "$dir" apiserver apiserver-external "$apiport" 443 || return 1
  _start_tunnel "$kubeconfig" "$ns" "$dir" konnectivity konnectivity-server "$konport" 443 || return 1
  mlaport="$(kubectl --kubeconfig "$kubeconfig" get svc mla-gateway-ext -n "$ns" -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null || true)"
  if [ -n "$mlaport" ]; then
    _start_tunnel "$kubeconfig" "$ns" "$dir" mla-gateway mla-gateway-ext "$mlaport" 80
  fi
}

# tunnels_add_mla_gateway <kubeconfig> <name>: for a cluster that just had MLA switched on, wait
# for its mla-gateway-ext service (the cluster controller creates it a moment later), then start
# the missing tunnel. Returns 1 if the service never appears.
tunnels_add_mla_gateway() {
  local kubeconfig="$1" name="$2" ns i not_ready=false
  local attempts="${MLA_TUNNEL_WAIT_ATTEMPTS:-36}"
  ns="cluster-$(cluster_id_for "$name")"
  for ((i = 1; i <= attempts; i++)); do
    if kubectl --kubeconfig "$kubeconfig" get svc mla-gateway-ext -n "$ns" >/dev/null 2>&1; then
      # the service exists before its pod runs; port-forward fails ("pod is not running") until there is a
      # ready endpoint, and then nothing would listen on the NodePort
      if [ -n "$(kubectl --kubeconfig "$kubeconfig" get endpoints mla-gateway-ext -n "$ns" \
        -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)" ]; then
        tunnels_start "$kubeconfig" "$name"
        return
      fi
      not_ready=true
    fi
    # KKP's MLA datasource controller can give up for good when it ran before the project's Grafana org
    # existed (it never retries on its own). A forced reconcile (twice at most) wakes it up; it only helps
    # once the org annotation exists, which enabling MLA now waits for.
    if [ "$i" -eq 12 ] || [ "$i" -eq 24 ]; then
      echodate "mla-gateway-ext still missing; nudging the MLA controller (mla-force-reconcile on the cluster)."
      kubectl --kubeconfig "$kubeconfig" annotate cluster "$(cluster_id_for "$name")" \
        "mla-force-reconcile=$(date +%s)" --overwrite >/dev/null 2>&1 || true
    fi
    sleep "${MLA_TUNNEL_WAIT_SLEEP:-5}"
  done
  if [ "$not_ready" = true ]; then
    echodate "WARNING: service mla-gateway-ext in ${ns} has no ready pod yet (kubectl -n ${ns} get pods); MLA data cannot reach the seed until its tunnel runs. Later: $(kkp_cmd usercluster tunnels "${name}" start)"
    return 1
  fi
  echodate "WARNING: service mla-gateway-ext did not appear in ${ns}; MLA data cannot reach the seed until its tunnel runs. Later: $(kkp_cmd usercluster tunnels "${name}" start)"
  return 1
}

tunnels_stop() {
  local dir f
  dir="$(tunnel_state_dir "$2")"
  for f in "$dir"/*.pid; do
    [ -f "$f" ] || continue
    _pidfile_alive "$f" && kill "$(cat "$f")" 2>/dev/null
    rm -f "$f"
  done
  return 0
}

tunnels_status() {
  tunnels_status_dir "$(tunnel_state_dir "$2")"
}

# usercluster_admin_kubeconfig <kubeconfig> <name> <out>: the cluster's admin kubeconfig, mode 600. A failed
# read (cluster not ready, no such cluster) fails and leaves no empty file.
usercluster_admin_kubeconfig() {
  local kubeconfig="$1" name="$2" out="$3" id data tmp
  id="$(cluster_id_for "$name")"
  data="$(kubectl --kubeconfig "$kubeconfig" get secret admin-kubeconfig -n "cluster-${id}" \
    -o jsonpath='{.data.kubeconfig}' 2>/dev/null)" || data=""
  if [ -z "$data" ]; then
    echo "Error: could not read the admin kubeconfig of cluster '${name}' (does it exist and is the control plane up?)." >&2
    return 1
  fi
  tmp="$(mktemp "${out}.XXXXXX")"
  if ! printf '%s' "$data" | base64 -d >"$tmp" 2>/dev/null || [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    echo "Error: the admin kubeconfig of '${name}' could not be decoded." >&2
    return 1
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$out"
}

# worker_remove <name>: container and its /var volume.
worker_remove() {
  local w
  w="$(worker_name "$1")"
  podman rm -f "$w" >/dev/null 2>&1 || true
  podman volume rm "${w}-var" >/dev/null 2>&1 || true
}

# _wait_systemd_unit <container> <unit>
_wait_systemd_unit() {
  local _i
  for _i in $(seq 1 30); do
    podman exec "$1" systemctl is-active "$2" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# usercluster_join <kubeconfig> <name>: idempotent; skips when the worker node is
# already Ready in the user cluster. Needs rootful podman, bpffs, memlock.
usercluster_join() {
  local kubeconfig="$1" name="$2" w admin scratch join_cmd f
  w="$(worker_name "$name")"
  admin="${ROOT}/${name}-admin.kubeconfig"

  if ! mountpoint -q /sys/fs/bpf 2>/dev/null; then
    echodate "Error: /sys/fs/bpf is not mounted; run: sudo mount -t bpf bpf /sys/fs/bpf (cilium needs it)."
    return 1
  fi
  ulimit -H -l unlimited 2>/dev/null || true

  tunnels_start "$kubeconfig" "$name" || return 1
  usercluster_admin_kubeconfig "$kubeconfig" "$name" "$admin" || return 1
  for f in $(seq 1 15); do
    kubectl --kubeconfig "$admin" get --raw /healthz >/dev/null 2>&1 && break
    sleep 2
  done

  if [ "$(kubectl --kubeconfig "$admin" get node "$w" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; then
    echodate "Worker ${w} is already Ready; nothing to do."
    return 0
  fi

  scratch="$(mktemp -d)"
  mkdir -p "${scratch}/bin"
  echodate "Copying kubeadm/kubelet/kubectl from ${KKP_SEED_NODE}."
  for f in kubeadm kubelet kubectl; do
    podman cp "${KKP_SEED_NODE}:/usr/bin/${f}" "${scratch}/bin/${f}" || { rm -rf "$scratch"; return 1; }
    chmod +x "${scratch}/bin/${f}"
  done
  podman cp "${KKP_SEED_NODE}:/etc/systemd/system/kubelet.service" "${scratch}/bin/kubelet.service"
  podman cp "${KKP_SEED_NODE}:/etc/systemd/system/kubelet.service.d" "${scratch}/bin/kubelet.service.d"
  chmod -R u+rwX "${scratch}/bin/kubelet.service.d"

  join_cmd="$("${scratch}/bin/kubeadm" token create --kubeconfig "$admin" --print-join-command --ttl=1h)" \
    || { rm -rf "$scratch"; return 1; }

  worker_remove "$name"
  echodate "Starting worker container ${w}."
  mapfile -t run_args < <(worker_run_args "$w" "$KKP_WORKER_BASE_IMAGE")
  podman run "${run_args[@]}" >/dev/null || { rm -rf "$scratch"; return 1; }
  _wait_systemd_unit "$w" containerd || { echodate "Error: containerd did not start in ${w}."; rm -rf "$scratch"; return 1; }

  worker_containerd_config | podman exec -i "$w" tee -a /etc/containerd/config.toml >/dev/null
  podman exec "$w" systemctl restart containerd
  _wait_systemd_unit "$w" containerd || { rm -rf "$scratch"; return 1; }
  podman exec "$w" sysctl -w net.ipv4.ip_forward=1 >/dev/null

  for f in kubeadm kubelet kubectl; do
    podman cp "${scratch}/bin/${f}" "${w}:/usr/bin/${f}"
    podman exec "$w" chmod +x "/usr/bin/${f}"
  done
  podman cp "${scratch}/bin/kubelet.service" "${w}:/etc/systemd/system/kubelet.service"
  podman cp "${scratch}/bin/kubelet.service.d" "${w}:/etc/systemd/system/kubelet.service.d"
  podman exec "$w" systemctl daemon-reload
  podman exec "$w" systemctl enable kubelet >/dev/null 2>&1 || true
  podman exec "$w" sh -c "echo '$(worker_kubelet_args)' > /etc/default/kubelet"
  rm -rf "$scratch"

  echodate "Joining ${w}."
  podman exec "$w" bash -c "$(worker_join_command "$join_cmd")"
}

# teardown_user_clusters: removes every worker container (+ volume) and stops every
# tunnel this tool knows about; used by `down` and before the kind cluster is
# recreated, so nothing is orphaned.
teardown_user_clusters() {
  local c name d
  for c in $(podman ps -a --filter name=kkp-worker- --format '{{.Names}}' 2>/dev/null); do
    name="${c#kkp-worker-}"
    echodate "Removing worker ${c}."
    worker_remove "$name"
  done
  for d in "$(tunnel_state_root)"/*/; do
    [ -d "$d" ] || continue
    tunnels_stop "" "$(basename "$d")"
  done
}
