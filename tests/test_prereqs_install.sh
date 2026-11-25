#! /bin/bash
# shellcheck disable=SC2034,SC2016,SC2317
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/platform.sh"
source "$(dirname "$0")/../lib/memory.sh"
source "$(dirname "$0")/../lib/prereqs.sh"
source "$(dirname "$0")/../lib/prereqs_install.sh"

tmp="$(mktemp -d)"
export TMPDIR="$tmp/tmpdir"; mkdir -p "$TMPDIR"
prefix="$tmp/root"; mkdir -p "$prefix"
stubs="$tmp/stubs"; mkdir -p "$stubs"
rel="$tmp/release"; mkdir -p "$rel"
export KKP_PREFIX="$prefix" KKP_UNAME_M=x86_64 KKP_BPFFS_PATH=/proc
printf 'ID=ubuntu\nID_LIKE=debian\n' >"$tmp/os-ubuntu"
printf 'ID=fedora\nID_LIKE="rhel"\n' >"$tmp/os-fedora"
export KKP_OS_RELEASE="$tmp/os-ubuntu"

# --- verify_sha256
echo hello >"$tmp/f"
good="$(sha256sum "$tmp/f" | awk '{print $1}')"
assert_ok "matching hash" verify_sha256 "$tmp/f" "$good"
assert_fail "wrong hash" verify_sha256 "$tmp/f" "0000"

# --- sysctl drop-in: raises what is below the target, never lowers what is already higher
mkdir -p "$tmp/procsys/fs/inotify" "$tmp/procsys/net/ipv4"
setsys() { echo "$1" >"$tmp/procsys/fs/inotify/max_user_instances"; echo "$2" >"$tmp/procsys/fs/inotify/max_user_watches"; echo "$3" >"$tmp/procsys/net/ipv4/ip_forward"; }
export KKP_PROC_SYS="$tmp/procsys"
setsys 128 8192 0
assert_eq $'fs.inotify.max_user_instances=512\nfs.inotify.max_user_watches=524288\nnet.ipv4.ip_forward=1' "$(sysctl_dropin)" "low host: the targets are written"
setsys 2048 1048576 1
assert_eq $'fs.inotify.max_user_instances=2048\nfs.inotify.max_user_watches=1048576\nnet.ipv4.ip_forward=1' "$(sysctl_dropin)" "higher host values are kept, never lowered"
setsys 256 1048576 1
assert_eq $'fs.inotify.max_user_instances=512\nfs.inotify.max_user_watches=1048576\nnet.ipv4.ip_forward=1' "$(sysctl_dropin)" "per key: only the low one is raised"
rm -rf "$tmp/procsys"; export KKP_PROC_SYS="$tmp/nonexistent"
assert_eq $'fs.inotify.max_user_instances=512\nfs.inotify.max_user_watches=524288\nnet.ipv4.ip_forward=1' "$(sysctl_dropin)" "unreadable /proc/sys: the targets"
mkdir -p "$tmp/procsys/fs/inotify" "$tmp/procsys/net/ipv4"; setsys 128 8192 0; export KKP_PROC_SYS="$tmp/procsys"
# idempotent: once applied (runtime == written value) the content does not change
first="$(sysctl_dropin)"; setsys 512 524288 1
assert_eq "$first" "$(sysctl_dropin)" "re-evaluating after the drop-in took effect gives the same content"
cc="$tmp/cc"; mkdir -p "$cc/containers.conf.d"
export KKP_CONTAINERS_CONF="$cc/containers.conf"
assert_eq $'[containers]\npids_limit = 16384' "$(containers_dropin)" "no pids_limit configured: the target"
printf '[containers]\npids_limit = 2048\n' >"$cc/containers.conf"
assert_eq $'[containers]\npids_limit = 16384' "$(containers_dropin)" "lower configured value is raised"
printf '[containers]\npids_limit = 32768\n' >"$cc/containers.conf"
assert_eq $'[containers]\npids_limit = 32768' "$(containers_dropin)" "higher configured value is kept, never lowered"
printf '[containers]\npids_limit = 0\n' >"$cc/containers.conf"
assert_eq $'[containers]\npids_limit = 0' "$(containers_dropin)" "unlimited (0) is kept"
printf '[containers]\npids_limit = -1\n' >"$cc/containers.conf"
assert_eq $'[containers]\npids_limit = -1' "$(containers_dropin)" "unlimited (-1) is kept"
printf '[containers]\npids_limit = 2048\n' >"$cc/containers.conf"; printf '[containers]\npids_limit = 65536\n' >"$cc/containers.conf.d/50-other.conf"
assert_eq $'[containers]\npids_limit = 65536' "$(containers_dropin)" "a drop-in with a higher value wins and is kept"
rm -f "$cc/containers.conf" "$cc/containers.conf.d/50-other.conf"

