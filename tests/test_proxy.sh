#! /bin/bash
# shellcheck disable=SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/proxy.sh"

out="$(proxy_hint kkp.lab.example.com 18080 18443 192.0.2.10 false false kubermatic)"
assert_contains "$out" "kkp.lab.example.com" "names the public host"
assert_contains "$out" "https://192.0.2.10:18443" "gives the upstream (box LAN IP + HTTPS port)"
assert_contains "$out" "proxy_ssl_server_name on;" "tells the proxy to send SNI (the Gateway listener matches the hostname)"
assert_contains "$out" 'proxy_ssl_name $host;' "and which name"
assert_contains "$out" "Websockets" "websocket support is called out"
assert_eq "0" "$(grep -c 'grafana' <<<"$out")" "no MLA hostnames when the stacks are off"

out="$(proxy_hint kkp.lab.example.com 18080 18443 192.0.2.10 true false kubermatic)"
for h in grafana prometheus alertmanager; do assert_contains "$out" "${h}.kkp.lab.example.com" "seed MLA host ${h}"; done
assert_eq "0" "$(grep -c 'grafana-user' <<<"$out")" "no user-cluster MLA hosts yet"
out="$(proxy_hint kkp.lab.example.com 18080 18443 192.0.2.10 false true kubermatic)"
for h in grafana-user alertmanager-user; do assert_contains "$out" "${h}.kubermatic.kkp.lab.example.com" "user-cluster MLA host ${h} includes the seed name"; done
assert_eq "0" "$(grep -c "grafana-user.kkp.lab" <<<"$out")" "and not the old name without it"
out="$(proxy_hint kkp.lab.example.com 18080 18443 192.0.2.10 true true kubermatic)"
assert_eq "6" "$(grep -cE '^ +[a-z.-]+\.lab\.example\.com +->|^ +kkp\.lab\.example\.com +->' <<<"$out")" "domain + 5 MLA hosts = 6 names when everything is on"

# ports_are_default
assert_ok "80/443 are the defaults" ports_are_default 80 443
assert_fail "anything else is not" ports_are_default 18080 18443
assert_fail "one non-default is enough" ports_are_default 80 18443

# valid_port
assert_ok "18443 valid" valid_port 18443
for bad in 0 70000 abc "" -1 "80 443"; do assert_fail "port '${bad}' rejected" valid_port "$bad"; done
finish
