#! /bin/bash
# `prereqs install` (Debian/Ubuntu): installs what `prereqs check` finds missing.
# Meant to be sourced; requires lib/common.sh, lib/platform.sh, lib/prereqs.sh.
# Files are written under ${KKP_PREFIX:-} (empty on a real host) so tests can use a
# temp root; KKP_TOOLS_PATH overrides where tools are looked up (tests only).

KKP_KIND_PIN_VERSION=v0.33.0
KKP_HELM_PIN_VERSION=v3.22.1
KKP_KUBECTL_PIN_VERSION=v1.35.10

# SHA-256 of the pinned artifacts, copied from the projects' own checksum files:
#   kind     https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-<arch>.sha256sum
#   helm     https://get.helm.sh/helm-v3.22.1-linux-<arch>.tar.gz.sha256sum
#   kubectl  https://dl.k8s.io/release/v1.35.10/bin/linux/<arch>/kubectl.sha256
declare -A KKP_PIN_SHA=(
  [kind-amd64]=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
  [kind-arm64]=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2
  [helm-amd64]=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
  [helm-arm64]=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d
  [kubectl-amd64]=c49a28f1f4efc4d475ed05f47f2ce8e563bf7bef69ed77fe1b924ea6d83b6327
  [kubectl-arm64]=283f1be6a46b3695b625e25030106b8ffe18bd0d3a900f5b65c259ca407f04f5
)

# pin_version <tool>: KIND_VERSION overrides kind's pin (then KIND_SHA256 is required).
pin_version() {
  case "$1" in
    kind) echo "${KIND_VERSION:-$KKP_KIND_PIN_VERSION}" ;;
    helm) echo "$KKP_HELM_PIN_VERSION" ;;
    kubectl) echo "$KKP_KUBECTL_PIN_VERSION" ;;
  esac
}

# pin_url <tool>
pin_url() {
  local arch v
  arch="$(detect_arch)" || return 1
  v="$(pin_version "$1")"
  case "$1" in
    kind) echo "https://github.com/kubernetes-sigs/kind/releases/download/${v}/kind-linux-${arch}" ;;
    helm) echo "https://get.helm.sh/helm-${v}-linux-${arch}.tar.gz" ;;
    kubectl) echo "https://dl.k8s.io/release/${v}/bin/linux/${arch}/kubectl" ;;
  esac
}

# pin_sha <tool>
pin_sha() {
  local arch
  arch="$(detect_arch)" || return 1
  if [ "$1" = kind ] && [ -n "${KIND_VERSION:-}" ] && [ "$KIND_VERSION" != "$KKP_KIND_PIN_VERSION" ]; then
    echo "${KIND_SHA256:-}"
    return 0
  fi
  echo "${KKP_PIN_SHA[$1-$arch]}"
}

# verify_sha256 <file> <expected>
verify_sha256() {
  [ -n "$2" ] && [ "$(sha256sum "$1" | awk '{print $1}')" = "$2" ]
}

