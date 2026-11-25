#! /bin/bash
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/fetch.sh"

assert_eq "tag" "$(classify_version v2.31.0)" "tag"
assert_eq "tag" "$(classify_version v2.31.0-rc.1)" "prerelease tag"
assert_eq "sha" "$(classify_version 8db6617fa24126322661a54187a3902abdd9415b)" "full sha"
assert_eq "sha" "$(classify_version 8db6617)" "short sha classified"
assert_fail "branch name rejected" classify_version main
assert_fail "tag without v rejected" classify_version 2.31.0
assert_fail "empty rejected" classify_version ""

cache="$(mktemp -d)"
assert_fail "bogus version fails" fetch_kkp bogus-version "$cache"
assert_eq "" "$(ls -A "$cache")" "failed fetch leaves cache empty"
assert_fail "nonexistent sha fails" fetch_kkp 0000000000000000000000000000000000000000 "$cache"
assert_eq "" "$(ls -A "$cache")" "failed image fetch leaves cache empty"
rm -rf "$cache"
finish
