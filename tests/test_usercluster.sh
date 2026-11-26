#! /bin/bash
# shellcheck disable=SC2034,SC2317  # SC2317: the kubectl stubs are called indirectly
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/secrets.sh"
source "$(dirname "$0")/../lib/usercluster.sh"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"

# --- cluster_id_for
id1="$(cluster_id_for demo)"
assert_eq "$id1" "$(cluster_id_for demo)" "id is deterministic"
assert_eq "10" "${#id1}" "id has 10 chars"
case "$id1" in *[!a-z0-9]*) echo "  FAIL: id has invalid chars: $id1"; FAILED=1 ;; *) echo "  ok: id is [a-z0-9]" ;; esac
assert_eq "1" "$([ "$id1" != "$(cluster_id_for other)" ] && echo 1 || echo 0)" "different names give different ids"

# --- parse_supported_versions (real webhook message shape)
msg='Error from server (Forbidden): admission webhook "clusters.kubermatic.io" denied the request: [version: Unsupported value: "1.33.30": supported values: "1.33.0", "1.33.2", "1.34.1", "1.35.10", metadata.labels: Invalid value: "kkplocalp1": no such project exists]'
assert_eq "v1.33.0 v1.33.2 v1.34.1 v1.35.10" "$(parse_supported_versions "$msg" | tr '\n' ' ' | sed 's/ $//')" "versions parsed, v-prefixed, rejected value and project id excluded"
assert_eq "" "$(parse_supported_versions "some other error")" "no list -> nothing"

# --- pick_k8s_version <kubelet> <requested> <offered...>
offered=(v1.32.9 v1.33.0 v1.33.2 v1.33.13 v1.34.2 v1.34.13 v1.37.2)
assert_eq "v1.33.13" "$(pick_k8s_version v1.33.1 "" "${offered[@]}")" "default: newest patch of the kubelet's minor"
assert_eq "v1.34.2" "$(pick_k8s_version v1.33.1 v1.34.2 "${offered[@]}")" "requested newer minor within skew accepted"
out="$(pick_k8s_version v1.33.1 v1.32.9 "${offered[@]}" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "older than the kubelet refused"
assert_contains "$out" "older than the kubelet" "message says why"
out="$(pick_k8s_version v1.33.1 v1.37.2 "${offered[@]}" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "more than 3 minors ahead refused"
assert_contains "$out" "3 minors" "message mentions the skew limit"
out="$(pick_k8s_version v1.33.1 v1.33.99 "${offered[@]}" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "version not offered refused"
assert_contains "$out" "not offered" "message says not offered"
out="$(KKP_REMOTE_HOST=user@1.2.3.4 pick_k8s_version v1.35.8 "" 2>&1)"
assert_contains "$out" "./kkp-local.sh remote user@1.2.3.4 usercluster versions" "the 'versions' hint is the remote command on a remote run"
assert_fail "no offered version in range fails" pick_k8s_version v1.31.0 "" v1.36.0 v1.37.1
out="$(pick_k8s_version v1.35.8 "" v1.33.13 v1.34.2 v1.34.13 v1.36.3 v1.36.4 v1.37.0 2>&1)"
assert_contains "$out" "offered minors: 1.33 1.34 1.36 1.37" "the failure lists the minors that ARE offered"
assert_contains "$out" "KIND_NODE_IMAGE" "and says how to fix it from the node side"
out="$(pick_k8s_version v1.35.8 "" 2>&1)"
assert_contains "$out" "no versions were read" "an empty offered list is reported as such, not as a minor mismatch"
assert_fail "no offered versions at all fails" pick_k8s_version v1.33.1 ""

# --- MLA enabling waits for the project's Grafana org annotation (KKP's datasource controller gives up for good if
# MLA is enabled on a cluster before it exists, and then never creates mla-gateway-ext)
assert_eq "kkplocalp1" "$(grep -m1 'name: kkplocalp1' "$ROOT/templates/2.31/usercluster/usercluster.yaml.tmpl" | awk '{print $2}')" "the template's project is the one the code waits on"
polls="$tmp/org.polls"; : >"$polls"
kubectl() {
  case "$*" in
    *"get project"*)
      echo x >>"$polls"
      if [ "$(wc -l <"$polls")" -gt "${ORG_AFTER:-0}" ]; then printf '2'; fi ;;
    *"patch cluster"*) echo "PATCHED" >>"$tmp/org.events" ;;
  esac
  return 0
}
rm -f "$tmp/org.events"
ORG_AFTER=3 MLA_ORG_WAIT_SLEEP=0 usercluster_enable_mla /kc demo >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "enabling succeeds once the annotation has appeared"
assert_eq "4" "$(wc -l <"$polls" | tr -d ' ')" "it polled until the annotation showed up"
assert_eq "1" "$(grep -c PATCHED "$tmp/org.events")" "and patched exactly once, after that"
: >"$polls"; rm -f "$tmp/org.events"
out="$(ORG_AFTER=9999 MLA_ORG_WAIT_ATTEMPTS=3 MLA_ORG_WAIT_SLEEP=0 usercluster_enable_mla /kc demo 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "no annotation within the time: enabling fails"
assert_eq "no" "$([ -f "$tmp/org.events" ] && echo yes || echo no)" "WITHOUT patching (patching now would trigger the stall)"
assert_contains "$out" "mla.k8c.io/organization" "naming what it waited for"
assert_contains "$out" "kkplocalp1" "and which project"
unset -f kubectl

