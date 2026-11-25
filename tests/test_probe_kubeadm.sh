#! /bin/bash

set -e

# shellcheck disable=SC2016
source "$(dirname "$0")/lib.sh"
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; stubs="$tmp/stubs"; mkdir -p "$stubs"

# fake kubeadms served by a curl stub: 1.34/1.35 read v1beta3, 1.36 cannot; v1.99.0 has a wrong checksum
mkdir -p "$tmp/serve"
# shellcheck disable=SC2016  # the fake kubeadm scripts are written with a literal $1
for v in v1.34.11 v1.35.8 v1.99.0; do printf '#!/bin/sh\n[ "$1" = config ] && echo ok\nexit 0\n' >"$tmp/serve/$v"; done
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1" = config ] && echo "error: no kind \\"ClusterConfiguration\\" is registered for version \\"kubeadm.k8s.io/v1beta3\\" in scheme" >&2\nexit 1\n' >"$tmp/serve/v1.36.4"
cat >"$stubs/curl" <<EOT
#!/bin/bash
out=""; url=""
while [ \$# -gt 0 ]; do case "\$1" in -o) out="\$2"; shift ;; -*) ;; *) url="\$1" ;; esac; shift; done
ver="\$(grep -oE 'v1\.[0-9]+\.[0-9]+' <<<"\$url" | head -n1)"
if [[ "\$url" == *.sha256 ]]; then
  if [ "\$ver" = v1.99.0 ]; then printf 0000; else sha256sum "$tmp/serve/\$ver" | awk '{printf "%s", \$1}'; fi
else
  cp "$tmp/serve/\$ver" "\$out"
fi
EOT
chmod +x "$stubs/curl"

rc=0; out="$(PATH="$stubs:$PATH" bash "$root/scripts/probe-kubeadm.sh" v1.34.11 v1.35.8 v1.36.4 2>&1)" || rc=$?
assert_eq "0" "$rc" "probe runs"
assert_contains "$out" "v1.34.11: reads v1beta3" "1.34 reads it"
assert_contains "$out" "v1.35.8: reads v1beta3" "1.35 reads it"
assert_contains "$out" "v1.36.4: CANNOT read v1beta3" "1.36 cannot"
assert_contains "$out" "highest version that can read v1beta3: v1.35.8" "the answer is named"
assert_contains "$out" "kindest/node:v1.35.8" "the matching node image is suggested"

out="$(PATH="$stubs:$PATH" bash "$root/scripts/probe-kubeadm.sh" v1.99.0 2>&1)"
assert_contains "$out" "checksum" "a wrong checksum is refused"
assert_contains "$out" "v1.99.0: skipped" "and the version is skipped, not run"

rc=0; out="$(bash "$root/scripts/probe-kubeadm.sh" 'v1.34.0;rm' 2>&1)" || rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "malformed version refused"
assert_contains "$out" "invalid version" "says why"

# runs under zsh and sh-style invocation too: the script pins its own interpreter
if command -v zsh >/dev/null; then
  out="$(PATH="$stubs:$PATH" zsh -c "bash '$root/scripts/probe-kubeadm.sh' v1.34.11" 2>&1)"
  assert_contains "$out" "v1.34.11: reads v1beta3" "works when started from zsh"
fi
rm -rf "$tmp"
finish
