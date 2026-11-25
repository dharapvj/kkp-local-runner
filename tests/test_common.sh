#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"

stubs="$(mktemp -d)"
printf '#!/bin/sh\necho "$@" >> "%s/chown.args"\n' "$stubs" >"$stubs/chown"
chmod +x "$stubs/chown"
touch "$stubs/exists"

PATH="$stubs:$PATH" hand_back_ownership "$(id -un)" "$stubs/exists" "$stubs/missing"
args="$(cat "$stubs/chown.args")"
assert_contains "$args" "$(id -un):$(id -gn)" "chown user and group"
assert_contains "$args" "$stubs/exists" "existing path chowned"
assert_eq "0" "$(grep -c missing <<<"$args")" "missing path skipped"
PATH="$stubs:$PATH" hand_back_ownership "" "$stubs/exists"
assert_eq "1" "$(wc -l <"$stubs/chown.args")" "empty user is a no-op"

# I2: a failing issuer job reports why (retry's message must not be swallowed)
source "$(dirname "$0")/../lib/install.sh"
printf '#!/bin/sh\nexit 1\n' >"$stubs/kubectl"; chmod +x "$stubs/kubectl"
out="$(PATH="$stubs:$PATH" RETRY_SLEEP=0 install_issuers_when_ready /kc /rendered 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "issuer job fails when cert-manager never appears"
assert_contains "$out" "failed after" "issuer failure is reported"

rm -rf "$stubs"
finish
