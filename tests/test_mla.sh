#! /bin/bash
# shellcheck disable=SC2034
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/secrets.sh"
source "$(dirname "$0")/../lib/mla.sh"

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
export KKP_DOMAIN=kkp.1.2.3.4.nip.io SEED_NAME=kubermatic

# --- conditional blocks in render_templates
mkdir -p "$tmp/t"
cat >"$tmp/t/c.yaml.tmpl" <<'EOT'
always: 1
{{#IF FEATURE_X}}
only_x: __SECRET_NEEDS_X__
{{/IF}}
tail: 1
EOT
assert_ok "hidden block may reference unset secrets" bash -c "source lib/common.sh; source lib/secrets.sh; unset FEATURE_X NEEDS_X; render_templates $tmp/t $tmp/o1"
assert_eq "0" "$(grep -c only_x "$tmp/o1/c.yaml")" "block hidden when switch unset"
assert_eq "1" "$(grep -c '^tail' "$tmp/o1/c.yaml")" "lines after the block kept"
FEATURE_X=true NEEDS_X=val render_templates "$tmp/t" "$tmp/o2"
assert_contains "$(cat "$tmp/o2/c.yaml")" "only_x: val" "block shown and token substituted when true"
assert_eq "0" "$(grep -c '{{' "$tmp/o2/c.yaml")" "no directive lines leak into output"
FEATURE_X=false render_templates "$tmp/t" "$tmp/o3"
assert_eq "0" "$(grep -c only_x "$tmp/o3/c.yaml")" "explicit false hides the block"

# --- shipped templates: switches off vs on
for v in DASHBOARD_LOGIN_EMAIL DEX_STATIC_PASSWORD_HASH DEX_KUBERMATIC_CLIENT_SECRET DEX_ISSUER_CLIENT_SECRET ISSUER_COOKIE_KEY SERVICE_ACCOUNT_KEY \
  DEX_IAP_GRAFANA_SECRET DEX_IAP_ALERTMANAGER_SECRET DEX_IAP_PROMETHEUS_SECRET DEX_IAP_GRAFANA_USER_SECRET DEX_IAP_ALERTMANAGER_USER_SECRET IAP_COOKIE_SECRET; do
  export "$v=s-$v"
done
(unset SEED_MLA USERCLUSTER_MLA; render_templates "$root/templates/2.31" "$tmp/off")
assert_eq "0" "$(grep -c 'UserClusterMLA' "$tmp/off/kubermatic.yaml")" "gate absent with switches off"
assert_eq "0" "$(grep -c 'userClusterMLAEnabled' "$tmp/off/seed.yaml")" "seed MLA absent with switches off"
assert_eq "0" "$(grep -c 'grafana' "$tmp/off/helm-values.yaml")" "no IAP dex clients with switches off"
assert_eq "0" "$(grep -c . "$tmp/off/values-seed-mla.yaml")" "seed-mla values blank when off"
assert_eq "0" "$(grep -c . "$tmp/off/values-usercluster-mla.yaml")" "usercluster-mla values blank when off"

SEED_MLA=true USERCLUSTER_MLA=true render_templates "$root/templates/2.31" "$tmp/on"
assert_contains "$(cat "$tmp/on/kubermatic.yaml")" "UserClusterMLA: true" "gate present when USERCLUSTER_MLA"
assert_contains "$(cat "$tmp/on/seed.yaml")" "userClusterMLAEnabled: true" "seed MLA present when USERCLUSTER_MLA"
assert_contains "$(cat "$tmp/on/helm-values.yaml")" "id: grafana_user_self" "user-cluster dex client present"
assert_contains "$(cat "$tmp/on/helm-values.yaml")" "id: prometheus" "seed dex client present"
for h in grafana alertmanager prometheus; do
  assert_contains "$(cat "$tmp/on/helm-values.yaml")" "https://${h}.kkp.1.2.3.4.nip.io/oauth/callback" "dex redirect URI for ${h}"
done
# the dashboard builds the user-cluster MLA URLs as <prefix>.<seed name>.<domain>
for h in grafana-user alertmanager-user; do
  assert_contains "$(cat "$tmp/on/helm-values.yaml")" "https://${h}.kubermatic.kkp.1.2.3.4.nip.io/oauth/callback" "dex redirect URI for ${h} includes the seed name"
  assert_contains "$(cat "$tmp/on/values-usercluster-mla.yaml")" "host: \"${h}.kubermatic.kkp.1.2.3.4.nip.io\"" "IAP host for ${h} includes the seed name"
  assert_contains "$(cat "$tmp/on/settings.yaml")" "https://${h}.kubermatic.kkp.1.2.3.4.nip.io" "custom link for ${h} includes the seed name"
  assert_eq "0" "$(cat "$tmp/on/helm-values.yaml" "$tmp/on/values-usercluster-mla.yaml" "$tmp/on/settings.yaml" | grep -c "${h}\.kkp\.1\.2\.3\.4")" "no ${h} URL without the seed name"
done
assert_contains "$(cat "$tmp/on/seed.yaml")" "name: ${SEED_NAME}" "the Seed resource carries the same name the URLs use"
assert_eq "0" "$(grep -c 'oauth2/callback' "$tmp/on/helm-values.yaml")" "no wrong /oauth2/callback URIs"
assert_contains "$(cat "$tmp/on/helm-values.yaml")" "https://grafana.kkp.1.2.3.4.nip.io/oauth/callback" "redirect URI is port-free and matches oauth2-proxy's /oauth/callback"
assert_contains "$(cat "$tmp/on/values-seed-mla.yaml")" "client_id: prometheus" "seed IAP deployment"
assert_contains "$(cat "$tmp/on/values-seed-mla.yaml")" "oidc_issuer_url: https://kkp.1.2.3.4.nip.io/dex" "IAP issuer port-free"
assert_contains "$(cat "$tmp/on/values-usercluster-mla.yaml")" "client_id: grafana_user_self" "user IAP deployment"
assert_eq "0" "$(grep -rc ':8443' "$tmp/on" | awk -F: '{s+=$2} END {print s}')" "no :8443 anywhere"
(SEED_MLA=true; unset USERCLUSTER_MLA; render_templates "$root/templates/2.31" "$tmp/seedonly")
assert_eq "0" "$(grep -c 'grafana_user_self' "$tmp/seedonly/helm-values.yaml")" "user-cluster clients absent with only SEED_MLA"
if python3 -c "
import yaml,glob
for f in glob.glob('$tmp/on/*.yaml'):
    list(yaml.safe_load_all(open(f)))
"; then echo "  ok: all rendered files are valid YAML"; else echo "  FAIL: invalid YAML rendered"; FAILED=1; fi

# --- EE: the pull secret is injected as a YAML block scalar, and only for EDITION_EE
json='{"auths":{"quay.io/kubermatic":{"auth":"dXNlcjp0b2tlbjoxMjM="}}}'
(unset EDITION_EE; render_templates "$root/templates/2.31" "$tmp/ce")
assert_eq "0" "$(grep -c imagePullSecret "$tmp/ce/kubermatic.yaml")" "CE: no imagePullSecret rendered"
EDITION_EE=true IMAGE_PULL_SECRET_JSON="$json" render_templates "$root/templates/2.31" "$tmp/ee"
assert_contains "$(cat "$tmp/ee/kubermatic.yaml")" "imagePullSecret: |" "EE: imagePullSecret rendered as a block scalar"
got="$(python3 -c "
import yaml
d = yaml.safe_load(open('$tmp/ee/kubermatic.yaml'))
print(d['spec']['imagePullSecret'].strip())")"
assert_eq "$json" "$got" "the YAML value round-trips to exactly the JSON"
assert_contains "$(cat "$tmp/ee/kubermatic.yaml")" "clientID: kubermatic" "the rest of the config is intact"
if (unset IMAGE_PULL_SECRET_JSON; EDITION_EE=true render_templates "$root/templates/2.31" "$tmp/ee2" >/dev/null 2>&1); then
  echo "  FAIL: EE without the secret rendered a config"; FAILED=1
else
  echo "  ok: EE without the secret fails to render (never a config without it)"
fi

# --- EE: the OPERATOR image must be the EE one; it decides the image of every other component
assert_eq "0" "$(grep -c 'kubermatic-ee' "$tmp/ce/helm-values.yaml")" "CE: operator image left at the chart default"
assert_contains "$(cat "$tmp/ee/helm-values.yaml")" "repository: quay.io/kubermatic/kubermatic-ee" "EE: operator image repository is kubermatic-ee"
if [ -d "$root/.cache/v2.31.4/charts/kubermatic-operator" ] && command -v helm >/dev/null; then
  img="$(helm template op "$root/.cache/v2.31.4/charts/kubermatic-operator" -f "$tmp/ee/helm-values.yaml" 2>/dev/null | grep -m1 'image:' | tr -d " '\"")"
  assert_contains "$img" "quay.io/kubermatic/kubermatic-ee:" "the operator chart renders the EE image from our values"
  img="$(helm template op "$root/.cache/v2.31.4/charts/kubermatic-operator" -f "$tmp/ce/helm-values.yaml" 2>/dev/null | grep -m1 'image:' | tr -d " '\"")"
  assert_eq "0" "$(grep -c 'kubermatic-ee' <<<"$img")" "and the CE image for CE"
fi

# --- settings.yaml: a freshly created KubermaticSetting needs every required field
for f in displayAPIDocs displayDemoInfo displayTermsOfService enableDashboard enableExternalClusterImport enableOIDCKubeconfig \
  mlaAlertmanagerPrefix mlaGrafanaPrefix restrictProjectCreation restrictProjectDeletion restrictProjectModification userProjectsLimit; do
  assert_contains "$(cat "$tmp/on/settings.yaml")" "  ${f}:" "settings has required field ${f}"
done
assert_contains "$(cat "$tmp/on/settings.yaml")" "mlaGrafanaPrefix: grafana-user" "user-cluster grafana prefix matches the IAP host"

# --- deploy functions
stub="$tmp/installer"
printf '#!/bin/sh\necho "$@" > "%s.args"\n' "$stub" >"$stub"; chmod +x "$stub"
mkdir -p "$tmp/custom"; touch "$tmp/custom/10-a.yaml"
deploy_seed_mla "$stub" /charts /kc /rendered "$tmp/custom" >/dev/null
a="$(cat "$stub.args")"
assert_contains "$a" "deploy seed-mla" "seed-mla stack name"
assert_contains "$a" "--mla-include-iap" "IAP included"
assert_contains "$a" "--helm-values /rendered/helm-values.yaml --helm-values /rendered/values-seed-mla.yaml --helm-values $tmp/custom/10-a.yaml" "values order: base, stack, custom"
assert_contains "$a" "--helm-timeout 15m" "long helm timeout"
deploy_usercluster_mla "$stub" /charts /kc /rendered "$tmp/custom" >/dev/null
assert_contains "$(cat "$stub.args")" "deploy usercluster-mla" "usercluster-mla stack name"
assert_contains "$(cat "$stub.args")" "--helm-values /rendered/values-usercluster-mla.yaml" "usercluster values file"

# --- ensure_iap_ca_secret
printf '#!/bin/sh\necho "$@" >> "%s/kubectl.calls"\ncase "$*" in *jsonpath*) printf Q0E= ;; esac\ncat >/dev/null 2>&1 </dev/null\n' "$tmp" >"$tmp/kubectl"; chmod +x "$tmp/kubectl"
PATH="$tmp:$PATH" ensure_iap_ca_secret /kc mla >/dev/null 2>&1
calls="$(cat "$tmp/kubectl.calls")"
assert_contains "$calls" "create ns mla" "namespace ensured"
assert_contains "$calls" "create secret generic iap-ca -n mla" "CA secret created in the IAP namespace"
assert_contains "$calls" "local-kind-ca-secret" "CA taken from the cert-manager secret"

rm -rf "$tmp"
finish
