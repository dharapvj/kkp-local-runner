#!/bin/bash
#
# probe-kubeadm.sh [version...]
#
# Which kubeadm versions can still read the `kubeadm.k8s.io/v1beta3` join config that KKP 2.31
# writes into every user cluster (addons/kubeadm-configmap)? The worker joins with the kubeadm
# from the kind node, so the node image has to be one whose kubeadm can read it.
#
# Downloads each kubeadm from dl.k8s.io, verifies its published SHA-256, asks it to validate a
# v1beta3 ClusterConfiguration, and names the highest version that works. Needs only curl and
# sha256sum, no cluster and no root. Always runs under bash, whatever shell you start it from:
#   bash scripts/probe-kubeadm.sh                      # v1.34.11 v1.35.8 v1.36.4
#   bash scripts/probe-kubeadm.sh v1.36.4 v1.37.0
set -uo pipefail

versions=("$@")
[ "${#versions[@]}" -gt 0 ] || versions=(v1.34.11 v1.35.8 v1.36.4)
for v in "${versions[@]}"; do
  [[ "$v" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Error: invalid version '${v}' (expected like v1.36.4)." >&2; exit 1; }
done

case "$(uname -m)" in
  x86_64 | amd64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) echo "Error: unsupported architecture $(uname -m)." >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
printf 'apiVersion: kubeadm.k8s.io/v1beta3\nkind: ClusterConfiguration\nkubernetesVersion: v1.34.0\n' >"${tmp}/b3.yaml"

best=""
for v in "${versions[@]}"; do
  base="https://dl.k8s.io/release/${v}/bin/linux/${arch}"
  if ! curl -fsSL -o "${tmp}/kubeadm-${v}" "${base}/kubeadm"; then
    echo "${v}: skipped (download failed)"
    continue
  fi
  want="$(curl -fsSL "${base}/kubeadm.sha256" 2>/dev/null)"
  got="$(sha256sum "${tmp}/kubeadm-${v}" | awk '{print $1}')"
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    echo "${v}: skipped (checksum mismatch or missing; not executing it)"
    continue
  fi
  chmod +x "${tmp}/kubeadm-${v}"
  out="$("${tmp}/kubeadm-${v}" config validate --config "${tmp}/b3.yaml" 2>&1)"
  rc=$?
  if grep -q 'is registered for version' <<<"$out"; then
    echo "${v}: CANNOT read v1beta3"
  elif [ "$rc" -eq 0 ]; then
    echo "${v}: reads v1beta3 OK"
    best="$(printf '%s\n%s\n' "$best" "$v" | sed '/^$/d' | sort -V | tail -n1)"
  else
    echo "${v}: unclear (exit ${rc}): $(tail -n1 <<<"$out")"
  fi
done

echo
if [ -n "$best" ]; then
  echo "highest version that can read v1beta3: ${best}"
  echo "  config.env: KIND_NODE_IMAGE=kindest/node:${best}"
else
  echo "none of the tested versions could be confirmed to read v1beta3."
fi
