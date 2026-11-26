#! /bin/bash
# shellcheck disable=SC2034,SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/platform.sh"
source "$(dirname "$0")/../lib/memory.sh"
source "$(dirname "$0")/../lib/prereqs.sh"

tmp="$(mktemp -d)"
mkdir -p "$tmp/bin" "$tmp/cg" "$tmp/proc/fs/inotify" "$tmp/proc/net/ipv4" "$tmp/containers"
stub() { printf '#!/bin/sh\n%s\n' "$2" >"$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
stub kind 'echo "kind v0.33.0 go1.24.2 linux/amd64"'
stub helm 'echo v3.19.0'
stub kubectl 'echo v1.34.0'
stub podman 'case "$1" in --version) echo "podman version 5.0.0" ;; ps) : ;; esac'
stub curl 'exit 0'
stub ss ': # nothing listening'
stub ufw 'echo "Status: inactive"'
touch "$tmp/cg/cgroup.controllers"
echo 1024 >"$tmp/proc/fs/inotify/max_user_instances"
echo 1048576 >"$tmp/proc/fs/inotify/max_user_watches"
echo 1 >"$tmp/proc/net/ipv4/ip_forward"
printf '[containers]\npids_limit = 16384\n' >"$tmp/containers/containers.conf"
printf 'MemTotal:       65536000 kB\nMemAvailable:   60000000 kB\n' >"$tmp/meminfo"
echo "Linux version 6.8.0-45-generic (buildd@lcy02)" >"$tmp/native"
echo "Linux version 6.18.58.1-microsoft-standard-WSL2" >"$tmp/wsl"

# a healthy native host
good() {
  PATH="$tmp/bin:/usr/bin:/bin" KKP_CGROUP_FS="$tmp/cg" KKP_PROC_SYS="$tmp/proc" KKP_MEMINFO="$tmp/meminfo" \
    KKP_CONTAINERS_CONF="$tmp/containers/containers.conf" KKP_BPFFS_PATH=/proc KKP_DISK_MIN_KB=1 \
    KKP_PROC_VERSION="$tmp/native" KKP_FAKE_UID=${FAKE_UID:-0} "$@"
}

out="$(good prereqs_check)"; rc=$?
assert_eq "0" "$rc" "healthy host: exit 0"
assert_eq "0" "$(grep -cE '^(WARN|FAIL)' <<<"$out")" "healthy host: no WARN/FAIL lines"
assert_contains "$out" "ok: binaries" "healthy host: binaries ok"
assert_eq "0" "$(grep -ci wsl <<<"$out")" "native host output never mentions WSL"

# follow-up commands in messages carry the remote host when the run came from `remote`
rm -f "$tmp/bin/kind"
assert_contains "$(KKP_REMOTE_HOST=user@1.2.3.4 good prereqs_check)" "run: ./kkp-local.sh remote user@1.2.3.4 prereqs install" "missing tool: the install hint is the remote command"
assert_contains "$(unset KKP_REMOTE_HOST; good prereqs_check)" "run: ./kkp-local.sh prereqs install" "local: plain"
stub kind 'echo "kind v0.33.0 go1.24.2 linux/amd64"'

# missing kind -> FAIL naming it
rm "$tmp/bin/kind"
out="$(good prereqs_check)"; rc=$?
assert_eq "1" "$rc" "missing kind: exit 1"
assert_contains "$out" "FAIL: binaries" "missing kind: binaries FAIL"
assert_contains "$out" "kind" "missing kind: named"
stub kind 'echo "kind v0.28.0 go1.23 linux/amd64"'
out="$(good prereqs_check)"; rc=$?
assert_eq "1" "$rc" "old kind: exit 1"
assert_contains "$out" "FAIL: kind version" "old kind: FAIL"
stub kind 'echo "kind v0.33.0 go1.24.2 linux/amd64"'

# old podman, cgroup v1
stub podman 'case "$1" in --version) echo "podman version 4.3.1" ;; ps) : ;; esac'
assert_contains "$(good prereqs_check)" "FAIL: podman version" "old podman FAIL"
stub podman 'case "$1" in --version) echo "podman version 5.0.0" ;; ps) : ;; esac'
rm "$tmp/cg/cgroup.controllers"
assert_contains "$(good prereqs_check)" "FAIL: cgroup" "no cgroup v2 FAIL"
touch "$tmp/cg/cgroup.controllers"

# ports: someone else on 80 fails; our own kind node on 80/443 is fine
stub ss 'printf "LISTEN 0 128 0.0.0.0:80 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n"'
out="$(good prereqs_check)"; rc=$?
assert_eq "1" "$rc" "port 80 taken: exit 1"
assert_contains "$out" "FAIL: ports" "port 80 taken: FAIL"
stub podman 'case "$1" in --version) echo "podman version 5.0.0" ;; ps) echo kkp-local-control-plane ;; esac'
assert_contains "$(good prereqs_check)" "ok: ports" "our own kind node holding 80/443 is fine"
stub podman 'case "$1" in --version) echo "podman version 5.0.0" ;; ps) : ;; esac'
stub ss ': # nothing listening'

# ports: the CONFIGURED host ports are checked, not a hardcoded 80/443
stub ss 'printf "LISTEN 0 128 0.0.0.0:80 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n"'
out="$(HOST_HTTP_PORT=18080 HOST_HTTPS_PORT=18443 KKP_HOST_HTTP_PORT=18080 KKP_HOST_HTTPS_PORT=18443 good prereqs_check)"; rc=$?
assert_eq "0" "$rc" "other services on 80/443 do not matter when KKP uses 18080/18443"
assert_contains "$out" "ok: ports" "ports ok"
assert_contains "$out" "18443" "the message names the configured ports"
stub ss 'printf "LISTEN 0 128 0.0.0.0:18443 0.0.0.0:*\n"'
out="$(KKP_HOST_HTTP_PORT=18080 KKP_HOST_HTTPS_PORT=18443 good prereqs_check)"; rc=$?
assert_eq "1" "$rc" "a listener on the configured HTTPS port fails"
assert_contains "$out" "FAIL: ports" "FAIL"
assert_contains "$out" "18443" "naming the busy port"
stub ss ': # nothing listening'

# I6: without root our own rootful node is invisible: never a false FAIL
stub ss 'printf "LISTEN 0 128 0.0.0.0:80 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n"'
out="$(FAKE_UID=1000 good prereqs_check)"; rc=$?
assert_eq "0" "$rc" "non-root with busy ports: WARN, not FAIL"
assert_contains "$out" "WARN: ports" "non-root busy ports is a WARN"
assert_contains "$out" "as root" "advice says to re-run as root"
stub sudo 'shift; case "$*" in *"podman ps"*) echo kkp-local-control-plane ;; esac'
assert_contains "$(FAKE_UID=1000 good prereqs_check)" "ok: ports" "non-root with sudo -n access to podman sees our node"
rm -f "$tmp/bin/sudo"
stub ss ': # nothing listening'

# I7: the firewall line is never silently missing
rm -f "$tmp/bin/ufw"; stub ufw 'echo "ERROR: You need to be root to run this script" >&2; exit 1'
out="$(FAKE_UID=1000 good prereqs_check)"
assert_contains "$out" "WARN: firewall" "non-root: ufw status needs root, reported as WARN"
assert_contains "$out" "sudo ufw status" "advice names the command"
stub ufw 'echo "Status: inactive"'

# warnings carry the exact fix
echo 128 >"$tmp/proc/fs/inotify/max_user_instances"
out="$(good prereqs_check)"; rc=$?
assert_eq "0" "$rc" "WARN alone does not fail"
assert_contains "$out" "WARN: inotify" "low inotify WARN"
assert_contains "$out" "fs.inotify.max_user_instances" "inotify names the sysctl"
echo 1024 >"$tmp/proc/fs/inotify/max_user_instances"
echo 0 >"$tmp/proc/net/ipv4/ip_forward"
assert_contains "$(good prereqs_check)" "WARN: ip_forward" "ip_forward WARN"
echo 1 >"$tmp/proc/net/ipv4/ip_forward"
assert_contains "$(good env KKP_BPFFS_PATH="$tmp/cg" bash -c 'source lib/common.sh; source lib/platform.sh; source lib/memory.sh; source lib/prereqs.sh; prereqs_check')" "WARN: bpffs" "bpffs not mounted WARN"
assert_contains "$(good env KKP_DISK_MIN_KB=999999999999 bash -c 'source lib/common.sh; source lib/platform.sh; source lib/memory.sh; source lib/prereqs.sh; prereqs_check')" "WARN: disk" "low disk WARN"
printf '[containers]\npids_limit = 2048\n' >"$tmp/containers/containers.conf"
assert_contains "$(good prereqs_check)" "WARN: pids_limit" "low pids_limit WARN"
printf '[containers]\npids_limit = 0\n' >"$tmp/containers/containers.conf"
assert_eq "0" "$(good prereqs_check | grep -c 'WARN: pids_limit')" "pids_limit 0 (unlimited) is fine"
printf '[containers]\npids_limit = -1\n' >"$tmp/containers/containers.conf"
assert_eq "0" "$(good prereqs_check | grep -c 'WARN: pids_limit')" "pids_limit -1 (unlimited) is fine"
printf '[containers]\npids_limit = 16384\n' >"$tmp/containers/containers.conf"

# firewall (native only)
stub ufw 'printf "Status: active\n\nTo   Action   From\n22/tcp ALLOW Anywhere\n"'
assert_contains "$(good prereqs_check)" "WARN: firewall" "ufw active without 80/443 WARN"
stub ufw 'printf "Status: active\n\n80/tcp ALLOW Anywhere\n443/tcp ALLOW Anywhere\n"'
assert_eq "0" "$(good prereqs_check | grep -c 'WARN: firewall')" "ufw allowing 80/443 is fine"
# the firewall check follows the configured host ports (the proxy VM must reach them)
stub ufw 'printf "Status: active\n\n80/tcp ALLOW Anywhere\n443/tcp ALLOW Anywhere\n"'
out="$(KKP_HOST_HTTP_PORT=18080 KKP_HOST_HTTPS_PORT=18443 good prereqs_check)"
assert_contains "$out" "WARN: firewall" "ufw allowing only 80/443 is a WARN when KKP uses 18080/18443"
assert_contains "$out" "18443" "and names the configured port"
stub ufw 'printf "Status: active\n\n18080/tcp ALLOW Anywhere\n18443/tcp ALLOW Anywhere\n"'
assert_eq "0" "$(KKP_HOST_HTTP_PORT=18080 KKP_HOST_HTTPS_PORT=18443 good prereqs_check | grep -c 'WARN: firewall')" "ufw allowing the configured ports is fine"
stub ufw 'echo "Status: inactive"'

# memory: MemTotal vs the estimate for the enabled switches; WSL advice only on WSL
printf 'MemTotal:       4000000 kB\nMemAvailable:   3500000 kB\n' >"$tmp/meminfo"
out="$(SEED_MLA=true USERCLUSTER_MLA=true good prereqs_check)"
assert_contains "$out" "WARN: memory" "4 GB for the full stack WARN (native)"
assert_eq "0" "$(grep -ci 'wslconfig' <<<"$out")" "native memory advice does not mention .wslconfig"
out="$(SEED_MLA=true USERCLUSTER_MLA=true good env KKP_PROC_VERSION="$tmp/wsl" SEED_MLA=true USERCLUSTER_MLA=true bash -c 'source lib/common.sh; source lib/platform.sh; source lib/memory.sh; source lib/prereqs.sh; prereqs_check')"
assert_contains "$out" ".wslconfig" "WSL memory advice names .wslconfig"
assert_eq "0" "$(grep -c 'WARN: firewall' <<<"$out")" "firewall check skipped on WSL"
assert_eq "0" "$(good prereqs_check | grep -c 'WARN: memory')" "no switches on: 4 GB is enough for the base"

# strict mode survival (phase 1 bug: a failing grep killed the script)
out="$(KKP_CONTAINERS_CONF=/nonexistent good bash -c 'set -euo pipefail; source lib/common.sh; source lib/platform.sh; source lib/memory.sh; source lib/prereqs.sh; prereqs_check; echo reached-end' 2>&1)"
assert_contains "$out" "reached-end" "prereqs_check survives set -euo pipefail without conf files"

rm -rf "$tmp"
finish