# sysctl_dropin: the target values, but never LOWER than what the host already has (a host
# with 1048576 inotify watches must not be cut to 524288). Per key the written value is
# max(current runtime value, target); once applied, re-evaluating gives the same content.
sysctl_dropin() {
  local root="${KKP_PROC_SYS:-/proc/sys}" key path target cur
  for key in "fs.inotify.max_user_instances 512" "fs.inotify.max_user_watches 524288" "net.ipv4.ip_forward 1"; do
    # shellcheck disable=SC2086  # splitting "name target" is intended
    set -- $key
    path="${root}/${1//./\/}"
    target="$2"
    cur="$(cat "$path" 2>/dev/null || echo 0)"
    [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
    printf '%s=%s\n' "$1" "$((cur > target ? cur : target))"
  done
}

# containers_dropin: pids_limit 16384, unless the host already has a higher value (or
# unlimited: 0/-1), which is kept. Reads containers.conf and containers.conf.d/*.conf
# (last one wins, as podman does), including our own file once it exists.
containers_dropin() {
  local conf="${KKP_CONTAINERS_CONF:-/etc/containers/containers.conf}" cur
  cur="$(grep -hs '^pids_limit' "$conf" "${conf%.conf}.conf.d"/*.conf 2>/dev/null | tail -n1 | grep -oE -- '-?[0-9]+' | head -n1 || true)"
  if [ -z "$cur" ] || { [ "$cur" -gt 0 ] && [ "$cur" -lt 16384 ]; }; then
    cur=16384
  fi
  printf '%s\n%s\n' '[containers]' "pids_limit = ${cur}"
}

_kkp_bindir() { echo "${KKP_PREFIX:-}/usr/local/bin"; }
_kkp_sysctl_file() { echo "${KKP_PREFIX:-}/etc/sysctl.d/99-kkp-local.conf"; }
_kkp_containers_file() { echo "${KKP_PREFIX:-}/etc/containers/containers.conf.d/99-kkp-local.conf"; }

# _have_bin <name>: prints the path when the tool is available.
_have_bin() {
  ( PATH="${KKP_TOOLS_PATH:-$PATH}"; command -v "$1" )
}

# _tool_needs_install <kind|helm|kubectl>
_tool_needs_install() {
  local path v
  path="$(_have_bin "$1")"
  [ -n "$path" ] || return 0
  if [ "$1" = kind ]; then
    v="$("$path" version 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
    [ -n "$v" ] && version_ge "$v" "$KKP_MIN_KIND" && return 1
    return 0
  fi
  return 1
}

# _dropin_state <file> <content>: ok | perms | write
#   ok     content matches and the modes are right (file 644, directory 755)
#   perms  content matches but a mode is wrong (e.g. written under umask 077)
#   write  missing or different
_dropin_state() {
  if [ ! -f "$1" ] || [ "$(cat "$1")" != "$2" ]; then
    echo write
    return 0
  fi
  if [ "$(stat -c %a "$1")" = 644 ] && [ "$(stat -c %a "$(dirname "$1")")" = 755 ]; then
    echo ok
  else
    echo perms
  fi
}

# _write_dropin <file> <content>: system config must be readable by every user (rootless
# podman reads containers.conf.d as the normal user), whatever umask the caller has
# (kkp-local.sh runs with umask 077 for its secrets).
_write_dropin() {
  local f="$1" dir
  dir="$(dirname "$f")"
  ( umask 022; mkdir -p "$dir" && printf '%s\n' "$2" >"$f" ) || return 1
  chmod 755 "$dir" && chmod 644 "$f"
}

# _fix_dropin_perms <file>
_fix_dropin_perms() {
  chmod 755 "$(dirname "$1")" && chmod 644 "$1"
}

_missing_apt_packages() {
  local p out=""
  for p in podman curl tmux rsync; do
    [ -n "$(_have_bin "$p")" ] || out+="${p} "
  done
  echo "${out% }"
}

# prereqs_plan: one line per change that is actually needed (empty when none).
prereqs_plan() {
  local pkgs t pair
  pkgs="$(_missing_apt_packages)"
  [ -z "$pkgs" ] || echo "apt-get update, then install: ${pkgs}"
  for t in kind helm kubectl; do
    if _tool_needs_install "$t"; then
      echo "download + verify + install: ${t} $(pin_version "$t") -> $(_kkp_bindir)/${t}"
    fi
  done
  local f c
  for pair in "$(_kkp_sysctl_file)|$(sysctl_dropin)|inotify limits, ip_forward" "$(_kkp_containers_file)|$(containers_dropin)|pids_limit"; do
    f="${pair%%|*}"; c="${pair#*|}"; c="${c%|*}"
    case "$(_dropin_state "$f" "$c")" in
      write) echo "write: ${f} (${pair##*|})" ;;
      perms) echo "fix permissions: ${f} (file 644, directory 755)" ;;
    esac
  done
  mountpoint -q "${KKP_BPFFS_PATH:-/sys/fs/bpf}" 2>/dev/null || echo "mount: bpffs at ${KKP_BPFFS_PATH:-/sys/fs/bpf}"
  return 0
}

