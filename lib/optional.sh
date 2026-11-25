#! /bin/bash
# Optional parts of `up`, driven by SEED_MLA / USERCLUSTER_MLA / USERCLUSTER.
# Meant to be sourced; requires lib/mla.sh, lib/usercluster.sh, lib/worker.sh.

# install_optional_parts <installer> <charts_dir> <kubeconfig> <rendered_dir> <custom_dir>
# With every switch off this does nothing, so phase 1 behaviour is unchanged.
install_optional_parts() {
  local installer="$1" charts="$2" kubeconfig="$3" rendered="$4" custom="$5"
  if [ "${SEED_MLA:-false}" = true ]; then
    ensure_iap_ca_secret "$kubeconfig" monitoring
    deploy_seed_mla "$installer" "$charts" "$kubeconfig" "$rendered" "$custom"
  fi
  if [ "${USERCLUSTER_MLA:-false}" = true ]; then
    ensure_iap_ca_secret "$kubeconfig" mla
    deploy_usercluster_mla "$installer" "$charts" "$kubeconfig" "$rendered" "$custom"
  fi
  if [ "${SEED_MLA:-false}" = true ] || [ "${USERCLUSTER_MLA:-false}" = true ]; then
    kubectl --kubeconfig "$kubeconfig" apply -f "${rendered}/settings.yaml"
  fi
  if [ -n "${USERCLUSTER:-}" ]; then
    usercluster_create "$kubeconfig" "$USERCLUSTER"
    usercluster_join "$kubeconfig" "$USERCLUSTER"
  fi
}
