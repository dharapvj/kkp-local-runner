#! /bin/bash
# shellcheck disable=SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"
source "$(dirname "$0")/../lib/usercluster.sh"
source "$(dirname "$0")/../lib/worker.sh"
source "$(dirname "$0")/../lib/optional.sh"

calls_file="$(mktemp)"
rec() { echo "$*" >>"$calls_file"; }
ensure_iap_ca_secret() { rec "ensure:$2"; }
deploy_seed_mla() { sleep 0.3; rec "seed-mla"; return "${FAIL_SEED:-0}"; }
deploy_usercluster_mla() { sleep 0.3; rec "usercluster-mla"; }
usercluster_create() { sleep 0.3; rec "create:$2:mla=${USERCLUSTER_RENDER_MLA:-unset}"; return "${FAIL_CREATE:-0}"; }
usercluster_join() { sleep 0.3; rec "join:$2"; }
usercluster_enable_mla() { rec "enable-mla:$2"; }
tunnels_add_mla_gateway() { rec "mla-tunnel:$2"; return "${FAIL_TUNNEL:-0}"; }
kubectl() { rec "kubectl:$*"; }

run() { : >"$calls_file"; install_optional_parts /i /c /kc /r /r/custom >/dev/null 2>&1; echo "rc=$?"; tr '\n' ' ' <"$calls_file" | sed 's/ $//'; }

out="$(SEED_MLA=false USERCLUSTER_MLA=false USERCLUSTER="" run)"
assert_eq "rc=0" "$out" "all switches off: nothing is called"
out="$(SEED_MLA=true USERCLUSTER_MLA=false USERCLUSTER="" run | tr '\n' ' ')"
assert_eq "rc=0 ensure:monitoring seed-mla kubectl:--kubeconfig /kc apply -f /r/settings.yaml" "${out% }" "SEED_MLA only"
out="$(SEED_MLA=false USERCLUSTER_MLA=true USERCLUSTER="" run | tr '\n' ' ')"
assert_eq "rc=0 ensure:mla usercluster-mla kubectl:--kubeconfig /kc apply -f /r/settings.yaml" "${out% }" "USERCLUSTER_MLA only"
out="$(SEED_MLA=false USERCLUSTER_MLA=false USERCLUSTER=demo run | tr '\n' ' ')"
assert_eq "rc=0 create:demo:mla=false join:demo" "${out% }" "USERCLUSTER alone: created (MLA deferred), joined, nothing to enable"

# stacks AND the user cluster run concurrently: CA secrets first, all three jobs overlap
# (0.3s per step), MLA is enabled on the cluster and settings applied only after the stacks
start=$SECONDS
out="$(SEED_MLA=true USERCLUSTER_MLA=true USERCLUSTER=demo run)"
took=$((SECONDS - start))
assert_eq "rc=0" "$(sed -n '1p' <<<"$out")" "stacks + cluster succeed"
seq_="$(sed -n '2p' <<<"$out")"
assert_contains "$seq_" "ensure:monitoring ensure:mla" "CA secrets are created before any deploy"
# the create/join chain is two 0.3s steps; with the stacks overlapping the whole thing stays near 0.6s
assert_eq "1" "$([ "$took" -le 1 ] && echo 1 || echo 0)" "everything overlaps (took ${took}s for 0.3s steps and a 0.6s create+join chain)"
assert_contains "$seq_" "create:demo:mla=false" "cluster created with MLA deferred (the stack is not up yet)"
assert_contains "$seq_" "enable-mla:demo mla-tunnel:demo" "MLA enabled on the cluster, then its gateway tunnel (the agents push through it)"
before="${seq_%%enable-mla:demo*}"
for w in seed-mla usercluster-mla join:demo; do assert_contains "$before" "$w" "$w finished before MLA is enabled"; done
assert_contains "$before" "kubectl:--kubeconfig /kc apply -f /r/settings.yaml" "settings applied before MLA is enabled"
settings_prefix="${before%%kubectl:*}"
for w in seed-mla usercluster-mla; do assert_contains "$settings_prefix" "$w" "settings come after $w finished"; done

