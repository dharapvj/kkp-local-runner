#! /bin/bash
# shellcheck disable=SC2034,SC2016,SC2088
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/remote.sh"

tmp="$(mktemp -d)"
stubs="$tmp/stubs"; mkdir -p "$stubs"
for b in ssh rsync scp; do
  printf '#!/bin/sh\nprintf "%%s" "%s"  >> "%s/calls"\nfor a in "$@"; do printf "|%%s" "$a" >> "%s/calls"; done\necho >> "%s/calls"\n' "$b" "$tmp" "$tmp" "$tmp" >"$stubs/$b"
  chmod +x "$stubs/$b"
done
export PATH="$stubs:$PATH"
calls() { cat "$tmp/calls" 2>/dev/null; }
reset() { rm -f "$tmp/calls"; }

# a fake repo with secrets whose VALUES must never appear in any argv
export ROOT="$tmp/repo"; mkdir -p "$ROOT/secrets" "$ROOT/custom"
echo "DEX_STATIC_PASSWORD_HASH='TOPSECRETVALUE'" >"$ROOT/secrets/secrets.env"; chmod 600 "$ROOT/secrets/secrets.env"
echo "VERSION=v2.31.4" >"$ROOT/config.env"
echo "x: 1" >"$ROOT/custom/10-a.yaml"
export REMOTE_DIR="~/kkp-local-runner"

# --- validation
assert_ok "plain host" valid_remote_host kkp-box
assert_ok "user@host.domain" valid_remote_host user@box-1.example.com
for h in "a b" '$(touch x)' ';ls' '-oProxyCommand=x' '' 'a|b' 'a&b'; do
  assert_fail "host '${h}' rejected" valid_remote_host "$h"
done
assert_ok "dir ~/x" valid_remote_dir '~/kkp-local-runner'
for d in '../x' 'a b' '-x' '$(x)' 'a;b' ''; do
  assert_fail "dir '${d}' rejected" valid_remote_dir "$d"
done
assert_ok "long: up" remote_is_long up
assert_ok "long: prereqs install" remote_is_long prereqs install
assert_ok "long: usercluster create" remote_is_long usercluster create demo
assert_fail "short: status" remote_is_long status
assert_fail "short: prereqs check" remote_is_long prereqs check

# --- hostile input never reaches ssh/rsync/scp
reset
for h in "a b" '$(touch x)' ';ls' '-oProxyCommand=x'; do
  remote_run "$h" status >/dev/null 2>&1
done
REMOTE_DIR='../x' remote_run kkp-box status >/dev/null 2>&1
REMOTE_SSH_OPTS='-oProxyCommand=evil;x' remote_run kkp-box status >/dev/null 2>&1
remote_run kkp-box 'up;rm' >/dev/null 2>&1
assert_eq "" "$(calls)" "no ssh/rsync/scp ran for hostile host, dir, ssh opts or command"

# --- sync: excludes, secrets by scp only, mode 600, nothing secret in argv
reset
remote_run kkp-box status >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "status over remote succeeds"
c="$(calls)"
for ex in .git .cache .rendered '*kubeconfig*' secrets/ config.env custom/ remote/; do
  assert_contains "$c" "--exclude=${ex}" "rsync excludes ${ex}"
done
assert_contains "$c" "scp|" "scp is used"
assert_contains "$c" "secrets/secrets.env" "secrets.env copied by scp"
assert_contains "$c" "config.env" "config.env copied by scp"
assert_contains "$c" "chmod 600" "files are chmod 600 on the host"
assert_eq "0" "$(grep -c TOPSECRETVALUE <<<"$c")" "secret VALUES never appear in any argv"
assert_eq "0" "$(grep '^rsync' <<<"$c" | grep -c 'secrets.env')" "rsync itself never carries secrets.env"
assert_contains "$c" "kkp-box:" "target host used"

# --- long vs short commands
reset; remote_run kkp-box up >/dev/null 2>&1
c="$(calls)"
assert_contains "$c" "tmux new-session -A -s kkp" "up runs inside tmux"
assert_contains "$c" "./kkp-local.sh up" "up command passed through"
assert_contains "$c" "|-t|" "ssh -t for the sudo prompt"
reset; remote_run kkp-box status >/dev/null 2>&1
assert_eq "0" "$(calls | grep -c tmux)" "status does not use tmux"
assert_contains "$(calls)" "./kkp-local.sh status" "status passed through"
reset; remote_run kkp-box prereqs check >/dev/null 2>&1
assert_eq "0" "$(calls | grep -c tmux)" "prereqs check is a short command"
reset; remote_run kkp-box prereqs install >/dev/null 2>&1
assert_contains "$(calls)" "tmux new-session" "prereqs install runs in tmux"

# --- attach, kubectl, fetch
reset; remote_run kkp-box attach >/dev/null 2>&1
assert_contains "$(calls)" "tmux attach -t kkp" "attach"
assert_eq "0" "$(calls | grep -c rsync)" "attach does not sync"
reset; remote_run kkp-box kubectl get pods -A >/dev/null 2>&1
assert_contains "$(calls)" "kubectl --kubeconfig ./kkp-local-kubeconfig get pods -A" "kubectl runs on the host with its seed kubeconfig"
reset; remote_run kkp-box fetch >/dev/null 2>&1
assert_contains "$(calls)" "-admin.kubeconfig" "fetch copies admin kubeconfigs"
assert_eq "700" "$(stat -c %a "$ROOT/remote/kkp-box")" "fetched dir is mode 700"

rm -rf "$tmp"
finish
