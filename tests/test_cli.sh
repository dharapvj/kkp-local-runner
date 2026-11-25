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

rm -rf "$stubs"
finish
