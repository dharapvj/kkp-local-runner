#! /bin/bash
source "$(dirname "$0")/lib.sh"

root="$(cd "$(dirname "$0")/.." && pwd)"
cli="${root}/kkp-local.sh"
export KKP_SKIP_SUDO=1

# kind/podman stubs record any invocation and fail loudly
stubs="$(mktemp -d)"
for b in kind podman; do
  printf '#!/bin/sh\necho called >> "%s/%s.called"\nexit 1\n' "$stubs" "$b" >"$stubs/$b"
  chmod +x "$stubs/$b"
done

run() { PATH="$stubs:$PATH" "$cli" "$@" 2>&1; }

out="$(run)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "no args exits non-zero"
assert_contains "$out" "Usage" "no args prints usage"

out="$(unset VERSION; KKP_CONFIG_FILE=/nonexistent run up)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "up without VERSION exits non-zero"
assert_contains "$out" "VERSION" "up without VERSION mentions VERSION"

out="$(VERSION=main KKP_CONFIG_FILE=/nonexistent run up)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "up with branch VERSION exits non-zero"
assert_contains "$out" "VERSION" "bad VERSION mentions VERSION"

out="$(VERSION=v2.31.4 KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent/secrets.env run up)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "up without secrets exits non-zero"
assert_contains "$out" "secrets" "up without secrets mentions secrets"
assert_eq "0" "$(find "$stubs" -name "*.called" | wc -l)" "kind/podman never invoked before checks pass"

# usercluster subcommand validation
for args in "usercluster" "usercluster bogus x" "usercluster create" "usercluster tunnels x" "usercluster tunnels x bogus"; do
  # shellcheck disable=SC2086
  out="$(run $args)"; rc=$?
  assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "'${args}' exits non-zero"
  assert_contains "$out" "Usage" "'${args}' prints usage"
done

# create/delete need a cluster: without a kubeconfig they say so, naming `up`
for args in "usercluster create demo" "usercluster delete demo" "usercluster join demo" "usercluster kubeconfig demo" "usercluster tunnels demo status" "usercluster versions"; do
  # shellcheck disable=SC2086
  out="$(KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig run $args)"; rc=$?
  assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "'${args}' without a cluster exits non-zero"
  assert_contains "$out" "up" "'${args}' without a cluster points at up"
done
out="$(KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig run usercluster versions)"
assert_contains "$out" "no cluster found" "usercluster versions needs a cluster (and is a real subcommand)"

out="$(KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig run usercluster kubeconfig demo)"
assert_contains "$out" "no cluster found" "usercluster kubeconfig is a real subcommand (needs a cluster)"

# colour: the wrapper colours a terminal-bound run, keeps the exit status, and NO_COLOR turns it off
out="$(KKP_COLOR=always KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig bash "$cli" usercluster versions 2>&1)"; rc=$?
assert_contains "$out" $'\033[1;31m' "an Error: line is red when colour is on"
assert_eq "1" "$rc" "the exit status passes through the colour filter"
out="$(NO_COLOR=1 KKP_COLOR=always KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig bash "$cli" usercluster versions 2>&1)"
assert_eq "0" "$(grep -c $'\033' <<<"$out")" "NO_COLOR: plain output"
out="$(KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig bash "$cli" usercluster versions 2>&1)"
assert_eq "0" "$(grep -c $'\033' <<<"$out")" "not a terminal and not forced: plain output (logs and pipes stay clean)"

out="$(KKP_REMOTE_HOST=user@1.2.3.4 KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig run usercluster versions)"
assert_contains "$out" "run './kkp-local.sh remote user@1.2.3.4 up' first" "'no cluster' hint is the remote command on a remote run"
out="$(unset KKP_REMOTE_HOST; KKP_KUBECONFIG_FILE=/nonexistent/kubeconfig run usercluster versions)"
assert_contains "$out" "run './kkp-local.sh up' first" "and the plain one locally"

# create needs the secrets (owner email): refuses before touching the cluster
touch "$stubs/fake-kubeconfig"
out="$(KKP_KUBECONFIG_FILE="$stubs/fake-kubeconfig" KKP_SECRETS_FILE=/nonexistent/secrets.env run usercluster create demo)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "create without secrets exits non-zero"
assert_contains "$out" "secrets" "create without secrets names the secrets file"
assert_eq "0" "$(find "$stubs" -name '*.called' | wc -l)" "no kind/podman call on the way"

