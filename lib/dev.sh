#! /bin/bash
# Work-in-progress builds: build the KKP images from a local kubermatic checkout (or a fork's branch) and
# install them instead of a release. Meant to be sourced; requires lib/common.sh.
#
#   ./kkp-local.sh build [--fork <url>] [--ref <ref>]   -> .cache/dev-<gitsha>[-dirty-<hash>]/
#   VERSION=dev-<gitsha> ./kkp-local.sh up              -> installs that build (EE only)
#
# The operator binary has its image tag compiled in (KUBERMATICDOCKERTAG) and derives every other
# component's image from it, under the usual quay.io/kubermatic/* names, so no repository overrides are
# needed: the images carry the dev tag and are loaded into the kind node. Nothing is pushed anywhere.
# `build` runs as the invoking user (never root): the checkout must not get root-owned files, and a tar
# archive of rootless podman images loads into the rootful kind node just the same.

DEV_REPO="${DEV_REPO:-quay.io/kubermatic}"
DEV_TAG_RE='^dev-[0-9a-f]{12}(-dirty-[0-9a-f]{8})?$'

# the images the operator derives from its tag (see release-images.sh in the kubermatic repo)
DEV_IMAGES=(kubermatic-ee addons etcd-launcher nodeport-proxy kubeletdnat-controller network-interface-manager user-ssh-keys-agent)

# dev_src_dir: the kubermatic checkout (KKP_SRC, default: ../kubermatic next to this repo)
dev_src_dir() {
  echo "${KKP_SRC:-${ROOT}/../kubermatic}"
}

# valid_dev_tag <string>: a tag `build` produces
valid_dev_tag() {
  [[ "$1" =~ $DEV_TAG_RE ]]
}

# dev_tag <src_dir>: dev-<12-char commit>; a dirty tree adds -dirty-<8 chars of a hash over the diff and the
# untracked files>, so two different edits of the same commit never share a tag (containerd keeps the
# first image it has for a tag).
dev_tag() {
  local src="$1" sha dirty
  sha="$(git -C "$src" rev-parse --short=12 HEAD)" || return 1
  dirty="$(git -C "$src" status --porcelain)" || return 1
  if [ -z "$dirty" ]; then
    echo "dev-${sha}"
    return 0
  fi
  local h
  h="$({ git -C "$src" diff HEAD; git -C "$src" ls-files -o --exclude-standard -z | (cd "$src" && xargs -0 -r sha256sum); } | sha256sum | cut -c1-8)"
  echo "dev-${sha}-dirty-${h}"
}

# dev_checkout <src_dir> <ref> [<fork_url>]: moves the checkout to <ref> (detached), from <fork_url> when given.
# Refuses a dirty tree: it would carry someone's uncommitted work into another branch.
dev_checkout() {
  local src="$1" ref="$2" url="${3:-}"
  if [ -n "$(git -C "$src" status --porcelain)" ]; then
    echo "Error: ${src} has uncommitted changes; commit or stash them before switching to ${ref}." >&2
    return 1
  fi
  if [ -n "$url" ]; then
    echodate "Fetching ${ref} from ${url}."
    git -C "$src" fetch --no-tags "$url" "$ref" || return 1
    git -C "$src" checkout --detach FETCH_HEAD || return 1
  else
    git -C "$src" checkout --detach "$ref" || return 1
  fi
}

