#! /bin/bash
# shellcheck disable=SC2034
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/platform.sh"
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

# --- EE, release tags: the OFFICIAL EE release tarball (installer + charts, with the operator image already
# switched to kubermatic-ee by the release), as the earlier setup did; nothing is patched by us
ptmp="$(mktemp -d)"; pstubs="$ptmp/stubs"; mkdir -p "$pstubs" "$ptmp/cache" "$ptmp/rel/charts/kubermatic-operator"
printf '#!/bin/sh\necho "Kubermatic Enterprise Edition Installer"\n' >"$ptmp/rel/kubermatic-installer"; chmod +x "$ptmp/rel/kubermatic-installer"
printf 'kubermaticOperator:\n  image:\n    repository: "quay.io/kubermatic/kubermatic-ee"\n    tag: "v2.31.4"\n' >"$ptmp/rel/charts/kubermatic-operator/values.yaml"
tar -C "$ptmp/rel" -czf "$ptmp/ee-good.tgz" kubermatic-installer charts
# a tarball whose operator chart still names the CE image (not an EE release)
mkdir -p "$ptmp/rel2/charts/kubermatic-operator"; cp "$ptmp/rel/kubermatic-installer" "$ptmp/rel2/"
printf 'kubermaticOperator:\n  image:\n    repository: "quay.io/kubermatic/kubermatic"\n' >"$ptmp/rel2/charts/kubermatic-operator/values.yaml"
tar -C "$ptmp/rel2" -czf "$ptmp/ee-bad.tgz" kubermatic-installer charts
cat >"$pstubs/curl" <<EOT
#!/bin/bash
echo "\$*" >> "$ptmp/curl.calls"
out=""; while [ \$# -gt 0 ]; do case "\$1" in -o) out="\$2"; shift ;; esac; shift; done
n=\$(cat "$ptmp/curl.n" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n >"$ptmp/curl.n"
if [ "\$n" -le "\${CURL_FAILS:-0}" ]; then echo "curl: (35) OpenSSL SSL_connect: Connection reset by peer" >&2; exit 35; fi
[ -z "\${CURL_ALWAYS_FAIL:-}" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
cp "\${EE_TARBALL:-$ptmp/ee-good.tgz}" "\$out"
EOT
cat >"$pstubs/podman" <<EOT
#!/bin/bash
echo "\$*" >> "$ptmp/podman.calls"
case "\$1" in
  cp) dest="\${@: -1}"; case "\$2" in
        *kubermatic-installer) printf '#!/bin/sh\n' >"\$dest" ;;
        *) mkdir -p "\$dest/kubermatic-operator"; printf 'kubermaticOperator:\n  image:\n    repository: "quay.io/kubermatic/kubermatic"\n' >"\$dest/kubermatic-operator/values.yaml" ;; esac ;;
esac
exit 0
EOT
chmod +x "$pstubs/curl" "$pstubs/podman"
export INSTALL_RETRY_SLEEP=0
authf="$ptmp/imagepullsecret.json"; echo '{"auths":{}}' >"$authf"

d="$(PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ee "$authf" 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4-ee-rel" "$d" "EE tag: its own cache dir (new name: older -ee dirs were built from the image and must not be reused)"
assert_contains "$(cat "$ptmp/curl.calls")" "github.com/kubermatic/kubermatic/releases/download/v2.31.4/kubermatic-ee-v2.31.4-linux-" "the official EE release tarball is downloaded"
assert_eq "yes" "$([ -x "$d/kubermatic-installer" ] && echo yes || echo no)" "installer extracted and executable"
assert_contains "$(cat "$d/charts/kubermatic-operator/values.yaml")" "kubermatic-ee" "the chart is the release's own (operator image already EE)"
assert_eq "no" "$([ -f "$ptmp/podman.calls" ] && echo yes || echo no)" "no container image involved for a tag (podman was never called)"
assert_eq "0" "$(grep -c -- '--authfile\|TOPSECRET' "$ptmp/curl.calls")" "the tarball download carries no credentials"
assert_eq "0" "$(find "$ptmp/cache" -name '*.tmp' | wc -l)" "no temp dir left behind"

