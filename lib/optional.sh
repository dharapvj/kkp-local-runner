#! /bin/bash
# Optional parts of `up`, driven by SEED_MLA / USERCLUSTER_MLA / USERCLUSTER.
# Meant to be sourced; requires lib/mla.sh, lib/usercluster.sh, lib/worker.sh.

# _optional_job <label> <command...>: runs in the background, output prefixed with [label]
_optional_job() {
  local label="$1"
  shift
  ( set -o pipefail; "$@" 2>&1 | sed -u "s/^/[${label}] /" ) &
  OPT_PIDS+=($!)
  OPT_NAMES+=("$label")
}

# the user cluster: created (MLA deferred while the stacks are still installing), then joined
_optional_cluster_job() {
  USERCLUSTER_RENDER_MLA=false usercluster_create "$1" "$2" && usercluster_join "$1" "$2"
}

# install_optional_parts <installer> <charts_dir> <kubeconfig> <rendered_dir> <custom_dir>
# With every switch off this does nothing, so phase 1 behaviour is unchanged.
# The MLA stacks AND the user cluster (create + join) run concurrently: the cluster does not
# need the stacks, only its MLA wiring does, so MLA is enabled on it afterwards. If anything
# fails nothing that depends on it runs. PARALLEL_INSTALL=false runs the cluster after the
# stacks instead (lower CPU/memory peak).
install_optional_parts() {
  local installer="$1" charts="$2" kubeconfig="$3" rendered="$4" custom="$5"
  local seed="${SEED_MLA:-false}" ucl="${USERCLUSTER_MLA:-false}" par="${PARALLEL_INSTALL:-true}"
  local cluster="${USERCLUSTER:-}"
  local i stacks_rc=0 cluster_rc=0 rc=0
  OPT_PIDS=(); OPT_NAMES=()

  if [ "$seed" = true ]; then ensure_iap_ca_secret "$kubeconfig" monitoring; fi
  if [ "$ucl" = true ]; then ensure_iap_ca_secret "$kubeconfig" mla; fi
  if [ "$seed" = true ]; then
    _optional_job seed-mla deploy_seed_mla "$installer" "$charts" "$kubeconfig" "$rendered" "$custom"
  fi
  if [ "$ucl" = true ]; then
    _optional_job usercluster-mla deploy_usercluster_mla "$installer" "$charts" "$kubeconfig" "$rendered" "$custom"
  fi
  local n_stacks=${#OPT_PIDS[@]}
  if [ -n "$cluster" ] && [ "$par" != false ]; then
    _optional_job usercluster _optional_cluster_job "$kubeconfig" "$cluster"
  fi

  for i in "${!OPT_PIDS[@]}"; do
    if ! wait "${OPT_PIDS[$i]}"; then
      echodate "Error: ${OPT_NAMES[$i]} failed (see its [${OPT_NAMES[$i]}] output above)." >&2
      if [ "$i" -lt "$n_stacks" ]; then stacks_rc=1; else cluster_rc=1; fi
    fi
  done
  [ "$stacks_rc" = 0 ] || return 1

  if [ "$seed" = true ] || [ "$ucl" = true ]; then
    kubectl --kubeconfig "$kubeconfig" apply -f "${rendered}/settings.yaml" || rc=1
  fi
  if [ -n "$cluster" ]; then
    if [ "$par" != false ]; then
      # created without MLA while the stacks installed: switch it on now that they are up
      if [ "$cluster_rc" = 0 ] && [ "$ucl" = true ]; then
        usercluster_enable_mla "$kubeconfig" "$cluster" || rc=1
        # the agents push through the seed's mla-gateway NodePort: it needs a tunnel on the host
        # (a warning only: `usercluster tunnels <name> start` can add it later)
        tunnels_add_mla_gateway "$kubeconfig" "$cluster" || true
      fi
    else
      usercluster_create "$kubeconfig" "$cluster" && usercluster_join "$kubeconfig" "$cluster" || rc=1
      # MLA is already on at creation here, but its gateway service can appear after the join's
      # tunnels started: add that tunnel (warning only)
      if [ "$rc" = 0 ] && [ "$ucl" = true ]; then tunnels_add_mla_gateway "$kubeconfig" "$cluster" || true; fi
    fi
  fi
  [ "$cluster_rc" = 0 ] || rc=1
  return "$rc"
}
