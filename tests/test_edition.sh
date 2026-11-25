#! /bin/bash
# shellcheck disable=SC2034,SC2317
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/edition.sh"

tmp="$(mktemp -d)"
TOKEN="s3cr3tTOKEN-ZZZ"
auth="$(printf 'kubermatic+robot:%s' "$TOKEN" | base64 -w0)"
good="$tmp/imagepullsecret.json"
printf '{\n  "auths": {\n    "quay.io/kubermatic": {"auth": "%s", "email": ""}\n  }\n}\n' "$auth" >"$good"; chmod 600 "$good"

# --- valid_edition
assert_ok "ce" valid_edition ce
assert_ok "ee" valid_edition ee
for e in EE Ce enterprise "" "ee "; do assert_fail "edition '${e}' rejected" valid_edition "$e"; done

# --- pull_secret_check
assert_ok "good secret passes" pull_secret_check "$good"
out="$(pull_secret_check "$tmp/nodir/imagepullsecret.json" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "missing file fails"
assert_contains "$out" "imagepullsecret.json" "names the file to create"
chmod 644 "$good"
out="$(pull_secret_check "$good" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "group/world readable file refused"
assert_contains "$out" "chmod 600" "with the fix"
chmod 640 "$good"; assert_fail "mode 640 refused too" pull_secret_check "$good"
chmod 600 "$good"
printf '{ not json' >"$tmp/bad.json"; chmod 600 "$tmp/bad.json"
out="$(pull_secret_check "$tmp/bad.json" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "invalid JSON refused"
assert_contains "$out" "not valid JSON" "says why"
printf '{"auths": {"docker.io": {"auth": "eDp5"}}}' >"$tmp/noquay.json"; chmod 600 "$tmp/noquay.json"
out="$(pull_secret_check "$tmp/noquay.json" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "no quay.io entry refused"
assert_contains "$out" "quay.io" "says what is missing"
printf '{"auths": {}}' >"$tmp/empty.json"; chmod 600 "$tmp/empty.json"
assert_fail "empty auths refused" pull_secret_check "$tmp/empty.json"
printf '["x"]' >"$tmp/arr.json"; chmod 600 "$tmp/arr.json"
assert_fail "a JSON array is not a pull secret" pull_secret_check "$tmp/arr.json"
# no message may ever contain the token
all="$(for f in "$tmp/bad.json" "$tmp/noquay.json" "$tmp/empty.json" "$tmp/arr.json"; do pull_secret_check "$f" 2>&1; done)"
assert_eq "0" "$(grep -c "$TOKEN" <<<"$all")" "errors never print secret material"

# --- pull_secret_compact: one line, same content
c="$(pull_secret_compact "$good")"
assert_eq "1" "$(wc -l <<<"$c" | tr -d ' ')" "compact JSON is a single line"
assert_eq "$auth" "$(python3 -c 'import json,sys;print(json.loads(sys.argv[1])["auths"]["quay.io/kubermatic"]["auth"])' "$c")" "content unchanged"

# --- pull_secret_quay_credentials: user, password (from base64 auth or explicit fields)
mapfile -t cr < <(pull_secret_quay_credentials "$good")
assert_eq "kubermatic+robot" "${cr[0]}" "username decoded"
assert_eq "$TOKEN" "${cr[1]}" "token decoded"
printf '{"auths": {"quay.io": {"username": "u1", "password": "p:w1"}}}' >"$tmp/explicit.json"; chmod 600 "$tmp/explicit.json"
mapfile -t cr < <(pull_secret_quay_credentials "$tmp/explicit.json")
assert_eq "u1" "${cr[0]}" "explicit username"
assert_eq "p:w1" "${cr[1]}" "explicit password (colon kept)"
printf '{"auths": {"quay.io": {"auth": "%s"}, "quay.io/kubermatic": {"auth": "%s"}}}' "$(printf 'generic:g' | base64 -w0)" "$auth" >"$tmp/both.json"; chmod 600 "$tmp/both.json"
mapfile -t cr < <(pull_secret_quay_credentials "$tmp/both.json")
assert_eq "kubermatic+robot" "${cr[0]}" "the more specific quay.io/kubermatic entry wins"
printf '{"auths": {"quay.io/kubermatic": {"auth": "%s"}}}' "$(printf 'passwordless' | base64 -w0)" >"$tmp/nocolon.json"; chmod 600 "$tmp/nocolon.json"
assert_fail "an auth value without user:token is refused" pull_secret_quay_credentials "$tmp/nocolon.json"

# --- kubermatic_overlay_apply: merge secret-bearing overlay over the rendered config (offline kubectl)
cat >"$tmp/kubermatic.yaml" <<'EOT'
apiVersion: kubermatic.k8c.io/v1
kind: KubermaticConfiguration
metadata:
  name: kubermatic
  namespace: kubermatic
spec:
  ingress:
    domain: kkp.example.com
  auth:
    clientID: kubermatic
EOT
cat >"$tmp/overlay.yaml" <<'EOT'
spec:
  auth:
    skipTokenIssuerTLSVerify: true
  featureGates:
    SomethingEE: true
EOT
kubermatic_overlay_apply "$tmp/kubermatic.yaml" "$tmp/overlay.yaml" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "overlay merges"
m="$(cat "$tmp/kubermatic.yaml")"
assert_contains "$m" "domain: kkp.example.com" "original fields kept"
assert_contains "$m" "clientID: kubermatic" "nested original field kept (merge, not replace)"
assert_contains "$m" "skipTokenIssuerTLSVerify: true" "overlay field added inside an existing map"
assert_contains "$m" "SomethingEE: true" "new overlay section added"
assert_eq "600" "$(stat -c %a "$tmp/kubermatic.yaml")" "merged config stays private"
kubermatic_overlay_apply "$tmp/kubermatic.yaml" "$tmp/nonexistent.yaml" >/dev/null 2>&1
assert_eq "0" "$?" "no overlay file: nothing to do"
printf 'spec: [unclosed' >"$tmp/badoverlay.yaml"
cp "$tmp/kubermatic.yaml" "$tmp/before.yaml"
kubermatic_overlay_apply "$tmp/kubermatic.yaml" "$tmp/badoverlay.yaml" >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "invalid overlay fails"
assert_eq "$(cat "$tmp/before.yaml")" "$(cat "$tmp/kubermatic.yaml")" "and leaves the config untouched"

# --- cluster_edition / edition_guard (kubectl stubbed)
kubectl() {
  case "$*" in
    *"get deploy"*kubermatic-operator*) [ -n "${OPERATOR_IMAGE:-}" ] && printf '%s' "$OPERATOR_IMAGE" || return 1 ;;
  esac
}
assert_eq "ee" "$(OPERATOR_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4 cluster_edition /kc)" "EE operator image -> ee"
assert_eq "ce" "$(OPERATOR_IMAGE=quay.io/kubermatic/kubermatic:v2.31.4 cluster_edition /kc)" "CE operator image -> ce"
assert_eq "" "$(unset OPERATOR_IMAGE; cluster_edition /kc)" "no operator -> empty (fresh cluster)"
assert_ok "fresh cluster: any edition" bash -c "source lib/common.sh; source lib/edition.sh; kubectl() { return 1; }; edition_guard /kc ee"
export OPERATOR_IMAGE=quay.io/kubermatic/kubermatic:v2.31.4
assert_ok "same edition passes" edition_guard /kc ce
out="$(edition_guard /kc ee 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "CE cluster + EDITION=ee refused"
assert_contains "$out" "recreate" "tells the user to recreate"
unset -f kubectl

rm -rf "$tmp"
finish
