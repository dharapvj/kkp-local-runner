#! /bin/bash
# Platform detection and version helpers. Meant to be sourced. Every source can
# be overridden (KKP_PROC_VERSION, KKP_UNAME_M, KKP_OS_RELEASE) for tests.

# detect_platform: wsl | linux
detect_platform() {
  if grep -qi microsoft "${KKP_PROC_VERSION:-/proc/version}" 2>/dev/null; then
    echo wsl
  else
    echo linux
  fi
}

# detect_arch: amd64 | arm64 (returns 1 otherwise)
detect_arch() {
  case "${KKP_UNAME_M:-$(uname -m)}" in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) echo "Error: unsupported architecture '${KKP_UNAME_M:-$(uname -m)}'." >&2; return 1 ;;
  esac
}

# detect_distro_family: debian (Debian/Ubuntu and derivatives) | other
detect_distro_family() {
  local f="${KKP_OS_RELEASE:-/etc/os-release}"
  if [ -r "$f" ] && grep -qiE '^(ID|ID_LIKE)=.*(debian|ubuntu)' "$f"; then
    echo debian
  else
    echo other
  fi
}

# version_ge <have> <want>: 0 when have >= want, comparing numeric fields
# (a leading v is ignored, missing fields count as 0).
version_ge() {
  local have="${1#v}" want="${2#v}" i h w
  local -a hv wv
  IFS=. read -ra hv <<<"$have"
  IFS=. read -ra wv <<<"$want"
  for i in 0 1 2 3; do
    h="${hv[$i]:-0}"
    w="${wv[$i]:-0}"
    h="${h%%[!0-9]*}"; w="${w%%[!0-9]*}"
    [ "${h:-0}" -gt "${w:-0}" ] && return 0
    [ "${h:-0}" -lt "${w:-0}" ] && return 1
  done
  return 0
}
