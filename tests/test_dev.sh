#! /bin/bash
# shellcheck disable=SC2034,SC2317
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/platform.sh"
source "$(dirname "$0")/../lib/dev.sh"
source "$(dirname "$0")/../lib/fetch.sh"
source "$(dirname "$0")/../lib/guard.sh"
source "$(dirname "$0")/../lib/secrets.sh"
source "$(dirname "$0")/../lib/preflight.sh"

tmp="$(mktemp -d)"

# --- version kinds
assert_eq "dev" "$(classify_version dev-0123456789ab)" "dev tag"
assert_eq "dev" "$(classify_version dev-0123456789ab-dirty-0a1b2c3d)" "dirty dev tag"
assert_fail "short dev sha rejected" classify_version dev-0123456
assert_fail "dev with junk rejected" classify_version dev-0123456789ab-foo
assert_ok "valid_dev_tag" valid_dev_tag dev-0123456789ab
assert_fail "valid_dev_tag rejects a release tag" valid_dev_tag v2.31.4

# --- dev_tag: clean, dirty, and distinct edits get distinct tags
src="$tmp/src"; mkdir -p "$src/charts/kubermatic-operator" "$src/pkg/crd/k8c.io"
git -C "$src" init -q . && git -C "$src" config user.email t@t && git -C "$src" config user.name t
printf 'kubermaticOperator:\n  image:\n    repository: "quay.io/kubermatic/kubermatic"\n    # note\n    tag: "v9.9.9-dev"\n\n  other: 1\n' >"$src/charts/kubermatic-operator/values.yaml"
printf 'metadata:\n  name: a\n' >"$src/pkg/crd/k8c.io/a.yaml"
git -C "$src" add -A && git -C "$src" commit -q -m init
sha="$(git -C "$src" rev-parse --short=12 HEAD)"
assert_eq "dev-${sha}" "$(dev_tag "$src")" "clean tree: dev-<sha>"
echo x >"$src/new.txt"; t1="$(dev_tag "$src")"
assert_contains "$t1" "dev-${sha}-dirty-" "untracked file: dirty tag"
assert_ok "dirty tag is a valid dev tag" valid_dev_tag "$t1"
echo y >"$src/new.txt"; t2="$(dev_tag "$src")"
assert_eq "1" "$([ "$t1" != "$t2" ] && echo 1 || echo 0)" "a different edit gets a different tag"

# --- dev_checkout refuses a dirty tree
out="$(dev_checkout "$src" HEAD 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "checkout of a dirty tree refused"
assert_contains "$out" "uncommitted changes" "says why"
rm "$src/new.txt"
assert_ok "clean tree: checkout of HEAD works" dev_checkout "$src" HEAD

# --- dev_stage_charts: operator chart names the dev EE image, CRDs copied and stamped
tag="dev-${sha}"
assert_ok "stage charts" dev_stage_charts "$src" "$tmp/staged" "$tag"
v="$(cat "$tmp/staged/kubermatic-operator/values.yaml")"
assert_contains "$v" 'repository: "quay.io/kubermatic/kubermatic-ee"' "operator repository is the EE image"
assert_contains "$v" "tag: \"${tag}\"" "operator tag is the dev tag"
assert_contains "$v" "other: 1" "rest of the values untouched"
assert_contains "$(cat "$tmp/staged/kubermatic-operator/crd/k8c.io/a.yaml")" "app.kubernetes.io/version" "CRDs carry the version annotation"
assert_eq "v9.9.9-dev" "$(grep -c . "$src/charts/kubermatic-operator/values.yaml" >/dev/null; grep -o 'v9.9.9-dev' "$src/charts/kubermatic-operator/values.yaml")" "the checkout's own chart is not modified"

