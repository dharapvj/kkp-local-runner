#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"
source "$(dirname "$0")/../lib/usercluster.sh"
source "$(dirname "$0")/../lib/worker.sh"

assert_eq "kkp-worker-demo" "$(worker_name demo)" "worker container name"
assert_eq "/tmp/x/demo" "$(KKP_STATE_DIR=/tmp/x tunnel_state_dir demo)" "state dir honours KKP_STATE_DIR"
assert_eq "/run/kkp-local-tunnels/demo" "$(unset KKP_STATE_DIR; tunnel_state_dir demo)" "default state dir is root-only tmpfs"

assert_eq "/run/kkp-local-tunnels" "$(unset KKP_STATE_DIR; tunnel_state_root)" "default state root is the same root-only dir teardown scans"
assert_contains "$(worker_containerd_config)" 'endpoint = ["http://kind-registry-quay:5000"]' "worker uses the same registry mirrors as the kind node"

# podman run flags the cilium/eBPF worker needs (from the proven earlier setup)
args="$(worker_run_args kkp-worker-demo example.io/base:1 | tr '\n' ' ')"
for want in "--privileged" "--name kkp-worker-demo" "--net kind" "/sys/fs/bpf:/sys/fs/bpf" "--ulimit memlock=-1:-1" "--cgroupns=private" "kkp-worker-demo-var:/var" "example.io/base:1"; do
  assert_contains "$args" "$want" "podman run has ${want}"
done
assert_eq "0" "$(unset KIND_CPUS; worker_run_args w img | grep -c -- '--cpus')" "no cpu cap by default"
assert_contains "$(KIND_CPUS=3 worker_run_args w img | tr '\n' ' ')" "--cpus 3" "worker honours KIND_CPUS"
assert_contains "$(worker_kubelet_args)" "--fail-swap-on=false" "kubelet tolerates host swap"
assert_contains "$(worker_kubelet_args)" "KubeletInUserNamespace=true" "kubelet tolerates denied sysctls"

# kubeadm's kernel-config check cannot work inside a container on distro kernels
j="$(worker_join_command "kubeadm join 10.0.0.5:30443 --token abc.def --discovery-token-ca-cert-hash sha256:123")"
assert_contains "$j" "kubeadm join 10.0.0.5:30443 --token abc.def" "the original join command is kept"
assert_contains "$j" "--ignore-preflight-errors=SystemVerification" "SystemVerification is skipped (as kind does for its nodes)"
assert_eq "1" "$(grep -o -- '--ignore-preflight-errors' <<<"$(worker_join_command "$j")" | wc -l)" "applying it twice does not duplicate the flag"
assert_eq "0" "$(grep -c -- 'Swap' <<<"$j")" "only the check that cannot work is ignored (swap is handled by the kubelet args)"

# stale pid handling
d="$(mktemp -d)"
echo 999999 >"$d/dead.pid"
# a process that looks like our tunnel (argv contains port-forward)
bash -c 'exec -a "kubectl port-forward svc/x" sleep 60' & tpid=$!
sleep 0.3
echo "$tpid" >"$d/live.pid"
# a live but UNRELATED process (the test shell): PID reuse must not count as a tunnel
echo $$ >"$d/reused.pid"
tunnel_cleanup_stale "$d" >/dev/null
assert_eq "no" "$([ -f "$d/dead.pid" ] && echo yes || echo no)" "dead pid file removed"
assert_eq "yes" "$([ -f "$d/live.pid" ] && echo yes || echo no)" "live tunnel pid file kept"
assert_eq "no" "$([ -f "$d/reused.pid" ] && echo yes || echo no)" "pid file of an unrelated process (PID reuse) removed"
assert_ok "pid alive helper true for live" _pidfile_alive "$d/live.pid"
assert_fail "pid alive helper false for missing" _pidfile_alive "$d/none.pid"

# tunnels_status on a state dir with a live and a stale file
echo 999999 >"$d/dead.pid"
out="$(tunnels_status_dir "$d")"
assert_contains "$out" "live: RUNNING" "status lists running tunnel"
assert_contains "$out" "dead: STALE" "status flags stale tunnel"
# tunnels_stop never signals an unrelated process whose PID was reused
echo $$ >"$d/reused.pid"
tunnels_stop "" x >/dev/null 2>&1
KKP_STATE_DIR="$(dirname "$d")" tunnels_stop "" "$(basename "$d")" >/dev/null 2>&1
assert_eq "yes" "$(kill -0 $$ 2>/dev/null && echo yes || echo no)" "unrelated process survives tunnels_stop"
assert_eq "no" "$(kill -0 "$tpid" 2>/dev/null && echo yes || echo no)" "real tunnel process is stopped"

# state dir safety: refuse a directory owned by someone else / group-or-world accessible
sd="$(mktemp -d)"; chmod 755 "$sd"
KKP_STATE_DIR="$sd" ensure_state_dir demo >/dev/null 2>&1
assert_eq "700" "$(stat -c %a "$sd/demo")" "state dir created 700"
assert_ok "own 700 dir accepted" bash -c "source lib/common.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/worker.sh; KKP_STATE_DIR=$sd ensure_state_dir demo"
chmod 777 "$sd/demo"
assert_fail "world-writable state dir refused" bash -c "source lib/common.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/worker.sh; KKP_STATE_DIR=$sd ensure_state_dir demo"
rm -rf "$d" "$sd"
finish