# sequential escape hatch: the cluster only starts after the stacks finished
out="$(PARALLEL_INSTALL=false SEED_MLA=true USERCLUSTER_MLA=true USERCLUSTER=demo run)"
seq_="$(sed -n '2p' <<<"$out")"
assert_eq "rc=0" "$(sed -n '1p' <<<"$out")" "sequential mode succeeds"
assert_contains "$seq_" "kubectl:--kubeconfig /kc apply -f /r/settings.yaml create:demo" "sequential: settings, then the cluster"
assert_contains "$seq_" "join:demo mla-tunnel:demo" "sequential: the MLA gateway tunnel is added after the join (the service may appear a moment late)"
out="$(PARALLEL_INSTALL=false SEED_MLA=true USERCLUSTER_MLA=false USERCLUSTER=demo run)"
assert_eq "0" "$(grep -c mla-tunnel <<<"$out")" "sequential without USERCLUSTER_MLA: no MLA tunnel"
assert_contains "${seq_%%kubectl:*}" "seed-mla" "sequential: seed-mla before settings"
assert_contains "${seq_%%kubectl:*}" "usercluster-mla" "sequential: usercluster-mla before settings"

# without USERCLUSTER_MLA the cluster is not created deferred and nothing is enabled
out="$(SEED_MLA=true USERCLUSTER_MLA=false USERCLUSTER=demo run)"
assert_eq "0" "$(grep -c enable-mla <<<"$out")" "no MLA enabling when USERCLUSTER_MLA is off"

# without USERCLUSTER_MLA there is no gateway tunnel
out="$(SEED_MLA=true USERCLUSTER_MLA=false USERCLUSTER=demo run)"
assert_eq "0" "$(grep -c mla-tunnel <<<"$out")" "no MLA tunnel when USERCLUSTER_MLA is off"
# a tunnel that cannot be started is a warning, not a failed install
out="$(FAIL_TUNNEL=1 SEED_MLA=true USERCLUSTER_MLA=true USERCLUSTER=demo run)"
assert_eq "rc=0" "$(sed -n '1p' <<<"$out")" "a failed MLA tunnel does not fail the install"

# a failing stack: no MLA enabling, no settings; the cluster job still finishes cleanly
out="$(FAIL_SEED=1 SEED_MLA=true USERCLUSTER_MLA=true USERCLUSTER=demo run)"
assert_eq "rc=1" "$(sed -n '1p' <<<"$out")" "failure in one stack fails install_optional_parts"
assert_eq "0" "$(grep -c 'enable-mla' <<<"$out")" "no MLA enabling after a failed stack"
assert_eq "0" "$(grep -c 'settings.yaml' <<<"$out")" "settings not applied after a failed stack"
assert_contains "$out" "join:demo" "the cluster job was allowed to finish (no orphaned half-run)"

# a failing cluster job: fails the step, no MLA enabling
out="$(FAIL_CREATE=1 SEED_MLA=true USERCLUSTER_MLA=true USERCLUSTER=demo run)"
assert_eq "rc=1" "$(sed -n '1p' <<<"$out")" "failed cluster creation fails install_optional_parts"
assert_eq "0" "$(grep -c 'enable-mla' <<<"$out")" "no MLA enabling after a failed cluster"
assert_eq "0" "$(grep -c 'join:' <<<"$out")" "no join after a failed create"

# --- teardown_user_clusters: workers and tunnels go away
tmp="$(mktemp -d)"
printf '#!/bin/sh\ncase "$1" in ps) printf "kkp-worker-a\\nkkp-worker-b\\n" ;; *) echo "$@" >> "%s/podman.calls" ;; esac\n' "$tmp" >"$tmp/podman"; chmod +x "$tmp/podman"
mkdir -p "$tmp/state/a"
bash -c 'exec -a "kubectl port-forward svc/x" sleep 60' & pid=$!
sleep 0.3
echo "$pid" >"$tmp/state/a/apiserver.pid"
PATH="$tmp:$PATH" KKP_STATE_DIR="$tmp/state" teardown_user_clusters >/dev/null 2>&1
assert_contains "$(cat "$tmp/podman.calls")" "rm -f kkp-worker-a" "worker a container removed"
assert_contains "$(cat "$tmp/podman.calls")" "rm -f kkp-worker-b" "worker b container removed"
assert_contains "$(cat "$tmp/podman.calls")" "volume rm kkp-worker-a-var" "worker a volume removed"
assert_eq "no" "$(kill -0 "$pid" 2>/dev/null && echo yes || echo no)" "tunnel process stopped"
assert_eq "no" "$([ -f "$tmp/state/a/apiserver.pid" ] && echo yes || echo no)" "pid file removed"
kill "$pid" 2>/dev/null
rm -rf "$tmp"
finish
