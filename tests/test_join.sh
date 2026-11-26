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
# --- if mla-gateway-ext still does not appear, the stuck MLA controller is nudged (mla-force-reconcile) at most twice
nn="$(mktemp -d)"; : >"$nn/events"
# shellcheck disable=SC2317  # kubectl stub, called indirectly
kubectl() {
  case "$*" in
    *"annotate cluster"*) echo "ANNOTATE $*" >>"$nn/events"; : >"$nn/nudged" ;;
    *"get endpoints"*) printf 10.0.0.1 ;;
    *"get svc mla-gateway-ext"*) [ -f "$nn/nudged" ] && [ -z "${NEVER:-}" ] && printf 31581 || return 1 ;;
  esac
  return 0
}
MLA_TUNNEL_WAIT_SLEEP=0 tunnels_add_mla_gateway /kc demo >/dev/null 2>&1 || true
assert_eq "1" "$(grep -c ANNOTATE "$nn/events")" "a stalled gateway gets one nudge, and once the service appears nothing more"
assert_contains "$(cat "$nn/events")" "annotate cluster $(cluster_id_for demo) mla-force-reconcile=" "the known workaround annotation on the cluster"
assert_contains "$(cat "$nn/events")" "--overwrite" "overwritten so a later nudge fires again"
: >"$nn/events"; rm -f "$nn/nudged"
NEVER=1 MLA_TUNNEL_WAIT_SLEEP=0 tunnels_add_mla_gateway /kc demo >/dev/null 2>&1 || true
assert_eq "2" "$(grep -c ANNOTATE "$nn/events")" "never appearing: nudged twice, not endlessly"
unset -f kubectl; rm -rf "$nn"

# --- the service exists before its pod runs: the tunnel (kubectl port-forward) must wait for a ready endpoint,
# otherwise it fails with "pod is not running" and nothing listens on the NodePort (agents: connection refused)
ep="$(mktemp -d)"; : >"$ep/polls"; : >"$ep/started"
# shellcheck disable=SC2317  # stubs, called indirectly
kubectl() {
  case "$*" in
    *"get svc mla-gateway-ext"*) printf 30284 ;;
    *"get endpoints mla-gateway-ext"*) echo x >>"$ep/polls"; [ "$(wc -l <"$ep/polls")" -gt "${EP_AFTER:-3}" ] && printf '10.244.0.9' ;;
  esac
  return 0
}
# shellcheck disable=SC2317
tunnels_start() { echo "$(wc -l <"$ep/polls") polls" >>"$ep/started"; }
MLA_TUNNEL_WAIT_SLEEP=0 tunnels_add_mla_gateway /kc demo >/dev/null 2>&1
assert_eq "4 polls" "$(cat "$ep/started")" "tunnel starts only once the gateway has a ready endpoint"
: >"$ep/polls"; : >"$ep/started"
out="$(EP_AFTER=9999 MLA_TUNNEL_WAIT_ATTEMPTS=3 MLA_TUNNEL_WAIT_SLEEP=0 tunnels_add_mla_gateway /kc demo 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "never ready: fails"
assert_eq "0" "$(wc -c <"$ep/started")" "and the tunnel is not started"
assert_contains "$out" "no ready pod" "the warning says the pod is not ready"
unset -f kubectl tunnels_start; rm -rf "$ep"
source lib/worker.sh

# --- the warning that suggests `usercluster tunnels <name> start` must be copy-pasteable from the laptop
out="$(KKP_REMOTE_HOST=user@192.0.2.10 MLA_TUNNEL_WAIT_SLEEP=0 MLA_TUNNEL_WAIT_ATTEMPTS=1 bash -c "source lib/common.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/worker.sh; kubectl() { return 1; }; tunnels_add_mla_gateway /kc demo" 2>&1)"
assert_contains "$out" "./kkp-local.sh remote user@192.0.2.10 usercluster tunnels demo start" "remote run: the warning includes the host"
out="$(unset KKP_REMOTE_HOST; MLA_TUNNEL_WAIT_SLEEP=0 MLA_TUNNEL_WAIT_ATTEMPTS=1 bash -c "source lib/common.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/worker.sh; kubectl() { return 1; }; tunnels_add_mla_gateway /kc demo" 2>&1)"
assert_contains "$out" "./kkp-local.sh usercluster tunnels demo start" "local run: unchanged"
assert_eq "0" "$(grep -c 'remote' <<<"$out")" "and no 'remote' in it"

# --- usercluster_admin_kubeconfig: writes the admin kubeconfig privately; a failed read must not leave an empty file
ak="$(mktemp -d)"
# shellcheck disable=SC2317  # kubectl stub, called indirectly
kubectl() {
  case "$*" in
    *"get secret admin-kubeconfig"*) [ -n "${NO_SECRET:-}" ] && return 1; printf '%s' "$(printf 'apiVersion: v1\nclusters: []\n' | base64 -w0)" ;;
  esac
}
usercluster_admin_kubeconfig /kc demo "$ak/demo-admin.kubeconfig" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "writes the admin kubeconfig"
assert_contains "$(cat "$ak/demo-admin.kubeconfig")" "apiVersion: v1" "decoded content"
assert_eq "600" "$(stat -c %a "$ak/demo-admin.kubeconfig")" "private (it is an admin credential)"
rm -f "$ak/demo-admin.kubeconfig"
NO_SECRET=1 usercluster_admin_kubeconfig /kc demo "$ak/demo-admin.kubeconfig" >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a missing secret fails"
assert_eq "no" "$([ -s "$ak/demo-admin.kubeconfig" ] && echo yes || echo no)" "and leaves no empty/partial file behind"
unset -f kubectl; rm -rf "$ak"