# I1: environment wins over config.env
cfg="$(mktemp)"; printf 'VERSION=bogus\nRECREATE_CLUSTER=true\n' >"$cfg"
out="$(VERSION=v2.31.4 KKP_CONFIG_FILE="$cfg" KKP_SECRETS_FILE=/nonexistent/secrets.env run up)"
assert_contains "$out" "secrets" "env VERSION overrides config.env VERSION"
rm -f "$cfg"

# I1 (phase 2): environment wins for the new switches too
base_secrets="$(mktemp)"
printf "DASHBOARD_LOGIN_EMAIL=a@b.c\nDEX_STATIC_PASSWORD_HASH=x\nDEX_KUBERMATIC_CLIENT_SECRET=x\nDEX_ISSUER_CLIENT_SECRET=x\nISSUER_COOKIE_KEY=x\nSERVICE_ACCOUNT_KEY=x\n" >"$base_secrets"
cfg="$(mktemp)"; printf 'SEED_MLA=true\nUSERCLUSTER=fromconfig\n' >"$cfg"
out="$(VERSION=v2.31.4 KKP_CONFIG_FILE="$cfg" KKP_SECRETS_FILE="$base_secrets" run up)"
assert_contains "$out" "DEX_IAP_GRAFANA_SECRET" "control: SEED_MLA=true from config.env demands the IAP secrets"
out="$(VERSION=v2.31.4 SEED_MLA=false KKP_CONFIG_FILE="$cfg" KKP_SECRETS_FILE="$base_secrets" run up)"
assert_eq "0" "$(grep -c DEX_IAP_GRAFANA_SECRET <<<"$out")" "SEED_MLA=false in the environment overrides config.env"
out="$(VERSION=v2.31.4 SEED_MLA=false USERCLUSTER="" KKP_CONFIG_FILE="$cfg" KKP_SECRETS_FILE="$base_secrets" run up)"
assert_eq "0" "$(grep -c fromconfig <<<"$out")" "empty USERCLUSTER in the environment overrides config.env"
rm -f "$cfg" "$base_secrets"

