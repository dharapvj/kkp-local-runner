#! /bin/bash
# shellcheck disable=SC2034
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
assert_fail "no offered version in range fails" pick_k8s_version v1.31.0 "" v1.36.0 v1.37.1
assert_fail "no offered versions at all fails" pick_k8s_version v1.33.1 ""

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

rm -rf "$tmp"
finish
