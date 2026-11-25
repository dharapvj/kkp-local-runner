#! /bin/bash
# Fetches kubermatic-installer + charts out of the public quay.io image for a
# release tag or commit sha (see docs/spike-fetch.md). Meant to be sourced.

KKP_IMAGE_REPO="${KKP_IMAGE_REPO:-quay.io/kubermatic/kubermatic}"

# classify_version <string>: prints "tag" or "sha", returns 1 for anything else.
classify_version() {
  local v="$1"
  if [[ "$v" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]]; then
    echo tag
  elif [[ "$v" =~ ^[0-9a-f]{7,40}$ ]]; then
    echo sha
  else
    echo "Error: VERSION '${v}' is neither a release tag (v2.31.0) nor a commit sha." >&2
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
fetch_kkp() {
  local version="$1" cache="$2" kind dest tmp container
  kind="$(classify_version "$version")" || return 1
  if [ "$kind" = sha ] && [ "${#version}" -ne 40 ]; then
    echo "Error: image tags use the full 40-char commit sha; got '${version}'." >&2
    return 1
  fi

  dest="${cache}/${version}"
  if [ -x "${dest}/kubermatic-installer" ] && [ -d "${dest}/charts" ]; then
    prune_dangling_symlinks "${dest}/charts"
    echo "$dest"
    return 0
  fi

  require_bins podman || return 1
  tmp="${dest}.tmp"
  container="kkp-fetch-$$"
  rm -rf "$tmp"
  mkdir -p "$tmp"

  echodate "Fetching ${KKP_IMAGE_REPO}:${version}." >&2
  if podman create --name "$container" "${KKP_IMAGE_REPO}:${version}" >/dev/null 2>&1 \
    && podman cp "${container}:/usr/local/bin/kubermatic-installer" "${tmp}/kubermatic-installer" >/dev/null 2>&1 \
    && podman cp "${container}:/opt/charts" "${tmp}/charts" >/dev/null 2>&1; then
    podman rm "$container" >/dev/null 2>&1
    chmod +x "${tmp}/kubermatic-installer"
    prune_dangling_symlinks "${tmp}/charts"
    mv "$tmp" "$dest"
    echo "$dest"
    return 0
  fi

  podman rm -f "$container" >/dev/null 2>&1
  rm -rf "$tmp"
  echo "Error: could not fetch ${KKP_IMAGE_REPO}:${version}." >&2
  return 1
}
