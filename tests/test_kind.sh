#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"
source "$(dirname "$0")/../lib/kind.sh"

out="$(mktemp)"
render_kind_config "$out"
cfg="$(cat "$out")"
assert_contains "$cfg" 'hostPort: 443' "https host port"
assert_contains "$cfg" 'containerPort: 30443' "https nodeport"
assert_contains "$cfg" 'hostPort: 80' "http host port"
assert_contains "$cfg" 'containerPort: 30080' "http nodeport"
assert_contains "$cfg" 'endpoint = ["http://kind-registry-quay:5000"]' "quay mirror patch"
assert_eq "0" "$(grep -cE "hostPort: 8[0-9]{3}" <<<"$cfg")" "no 8xxx host ports"
rm -f "$out"
out="$(mktemp)"
KKP_HOST_HTTP_PORT=18080 KKP_HOST_HTTPS_PORT=18443 render_kind_config "$out"
assert_contains "$(cat "$out")" "hostPort: 18443" "https host port overridable"
assert_contains "$(cat "$out")" "hostPort: 18080" "http host port overridable"
rm -f "$out"
# KIND_NODE_IMAGE pins the node image (= the Kubernetes version of the seed and of the worker's kubelet)
out="$(mktemp)"
KIND_NODE_IMAGE=kindest/node:v1.37.0 render_kind_config "$out"
assert_contains "$(cat "$out")" "image: kindest/node:v1.37.0" "node image rendered when set"
(unset KIND_NODE_IMAGE; render_kind_config "$out")
assert_eq "0" "$(grep -c 'image:' "$out")" "no image line when unset (kind default)"

# CPU limit
assert_ok "2 is a valid cpu limit" cpu_limit_valid 2
assert_ok "2.5 is a valid cpu limit" cpu_limit_valid 2.5
assert_fail "0 is not valid" cpu_limit_valid 0
assert_fail "abc is not valid" cpu_limit_valid abc
assert_fail "negative is not valid" cpu_limit_valid -1
stubs="$(mktemp -d)"
printf '#!/bin/sh\necho "$@" >> "%s/podman.calls"\n' "$stubs" >"$stubs/podman"; chmod +x "$stubs/podman"
PATH="$stubs:$PATH" apply_cpu_limit node1 4 >/dev/null 2>&1
assert_contains "$(cat "$stubs/podman.calls")" "update --cpus 4 node1" "podman update applied"
rm -f "$stubs/podman.calls"
PATH="$stubs:$PATH" apply_cpu_limit node1 "" >/dev/null 2>&1
assert_eq "no" "$([ -f "$stubs/podman.calls" ] && echo yes || echo no)" "empty limit does nothing"
rm -rf "$stubs" "$out"
finish