# --- dev_source_dir / fetch_kkp for dev builds
cache="$tmp/cache"; mkdir -p "$cache"
out="$(fetch_kkp "$tag" "$cache" ee 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "no build: fetch fails"
assert_contains "$out" "./kkp-local.sh build" "and names the way out"
mkdir -p "$cache/$tag/charts"; : >"$cache/$tag/images.tar"; printf '#!/bin/sh\n' >"$cache/$tag/kubermatic-installer"; chmod +x "$cache/$tag/kubermatic-installer"
assert_eq "$cache/$tag" "$(fetch_kkp "$tag" "$cache" ee)" "a complete build is used as it is (no download)"
rm "$cache/$tag/images.tar"
assert_fail "a build without its image archive is not complete" fetch_kkp "$tag" "$cache" ee

# --- preflight: a dev build is EE only
assert_fail "dev build with EDITION=ce refused" env VERSION="$tag" EDITION=ce bash -c "cd $(dirname "$0")/..; source lib/common.sh; source lib/platform.sh; source lib/fetch.sh; source lib/edition.sh; source lib/domain.sh; source lib/proxy.sh; source lib/kind.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/guard.sh; source lib/secrets.sh; source lib/preflight.sh; preflight_config"
assert_ok "dev build with EDITION=ee passes" env VERSION="$tag" EDITION=ee bash -c "cd $(dirname "$0")/..; source lib/common.sh; source lib/platform.sh; source lib/fetch.sh; source lib/edition.sh; source lib/domain.sh; source lib/proxy.sh; source lib/kind.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/guard.sh; source lib/secrets.sh; source lib/preflight.sh; preflight_config"

# --- verify_version_running (kubectl stub: image per deployment name)
stubs="$tmp/stubs"; mkdir -p "$stubs"
cat >"$stubs/kubectl" <<'EOT'
#!/bin/bash
for a in "$@"; do
  case "$a" in
    kubermatic-operator) echo -n "${OP_IMAGE-}"; exit 0 ;;
    kubermatic-api) echo -n "${API_IMAGE-}"; exit 0 ;;
    kubermatic-dashboard) echo -n "${UI_IMAGE-}"; exit 0 ;;
  esac
done
exit 1
EOT
chmod +x "$stubs/kubectl"
export PATH="$stubs:$PATH"
OP_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4 API_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4 assert_ok "matching tags pass" verify_version_running kc v2.31.4
out="$(OP_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.3 API_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4 verify_version_running kc v2.31.4 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "operator on another tag fails"
assert_contains "$out" "expected kubermatic-operator to run tag v2.31.4" "names the component"
OP_IMAGE=quay.io/kubermatic/kubermatic-ee:dev-x API_IMAGE='' assert_fail "API deployment missing fails" verify_version_running kc dev-x

# the dashboard tag is checked when one is pinned
OP_IMAGE=quay.io/kubermatic/kubermatic-ee:abc API_IMAGE=quay.io/kubermatic/dashboard-ee:ddd UI_IMAGE=quay.io/kubermatic/dashboard-ee:ddd assert_ok "pinned dashboard tag matches" verify_version_running kc abc ddd
OP_IMAGE=quay.io/kubermatic/kubermatic-ee:abc API_IMAGE=quay.io/kubermatic/dashboard-ee:ddd UI_IMAGE=quay.io/kubermatic/dashboard-ee:ddd assert_ok "API is the dashboard repo's image, with the dashboard tag" verify_version_running kc abc ddd
OP_IMAGE=quay.io/kubermatic/kubermatic-ee:abc API_IMAGE=quay.io/kubermatic/dashboard-ee:ddd UI_IMAGE=quay.io/kubermatic/dashboard-ee:eee assert_fail "pinned dashboard tag differs: fails" verify_version_running kc abc ddd
OP_IMAGE=quay.io/kubermatic/kubermatic-ee:abc API_IMAGE=quay.io/kubermatic/kubermatic-ee:abc UI_IMAGE=quay.io/kubermatic/dashboard-ee:eee assert_ok "no pin: dashboard tag not checked" verify_version_running kc abc

