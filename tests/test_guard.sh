#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/guard.sh"

repo="$(mktemp -d)"
git -C "$repo" init -q
echo 'secrets/*' >"$repo/.gitignore"

assert_ok "ignored path passes" assert_gitignored "$repo" secrets/a.env
assert_fail "unignored path fails" assert_gitignored "$repo" rendered/b.yaml
assert_fail "one bad path among good fails" assert_gitignored "$repo" secrets/a.env rendered/b.yaml
assert_fail "missing binary reported" require_bins definitely-not-a-binary-xyz
assert_ok "retry succeeds on first try" retry 1 true
assert_fail "retry gives up" retry 1 false

rm -rf "$repo"
finish
