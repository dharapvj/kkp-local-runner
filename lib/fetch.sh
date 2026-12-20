#! /bin/bash
# Fetches kubermatic-installer + charts out of the public quay.io image for a
# release tag or commit sha (see docs/spike-fetch.md). Meant to be sourced.

KKP_IMAGE_REPO="${KKP_IMAGE_REPO:-quay.io/kubermatic/kubermatic}"
KKP_EE_IMAGE_REPO="${KKP_EE_IMAGE_REPO:-quay.io/kubermatic/kubermatic-ee}"

# classify_version <string>: prints "tag", "sha" or "dev" (a local build, lib/dev.sh); 1 for anything else.
classify_version() {
  local v="$1"
  if [[ "$v" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]]; then
    echo tag
  elif [[ "$v" =~ ^[0-9a-f]{7,40}$ ]]; then
    echo sha
  elif [[ "$v" =~ ^dev-[0-9a-f]{12}(-dirty-[0-9a-f]{8})?$ ]]; then
    echo dev
  else
    echo "Error: VERSION '${v}' is neither a release tag (v2.31.0), a commit sha, nor a local build (dev-<sha>, see ./kkp-local.sh build)." >&2
    return 1
  fi
}

# prune_dangling_symlinks <dir>: the charts' test/*.sh symlink into the source
# repo's hack/ dir, which is not in the image; helm's dependency step chokes on them.
prune_dangling_symlinks() {
  find "$1" -xtype l -delete
}

# fetch_kkp <version> <cache_dir>: prints <cache_dir>/<version>, containing
# kubermatic-installer and charts/. A cached result is reused untouched.
# _ee_chart_rewrite <charts_dir>: the one change the release script makes to the charts of an EE release
# ("switch Docker repository used by the operator to the EE repository", hack/ci/github-release.sh): the
# operator chart's image repository becomes kubermatic-ee. Only needed for charts taken from the image
# (commit builds); the official EE release tarball already carries it. The operator decides the image of
# every other component, so with the CE operator image the whole stack would be CE.
_ee_chart_rewrite() {
  local values="$1/kubermatic-operator/values.yaml"
  [ -f "$values" ] || { echo "Error: ${values} not found." >&2; return 1; }
  sed -i '/^kubermaticOperator:/,/^[^ #]/ s|repository: "quay.io/kubermatic/kubermatic"|repository: "quay.io/kubermatic/kubermatic-ee"|' "$values"
  grep -q 'repository: "quay.io/kubermatic/kubermatic-ee"' "$values" || { echo "Error: could not switch the operator chart to the EE image." >&2; return 1; }
}

# _fetch_ee_tarball <version> <tmpdir>: the official EE release tarball from GitHub (installer + charts exactly
# as released; no credentials needed). Retried on network errors; refused unless its operator chart names
# the EE image.
_fetch_ee_tarball() {
  local version="$1" tmp="$2" arch url tgz="${2}.tgz"
  arch="$(detect_arch)" || return 1
  url="https://github.com/kubermatic/kubermatic/releases/download/${version}/kubermatic-ee-${version}-linux-${arch}.tar.gz"
  echodate "Downloading the EE release ${version}." >&2
  if ! retry_transient "download of the EE release" curl -fsSL --connect-timeout 20 --max-time 900 -o "$tgz" "$url" >&2; then
    rm -f "$tgz"
    echo "Error: could not download ${url}." >&2
    return 1
  fi
  if ! tar -xzf "$tgz" -C "$tmp" --no-same-owner kubermatic-installer charts >/dev/null 2>&1; then
    rm -f "$tgz"
    echo "Error: ${url} does not contain kubermatic-installer and charts." >&2
    return 1
  fi
  rm -f "$tgz"
  chmod +x "${tmp}/kubermatic-installer"
  if ! grep -q 'kubermatic-ee' "${tmp}/charts/kubermatic-operator/values.yaml" 2>/dev/null; then
    echo "Error: ${url} is not an EE release (its operator chart does not name the kubermatic-ee image)." >&2
    return 1
  fi
}