# prereqs_install [--yes]
prereqs_install() {
  local plan ans arch tmpd rc
  if [ "$(detect_distro_family)" != debian ]; then
    echo "Error: automatic install supports Debian/Ubuntu only. Install kind, helm, kubectl, podman, curl and tmux yourself, then run: ./kkp-local.sh prereqs check" >&2
    return 1
  fi
  plan="$(prereqs_plan)"
  if [ -z "$plan" ]; then
    echodate "Nothing to do: all prerequisites are already in place."
    return 0
  fi
  echo "The following changes will be made:"
  # shellcheck disable=SC2001
  sed 's/^/  - /' <<<"$plan"
  if [ "${1:-}" != --yes ]; then
    # to the terminal directly: a coloured/filtered stdout would hold a prompt without a newline back
    { printf 'Proceed? [y/N] ' >/dev/tty; } 2>/dev/null || printf 'Proceed? [y/N] '
    read -r ans || ans=""
    [[ "$ans" =~ ^[Yy] ]] || { echo "Aborted; nothing changed."; return 0; }
  fi

  arch="$(detect_arch)" || return 1
  tmpd="$(mktemp -d)"
  # cleaned on every exit path: under `set -e` a failing _prereqs_apply ends the shell before
  # any code after it runs, and Ctrl-C would otherwise leave the downloaded files behind
  _KKP_INSTALL_TMP="$tmpd"
  trap '[ -z "${_KKP_INSTALL_TMP:-}" ] || rm -rf "$_KKP_INSTALL_TMP"' EXIT INT TERM
  _prereqs_apply "$tmpd" "$arch"
  rc=$?
  rm -rf "$tmpd"
  _KKP_INSTALL_TMP=""
  trap - EXIT INT TERM
  return "$rc"
}

# _prereqs_apply <tmpdir> <arch>: the download/verify/install work; the caller removes <tmpdir>.
_prereqs_apply() {
  local tmpd="$1" arch="$2" t pkgs

  # 1) download and verify everything first: a bad checksum must change nothing
  for t in kind helm kubectl; do
    _tool_needs_install "$t" || continue
    echodate "Downloading ${t} $(pin_version "$t")."
    curl -fsSL -o "${tmpd}/${t}.dl" "$(pin_url "$t")" || { echo "Error: download of ${t} failed." >&2; return 1; }
    if ! verify_sha256 "${tmpd}/${t}.dl" "$(pin_sha "$t")"; then
      echo "Error: checksum mismatch for ${t}; refusing to install anything." >&2
      return 1
    fi
    if [ "$t" = helm ]; then
      tar -xzf "${tmpd}/helm.dl" -C "$tmpd" "linux-${arch}/helm" || return 1
      mv "${tmpd}/linux-${arch}/helm" "${tmpd}/helm.bin"
    else
      mv "${tmpd}/${t}.dl" "${tmpd}/${t}.bin"
    fi
  done

  # 2) system changes
  pkgs="$(_missing_apt_packages)"
  if [ -n "$pkgs" ]; then
    apt-get update || return 1
    # shellcheck disable=SC2086
    apt-get install -y $pkgs || return 1
  fi
  if [ ! -d "$(_kkp_bindir)" ]; then
    ( umask 022; mkdir -p "$(_kkp_bindir)" ) && chmod 755 "$(_kkp_bindir)" || return 1
  fi
  for t in kind helm kubectl; do
    [ -f "${tmpd}/${t}.bin" ] && install -m 755 "${tmpd}/${t}.bin" "$(_kkp_bindir)/${t}"
  done
  case "$(_dropin_state "$(_kkp_sysctl_file)" "$(sysctl_dropin)")" in
    write)
      _write_dropin "$(_kkp_sysctl_file)" "$(sysctl_dropin)" || return 1
      sysctl -p "$(_kkp_sysctl_file)" >/dev/null || true
      ;;
    perms) _fix_dropin_perms "$(_kkp_sysctl_file)" || return 1 ;;
  esac
  case "$(_dropin_state "$(_kkp_containers_file)" "$(containers_dropin)")" in
    write) _write_dropin "$(_kkp_containers_file)" "$(containers_dropin)" || return 1 ;;
    perms) _fix_dropin_perms "$(_kkp_containers_file)" || return 1 ;;
  esac
  if ! mountpoint -q "${KKP_BPFFS_PATH:-/sys/fs/bpf}" 2>/dev/null; then
    mount -t bpf bpf "${KKP_BPFFS_PATH:-/sys/fs/bpf}" || echodate "WARNING: could not mount bpffs; cilium user clusters need it."
  fi
  echodate "Done. Verify with: ./kkp-local.sh prereqs check"
}
