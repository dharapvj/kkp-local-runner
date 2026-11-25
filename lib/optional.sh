#! /bin/bash
# Optional parts of `up`, driven by SEED_MLA / USERCLUSTER_MLA / USERCLUSTER.
# Meant to be sourced; requires lib/mla.sh, lib/usercluster.sh, lib/worker.sh.

# install_optional_parts <installer> <charts_dir> <kubeconfig> <rendered_dir> <custom_dir>
# With every switch off this does nothing, so phase 1 behaviour is unchanged.
# Both MLA stacks run concurrently; if either fails nothing after them runs.
install_optional_parts() {
  local installer="$1" charts="$2" kubeconfig="$3" rendered="$4" custom="$5"
  local seed="${SEED_MLA:-false}" ucl="${USERCLUSTER_MLA:-false}"
  local -a pids=() names=()
  local i rc=0

  # The CA secrets first, then both stacks at the same time: they use different
  # namespaces and Helm releases, and each installer step is mostly waiting.
  if [ "$seed" = true ]; then ensure_iap_ca_secret "$kubeconfig" monitoring; fi
  if [ "$ucl" = true ]; then ensure_iap_ca_secret "$kubeconfig" mla; fi
  if [ "$seed" = true ]; then
    ( set -o pipefail; deploy_seed_mla "$installer" "$charts" "$kubeconfig" "$rendered" "$custom" 2>&1 | sed -u 's/^/[seed-mla] /' ) &
    pids+=($!); names+=(seed-mla)
  fi
  if [ "$ucl" = true ]; then
    ( set -o pipefail; deploy_usercluster_mla "$installer" "$charts" "$kubeconfig" "$rendered" "$custom" 2>&1 | sed -u 's/^/[usercluster-mla] /' ) &
    pids+=($!); names+=(usercluster-mla)
  fi
  for i in "${!pids[@]}"; do
    if ! wait "${pids[$i]}"; then
      echodate "Error: ${names[$i]} deployment failed (see its [${names[$i]}] output above)." >&2
      rc=1
    fi
  done
  [ "$rc" = 0 ] || return 1

  if [ "$seed" = true ] || [ "$ucl" = true ]; then
    kubectl --kubeconfig "$kubeconfig" apply -f "${rendered}/settings.yaml"
  fi
  if [ -n "${USERCLUSTER:-}" ]; then
    usercluster_create "$kubeconfig" "$USERCLUSTER"
    usercluster_join "$kubeconfig" "$USERCLUSTER"
  fi
}
