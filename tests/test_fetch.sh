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

# --- EE: the private image is fetched with the pull secret as podman's --authfile, into its own cache dir
ptmp="$(mktemp -d)"; pstubs="$ptmp/stubs"; mkdir -p "$pstubs" "$ptmp/cache"
cat >"$pstubs/podman" <<EOT
#!/bin/bash
echo "\$*" >> "$ptmp/podman.calls"
case "\$1" in
  cp) dest="\${@: -1}"; case "\$2" in *kubermatic-installer) printf '#!/bin/sh\n' >"\$dest" ;; *) mkdir -p "\$dest" ;; esac ;;
esac
exit 0
EOT
chmod +x "$pstubs/podman"
authf="$ptmp/imagepullsecret.json"; echo '{"auths":{}}' >"$authf"
d="$(PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ee "$authf" 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4-ee" "$d" "EE is cached in its own directory (a CE copy of the same tag is a different thing)"
assert_contains "$(cat "$ptmp/podman.calls")" "create --name" "container created"
assert_contains "$(grep '^create' "$ptmp/podman.calls")" "--authfile $authf" "the pull secret file is passed as --authfile (not its content)"
assert_contains "$(grep '^create' "$ptmp/podman.calls")" "kubermatic-ee:v2.31.4" "the EE image is fetched"
assert_eq "0" "$(grep -c 'kubermatic:v2.31.4' "$ptmp/podman.calls")" "not the CE image"
rm -f "$ptmp/podman.calls"
d="$(PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ce 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4" "$d" "CE keeps the original cache directory"
assert_eq "0" "$(grep -c -- '--authfile' "$ptmp/podman.calls")" "CE fetch passes no credentials"
assert_contains "$(grep '^create' "$ptmp/podman.calls")" "quay.io/kubermatic/kubermatic:v2.31.4" "the public image"
rm -f "$ptmp/podman.calls"
d="$(PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4" "$d" "edition defaults to ce (existing callers unchanged)"
assert_fail "EE without an authfile is refused" env PATH="$pstubs:$PATH" bash -c "source lib/common.sh; source lib/fetch.sh; fetch_kkp v2.31.4 $ptmp/cache2 ee ''"
assert_fail "unknown edition is refused" env PATH="$pstubs:$PATH" bash -c "source lib/common.sh; source lib/fetch.sh; fetch_kkp v2.31.4 $ptmp/cache2 gold ''"
rm -rf "$ptmp"

# dangling symlinks (the charts' test/*.sh point at the repo's hack/) break helm's dependency step
d="$(mktemp -d)"; mkdir -p "$d/c/test"
ln -s ../../../hack/test.sh "$d/c/test/test.sh"; echo ok >"$d/c/real.txt"; ln -s real.txt "$d/c/good-link"
prune_dangling_symlinks "$d/c"
assert_eq "0" "$(find "$d/c" -xtype l | wc -l)" "dangling symlinks removed"
assert_eq "ok" "$(cat "$d/c/good-link")" "valid symlinks kept"
rm -rf "$d"
finish
