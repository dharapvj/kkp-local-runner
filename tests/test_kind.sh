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
finish
