#! /bin/bash
# shellcheck disable=SC2034,SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/domain.sh"
source "$(dirname "$0")/../lib/secrets.sh"

# --- detect_domain
assert_eq "kkp.1.2.3.4.nip.io" "$(DOMAIN=kkp.1.2.3.4.nip.io detect_domain)" "DOMAIN override wins"
assert_eq "kkp.10.0.0.7.nip.io" "$(unset DOMAIN; KKP_IP_CMD='echo 10.0.0.7' detect_domain)" "domain from detected ip"
out="$(unset DOMAIN; KKP_IP_CMD=true detect_domain 2>&1)"
assert_fail "no ip and no DOMAIN fails" bash -c 'unset DOMAIN; source lib/common.sh; source lib/domain.sh; KKP_IP_CMD=true detect_domain'
case "$out" in *'..'*) echo "  FAIL: malformed domain emitted"; FAILED=1 ;; *) echo "  ok: no malformed domain" ;; esac

# --- ip_from_route_output (default-route source address, not an assumed eth0)
assert_eq "192.168.1.50" "$(ip_from_route_output '1.1.1.1 via 192.168.1.1 dev enp5s0 src 192.168.1.50 uid 1000')" "src address parsed"
assert_eq "" "$(ip_from_route_output 'RTNETLINK answers: Network is unreachable')" "no route -> empty"

# --- load_secrets
tmp="$(mktemp -d)"
printf "FOO='bar'\n" >"$tmp/good.env"
printf "FOO='CHANGEME'\n" >"$tmp/bad.env"
assert_fail "missing secrets file fails" load_secrets "$tmp/nope.env"
assert_fail "CHANGEME value fails" load_secrets "$tmp/bad.env"
assert_ok "good secrets file loads" load_secrets "$tmp/good.env"

# --- render_templates
mkdir -p "$tmp/t" "$tmp/o"
printf 'host: __KKP_DOMAIN__\nhash: __SECRET_HASH__\n' >"$tmp/t/a.yaml.tmpl"
printf 'static: yes\n' >"$tmp/t/b.yaml"
export KKP_DOMAIN=kkp.1.2.3.4.nip.io
export HASH='$2a$10$ab/c&d'
assert_ok "render succeeds" render_templates "$tmp/t" "$tmp/o"
assert_eq 'hash: $2a$10$ab/c&d' "$(grep hash "$tmp/o/a.yaml")" "secret substituted literally (\$, /, &)"
assert_eq "host: kkp.1.2.3.4.nip.io" "$(grep host "$tmp/o/a.yaml")" "domain substituted"
assert_eq "static: yes" "$(cat "$tmp/o/b.yaml")" "plain files copied"
unset HASH
assert_fail "unset secret fails" render_templates "$tmp/t" "$tmp/o2"

# --- __VAR_<NAME>__ (non-secret values)
mkdir -p "$tmp/tv"
printf 'name: __VAR_CLUSTER_NAME__\n' >"$tmp/tv/v.yaml.tmpl"
CLUSTER_NAME=demo render_templates "$tmp/tv" "$tmp/ov"
assert_eq "name: demo" "$(grep '^name' "$tmp/ov/v.yaml")" "__VAR_ token substituted"
assert_fail "unset __VAR_ token fails" bash -c "source lib/common.sh; source lib/secrets.sh; unset CLUSTER_NAME; render_templates $tmp/tv $tmp/ov2"

# --- C1: a user filling in only the assignments (comment keeps the word) loads
sed "s/='CHANGEME'/='x'/" secrets/secrets.env.example >"$tmp/user.env"
assert_ok "example filled by hand loads despite CHANGEME in comment" load_secrets "$tmp/user.env"

# --- shipped templates render cleanly with the example secrets
sed "s/CHANGEME/x/" secrets/secrets.env.example >"$tmp/ex.env"
assert_ok "example secrets load" load_secrets "$tmp/ex.env"
export KKP_DOMAIN=kkp.1.2.3.4.nip.io SEED_NAME=kubermatic
assert_ok "shipped templates render" render_templates templates/2.31 "$tmp/r"
assert_eq "0" "$(grep -rc '__[A-Z_]*__' "$tmp/r" | awk -F: '{s+=$2} END {print s}')" "no tokens left"
assert_contains "$(cat "$tmp/r/helm-values.yaml")" "nodePort: 30443" "gateway nodeport pinned"
assert_contains "$(cat "$tmp/r/helm-values.yaml")" "replicaCount: 1" "dex single replica"
assert_eq "0" "$(grep -c defaultApplicationCatalog "$tmp/r/kubermatic.yaml")" "CE: no application catalog setting (EE enables it, see test_mla.sh)"
assert_contains "$(cat "$tmp/r/kubermatic.yaml")" "masterController:" "light resource requests for kubermatic components"


# --- optional second dex user: hidden by default, rendered with DEX_USER2=true
assert_eq "0" "$(grep -c 'username: user2' "$tmp/r/helm-values.yaml")" "no second dex user by default"
DEX_USER2=true DASHBOARD_USER2_EMAIL=dev@example.com DEX_USER2_PASSWORD_HASH='$2a$10$abc' \
  render_templates templates/2.31 "$tmp/r2"
hv2="$(cat "$tmp/r2/helm-values.yaml")"
assert_contains "$hv2" "- email: dev@example.com" "second dex user rendered"
assert_contains "$hv2" "hash: '\$2a\$10\$abc'" "its hash rendered verbatim"
assert_eq "2" "$(grep -c 'userID:' "$tmp/r2/helm-values.yaml")" "two static users"
assert_eq "2" "$(grep -oE 'userID: [0-9a-f-]+' "$tmp/r2/helm-values.yaml" | sort -u | wc -l | tr -d ' ')" "distinct userIDs"

rm -rf "$tmp"
finish
