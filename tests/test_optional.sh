#! /bin/bash
# shellcheck disable=SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"
source "$(dirname "$0")/../lib/usercluster.sh"
source "$(dirname "$0")/../lib/worker.sh"
source "$(dirname "$0")/../lib/optional.sh"

calls=""
ensure_iap_ca_secret() { calls+="ensure:$2 "; }
deploy_seed_mla() { calls+="seed-mla "; }
deploy_usercluster_mla() { calls+="usercluster-mla "; }
usercluster_create() { calls+="create:$2 "; }
usercluster_join() { calls+="join:$2 "; }
kubectl() { calls+="kubectl:$* "; }

run() { calls=""; install_optional_parts /i /c /kc /r /r/custom >/dev/null; echo "${calls% }"; }

SEED_MLA=false USERCLUSTER_MLA=false USERCLUSTER="" assert_eq "" "$(SEED_MLA=false USERCLUSTER_MLA=false USERCLUSTER="" run)" "all switches off: nothing is called"
assert_eq "ensure:monitoring seed-mla kubectl:--kubeconfig /kc apply -f /r/settings.yaml" "$(SEED_MLA=true USERCLUSTER_MLA=false USERCLUSTER="" run)" "SEED_MLA only"
assert_eq "ensure:mla usercluster-mla kubectl:--kubeconfig /kc apply -f /r/settings.yaml" "$(SEED_MLA=false USERCLUSTER_MLA=true USERCLUSTER="" run)" "USERCLUSTER_MLA only"
assert_eq "create:demo join:demo" "$(SEED_MLA=false USERCLUSTER_MLA=false USERCLUSTER=demo run)" "USERCLUSTER creates then joins, no stacks"
assert_eq "ensure:monitoring seed-mla ensure:mla usercluster-mla kubectl:--kubeconfig /kc apply -f /r/settings.yaml create:demo join:demo" \
  "$(SEED_MLA=true USERCLUSTER_MLA=true USERCLUSTER=demo run)" "everything, in order: stacks, settings, then the cluster"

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
