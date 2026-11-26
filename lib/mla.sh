#! /bin/bash
# Seed / user-cluster MLA stacks via kubermatic-installer. Meant to be sourced;
# requires lib/common.sh. Rendered values come from templates/2.31 (empty when
# the matching switch is off, so these are only called when it is on).

# _deploy_mla_stack <stack> <installer> <charts_dir> <kubeconfig> <rendered_dir> [custom_dir]
# values order: base, stack-specific, then custom/*.yaml (later wins).
_deploy_mla_stack() {
  local stack="$1" installer="$2" charts="$3" kubeconfig="$4" rendered="$5" custom="${6:-}" f
  local -a extra=()
  if [ -n "$custom" ] && [ -d "$custom" ]; then
    for f in "$custom"/*.yaml; do
      [ -f "$f" ] && extra+=(--helm-values "$f")
    done
  fi
  # the archives are already in the chart dirs (lib/deps.sh); do not download them again
  [ "${INSTALLER_BUILD_DEPS:-false}" = true ] || extra+=(--skip-dependencies)
  # moving an existing cluster between editions is only done on request (the installer refuses otherwise)
  [ "${ALLOW_EDITION_CHANGE:-false}" != true ] || extra+=(--allow-edition-change)
  echodate "Running kubermatic-installer deploy ${stack} (this takes several minutes)."
  KUBECONFIG="$kubeconfig" retry_transient "deploy ${stack}" "$installer" deploy "$stack" \
    --charts-directory "$charts" \
    --config "${rendered}/kubermatic.yaml" \
    --helm-values "${rendered}/helm-values.yaml" \
    --helm-values "${rendered}/values-${stack}.yaml" \
    "${extra[@]}" \
    --mla-include-iap \
    --disable-telemetry \
    --helm-timeout 15m
}

deploy_seed_mla() { _deploy_mla_stack seed-mla "$@"; }
deploy_usercluster_mla() { _deploy_mla_stack usercluster-mla "$@"; }

# ensure_iap_ca_secret <kubeconfig> <namespace>: creates the namespace and the
# `iap-ca` Secret (key ca.crt) holding the local CA, which the IAP chart mounts
# via iap.customProviderCA so oauth2-proxy trusts dex (docs/spike-mla.md).
ensure_iap_ca_secret() {
  local kubeconfig="$1" ns="$2" ca_file
  ca_file="$(mktemp)"
  kubectl --kubeconfig "$kubeconfig" create ns "$ns" --dry-run=client -o yaml \
    | kubectl --kubeconfig "$kubeconfig" apply -f - || { rm -f "$ca_file"; return 1; }
  if ! kubectl --kubeconfig "$kubeconfig" get secret -n cert-manager local-kind-ca-secret \
    -o jsonpath='{.data.ca\.crt}' | base64 -d >"$ca_file"; then
    rm -f "$ca_file"
    return 1
  fi
  kubectl --kubeconfig "$kubeconfig" create secret generic iap-ca -n "$ns" \
    --from-file=ca.crt="$ca_file" --dry-run=client -o yaml \
    | kubectl --kubeconfig "$kubeconfig" apply -f -
  local rc=$?
  rm -f "$ca_file"
  return "$rc"
}