rm -f "$stubs"/*.called
# I3: cluster names are validated before anything happens
for bad in "Demo" "my_cluster" "../x" "a b" "-lead" "trail-" "$(printf 'a%.0s' $(seq 1 40))"; do
  out="$(KKP_KUBECONFIG_FILE="$stubs/fake-kubeconfig" run usercluster create "$bad")"; rc=$?
  assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "name '${bad:0:12}' rejected"
  assert_contains "$out" "invalid" "name '${bad:0:12}' says invalid"
done
out="$(VERSION=v2.31.4 USERCLUSTER=Bad_Name KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "USERCLUSTER" "bad USERCLUSTER in config is rejected in preflight"
assert_eq "0" "$(find "$stubs" -name '*.called' | wc -l)" "no kind/podman call for bad names"

# KIND_CPUS / names validated up front
out="$(VERSION=v2.31.4 KIND_CPUS=abc KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "KIND_CPUS" "invalid KIND_CPUS rejected in preflight"

# prereqs subcommand: validated, and `check` never asks for sudo
for args in "prereqs" "prereqs bogus" "prereqs check extra" "prereqs install --nope"; do
  # shellcheck disable=SC2086
  out="$(run $args)"; rc=$?
  assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "'${args}' exits non-zero"
  assert_contains "$out" "Usage" "'${args}' prints usage"
done
printf '#!/bin/sh\necho called >> "%s/sudo.called"\nexit 0\n' "$stubs" >"$stubs/sudo"; chmod +x "$stubs/sudo"
(unset KKP_SKIP_SUDO; PATH="$stubs:$PATH" bash "$cli" prereqs check >/dev/null 2>&1)
assert_eq "no" "$([ -f "$stubs/sudo.called" ] && echo yes || echo no)" "prereqs check does not use sudo"
(unset KKP_SKIP_SUDO; PATH="$stubs:$PATH" bash "$cli" prereqs install --yes >/dev/null 2>&1)
assert_eq "yes" "$([ -f "$stubs/sudo.called" ] && echo yes || echo no)" "prereqs install does use sudo"
rm -f "$stubs/sudo.called" "$stubs/sudo"
# the remote host must reach the root re-exec even if sudo filters the environment: passed through `env` like PATH
printf '#!/bin/sh\necho "$@" > "%s/sudo.args"\nexit 0\n' "$stubs" >"$stubs/sudo"; chmod +x "$stubs/sudo"
(unset KKP_SKIP_SUDO; KKP_REMOTE_HOST=user@1.2.3.4 PATH="$stubs:$PATH" bash "$cli" up >/dev/null 2>&1)
assert_contains "$(cat "$stubs/sudo.args")" "KKP_REMOTE_HOST=user@1.2.3.4" "the sudo re-exec carries KKP_REMOTE_HOST explicitly"
(unset KKP_SKIP_SUDO KKP_REMOTE_HOST; PATH="$stubs:$PATH" bash "$cli" up >/dev/null 2>&1)
assert_eq "0" "$(grep -c KKP_REMOTE_HOST "$stubs/sudo.args")" "and nothing when the run is local"
rm -f "$stubs/sudo.args" "$stubs/sudo"

# remote subcommand: validated, and it never needs local sudo
for args in "remote" "remote kkp-box" "remote bad;host status"; do
  # shellcheck disable=SC2086
  out="$(run $args)"; rc=$?
  assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "'${args}' exits non-zero"
done
out="$(run remote 'a b' status)"
assert_contains "$out" "invalid" "invalid remote host rejected by the CLI"
for b in ssh rsync scp; do printf '#!/bin/sh\necho called >> "%s/remote.called"\nexit 0\n' "$stubs" >"$stubs/$b"; chmod +x "$stubs/$b"; done
printf '#!/bin/sh\necho called >> "%s/sudo2.called"\nexit 0\n' "$stubs" >"$stubs/sudo"; chmod +x "$stubs/sudo"
(unset KKP_SKIP_SUDO; PATH="$stubs:$PATH" bash "$cli" remote kkp-box status >/dev/null 2>&1)
assert_eq "yes" "$([ -f "$stubs/remote.called" ] && echo yes || echo no)" "remote reaches ssh/rsync/scp"
assert_eq "no" "$([ -f "$stubs/sudo2.called" ] && echo yes || echo no)" "remote does not use local sudo"
rm -f "$stubs"/{ssh,rsync,scp,sudo} "$stubs/remote.called" "$stubs/sudo2.called"

# host ports: validated, and non-default ports need the public DOMAIN (the URLs carry no port)
out="$(VERSION=v2.31.4 HOST_HTTPS_PORT=99999 KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "HOST_HTTPS_PORT" "invalid port rejected"
out="$(VERSION=v2.31.4 HOST_HTTPS_PORT=8443 HOST_HTTP_PORT=8443 DOMAIN=kkp.example.com KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "different" "same port for HTTP and HTTPS rejected"
out="$(VERSION=v2.31.4 HOST_HTTPS_PORT=18443 KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "DOMAIN" "non-default ports without DOMAIN are refused (nip.io URLs would have no port)"
out="$(VERSION=v2.31.4 HOST_HTTPS_PORT=18443 DOMAIN=kkp.example.com KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_eq "0" "$(grep -c 'DOMAIN' <<<"$out")" "with DOMAIN set the port setup passes preflight_config (it then stops at the secrets)"
assert_contains "$out" "secrets" "and reaches the secrets check"

rm -f "$stubs"/*.called
# EDITION: validated, and EE needs a private, valid pull secret BEFORE anything is touched
out="$(VERSION=v2.31.4 EDITION=enterprise KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "EDITION" "unknown edition rejected"
out="$(VERSION=v2.31.4 EDITION=ee KKP_PULL_SECRET_FILE=/nonexistent/imagepullsecret.json KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "EDITION=ee without the pull secret fails"
assert_contains "$out" "imagepullsecret.json" "naming the file"
assert_eq "0" "$(find "$stubs" -name '*.called' | wc -l)" "before any kind/podman call"
ps="$(mktemp)"; echo '{"auths":{"quay.io/kubermatic":{"auth":"eDp5"}}}' >"$ps"; chmod 644 "$ps"
out="$(VERSION=v2.31.4 EDITION=ee KKP_PULL_SECRET_FILE="$ps" KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "chmod 600" "a world-readable pull secret is refused with the fix"
chmod 600 "$ps"
out="$(VERSION=v2.31.4 EDITION=ee KKP_PULL_SECRET_FILE="$ps" KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE=/nonexistent run up)"
assert_contains "$out" "secrets" "a valid pull secret passes and the run reaches the secrets check"
# a pull secret with a quay.io entry but no usable user:token must stop the run (not run with an anonymous mirror)
printf '{"auths":{"quay.io/kubermatic":{"auth":"%s"}}}' "$(printf 'nocolon' | base64 -w0)" >"$ps"; chmod 600 "$ps"
rm -f "$stubs"/*.called
# (a COMPLETE secrets file, so that without the check the run would go on to touch podman/kind)
good_secrets="$(mktemp)"
printf "DASHBOARD_LOGIN_EMAIL=a@b.c\nDEX_STATIC_PASSWORD_HASH=x\nDEX_KUBERMATIC_CLIENT_SECRET=x\nDEX_ISSUER_CLIENT_SECRET=x\nISSUER_COOKIE_KEY=x\nSERVICE_ACCOUNT_KEY=x\n" >"$good_secrets"
out="$(VERSION=v2.31.4 EDITION=ee DOMAIN=kkp.example.com KKP_PULL_SECRET_FILE="$ps" KKP_CONFIG_FILE=/nonexistent KKP_SECRETS_FILE="$good_secrets" run up)"; rc=$?
rm -f "$good_secrets"
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "unusable credentials stop the run"
assert_contains "$out" "credentials" "saying so"
assert_eq "0" "$(find "$stubs" -name '*.called' | wc -l)" "before any kind/podman call"
rm -f "$ps"

# I4: sudo re-exec keeps PATH, uses root HOME and an absolute script path
printf '#!/bin/sh\necho "$@" > "%s/sudo.args"\nexit 0\n' "$stubs" >"$stubs/sudo"
chmod +x "$stubs/sudo"
(unset KKP_SKIP_SUDO; PATH="$stubs:$PATH" bash "$cli" up >/dev/null 2>&1)
if [ "$(id -u)" -ne 0 ]; then
  args="$(cat "$stubs/sudo.args" 2>/dev/null)"
  assert_contains "$args" "PATH=" "sudo re-exec passes PATH"
  assert_contains "$args" "HOME=/root" "sudo re-exec uses root HOME"
  assert_contains "$args" "${root}/kkp-local.sh" "sudo re-exec uses absolute script path"
fi

# the colour filter runs inside the root re-exec, never around sudo (it would hold back sudo's password prompt):
# the first thing sudo sees is the re-exec itself, not a pipe
printf '#!/bin/sh\necho "$@" >> "%s/sudo.log"\nexit 0\n' "$stubs" >"$stubs/sudo"; chmod +x "$stubs/sudo"; rm -f "$stubs/sudo.log"
env -u KKP_SKIP_SUDO KKP_COLOR=always PATH="$stubs:$PATH" bash "$root/kkp-local.sh" status >/dev/null 2>&1 || true
assert_contains "$(head -n1 "$stubs/sudo.log" 2>/dev/null)" "${root}/kkp-local.sh" "sudo is started directly by the unfiltered script"
assert_eq "0" "$(grep -c -e '^-v' "$stubs/sudo.log")" "no separate sudo -v needed"
assert_eq "0" "$(grep -c KKP_COLORIZED "$stubs/sudo.log")" "the colour marker is not passed through sudo"

# `remote` output is not piped through the local colour filter (the remote sudo prompt would be held back)
printf '#!/bin/sh\necho x >> "%s/awk.called"\ncat >/dev/null\n' "$stubs" >"$stubs/awk"; chmod +x "$stubs/awk"; rm -f "$stubs/awk.called"
KKP_COLOR=always PATH="$stubs:$PATH" bash "$root/kkp-local.sh" remote 'bad host' up >/dev/null 2>&1 || true
assert_eq "no" "$([ -f "$stubs/awk.called" ] && echo yes || echo no)" "remote: no local colour filter"
KKP_SKIP_SUDO=1 KKP_COLOR=always PATH="$stubs:$PATH" bash "$root/kkp-local.sh" status >/dev/null 2>&1 || true
assert_eq "yes" "$([ -f "$stubs/awk.called" ] && echo yes || echo no)" "other commands: colour filter still used"
rm -f "$stubs/awk"

# --sudo-preauth only authenticates when the command would re-exec as root, and never runs the command
rm -f "$stubs/sudo.log"
env -u KKP_SKIP_SUDO PATH="$stubs:$PATH" bash "$root/kkp-local.sh" --sudo-preauth up >/dev/null 2>&1; rc=$?
assert_eq "0 -v" "${rc} $(head -n1 "$stubs/sudo.log")" "--sudo-preauth up: sudo -v only"
rm -f "$stubs/sudo.log"
env -u KKP_SKIP_SUDO PATH="$stubs:$PATH" bash "$root/kkp-local.sh" --sudo-preauth remote h up >/dev/null 2>&1
env -u KKP_SKIP_SUDO PATH="$stubs:$PATH" bash "$root/kkp-local.sh" --sudo-preauth prereqs check >/dev/null 2>&1
assert_eq "no" "$([ -f "$stubs/sudo.log" ] && echo yes || echo no)" "--sudo-preauth: nothing for remote / prereqs check"

rm -rf "$stubs"
finish
