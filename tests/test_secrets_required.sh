#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/secrets.sh"

base="DASHBOARD_LOGIN_EMAIL DEX_STATIC_PASSWORD_HASH DEX_KUBERMATIC_CLIENT_SECRET DEX_ISSUER_CLIENT_SECRET ISSUER_COOKIE_KEY SERVICE_ACCOUNT_KEY"
iap="DEX_IAP_GRAFANA_SECRET DEX_IAP_ALERTMANAGER_SECRET DEX_IAP_PROMETHEUS_SECRET DEX_IAP_GRAFANA_USER_SECRET DEX_IAP_ALERTMANAGER_USER_SECRET IAP_COOKIE_SECRET"

names() { required_secret_names | tr '\n' ' ' | sed 's/ $//'; }

assert_eq "$base" "$(unset SEED_MLA USERCLUSTER_MLA; names)" "switches off: only the base six"
assert_eq "$base $iap" "$(SEED_MLA=true names)" "SEED_MLA adds the IAP names"
assert_eq "$base $iap" "$(USERCLUSTER_MLA=true names)" "USERCLUSTER_MLA adds the IAP names"
assert_eq "$base" "$(SEED_MLA=false USERCLUSTER_MLA=false names)" "explicit false adds nothing"

# check_required_secrets: names every missing or CHANGEME one
for v in $base; do export "$v=x"; done
assert_ok "base satisfied with switches off" bash -c "source lib/common.sh; source lib/secrets.sh; $(for v in $base; do printf '%s=x ' "$v"; done) check_required_secrets"
out="$(SEED_MLA=true check_required_secrets 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "missing IAP secrets fail when SEED_MLA=true"
assert_contains "$out" "DEX_IAP_GRAFANA_SECRET" "missing secret is named"
out="$(DEX_ISSUER_CLIENT_SECRET=CHANGEME check_required_secrets 2>&1)"
assert_contains "$out" "DEX_ISSUER_CLIENT_SECRET" "CHANGEME value is named"

# check_second_user: optional, both or neither, must differ from the main login
second() { bash -c "source lib/common.sh; source lib/secrets.sh; DASHBOARD_LOGIN_EMAIL=Me@example.com; $1 check_second_user && echo \"\$DEX_USER2\""; }
assert_eq "false" "$(second '')" "no second user: switch off"
assert_eq "true" "$(second 'DASHBOARD_USER2_EMAIL=dev@example.com DEX_USER2_PASSWORD_HASH=h')" "both set: switch on"
assert_fail "only the e-mail fails" bash -c "source lib/common.sh; source lib/secrets.sh; DASHBOARD_USER2_EMAIL=dev@example.com check_second_user"
assert_fail "only the hash fails" bash -c "source lib/common.sh; source lib/secrets.sh; DEX_USER2_PASSWORD_HASH=h check_second_user"
assert_fail "CHANGEME fails" bash -c "source lib/common.sh; source lib/secrets.sh; DASHBOARD_USER2_EMAIL=dev@example.com DEX_USER2_PASSWORD_HASH=CHANGEME check_second_user"
assert_fail "same e-mail as the main login fails (case-insensitive)" bash -c "source lib/common.sh; source lib/secrets.sh; DASHBOARD_LOGIN_EMAIL=Me@example.com DASHBOARD_USER2_EMAIL=me@EXAMPLE.com DEX_USER2_PASSWORD_HASH=h check_second_user"
out="$(bash -c "source lib/common.sh; source lib/secrets.sh; DASHBOARD_USER2_EMAIL=dev@example.com check_second_user" 2>&1)"
assert_contains "$out" "DEX_USER2_PASSWORD_HASH" "error names the missing half"
finish
