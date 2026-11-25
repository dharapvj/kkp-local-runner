#! /bin/bash
# Fetches kubermatic-installer + charts out of the public quay.io image for a
# release tag or commit sha (see docs/spike-fetch.md). Meant to be sourced.

KKP_IMAGE_REPO="${KKP_IMAGE_REPO:-quay.io/kubermatic/kubermatic}"
KKP_EE_IMAGE_REPO="${KKP_EE_IMAGE_REPO:-quay.io/kubermatic/kubermatic-ee}"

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
# fetch_kkp <version> <cache_dir> [ce|ee] [authfile]: EE is private; the pull secret file (Docker
# config JSON) is handed to podman as --authfile and the result is cached as <version>-ee.
fetch_kkp() {
  local version="$1" cache="$2" edition="${3:-ce}" authfile="${4:-}" kind dest tmp container repo
  local -a auth=()
  kind="$(classify_version "$version")" || return 1
  case "$edition" in
    ce) repo="$KKP_IMAGE_REPO"; dest="${cache}/${version}" ;;
    ee)
      repo="$KKP_EE_IMAGE_REPO"; dest="${cache}/${version}-ee"
      if [ -z "$authfile" ] || [ ! -f "$authfile" ]; then
        echo "Error: fetching the EE image needs the pull secret file (secrets/imagepullsecret.json)." >&2
        return 1
      fi
      auth=(--authfile "$authfile")
      ;;
    *) echo "Error: unknown edition '${edition}' (ce or ee)." >&2; return 1 ;;
  esac
  if [ "$kind" = sha ] && [ "${#version}" -ne 40 ]; then
    echo "Error: image tags use the full 40-char commit sha; got '${version}'." >&2
    return 1
  fi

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

  echodate "Fetching ${repo}:${version}." >&2
  if podman create --name "$container" "${auth[@]}" "${repo}:${version}" >/dev/null 2>&1 \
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
  echo "Error: could not fetch ${repo}:${version}." >&2
  return 1
}
