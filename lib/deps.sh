#! /bin/bash
# Helm chart dependencies. The KKP release image ships every chart with its dependency
# archives already inside (charts/<name>/charts/*.tgz), but `kubermatic-installer deploy`
# runs `helm dependency build` before each chart, which downloads them AGAIN from GitHub
# release assets (flaky) and ignores what is there. So: make sure everything is present once
# (downloading, with retries, only what is missing), then deploy with --skip-dependencies.
# Meant to be sourced; requires lib/common.sh.

# ensure_chart_dependencies <charts_dir>: for every chart whose archives are missing or of the
# wrong version, runs `helm dependency build` (retried on network errors). Fails if it cannot
# complete them, so a deploy never starts with a dependency missing.
ensure_chart_dependencies() {
  local dir="$1" chart status
  while IFS= read -r chart; do
    status="$(helm dependency list "$chart" 2>/dev/null)" || continue
    if grep -qE '(missing|wrong version)[[:space:]]*$' <<<"$status"; then
      echodate "Downloading missing chart dependencies for ${chart#"$dir"/}."
      retry_transient "helm dependency build ${chart#"$dir"/}" helm dependency build "$chart" || return 1
    fi
  done < <(find "$dir" -maxdepth 3 -name Chart.yaml -printf '%h\n' | sort)
}
