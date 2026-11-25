#! /bin/bash
# Host prerequisite checks. Meant to be sourced; requires lib/common.sh,
# lib/platform.sh and lib/memory.sh. Each check prints exactly one line
#   ok|WARN|FAIL: <item> - <detail or fix>
# and returns 1 only for FAIL. Every system source can be overridden for tests
# (KKP_CGROUP_FS, KKP_PROC_SYS, KKP_BPFFS_PATH, KKP_CONTAINERS_CONF, KKP_DISK_PATH,
# KKP_DISK_MIN_KB, KKP_MEMINFO, KKP_PROC_VERSION).

KKP_MIN_KIND=v0.29.0
KKP_MIN_PODMAN=4.9

# the effective uid (KKP_FAKE_UID overrides it for tests)
_pc_uid() { echo "${KKP_FAKE_UID:-$(id -u)}"; }

_pc_ok() { echo "ok: $1 - $2"; }
_pc_warn() { echo "WARN: $1 - $2"; }
_pc_fail() { echo "FAIL: $1 - $2"; return 1; }

check_binaries() {
  local b missing=""
  for b in kind helm kubectl podman curl; do
    command -v "$b" >/dev/null 2>&1 || missing+="${b} "
  done
  if [ -n "$missing" ]; then
    _pc_fail binaries "missing: ${missing% }; run: ./kkp-local.sh prereqs install"
  else
    _pc_ok binaries "kind helm kubectl podman curl present"
  fi
}

check_kind_version() {
  local v
  command -v kind >/dev/null 2>&1 || return 0
  v="$(kind version 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
  if [ -n "$v" ] && version_ge "$v" "$KKP_MIN_KIND"; then
    _pc_ok "kind version" "$v"
  else
    _pc_fail "kind version" "${v:-unknown}, need >= ${KKP_MIN_KIND}; run: ./kkp-local.sh prereqs install"
  fi
}

check_podman_version() {
  local v
  command -v podman >/dev/null 2>&1 || return 0
  v="$(podman --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
  if [ -n "$v" ] && version_ge "$v" "$KKP_MIN_PODMAN"; then
    _pc_ok "podman version" "$v"
  else
    _pc_fail "podman version" "${v:-unknown}, need >= ${KKP_MIN_PODMAN}"
  fi
}

check_cgroup_v2() {
  if [ -e "${KKP_CGROUP_FS:-/sys/fs/cgroup}/cgroup.controllers" ]; then
    _pc_ok cgroup "cgroup v2"
  else
    _pc_fail cgroup "cgroup v2 is required (unified hierarchy not found)"
  fi
}

check_ports_free() {
  local busy own
  if ! command -v ss >/dev/null 2>&1; then
    _pc_ok ports "not checked (ss not installed)"
    return 0
  fi
  busy="$(ss -ltn 2>/dev/null | awk '{print $4}' | grep -E ':(80|443)$' | sed 's/.*://' | sort -u | tr '\n' ' ')"
  if [ -z "$busy" ]; then
    _pc_ok ports "80 and 443 are free"
    return 0
  fi
  # our kind node lives in rootful podman: only root (or sudo -n) can see it
  if [ "$(_pc_uid)" = 0 ]; then
    own="$(podman ps --filter name=kkp-local-control-plane --format '{{.Names}}' 2>/dev/null)"
  else
    own="$(sudo -n podman ps --filter name=kkp-local-control-plane --format '{{.Names}}' 2>/dev/null)" || own=""
  fi
  if [ -n "$own" ]; then
    _pc_ok ports "80/443 held by our own kind node"
  elif [ "$(_pc_uid)" != 0 ]; then
    _pc_warn ports "port(s) ${busy% } in use; may be this tool's own node, which only root can see: re-run as root (sudo ./kkp-local.sh prereqs check) to tell"
  else
    _pc_fail ports "port(s) ${busy% } already in use by something else; stop it first (the Gateway needs 80 and 443)"
  fi
}

check_bpffs() {
  if mountpoint -q "${KKP_BPFFS_PATH:-/sys/fs/bpf}" 2>/dev/null; then
    _pc_ok bpffs "mounted"
  else
    _pc_warn bpffs "not mounted (cilium in user clusters needs it); fix: sudo mount -t bpf bpf /sys/fs/bpf"
  fi
}

check_pids_limit() {
  local pids conf="${KKP_CONTAINERS_CONF:-/etc/containers/containers.conf}"
  # `|| true`: absent conf files make grep fail, which must not abort the run.
  pids="$(grep -hs '^pids_limit' "$conf" "${conf%.conf}.conf.d"/*.conf 2>/dev/null | tail -n1 | grep -oE -- '-?[0-9]+' | head -n1 || true)"
  # 0 and -1 mean unlimited
  if [ -n "$pids" ] && { [ "$pids" -ge 16384 ] || [ "$pids" -le 0 ]; }; then
    _pc_ok pids_limit "$pids"
  else
    _pc_warn pids_limit "podman pids_limit < 16384; fix: set 'pids_limit = 16384' under [containers] in /etc/containers/containers.conf (or ./kkp-local.sh prereqs install)"
  fi
}

