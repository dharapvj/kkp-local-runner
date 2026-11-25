#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"

patch="$(registry_containerd_patch)"
assert_contains "$patch" 'registry.mirrors."quay.io"' "quay.io stanza"
assert_contains "$patch" 'endpoint = ["http://kind-registry-quay:5000"]' "quay endpoint"
assert_contains "$patch" 'endpoint = ["http://kind-registry-docker:5000"]' "docker endpoint"
assert_eq "4" "$(grep -c 'registry.mirrors' <<<"$patch")" "exactly 4 mirror stanzas"
finish
