#! /bin/bash
# shellcheck disable=SC2034,SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/mla.sh"
source "$(dirname "$0")/../lib/install.sh"
source "$(dirname "$0")/../lib/deps.sh"

tmp="$(mktemp -d)"; stubs="$tmp/stubs"; mkdir -p "$stubs"
export INSTALL_RETRY_SLEEP=0

# a charts dir: two charts with dependencies (one complete, one missing its archive), one without
mkdir -p "$tmp/charts/good" "$tmp/charts/sub/missing-dep" "$tmp/charts/nodeps"
for c in good sub/missing-dep nodeps; do echo "name: x" >"$tmp/charts/$c/Chart.yaml"; done

# helm stub: `dependency list` reports status by chart path, `dependency build` is recorded
cat >"$stubs/helm" <<EOT
#!/bin/bash
echo "helm \$*" >> "$tmp/helm.calls"
if [ "\$1 \$2" = "dependency list" ]; then
  case "\$3" in
    *missing-dep) printf 'NAME\tVERSION\tREPOSITORY\tSTATUS\ngrafana\t12.3.3\thttps://x\tmissing\n' ;;
    *good) printf 'NAME\tVERSION\tREPOSITORY\tSTATUS\ngrafana\t12.3.3\thttps://x\tok\n' ;;
    *) echo "WARNING: no dependencies at \$3" ;;
  esac
elif [ "\$1 \$2" = "dependency build" ]; then
  [ "\${BUILD_FAILS:-0}" -eq 0 ] || { echo 'Error: could not download chart: context deadline exceeded' >&2; exit 1; }
fi
EOT
chmod +x "$stubs/helm"; export PATH="$stubs:$PATH"

# --- ensure_chart_dependencies: only a chart that is MISSING an archive is built
rm -f "$tmp/helm.calls"
ensure_chart_dependencies "$tmp/charts" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "succeeds"
assert_eq "1" "$(grep -c 'dependency build' "$tmp/helm.calls")" "exactly one build"
assert_contains "$(cat "$tmp/helm.calls")" "dependency build $tmp/charts/sub/missing-dep" "the chart with the missing archive is built"
assert_eq "0" "$(grep 'dependency build' "$tmp/helm.calls" | grep -c 'good')" "complete charts are left alone (no download)"

# complete tree: nothing is built at all
rm -rf "$tmp/charts/sub"; rm -f "$tmp/helm.calls"
ensure_chart_dependencies "$tmp/charts" >/dev/null 2>&1
assert_eq "0" "$(grep -c 'dependency build' "$tmp/helm.calls")" "all dependencies present: no network step"

# a flaky download is retried, a persistent failure fails the step
mkdir -p "$tmp/charts/sub/missing-dep"; echo "name: x" >"$tmp/charts/sub/missing-dep/Chart.yaml"
rm -f "$tmp/helm.calls"
BUILD_FAILS=1 ensure_chart_dependencies "$tmp/charts" >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a persistent download failure fails (never run with a missing dependency)"
assert_eq "3" "$(grep -c 'dependency build' "$tmp/helm.calls")" "transient failures are retried (3 attempts)"

# --- the installer is told to use what is already there
inst="$tmp/installer"; printf '#!/bin/sh\necho "$@" > "%s.args"\n' "$inst" >"$inst"; chmod +x "$inst"; mkdir -p "$tmp/r"
deploy_master "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_contains "$(cat "$inst.args")" "--skip-dependencies" "kubermatic-master uses the cached dependencies"
deploy_seed_mla "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_contains "$(cat "$inst.args")" "--skip-dependencies" "seed-mla uses the cached dependencies"
deploy_usercluster_mla "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_contains "$(cat "$inst.args")" "--skip-dependencies" "usercluster-mla uses the cached dependencies"
ALLOW_EDITION_CHANGE=true deploy_master "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_contains "$(cat "$inst.args")" "--allow-edition-change" "deploy_master passes --allow-edition-change when allowed"
ALLOW_EDITION_CHANGE=true deploy_usercluster_mla "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_contains "$(cat "$inst.args")" "--allow-edition-change" "usercluster-mla too"
deploy_master "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_eq "0" "$(grep -c -- '--allow-edition-change' "$inst.args")" "and not by default"
INSTALLER_BUILD_DEPS=true deploy_seed_mla "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_eq "0" "$(grep -c -- '--skip-dependencies' "$inst.args")" "INSTALLER_BUILD_DEPS=true restores the installer's own download"

rm -rf "$tmp"
finish
