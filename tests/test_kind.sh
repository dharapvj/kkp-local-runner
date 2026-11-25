#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"
source "$(dirname "$0")/../lib/kind.sh"

out="$(mktemp)"
render_kind_config "$out"
cfg="$(cat "$out")"
assert_contains "$cfg" 'hostPort: 8443' "https host port"
assert_contains "$cfg" 'containerPort: 30443' "https nodeport"
assert_contains "$cfg" 'hostPort: 8080' "http host port"
assert_contains "$cfg" 'containerPort: 30080' "http nodeport"
assert_contains "$cfg" 'endpoint = ["http://kind-registry-quay:5000"]' "quay mirror patch"
rm -f "$out"
finish