# fetch_kkp <version> <cache_dir> [ce|ee] [authfile]
#   CE: the public image quay.io/kubermatic/kubermatic:<version>            -> <version>
#   EE, release tag: the official EE release tarball from GitHub            -> <version>-ee-rel
#   EE, commit sha: the private kubermatic-ee image (pull secret file as podman --authfile; no tarball
#                   exists for commit builds) + the release's chart switch   -> <sha>-ee-img
# (The EE cache names are new on purpose: older <version>-ee dirs were built from the image without the
# chart switch and would give a CE operator.)
fetch_kkp() {
  local version="$1" cache="$2" edition="${3:-ce}" authfile="${4:-}" kind dest tmp container repo method=image
  local -a auth=()
  kind="$(classify_version "$version")" || return 1
  if [ "$kind" = dev ]; then
    # a local build: nothing to download, it is prepared by `build` (and copied to a remote host)
    dev_source_dir "$version" "$cache"
    return
  fi
  if [ "$kind" = sha ] && [ "${#version}" -ne 40 ]; then
    echo "Error: image tags use the full 40-char commit sha; got '${version}'." >&2
    return 1
  fi
  case "$edition" in
    ce) repo="$KKP_IMAGE_REPO"; dest="${cache}/${version}" ;;
    ee)
      if [ "$kind" = tag ]; then
        dest="${cache}/${version}-ee-rel"; method=tarball
      else
        repo="$KKP_EE_IMAGE_REPO"; dest="${cache}/${version}-ee-img"
        if [ -z "$authfile" ] || [ ! -f "$authfile" ]; then
          echo "Error: fetching the EE image needs the pull secret file (secrets/imagepullsecret.json)." >&2
          return 1
        fi
        auth=(--authfile "$authfile")
      fi
      ;;
    *) echo "Error: unknown edition '${edition}' (ce or ee)." >&2; return 1 ;;
  esac

  if [ -x "${dest}/kubermatic-installer" ] && [ -d "${dest}/charts" ]; then
    prune_dangling_symlinks "${dest}/charts"
    echo "$dest"
    return 0
  fi

  tmp="${dest}.tmp"
  rm -rf "$tmp"
  mkdir -p "$tmp"

  if [ "$method" = tarball ]; then
    if ! _fetch_ee_tarball "$version" "$tmp"; then
      rm -rf "$tmp"
      return 1
    fi
    prune_dangling_symlinks "${tmp}/charts"
    mv "$tmp" "$dest"
    echo "$dest"
    return 0
  fi

  require_bins podman || { rm -rf "$tmp"; return 1; }
  container="kkp-fetch-$$"
  echodate "Fetching ${repo}:${version}." >&2
  if podman create --name "$container" "${auth[@]}" "${repo}:${version}" >/dev/null 2>&1 \
    && podman cp "${container}:/usr/local/bin/kubermatic-installer" "${tmp}/kubermatic-installer" >/dev/null 2>&1 \
    && podman cp "${container}:/opt/charts" "${tmp}/charts" >/dev/null 2>&1; then
    podman rm "$container" >/dev/null 2>&1
    chmod +x "${tmp}/kubermatic-installer"
    prune_dangling_symlinks "${tmp}/charts"
    if [ "$edition" = ee ] && ! _ee_chart_rewrite "${tmp}/charts"; then
      rm -rf "$tmp"
      return 1
    fi
    mv "$tmp" "$dest"
    echo "$dest"
    return 0
  fi

  podman rm -f "$container" >/dev/null 2>&1
  rm -rf "$tmp"
  echo "Error: could not fetch ${repo}:${version}." >&2
  if [ "$kind" = sha ]; then
    echo "  Commit images exist only for commits the Kubermatic CI built (merged to main or a release branch), never for pull requests or forks. For work in progress use: ./kkp-local.sh build" >&2
  fi
  return 1
}