# --- a commit sha needs the dashboard commit too
sha40=0123456789abcdef0123456789abcdef01234567
dsha40=89abcdef0123456789abcdef0123456789abcdef
pre() { env "$@" bash -c "cd $(dirname "$0")/..; source lib/common.sh; source lib/platform.sh; source lib/fetch.sh; source lib/edition.sh; source lib/domain.sh; source lib/proxy.sh; source lib/kind.sh; source lib/registry.sh; source lib/usercluster.sh; source lib/guard.sh; source lib/secrets.sh; source lib/preflight.sh; preflight_config"; }
out="$(pre VERSION=$sha40 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "sha without DASHBOARD_VERSION fails"
assert_contains "$out" "DASHBOARD_VERSION must name the dashboard image" "says what to set"
assert_ok "sha with a dashboard sha passes" pre VERSION=$sha40 DASHBOARD_VERSION=$dsha40
assert_ok "sha with a dashboard release tag passes" pre VERSION=$sha40 DASHBOARD_VERSION=v2.31.4
assert_fail "short dashboard sha refused" pre VERSION=$sha40 DASHBOARD_VERSION=89abcde
assert_fail "dashboard branch name refused" pre VERSION=$sha40 DASHBOARD_VERSION=main
assert_ok "release tag needs no DASHBOARD_VERSION" pre VERSION=v2.31.4
assert_ok "release tag may pin one" pre VERSION=v2.31.4 DASHBOARD_VERSION=$dsha40

# --- the KubermaticConfiguration gets spec.ui.dockerTag only when pinned
tdir="$tmp/tmpl"; mkdir -p "$tdir"; cp "$(dirname "$0")/../templates/2.31/kubermatic.yaml.tmpl" "$tdir/"
export KKP_DOMAIN=x.example DEX_KUBERMATIC_CLIENT_SECRET=a DEX_ISSUER_CLIENT_SECRET=b ISSUER_COOKIE_KEY=c SERVICE_ACCOUNT_KEY=d EDITION_EE=false USERCLUSTER_MLA=false
(DASHBOARD_PIN=true DASHBOARD_VERSION=$dsha40 render_templates "$tdir" "$tmp/r1") 2>/dev/null
assert_eq "2" "$(grep -c "dockerTag: ${dsha40}" "$tmp/r1/kubermatic.yaml")" "pinned: spec.api.dockerTag and spec.ui.dockerTag set"
assert_eq "dockerTag" "$(awk '/^  api:/{a=1} a&&/dockerTag/{print "dockerTag"; exit}' "$tmp/r1/kubermatic.yaml")" "one of them is under api"
(DASHBOARD_PIN=false render_templates "$tdir" "$tmp/r2") 2>/dev/null
assert_eq "0" "$(grep -c dockerTag "$tmp/r2/kubermatic.yaml")" "not pinned: no dockerTag"

# --- the sha hint: a commit image that does not exist points at `build`
cat >"$stubs/podman" <<'EOT'
#!/bin/sh
exit 1
EOT
chmod +x "$stubs/podman"
out="$(fetch_kkp 0123456789abcdef0123456789abcdef01234567 "$tmp/c2" ce 2>&1)"
assert_contains "$out" "never for pull requests or forks" "sha without a CI image: explains and points at build"

# --- dev_ship: rsync of one build, host and dir as given
cat >"$stubs/ssh" <<EOT
#!/bin/sh
echo "ssh \$*" >> "$tmp/ship.calls"
exit 0
EOT
cat >"$stubs/rsync" <<EOT
#!/bin/sh
echo "rsync \$*" >> "$tmp/ship.calls"
EOT
chmod +x "$stubs/ssh" "$stubs/rsync"
: >"$cache/$tag/images.tar"
REMOTE_OPTS=(-oPort=22); REMOTE_DIR='/home/u/kkp'
assert_ok "dev_ship" dev_ship box "$tag" "$cache"
assert_contains "$(grep '^rsync' "$tmp/ship.calls")" "box:/home/u/kkp/.cache/${tag}/" "rsync target is the same cache path on the host"
assert_fail "dev_ship refuses a non-dev tag" dev_ship box v2.31.4 "$cache"

rm -rf "$tmp"
finish
