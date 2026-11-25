#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"
source "$(dirname "$0")/../lib/usercluster.sh"
source "$(dirname "$0")/../lib/worker.sh"

assert_eq "kkp-worker-demo" "$(worker_name demo)" "worker container name"
assert_eq "/tmp/x/demo" "$(KKP_STATE_DIR=/tmp/x tunnel_state_dir demo)" "state dir honours KKP_STATE_DIR"
assert_eq "/tmp/kkp-local-tunnels/demo" "$(unset KKP_STATE_DIR; tunnel_state_dir demo)" "default state dir"

assert_contains "$(worker_containerd_config)" 'endpoint = ["http://kind-registry-quay:5000"]' "worker uses the same registry mirrors as the kind node"

# podman run flags the cilium/eBPF worker needs (from the proven earlier setup)
args="$(worker_run_args kkp-worker-demo example.io/base:1 | tr '\n' ' ')"
for want in "--privileged" "--name kkp-worker-demo" "--net kind" "/sys/fs/bpf:/sys/fs/bpf" "--ulimit memlock=-1:-1" "--cgroupns=private" "kkp-worker-demo-var:/var" "example.io/base:1"; do
  assert_contains "$args" "$want" "podman run has ${want}"
done
assert_contains "$(worker_kubelet_args)" "--fail-swap-on=false" "kubelet tolerates host swap"
assert_contains "$(worker_kubelet_args)" "KubeletInUserNamespace=true" "kubelet tolerates denied sysctls"

# stale pid handling
d="$(mktemp -d)"
echo 999999 >"$d/dead.pid"
echo $$ >"$d/live.pid"
tunnel_cleanup_stale "$d" >/dev/null
assert_eq "no" "$([ -f "$d/dead.pid" ] && echo yes || echo no)" "dead pid file removed"
assert_eq "yes" "$([ -f "$d/live.pid" ] && echo yes || echo no)" "live pid file kept"
assert_ok "pid alive helper true for live" _pidfile_alive "$d/live.pid"
assert_fail "pid alive helper false for missing" _pidfile_alive "$d/none.pid"

# tunnels_status on a state dir with a live and a stale file
echo 999999 >"$d/dead.pid"
out="$(tunnels_status_dir "$d")"
assert_contains "$out" "live: RUNNING" "status lists running tunnel"
assert_contains "$out" "dead: STALE" "status flags stale tunnel"
rm -rf "$d"
finish