# --- usercluster_kubectl_hint: where to find the kubeconfig, from where the user is typing
out="$(unset KKP_REMOTE_HOST; usercluster_kubectl_hint demo /srv/kkp/demo-admin.kubeconfig)"
assert_contains "$out" "kubectl --kubeconfig /srv/kkp/demo-admin.kubeconfig get nodes" "local run: the file on this machine"
assert_eq "1" "$(wc -l <<<"$out" | tr -d ' ')" "one line"
out="$(KKP_REMOTE_HOST=user@1.2.3.4 usercluster_kubectl_hint demo /home/user/kkp-local-runner/demo-admin.kubeconfig)"
assert_contains "$out" "./kkp-local.sh remote user@1.2.3.4 fetch" "remote run: fetch it first (the file is on the other machine)"
assert_contains "$out" "kubectl --kubeconfig ./remote/user@1.2.3.4/demo-admin.kubeconfig get nodes" "then use the fetched copy"
assert_eq "0" "$(grep -c '/home/user/kkp-local-runner' <<<"$out")" "the path on the host is not shown as if it were usable here"

# --- offered_minors <versions...>
assert_eq "1.33 1.34 1.36" "$(offered_minors v1.33.13 v1.34.2 v1.34.13 v1.36.3 | tr '\n' ' ' | sed 's/ $//')" "distinct minors, sorted"

# --- usercluster_render
export DASHBOARD_LOGIN_EMAIL=me@example.com
(unset USERCLUSTER_MLA; usercluster_render demo v1.33.13 "$tmp/r1")
out="$(cat "$tmp/r1/usercluster.yaml")"
assert_eq "0" "$(grep -c '__' <<<"$out")" "no tokens left"
assert_contains "$out" "dc: byo-local" "bring-your-own datacenter"
assert_contains "$out" "version: v1.33.13" "version rendered"
assert_contains "$out" "name: $id1" "cluster id as metadata.name"
assert_contains "$out" "humanReadableName: demo" "human readable name"
assert_contains "$out" "userEmail: me@example.com" "owner binding email"
assert_eq "0" "$(grep -c 'loggingEnabled' <<<"$out")" "no MLA block when USERCLUSTER_MLA off"
USERCLUSTER_MLA=true usercluster_render demo v1.33.13 "$tmp/r2"
assert_contains "$(cat "$tmp/r2/usercluster.yaml")" "loggingEnabled: true" "MLA block when USERCLUSTER_MLA on"
if python3 -c "
import yaml
list(yaml.safe_load_all(open('$tmp/r2/usercluster.yaml')))"; then echo "  ok: rendered YAML is valid"; else echo "  FAIL: invalid YAML"; FAILED=1; fi

# --- check_skew <kubelet> <version>
assert_ok "same minor ok" check_skew v1.33.1 v1.33.13
assert_ok "+3 minors ok" check_skew v1.33.1 v1.36.2
assert_fail "older minor refused" check_skew v1.33.1 v1.32.9
assert_fail "+4 minors refused" check_skew v1.33.1 v1.37.2

# --- usercluster_create on an EXISTING cluster keeps its version and never probes
calls="$tmp/kubectl.calls"; : >"$calls"
kubectl() {
  echo "$*" >>"$calls"
  case "$*" in
    *"get nodes"*) printf 'v1.33.1' ;;
    *"get cluster"*"spec.version"*) printf 'v1.34.2' ;;
    *"get cluster"*"status.phase"*) printf 'Running' ;;
    *"apply --dry-run=server"*) echo "PROBE-CALLED" >>"$calls" ;;
    *"apply -f"*) f="${!#}"; cp "$f" "$tmp/applied.yaml" ;;
  esac
  return 0
}
(unset USERCLUSTER_K8S_VERSION; usercluster_create /kc demo >/dev/null 2>&1)
assert_contains "$(cat "$tmp/applied.yaml")" "version: v1.34.2" "re-run keeps the existing cluster version"
assert_eq "0" "$(grep -c PROBE-CALLED "$calls")" "no webhook probe for an existing cluster"