# dev_stage_charts <src_dir> <dest_charts_dir> <tag>: the charts of the checkout, prepared like the release
# does (hack/ci/release-images.sh): the operator chart names the dev image, and the CRDs generated in pkg/
# are copied in (the installer takes the CRDs from the chart, not from the binary).
dev_stage_charts() {
  local src="$1" dest="$2" tag="$3" values
  rm -rf "$dest"
  cp -r "${src}/charts" "$dest" || return 1
  mkdir -p "${dest}/kubermatic-operator/crd/k8c.io"
  cp "${src}"/pkg/crd/k8c.io/* "${dest}/kubermatic-operator/crd/k8c.io/" || return 1
  if command -v yq >/dev/null 2>&1; then
    local f version
    version="$(git -C "$src" describe --tags --always 2>/dev/null || echo "$tag")"
    for f in "${dest}"/kubermatic-operator/crd/k8c.io/*.yaml; do
      yq --inplace ".metadata.annotations.\"app.kubernetes.io/version\" = \"${version}\"" "$f" || return 1
    done
  else
    echo "Error: yq is needed to stamp the CRDs with a version (the release does the same)." >&2
    return 1
  fi
  values="${dest}/kubermatic-operator/values.yaml"
  sed -i -e '/^kubermaticOperator:/,/^[^ #]/ s|repository: "quay.io/kubermatic/kubermatic"|repository: "'"${DEV_REPO}"'/kubermatic-ee"|' \
    -e '/^kubermaticOperator:/,/^[^ #]/ s|^\(\s*\)tag: ".*"|\1tag: "'"${tag}"'"|' "$values" || return 1
  if ! grep -q "kubermatic-ee\"" "$values" || ! grep -q "tag: \"${tag}\"" "$values"; then
    echo "Error: could not set the dev image in ${values}." >&2
    return 1
  fi
}

# _dev_image_ref <name> <tag>
_dev_image_ref() { echo "${DEV_REPO}/${1}:${2}"; }

# dev_build_images <src_dir> <tag>: podman builds, as in release-images.sh but for this host's architecture
dev_build_images() {
  local src="$1" tag="$2" label="org.opencontainers.image.version=${2}" name
  for name in "${DEV_IMAGES[@]}"; do
    echodate "Building image ${name}:${tag}."
    case "$name" in
      kubermatic-ee) (cd "$src" && podman build --label "$label" -t "$(_dev_image_ref "$name" "$tag")" .) ;;
      addons) (cd "$src" && podman build --label "$label" -t "$(_dev_image_ref "$name" "$tag")" addons) ;;
      etcd-launcher) (cd "$src" && podman build --label "$label" -t "$(_dev_image_ref "$name" "$tag")" -f cmd/etcd-launcher/Dockerfile .) ;;
      nodeport-proxy) (cd "${src}/cmd/nodeport-proxy" && make build && podman build --label "$label" -t "$(_dev_image_ref "$name" "$tag")" .) ;;
      kubeletdnat-controller | network-interface-manager | user-ssh-keys-agent)
        (cd "$src" && podman build --label "$label" --build-arg KUBERMATIC_EDITION=ee \
          -f "cmd/${name}/Dockerfile.multiarch" -t "$(_dev_image_ref "$name" "$tag")" .)
        ;;
      *) echo "Error: no build recipe for image '${name}'." >&2; return 1 ;;
    esac || { echo "Error: building ${name} failed." >&2; return 1; }
  done
}

# dev_save_images <tag> <archive>: all images of a build in one tar (what `kind load image-archive` takes)
dev_save_images() {
  local tag="$1" archive="$2" name
  local -a refs=()
  for name in "${DEV_IMAGES[@]}"; do refs+=("$(_dev_image_ref "$name" "$tag")"); done
  rm -f "$archive"
  podman save -m -o "$archive" "${refs[@]}"
}

# dev_build <src_dir> <cache_dir>: builds binaries, images and charts for the checkout's HEAD; prints the tag.
# Result: <cache_dir>/<tag>/{kubermatic-installer,charts/,images.tar}, complete or absent.
dev_build() {
  local src="$1" cache="$2" tag ui dest tmp
  require_bins git go make podman yq || return 1
  [ -d "${src}/.git" ] || { echo "Error: ${src} is not a git checkout of the kubermatic repository (set KKP_SRC)." >&2; return 1; }
  tag="$(dev_tag "$src")" || return 1
  dest="${cache}/${tag}"
  ui="${DEV_UI_TAG:-}"
  if [ -z "$ui" ]; then
    # the dashboard has no build here yet: use its newest published main build, like the upstream CI. (Not
    # hack/lib.sh's get_latest_dashboard_hash: it rewrites the global git ssh configuration for CI.)
    ui="$(git ls-remote https://github.com/kubermatic/dashboard.git refs/heads/main | awk '{print $1}')" || ui=""
    [ -n "$ui" ] || { echo "Error: could not look up a dashboard image tag; set DEV_UI_TAG=<tag of quay.io/kubermatic/dashboard-ee>." >&2; return 1; }
  fi
  echodate "Building ${tag} from ${src} (dashboard image: ${ui})." >&2
  tmp="${dest}.tmp"
  rm -rf "$tmp"
  mkdir -p "$tmp" || return 1
  if ! { (cd "$src" && KUBERMATIC_EDITION=ee KUBERMATICDOCKERTAG="$tag" UIDOCKERTAG="$ui" make build) >&2 \
    && cp "${src}/_build/kubermatic-installer" "${tmp}/kubermatic-installer" \
    && dev_stage_charts "$src" "${tmp}/charts" "$tag" >&2 \
    && dev_build_images "$src" "$tag" >&2 \
    && dev_save_images "$tag" "${tmp}/images.tar" >&2; }; then
    rm -rf "$tmp"
    echo "Error: the build of ${tag} failed." >&2
    return 1
  fi
  chmod +x "${tmp}/kubermatic-installer"
  printf '%s\n' "$ui" >"${tmp}/dashboard-tag"
  rm -rf "$dest"
  mv "$tmp" "$dest"
  echo "$tag"
}

# dev_source_dir <tag> <cache_dir>: the prepared build (what fetch_kkp is for releases); fails with the way out
dev_source_dir() {
  local tag="$1" dest="${2}/${1}"
  if [ -x "${dest}/kubermatic-installer" ] && [ -d "${dest}/charts" ] && [ -f "${dest}/images.tar" ]; then
    echo "$dest"
    return 0
  fi
  echo "Error: no build ${tag} in ${2}. Build it on the machine that has the checkout: ./kkp-local.sh build (a remote run copies it to the host)." >&2
  return 1
}

# dev_dashboard_tag <build_dir>: the dashboard tag the build was made for (images of a dev build carry the dev
# tag, but the API and the dashboard are the dashboard repository's images and exist under its own tags only)
dev_dashboard_tag() {
  [ -s "${1}/dashboard-tag" ] && tr -d '\n' <"${1}/dashboard-tag"
}

# dev_load_images <kind_cluster> <archive>: into the kind node's containerd. The operator's pods then start
# from these, no registry involved.
dev_load_images() {
  local cluster="$1" archive="$2"
  echodate "Loading the dev images into the kind cluster '${cluster}'."
  kind load image-archive "$archive" --name "$cluster"
}

# dev_ship <host> <tag> <cache_dir>: copies a build to the same place on the remote host. rsync only
# sends what changed; the caller has made sure the directory exists remotely (remote_sync).
dev_ship() {
  local host="$1" tag="$2" cache="$3" dir="${REMOTE_DIR:-~/kkp-local-runner}"
  valid_dev_tag "$tag" || { echo "Error: '${tag}' is not a dev build tag." >&2; return 1; }
  [ -f "${cache}/${tag}/images.tar" ] || { echo "Error: no build ${tag} in ${cache}; run ./kkp-local.sh build first." >&2; return 1; }
  echodate "Copying the build ${tag} to ${host}:${dir}/.cache/ ($(du -sh "${cache}/${tag}" | cut -f1))."
  # shellcheck disable=SC2029  # ${dir} is meant to expand here, like the rest of remote.sh
  ssh "${REMOTE_OPTS[@]}" "$host" "mkdir -p ${dir}/.cache" || return 1
  if ssh "${REMOTE_OPTS[@]}" "$host" "command -v rsync >/dev/null 2>&1"; then
    rsync -a --delete -e "ssh ${REMOTE_OPTS[*]}" "${cache}/${tag}/" "${host}:${dir}/.cache/${tag}/" || return 1
  else
    ssh "${REMOTE_OPTS[@]}" "$host" "rm -rf ${dir}/.cache/${tag} && mkdir -p ${dir}/.cache/${tag}" || return 1
    tar -C "${cache}/${tag}" -cf - . | ssh "${REMOTE_OPTS[@]}" "$host" "tar -C ${dir}/.cache/${tag} -xf -" || return 1
  fi
}

# verify_version_running <kubeconfig> <version> [dashboard_version]: after the install the operator and the API
# must run the wanted tag, the API and the dashboard the pinned dashboard tag when there is one. Catches a stale chart, a cached
# older build, or an operator that kept an old image.
verify_version_running() {
  local kc="$1" want="$2" dash="${3:-}" what image wanted
  for what in kubermatic-operator kubermatic-api ${dash:+kubermatic-dashboard}; do
    # the API is built into the dashboard repository's image: with a pinned dashboard it has the dashboard's tag
    wanted="$want"
    [ -z "$dash" ] || [ "$what" = kubermatic-operator ] || wanted="$dash"
    if ! image="$(kubectl --kubeconfig "$kc" get deploy -n kubermatic "$what" --ignore-not-found \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)" || [ -z "$image" ]; then
      echo "Error: could not read the ${what} image to verify the version." >&2
      return 1
    fi
    if [ "${image##*:}" != "$wanted" ]; then
      echo "Error: expected ${what} to run tag ${wanted} but it runs '${image}'." >&2
      return 1
    fi
  done
}