check_inotify() {
  local root="${KKP_PROC_SYS:-/proc/sys}" inst watches
  inst="$(cat "${root}/fs/inotify/max_user_instances" 2>/dev/null || echo 0)"
  watches="$(cat "${root}/fs/inotify/max_user_watches" 2>/dev/null || echo 0)"
  if [ "$inst" -ge 512 ] && [ "$watches" -ge 524288 ]; then
    _pc_ok inotify "instances ${inst}, watches ${watches}"
  else
    _pc_warn inotify "fs.inotify.max_user_instances=${inst} (want >= 512), max_user_watches=${watches} (want >= 524288); fix: sudo sysctl -w fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288"
  fi
}

check_ip_forward() {
  if [ "$(cat "${KKP_PROC_SYS:-/proc/sys}/net/ipv4/ip_forward" 2>/dev/null || echo 0)" = 1 ]; then
    _pc_ok ip_forward "enabled"
  else
    _pc_warn ip_forward "disabled; fix: sudo sysctl -w net.ipv4.ip_forward=1"
  fi
}

check_disk() {
  local path="${KKP_DISK_PATH:-/var/lib/containers}" min="${KKP_DISK_MIN_KB:-41943040}" avail
  [ -d "$path" ] || path=/
  avail="$(df -Pk "$path" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [ -n "$avail" ] && [ "$avail" -ge "$min" ]; then
    _pc_ok disk "$((avail / 1024 / 1024)) GB free under ${path}"
  else
    _pc_warn disk "less than $((min / 1024 / 1024)) GB free under ${path} (images, volumes and the registry cache need room)"
  fi
}

check_memory() {
  local total needed sw="" advice
  total="$(awk '/^MemTotal:/ {print int($2/1024)}' "${KKP_MEMINFO:-/proc/meminfo}")"
  if [ "${SEED_MLA:-false}" = true ]; then sw+="SEED_MLA "; fi
  if [ "${USERCLUSTER_MLA:-false}" = true ]; then sw+="USERCLUSTER_MLA "; fi
  if [ -n "${USERCLUSTER:-}" ]; then sw+="USERCLUSTER "; fi
  # shellcheck disable=SC2086  # word-splitting the switch list is intended
  needed="$(memory_needed_mb "$(memory_estimate_mb $sw)")"
  if [ "$total" -ge "$needed" ]; then
    _pc_ok memory "${total} MiB total, about ${needed} MiB needed for what is enabled"
    return 0
  fi
  advice="turn some of SEED_MLA/USERCLUSTER_MLA/USERCLUSTER off in config.env or add memory"
  if [ "$(detect_platform)" = wsl ]; then
    advice="raise the WSL memory limit in %UserProfile%\\.wslconfig ([wsl2] memory=...), or ${advice}"
  fi
  _pc_warn memory "${total} MiB total but about ${needed} MiB needed for what is enabled; ${advice}"
}

# check_firewall: native Linux only (on WSL the browser reaches the VM through Windows, not through ufw).
check_firewall() {
  local out
  [ "$(detect_platform)" = linux ] || return 0
  command -v ufw >/dev/null 2>&1 || return 0
  if [ "$(_pc_uid)" = 0 ]; then
    out="$(ufw status 2>/dev/null)" || return 0
  else
    out="$(sudo -n ufw status 2>/dev/null)" || {
      _pc_warn firewall "ufw is installed but its status needs root; check: sudo ufw status (80/tcp and 443/tcp must be allowed for other machines)"
      return 0
    }
  fi
  grep -q '^Status: active' <<<"$out" || { _pc_ok firewall "ufw inactive"; return 0; }
  if grep -qE '(^|[^0-9])80(/tcp)? +ALLOW' <<<"$out" && grep -qE '(^|[^0-9])443(/tcp)? +ALLOW' <<<"$out"; then
    _pc_ok firewall "ufw allows 80 and 443"
  else
    _pc_warn firewall "ufw is active and does not allow 80/443, so other machines cannot reach the dashboard; fix: sudo ufw allow 80/tcp && sudo ufw allow 443/tcp"
  fi
}

# prereqs_check: runs every check, prints the lines, returns 1 if any is FAIL.
prereqs_check() {
  local rc=0 check
  for check in check_binaries check_kind_version check_podman_version check_cgroup_v2 check_ports_free \
    check_bpffs check_pids_limit check_inotify check_ip_forward check_disk check_memory check_firewall; do
    "$check" || rc=1
  done
  return "$rc"
}