# --- MLA deferral: a NEW cluster is rendered without MLA when asked, an existing one keeps the configured value
kubectl() {
  echo "$*" >>"$calls"
  case "$*" in
    *"get project"*) printf "2" ;;
    *"get nodes"*) printf 'v1.33.1' ;;
    *"get cluster"*"spec.version"*) printf '%s' "${EXISTING_VERSION:-}" ;;
    *"get cluster"*"status.phase"*) printf 'Running' ;;
    *"apply --dry-run=server"*) printf 'supported values: "1.33.0", "1.33.13"' ;;
    *"apply -f"*) f="${!#}"; cp "$f" "$tmp/applied2.yaml" ;;
  esac
  return 0
}
: >"$calls"
(unset EXISTING_VERSION; USERCLUSTER_MLA=true USERCLUSTER_RENDER_MLA=false usercluster_create /kc demo >/dev/null 2>&1)
assert_eq "0" "$(grep -c loggingEnabled "$tmp/applied2.yaml")" "new cluster + deferral: no MLA block yet"
(EXISTING_VERSION=v1.33.13 USERCLUSTER_MLA=true USERCLUSTER_RENDER_MLA=false usercluster_create /kc demo >/dev/null 2>&1)
assert_contains "$(cat "$tmp/applied2.yaml")" "loggingEnabled: true" "existing cluster: the configured MLA is kept (no flap)"
(unset EXISTING_VERSION; USERCLUSTER_MLA=true usercluster_create /kc demo >/dev/null 2>&1)
assert_contains "$(cat "$tmp/applied2.yaml")" "loggingEnabled: true" "standalone create (stacks already there): MLA on at creation"
: >"$calls"
usercluster_enable_mla /kc demo >/dev/null 2>&1
assert_contains "$(cat "$calls")" "patch cluster $(cluster_id_for demo) --type merge" "enable-mla patches the cluster"
assert_contains "$(cat "$calls")" '"loggingEnabled":true' "patch enables logging"
assert_contains "$(cat "$calls")" '"monitoringEnabled":true' "patch enables monitoring"
unset -f kubectl

# --- the probe works without any secrets loaded (usercluster versions does not load them)
kubectl() {
  case "$*" in
    *"apply --dry-run=server"*) printf 'denied: supported values: "1.35.0", "1.36.3"' ;;
  esac
  return 0
}
assert_eq "v1.35.0 v1.36.3" "$(unset DASHBOARD_LOGIN_EMAIL; offered_versions /kc demo 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" "offered_versions needs no DASHBOARD_LOGIN_EMAIL"
unset -f kubectl

# --- right after install the cluster webhook may not be serving yet: the probe waits and retries
cnt="$tmp/probe.count"; : >"$cnt"
kubectl() {
  case "$*" in
    *"apply --dry-run=server"*)
      echo x >>"$cnt"
      if [ "$(wc -l <"$cnt")" -le "${WEBHOOK_DOWN_CALLS:-2}" ]; then
        echo 'Error from server (InternalError): Internal error occurred: failed calling webhook "clusters.kubermatic.io": dial tcp 10.96.0.5:443: connect: connection refused'
      else
        printf 'denied: supported values: "1.35.0", "1.35.10"'
      fi
      ;;
  esac
  return 0
}
out="$(USERCLUSTER_PROBE_SLEEP=0 offered_versions /kc demo 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
assert_eq "v1.35.0 v1.35.10" "$out" "a webhook that is not ready yet is waited for, then the list is read"
assert_eq "3" "$(wc -l <"$cnt" | tr -d ' ')" "it took three probes (two not-ready answers, then the list)"
: >"$cnt"
out="$(WEBHOOK_DOWN_CALLS=99 USERCLUSTER_PROBE_ATTEMPTS=4 USERCLUSTER_PROBE_SLEEP=0 offered_versions /kc demo 2>&1 >/dev/null)"
assert_eq "4" "$(wc -l <"$cnt" | tr -d ' ')" "gives up after USERCLUSTER_PROBE_ATTEMPTS probes"
assert_eq "1" "$(grep -c 'could not read the supported versions' <<<"$out")" "and reports once, with what the webhook said"
assert_contains "$out" "connection refused" "the webhook's own words are shown"
unset -f kubectl

# --- the probe uses a throwaway cluster name (always the CREATE path) and reports unparsable answers
kubectl() {
  case "$*" in
    *"apply --dry-run=server"*) f="${!#}"; cp "$f" "$tmp/probe.yaml"; echo "Error: webhook said something unexpected" ;;
  esac
  return 0
}
err="$(USERCLUSTER_PROBE_SLEEP=0 offered_versions /kc demo 2>&1 >/dev/null)"
assert_contains "$(cat "$tmp/probe.yaml")" "humanReadableName: kkp-probe" "probe renders a throwaway cluster, not the real one"
assert_contains "$err" "unexpected" "unparsable webhook answer is shown"
unset -f kubectl

rm -rf "$tmp"
finish