rm -rf "$ptmp/cache"; mkdir -p "$ptmp/cache"; rm -f "$ptmp/curl.n" "$ptmp/curl.calls"
d="$(CURL_FAILS=2 PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ee "$authf" 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4-ee-rel" "$d" "a flaky GitHub download is retried (connection reset twice, then fine)"
assert_eq "3" "$(wc -l <"$ptmp/curl.calls" | tr -d ' ')" "three download attempts"

rm -rf "$ptmp/cache"; mkdir -p "$ptmp/cache"; rm -f "$ptmp/curl.n"
if CURL_ALWAYS_FAIL=1 PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ee "$authf" >/dev/null 2>&1; then echo "  FAIL: a 404 download succeeded"; FAILED=1; else echo "  ok: a failed download fails (and does not fall back to CE)"; fi
assert_eq "0" "$(find "$ptmp/cache" -mindepth 1 | wc -l)" "and leaves nothing behind"

rm -rf "$ptmp/cache"; mkdir -p "$ptmp/cache"; rm -f "$ptmp/curl.n"
out="$(EE_TARBALL="$ptmp/ee-bad.tgz" PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ee "$authf" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a tarball whose operator chart is not EE is refused"
assert_contains "$out" "not an EE release" "saying why"
assert_eq "0" "$(find "$ptmp/cache" -mindepth 1 | wc -l)" "and is not kept in the cache"

# --- EE, commit shas: no release tarball exists, so the image (with the pull secret as --authfile) is used and
# the chart gets the same one-line operator-image switch the release script applies
sha=0123456789abcdef0123456789abcdef01234567
rm -rf "$ptmp/cache"; mkdir -p "$ptmp/cache"; rm -f "$ptmp/podman.calls"
d="$(PATH="$pstubs:$PATH" fetch_kkp "$sha" "$ptmp/cache" ee "$authf" 2>/dev/null)"
assert_eq "$ptmp/cache/${sha}-ee-img" "$d" "EE sha: its own cache dir"
assert_contains "$(grep '^create' "$ptmp/podman.calls")" "--authfile $authf" "the pull secret file is passed as --authfile (not its content)"
assert_contains "$(grep '^create' "$ptmp/podman.calls")" "kubermatic-ee:${sha}" "the EE image is fetched"
assert_contains "$(cat "$d/charts/kubermatic-operator/values.yaml")" 'repository: "quay.io/kubermatic/kubermatic-ee"' "the operator image is switched to EE, as the release script does"
assert_eq "1" "$(grep -c 'repository:' "$d/charts/kubermatic-operator/values.yaml")" "only that line is touched"
assert_fail "EE sha without an authfile is refused" env PATH="$pstubs:$PATH" bash -c "source lib/common.sh; source lib/fetch.sh; fetch_kkp $sha $ptmp/cache2 ee ''"

# --- CE is unchanged
rm -f "$ptmp/podman.calls"
d="$(PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" ce 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4" "$d" "CE keeps the original cache directory"
assert_eq "0" "$(grep -c -- '--authfile' "$ptmp/podman.calls")" "CE fetch passes no credentials"
assert_contains "$(grep '^create' "$ptmp/podman.calls")" "quay.io/kubermatic/kubermatic:v2.31.4" "the public image"
rm -f "$ptmp/podman.calls"
d="$(PATH="$pstubs:$PATH" fetch_kkp v2.31.4 "$ptmp/cache" 2>/dev/null)"
assert_eq "$ptmp/cache/v2.31.4" "$d" "edition defaults to ce (existing callers unchanged)"
assert_fail "unknown edition is refused" env PATH="$pstubs:$PATH" bash -c "source lib/common.sh; source lib/fetch.sh; fetch_kkp v2.31.4 $ptmp/cache2 gold ''"
unset INSTALL_RETRY_SLEEP
rm -rf "$ptmp"

# dangling symlinks (the charts' test/*.sh point at the repo's hack/) break helm's dependency step
d="$(mktemp -d)"; mkdir -p "$d/c/test"
ln -s ../../../hack/test.sh "$d/c/test/test.sh"; echo ok >"$d/c/real.txt"; ln -s real.txt "$d/c/good-link"
prune_dangling_symlinks "$d/c"
assert_eq "0" "$(find "$d/c" -xtype l | wc -l)" "dangling symlinks removed"
assert_eq "ok" "$(cat "$d/c/good-link")" "valid symlinks kept"
rm -rf "$d"
finish
