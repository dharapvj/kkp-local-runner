#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/platform.sh"

tmp="$(mktemp -d)"
echo "Linux version 6.18.58.1-microsoft-standard-WSL2 (root@x) (gcc)" >"$tmp/wsl"
echo "Linux version 6.8.0-45-generic (buildd@lcy02) (gcc)" >"$tmp/native"
assert_eq "wsl" "$(KKP_PROC_VERSION="$tmp/wsl" detect_platform)" "WSL kernel string"
assert_eq "linux" "$(KKP_PROC_VERSION="$tmp/native" detect_platform)" "native kernel string"
assert_eq "linux" "$(KKP_PROC_VERSION="$tmp/missing" detect_platform)" "unreadable /proc/version -> linux"

assert_eq "amd64" "$(KKP_UNAME_M=x86_64 detect_arch)" "x86_64 -> amd64"
assert_eq "arm64" "$(KKP_UNAME_M=aarch64 detect_arch)" "aarch64 -> arm64"
assert_fail "unknown arch fails" env KKP_UNAME_M=riscv64 bash -c "source lib/common.sh; source lib/platform.sh; detect_arch"

printf 'ID=ubuntu\nID_LIKE=debian\n' >"$tmp/ubuntu"
printf 'ID=debian\n' >"$tmp/debian"
printf 'ID=linuxmint\nID_LIKE="ubuntu debian"\n' >"$tmp/mint"
printf 'ID=fedora\nID_LIKE="rhel centos"\n' >"$tmp/fedora"
assert_eq "debian" "$(KKP_OS_RELEASE="$tmp/ubuntu" detect_distro_family)" "ubuntu"
assert_eq "debian" "$(KKP_OS_RELEASE="$tmp/debian" detect_distro_family)" "debian"
assert_eq "debian" "$(KKP_OS_RELEASE="$tmp/mint" detect_distro_family)" "ID_LIKE with ubuntu"
assert_eq "other" "$(KKP_OS_RELEASE="$tmp/fedora" detect_distro_family)" "fedora"
assert_eq "other" "$(KKP_OS_RELEASE="$tmp/none" detect_distro_family)" "missing os-release"

assert_ok "0.33.0 >= 0.29.0" version_ge v0.33.0 v0.29.0
assert_fail "0.29.0 >= 0.33.0 is false" version_ge v0.29.0 v0.33.0
assert_ok "leading v optional" version_ge v0.29.0 0.29.0
assert_fail "4.9.3 >= 4.10.0 is false (numeric compare)" version_ge 4.9.3 4.10.0
assert_ok "5.0.0 >= 4.9" version_ge 5.0.0 4.9
assert_ok "equal versions" version_ge 1.2.3 1.2.3
assert_ok "missing patch field counts as 0" version_ge 4.9 4.9.0
rm -rf "$tmp"
finish