# --- the MLA gateway tunnel: the agents in the user cluster push to <cluster>.<seed>.<domain>:<nodeport>
# of the seed's mla-gateway-ext, and only the apiserver/konnectivity ports were exposed on the host
tt="$(mktemp -d)"; mkdir -p "$tt/bin"
cat >"$tt/bin/kubectl" <<EOT
#!/bin/bash
echo "\$*" >> "$tt/kubectl.calls"
case "\$*" in
  *port-forward*) exec -a "kubectl port-forward \$*" sleep 25 ;;
  *"get cluster"*address.port*) printf 30436 ;;
  *"get endpoints mla-gateway-ext"*) printf 10.0.0.1 ;;
  *"get svc konnectivity-server"*) printf 31203 ;;
  *"get svc mla-gateway-ext"*)
    n=\$(cat "$tt/svc.n" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n >"$tt/svc.n"
    [ -f "$tt/mla-present" ] && [ "\$n" -gt "\${MLA_SVC_AFTER:-0}" ] && printf 31581 || exit 1 ;;
esac
EOT
chmod +x "$tt/bin/kubectl"
export KKP_STATE_DIR="$tt/state"
pf() { grep -c "port-forward" "$tt/kubectl.calls" 2>/dev/null || echo 0; }

# MLA not enabled (no mla-gateway-ext service): only the two original tunnels
PATH="$tt/bin:$PATH" tunnels_start /kc demo >/dev/null 2>&1
sleep 0.3
assert_eq "2" "$(find "$tt/state/demo" -name "*.pid" 2>/dev/null | wc -l)" "no MLA gateway service: apiserver + konnectivity tunnels only" || true
PATH="$tt/bin:$PATH" tunnels_stop /kc demo >/dev/null 2>&1

# MLA enabled: a third tunnel, host port = the service's NodePort, to the service port 80
rm -rf "$tt/state" "$tt/kubectl.calls" "$tt/svc.n"; touch "$tt/mla-present"
PATH="$tt/bin:$PATH" tunnels_start /kc demo >/dev/null 2>&1
sleep 0.3
cid="$(cluster_id_for demo)"
assert_eq "3" "$(find "$tt/state/demo" -name "*.pid" 2>/dev/null | wc -l)" "with MLA enabled there are three tunnels"
assert_eq "yes" "$([ -f "$tt/state/demo/mla-gateway.pid" ] && echo yes || echo no)" "one of them is mla-gateway"
assert_contains "$(cat "$tt/kubectl.calls")" "port-forward -n cluster-${cid} svc/mla-gateway-ext --address 0.0.0.0 31581:80" "0.0.0.0:31581 -> svc/mla-gateway-ext:80"
PATH="$tt/bin:$PATH" tunnels_start /kc demo >/dev/null 2>&1
assert_eq "3" "$(find "$tt/state/demo" -name "*.pid" | wc -l)" "starting again does not duplicate any tunnel"
PATH="$tt/bin:$PATH" tunnels_stop /kc demo >/dev/null 2>&1

# right after MLA is switched on the service takes a moment: wait for it, then start the tunnel
rm -rf "$tt/state" "$tt/kubectl.calls" "$tt/svc.n"
PATH="$tt/bin:$PATH" MLA_SVC_AFTER=3 MLA_TUNNEL_WAIT_SLEEP=0 tunnels_add_mla_gateway /kc demo >/dev/null 2>&1; rc=$?
sleep 0.3
assert_eq "0" "$rc" "waits for the service to appear"
assert_eq "yes" "$([ -f "$tt/state/demo/mla-gateway.pid" ] && echo yes || echo no)" "and then starts the tunnel"
PATH="$tt/bin:$PATH" tunnels_stop /kc demo >/dev/null 2>&1
rm -rf "$tt/state" "$tt/kubectl.calls" "$tt/svc.n"
out="$(PATH="$tt/bin:$PATH" MLA_SVC_AFTER=999 MLA_TUNNEL_WAIT_SLEEP=0 MLA_TUNNEL_WAIT_ATTEMPTS=3 tunnels_add_mla_gateway /kc demo 2>&1)"; rc=$?
assert_eq "1" "$rc" "gives up (returns 1) if the service never appears"
assert_contains "$out" "mla-gateway-ext" "and says which service it waited for"
PATH="$tt/bin:$PATH" tunnels_stop /kc demo >/dev/null 2>&1
unset KKP_STATE_DIR
rm -rf "$tt"

rm -rf "$d" "$sd"
finish
