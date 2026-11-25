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
finish
