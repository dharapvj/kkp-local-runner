#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/install.sh"

corefile=$'.:53 {\n    errors\n    kubernetes cluster.local in-addr.arpa ip6.arpa {\n       pods insecure\n    }\n    forward . /etc/resolv.conf\n}'
target="envoy-x.envoy-gateway-controller.svc.cluster.local"

once="$(coredns_add_rewrite "$corefile" kkp.1.2.3.4.nip.io "$target")"
assert_contains "$once" "rewrite name kkp.1.2.3.4.nip.io ${target}" "rewrite added"
assert_eq "1" "$(grep -c 'rewrite name' <<<"$once")" "exactly one rewrite"
twice="$(coredns_add_rewrite "$once" kkp.1.2.3.4.nip.io "$target")"
assert_eq "$once" "$twice" "idempotent"
rw="$(grep -n 'rewrite name' <<<"$once" | cut -d: -f1)"
k="$(grep -n 'kubernetes cluster.local' <<<"$once" | cut -d: -f1)"
assert_eq "1" "$([ "$rw" -lt "$k" ] && echo 1 || echo 0)" "rewrite precedes kubernetes plugin"

kc="$(mktemp)"
printf 'clusters:\n- cluster:\n    certificate-authority-data: AAA\n    server: https://127.0.0.1:41234\n  name: kind-x\n' >"$kc"
kubeconfig_point_in_cluster "$kc"
assert_contains "$(cat "$kc")" "server: https://kubernetes.default.svc.cluster.local." "server rewritten"
assert_contains "$(cat "$kc")" "certificate-authority-data: AAA" "CA data kept"
rm -f "$kc"
# deploy_master must not preflight-connect to the Seed's in-cluster kubeconfig
# from the host (breaks every re-run once the Seed exists).
stub="$(mktemp)"
printf '#!/bin/sh\necho "$@" > "%s.args"\n' "$stub" >"$stub"
chmod +x "$stub"
deploy_master "$stub" /charts /kc /rendered >/dev/null
assert_contains "$(cat "$stub.args")" "--skip-seed-validation kubermatic" "deploy skips host-side seed validation"
rm -f "$stub" "$stub.args"

# custom overlay: extra --helm-values files are appended after the rendered one, sorted
custom="$(mktemp -d)"
touch "$custom/20-b.yaml" "$custom/10-a.yaml" "$custom/ignored.txt"
stub="$(mktemp)"
printf '#!/bin/sh\necho "$@" > "%s.args"\n' "$stub" >"$stub"
chmod +x "$stub"
deploy_master "$stub" /charts /kc /rendered "$custom" >/dev/null
assert_contains "$(cat "$stub.args")" "--helm-values /rendered/helm-values.yaml --helm-values ${custom}/10-a.yaml --helm-values ${custom}/20-b.yaml" "custom values appended in order"
assert_eq "0" "$(grep -c ignored "$stub.args")" "non-yaml custom files ignored"
deploy_master "$stub" /charts /kc /rendered /nonexistent-dir >/dev/null
assert_eq "1" "$(grep -o -- '--helm-values' "$stub.args" | wc -l)" "missing custom dir adds nothing"
rm -rf "$custom" "$stub" "$stub.args"
finish