# --- fake "release" artifacts and a recording world
printf '#!/bin/sh\necho "kind v0.33.0 go1.24 linux/amd64"\n' >"$rel/kind"
printf '#!/bin/sh\necho v3.22.1\n' >"$tmp/helm-bin"; mkdir -p "$tmp/hx/linux-amd64"; cp "$tmp/helm-bin" "$tmp/hx/linux-amd64/helm"; chmod +x "$tmp/hx/linux-amd64/helm"
tar -C "$tmp/hx" -czf "$rel/helm.tgz" linux-amd64
printf '#!/bin/sh\necho v1.35.10\n' >"$rel/kubectl"
pin_url() { case "$1" in kind) echo "file://$rel/kind" ;; helm) echo "file://$rel/helm.tgz" ;; kubectl) echo "file://$rel/kubectl" ;; esac; }
pin_sha() { sha256sum "$rel/$([ "$1" = helm ] && echo helm.tgz || echo "$1")" | awk '{print $1}'; }
for b in curl apt-get sysctl mount; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$b" "$tmp" >"$stubs/$b"
done
printf '#!/bin/sh\necho "curl $*" >> "%s/calls"\nexec /usr/bin/curl "$@"\n' "$tmp" >"$stubs/curl"
chmod +x "$stubs"/*
export PATH="$stubs:$PATH"
calls() { cat "$tmp/calls" 2>/dev/null; }
mkdir -p "$tmp/hostbin"; export KKP_TOOLS_PATH="$tmp/hostbin:$prefix/usr/local/bin"
host_has() { printf '#!/bin/sh\necho "%s"\n' "${2:-ok}" >"$tmp/hostbin/$1"; chmod +x "$tmp/hostbin/$1"; }

# --- plan on a host that has everything: empty
for b in helm kubectl podman curl tmux rsync; do host_has "$b"; done
host_has kind "kind v0.33.0 go1.24 linux/amd64"
mkdir -p "$prefix/etc/sysctl.d" "$prefix/etc/containers/containers.conf.d"
sysctl_dropin >"$prefix/etc/sysctl.d/99-kkp-local.conf"
containers_dropin >"$prefix/etc/containers/containers.conf.d/99-kkp-local.conf"
chmod 755 "$prefix/etc" "$prefix/etc/sysctl.d" "$prefix/etc/containers" "$prefix/etc/containers/containers.conf.d"
chmod 644 "$prefix/etc/sysctl.d/99-kkp-local.conf" "$prefix/etc/containers/containers.conf.d/99-kkp-local.conf"
assert_eq "" "$(prereqs_plan)" "nothing missing: empty plan"

# --- plan on a host missing kind and tmux (and with a too-old kind counted as missing)
rm "$tmp/hostbin/kind" "$tmp/hostbin/tmux"
plan="$(prereqs_plan)"
assert_contains "$plan" "kind" "plan names kind"
assert_contains "$plan" "tmux" "plan names tmux"
assert_eq "0" "$(grep -c 'helm' <<<"$plan")" "plan does not touch helm"
host_has kind "kind v0.28.0 go1.23 linux/amd64"
assert_contains "$(prereqs_plan)" "kind" "kind older than the minimum is upgraded"
host_has kind "kind v0.33.0 go1.24 linux/amd64"
assert_eq "0" "$(prereqs_plan | grep -c 'kind')" "newer kind is left alone"
host_has tmux

# --- declined prompt changes nothing
rm "$tmp/hostbin/kind"; rm -f "$tmp/calls"
out="$(echo n | prereqs_install 2>&1)"; rc=$?
assert_eq "0" "$rc" "declining is not an error"
assert_eq "" "$(calls)" "declined: no curl/apt/sysctl/mount call"
assert_eq "0" "$(find "$prefix" -type f -name kind | wc -l)" "declined: nothing installed"
assert_contains "$out" "kind" "the plan was printed before asking"
out="$(prereqs_install </dev/null 2>&1)"
assert_eq "" "$(calls)" "EOF on stdin counts as no"

# --- wrong checksum: nothing installed, no apt, no temp leftovers
rm -f "$tmp/hostbin/tmux"   # so apt WOULD be needed if verification passed
pin_sha() { echo 0000000000000000000000000000000000000000000000000000000000000000; }
rm -f "$tmp/calls"
out="$(prereqs_install --yes 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "checksum mismatch fails"
assert_contains "$out" "checksum" "mismatch is reported"
assert_eq "0" "$(calls | grep -c apt-get)" "no apt-get after a failed verification"
assert_eq "0" "$(find "$prefix" -type f -name kind | wc -l)" "mismatch: nothing installed"
assert_eq "0" "$(find "$TMPDIR" -mindepth 1 | wc -l)" "mismatch: no temp files left behind"

# --- good checksums with --yes: binaries and drop-ins land, second run is a no-op
pin_sha() { sha256sum "$rel/$([ "$1" = helm ] && echo helm.tgz || echo "$1")" | awk '{print $1}'; }
rm -rf "${prefix:?}/etc"; rm -f "$tmp/calls" "$tmp/hostbin/tmux"
prereqs_install --yes >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "--yes install succeeds"
assert_eq "755" "$(stat -c %a "$prefix/usr/local/bin/kind")" "kind installed mode 755"
assert_contains "$(cat "$prefix/etc/sysctl.d/99-kkp-local.conf")" "fs.inotify.max_user_watches=524288" "sysctl drop-in written"
assert_contains "$(cat "$prefix/etc/containers/containers.conf.d/99-kkp-local.conf")" "pids_limit = 16384" "containers drop-in written"
assert_contains "$(calls)" "apt-get update" "package lists refreshed before installing (I9)"
assert_contains "$(calls)" "apt-get install -y tmux" "only the missing apt package is installed"
assert_contains "$(calls)" "sysctl -p" "sysctl applied"
assert_eq "0" "$(find "$TMPDIR" -mindepth 1 | wc -l)" "success: no temp files left behind"

host_has tmux; rm -f "$tmp/calls"
out="$(prereqs_install --yes 2>&1)"
assert_eq "" "$(calls)" "second run: no download/apt/sysctl calls"
assert_contains "$out" "Nothing to do" "second run says so"

# kkp-local.sh runs with umask 077 (for secrets): the installed system files must STILL be
# readable by other users (rootless podman reads containers.conf.d as the normal user)
rm -rf "${prefix:?}/etc" "${prefix:?}/usr"; rm -f "$tmp/hostbin/kind"
( umask 077; prereqs_install --yes >/dev/null 2>&1 ); rc=$?
assert_eq "0" "$rc" "install under umask 077 succeeds"
for d in etc etc/sysctl.d etc/containers etc/containers/containers.conf.d usr/local/bin; do
  assert_eq "755" "$(stat -c %a "$prefix/$d")" "directory $d is 755 despite umask 077"
done
assert_eq "644" "$(stat -c %a "$prefix/etc/containers/containers.conf.d/99-kkp-local.conf")" "containers drop-in is 644 (readable by podman users)"
assert_eq "644" "$(stat -c %a "$prefix/etc/sysctl.d/99-kkp-local.conf")" "sysctl drop-in is 644"
assert_eq "755" "$(stat -c %a "$prefix/usr/local/bin/kind")" "binary is 755"

# a host already broken by an earlier run (right content, wrong modes) is repaired, not skipped
chmod 600 "$prefix/etc/containers/containers.conf.d/99-kkp-local.conf"; chmod 700 "$prefix/etc/containers/containers.conf.d"
assert_contains "$(prereqs_plan)" "permissions" "plan notices wrong permissions"
( umask 077; prereqs_install --yes >/dev/null 2>&1 )
assert_eq "644" "$(stat -c %a "$prefix/etc/containers/containers.conf.d/99-kkp-local.conf")" "file mode repaired to 644"
assert_eq "755" "$(stat -c %a "$prefix/etc/containers/containers.conf.d")" "directory mode repaired to 755"
assert_eq "" "$(prereqs_plan)" "after the repair nothing is left to do"
host_has kind "kind v0.33.0 go1.24 linux/amd64"

# --- non-Debian hosts get instructions and no changes
export KKP_OS_RELEASE="$tmp/os-fedora"; rm -f "$tmp/calls"; rm -rf "${prefix:?}/usr"
out="$(prereqs_install --yes 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "non-Debian: nonzero"
assert_contains "$out" "Debian/Ubuntu" "non-Debian: explains"
assert_eq "" "$(calls)" "non-Debian: nothing executed"
# I1: the real CLI runs under set -euo pipefail: a failed verification must still clean up
rm -rf "${prefix:?}/usr" "${prefix:?}/etc"; rm -f "$tmp/hostbin/kind" "$tmp/hostbin/tmux"
cat >"$tmp/runner.sh" <<EOT
set -euo pipefail
for l in common platform memory prereqs prereqs_install; do source "$(dirname "$0")/../lib/\$l.sh"; done
$(declare -f pin_url)
pin_sha() { echo 0000000000000000000000000000000000000000000000000000000000000000; }
prereqs_install --yes
EOT
PATH="$PATH" bash "$tmp/runner.sh" >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "strict-mode run: checksum mismatch fails"
assert_eq "0" "$(find "$TMPDIR" -mindepth 1 | wc -l)" "strict-mode run: no temp files left behind (errexit path)"
host_has tmux
rm -rf "$tmp"
finish
