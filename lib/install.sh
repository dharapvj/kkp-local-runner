#! /bin/bash
# KKP master+seed install steps around `kubermatic-installer deploy`.
# Meant to be sourced; requires lib/common.sh. All cluster-touching functions
# take the kubeconfig explicitly (never the current context).

GATEWAY_NAMESPACE="envoy-gateway-controller"
GATEWAY_SERVICE_SELECTOR="gateway.envoyproxy.io/owning-gateway-name=kubermatic"

# coredns_add_rewrite <corefile> <domain> <target>: prints the Corefile with a
# `rewrite name <domain> <target>` line before the kubernetes plugin; unchanged
# when already present.
coredns_add_rewrite() {
  local corefile="$1" domain="$2" target="$3"
  if grep -q "rewrite name ${domain} " <<<"$corefile"; then
    printf '%s\n' "$corefile"
    return 0
  fi
  # shellcheck disable=SC2001
  sed "s#^\\(\\s*\\)kubernetes cluster\\.local#\\1rewrite name ${domain} ${target}\\n\\1kubernetes cluster.local#" <<<"$corefile"
}

# kubeconfig_point_in_cluster <file>: replaces the (host-only) kind server
# address with the in-cluster API service, in place. The CA data stays valid.
kubeconfig_point_in_cluster() {
  sed -i 's#^\(\s*server:\) https://.*#\1 https://kubernetes.default.svc.cluster.local.#' "$1"
}

# gateway_service_fqdn <kubeconfig>: prints the cluster-local FQDN of the Envoy
# proxy Service (its name carries a hash suffix, so it is found by label).
gateway_service_fqdn() {
  local kubeconfig="$1" name
  name="$(kubectl --kubeconfig "$kubeconfig" get svc -n "$GATEWAY_NAMESPACE" \
    -l "$GATEWAY_SERVICE_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
  [ -n "$name" ] || return 1
  echo "${name}.${GATEWAY_NAMESPACE}.svc.cluster.local"
}

# kubectl_quiet <kubeconfig> <args...>: kubectl with output discarded, so a
# wrapping `retry` can still print its own failure message.
kubectl_quiet() {
  local kubeconfig="$1"
  shift
  kubectl --kubeconfig "$kubeconfig" "$@" >/dev/null 2>&1
}

# install_issuers_when_ready <kubeconfig> <rendered_dir>: waits for cert-manager,
# then applies the CA issuers. The installer blocks at Gateway readiness until
# ca-issuer exists (docs/spike-gateway.md), so run this in the background
# alongside deploy_master.
install_issuers_when_ready() {
  local kubeconfig="$1" rendered="$2"
  retry 180 kubectl_quiet "$kubeconfig" get crd clusterissuers.cert-manager.io || return 1
  retry 60 kubectl_quiet "$kubeconfig" wait --for=condition=Available \
    deploy/cert-manager-webhook -n cert-manager --timeout=10s || return 1
  echodate "Applying CA issuers."
  retry 30 kubectl --kubeconfig "$kubeconfig" apply -f "${rendered}/ca-issuer.yaml" || return 1
  retry 30 kubectl --kubeconfig "$kubeconfig" wait --for=condition=Ready \
    certificate/local-kind-ca -n cert-manager --timeout=10s
}

# deploy_master <installer> <charts_dir> <kubeconfig> <rendered_dir> [custom_dir]
# Every *.yaml in custom_dir (sorted) is appended as an extra --helm-values
# file after the rendered one; the installer lets later files win.
# --skip-seed-validation: once the Seed exists its kubeconfig points at the
# in-cluster API address, which the host-side installer cannot resolve, so the
# preflight would fail every re-run.
deploy_master() {
  local installer="$1" charts="$2" kubeconfig="$3" rendered="$4" custom="${5:-}" f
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
  echodate "Running kubermatic-installer deploy kubermatic-master."
  KUBECONFIG="$kubeconfig" retry_transient "deploy kubermatic-master" "$installer" deploy kubermatic-master \
    --charts-directory "$charts" \
    --config "${rendered}/kubermatic.yaml" \
    --helm-values "${rendered}/helm-values.yaml" \
    "${extra[@]}" \
    --storageclass copy-default \
    --disable-telemetry \
    --skip-seed-validation kubermatic
}

# patch_coredns_for_domain <kubeconfig> <domain>: in-cluster callers (e.g. the
# API hitting its own dex issuer) must reach the Gateway Service, not the host IP.
patch_coredns_for_domain() {
  local kubeconfig="$1" domain="$2" target corefile
  echodate "Patching CoreDNS so ${domain} resolves in-cluster to the Gateway Service."
  target="$(retry 60 gateway_service_fqdn "$kubeconfig" | tail -n1)" || return 1
  corefile="$(kubectl --kubeconfig "$kubeconfig" get configmap coredns -n kube-system -o jsonpath='{.data.Corefile}')"
  corefile="$(coredns_add_rewrite "$corefile" "$domain" "$target")"
  kubectl --kubeconfig "$kubeconfig" create configmap coredns -n kube-system \
    --from-literal=Corefile="$corefile" --dry-run=client -o yaml \
    | kubectl --kubeconfig "$kubeconfig" apply -f - || return 1
  kubectl --kubeconfig "$kubeconfig" rollout restart deploy/coredns -n kube-system
  kubectl --kubeconfig "$kubeconfig" rollout status deploy/coredns -n kube-system --timeout=60s
}

# apply_seed <installer> <kubeconfig> <rendered_dir>: master == seed, so the
# seed kubeconfig is the kind kubeconfig converted to a ServiceAccount token
# and pointed at the in-cluster API service.
apply_seed() {
  local installer="$1" kubeconfig="$2" rendered="$3" seed_kc
  echodate "Creating seed kubeconfig Secret and Seed."
  seed_kc="$(mktemp)"
  cp "$kubeconfig" "$seed_kc"
  KUBECONFIG="$kubeconfig" "$installer" convert-kubeconfig "$seed_kc" -i || { rm -f "$seed_kc"; return 1; }
  kubeconfig_point_in_cluster "$seed_kc"
  kubectl --kubeconfig "$kubeconfig" create secret generic kind-local-seed-kubeconfig \
    -n kubermatic --from-file=kubeconfig="$seed_kc" --dry-run=client -o yaml \
    | kubectl --kubeconfig "$kubeconfig" apply -f - || { rm -f "$seed_kc"; return 1; }
  rm -f "$seed_kc"
  retry 30 kubectl --kubeconfig "$kubeconfig" apply -f "${rendered}/seed.yaml"
}

# wait_seed_healthy <kubeconfig> <timeout e.g. 10m>
wait_seed_healthy() {
  kubectl --kubeconfig "$1" wait --for=jsonpath='{.status.phase}'=Healthy \
    seed/kubermatic -n kubermatic --timeout="$2"
}
