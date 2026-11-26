#! /bin/bash
# shellcheck disable=SC2034,SC2317,SC2181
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
    *"get deploy"*kubermatic-operator*)
      if [ -n "${API_ERROR:-}" ]; then echo "Unable to connect to the server: dial tcp: i/o timeout" >&2; return 1; fi
      # a really absent operator: --ignore-not-found makes kubectl print nothing and succeed
      case "$*" in *--ignore-not-found*) ;; *) [ -n "${OPERATOR_IMAGE:-}" ] || return 1 ;; esac
      printf '%s' "${OPERATOR_IMAGE:-}" ;;
  esac
}
assert_eq "ee" "$(OPERATOR_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4 cluster_edition /kc)" "EE operator image -> ee"
assert_eq "ce" "$(OPERATOR_IMAGE=quay.io/kubermatic/kubermatic:v2.31.4 cluster_edition /kc)" "CE operator image -> ce"
assert_eq "" "$(unset OPERATOR_IMAGE; cluster_edition /kc)" "no operator -> empty (fresh cluster)"
assert_ok "fresh cluster (operator really absent): any edition" bash -c "source lib/common.sh; source lib/edition.sh; kubectl() { printf ''; }; edition_guard /kc ee"
export OPERATOR_IMAGE=quay.io/kubermatic/kubermatic:v2.31.4
assert_ok "same edition passes" edition_guard /kc ce
out="$(edition_guard /kc ee 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "CE cluster + EDITION=ee refused"
assert_contains "$out" "recreate" "tells the user to recreate"
# I3: an API that cannot be read is NOT a fresh cluster: the guard must not wave the switch through
out="$(API_ERROR=1 edition_guard /kc ee 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "unreadable API: the guard fails"
assert_contains "$out" "could not read" "saying why"
assert_eq "" "$(API_ERROR=1 cluster_edition /kc 2>/dev/null)" "cluster_edition prints nothing on an API error"
assert_eq "1" "$(API_ERROR=1 cluster_edition /kc >/dev/null 2>&1; [ $? -ne 0 ] && echo 1 || echo 0)" "and fails"
unset -f kubectl

# the recreate advice is copy-pasteable from the laptop too
kubectl() { case "$*" in *"get deploy"*kubermatic-operator*) printf '%s' "quay.io/kubermatic/kubermatic:v2.31.4" ;; esac; }
out="$(KKP_REMOTE_HOST=user@1.2.3.4 edition_guard /kc ee 2>&1)"
assert_contains "$out" "./kkp-local.sh remote user@1.2.3.4 down" "edition guard: down via remote"
assert_contains "$out" "./kkp-local.sh remote user@1.2.3.4 up" "edition guard: up via remote"
unset -f kubectl

# --- I2: the guard for a REUSED cluster runs from the kind cluster name, before anything is touched
kind() {
  case "$*" in
    "get clusters") [ -n "${KIND_EXISTS:-}" ] && echo kkp-local ;;
    "get kubeconfig --name kkp-local") echo "kubeconfig-content" ;;
  esac
}
kubectl() {
  case "$*" in *"get deploy"*kubermatic-operator*) printf '%s' "${OPERATOR_IMAGE:-}" ;; esac
}
export OPERATOR_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4
out="$(KIND_EXISTS=1 edition_guard_existing kkp-local ce false 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "reused EE cluster + EDITION=ce is refused up front"
assert_contains "$out" "recreate" "with the fix"
assert_ok "same edition passes" env KIND_EXISTS=1 bash -c "source lib/common.sh; source lib/edition.sh; $(declare -f kind kubectl); export OPERATOR_IMAGE=$OPERATOR_IMAGE; edition_guard_existing kkp-local ee false"
assert_ok "no such kind cluster: nothing to guard" edition_guard_existing kkp-local ce false
assert_ok "recreate=true: the cluster is about to be deleted, nothing to guard" env KIND_EXISTS=1 bash -c "source lib/common.sh; source lib/edition.sh; $(declare -f kind kubectl); export OPERATOR_IMAGE=$OPERATOR_IMAGE; edition_guard_existing kkp-local ce true"
unset -f kind kubectl OPERATOR_IMAGE 2>/dev/null; unset OPERATOR_IMAGE

# the order in `up`: the guard comes before the mirrors are touched (a switch must not change them first)
guard_line="$(grep -n 'edition_guard_existing' "$(dirname "$0")/../kkp-local.sh" | head -1 | cut -d: -f1)"
mirror_line="$(grep -n 'ensure_registry_mirrors' "$(dirname "$0")/../kkp-local.sh" | head -1 | cut -d: -f1)"
assert_eq "1" "$([ -n "$guard_line" ] && [ "$guard_line" -lt "$mirror_line" ] && echo 1 || echo 0)" "kkp-local.sh runs the guard before ensure_registry_mirrors"

# --- ALLOW_EDITION_CHANGE: the installer's own --allow-edition-change path; the guards step aside (loudly)
kind() { case "$*" in "get clusters") echo kkp-local ;; "get kubeconfig --name kkp-local") echo kc ;; esac; }
kubectl() { case "$*" in *"get deploy"*kubermatic-operator*) printf '%s' "quay.io/kubermatic/kubermatic:v2.31.4" ;; esac; }
out="$(ALLOW_EDITION_CHANGE=true edition_guard_existing kkp-local ee false 2>&1)"; rc=$?
assert_eq "0" "$rc" "ALLOW_EDITION_CHANGE=true lets a CE cluster be moved to EE"
assert_contains "$out" "edition" "and says what is happening"
out="$(ALLOW_EDITION_CHANGE=true edition_guard /kc ee 2>&1)"; rc=$?
assert_eq "0" "$rc" "the post-create guard steps aside too"
assert_fail "without the switch the same case is refused" edition_guard_existing kkp-local ee false
unset -f kind kubectl

# --- verify_edition_running: after the install the operator MUST run the wanted edition
kubectl() { case "$*" in *"get deploy"*kubermatic-operator*) printf '%s' "${OPERATOR_IMAGE:-}" ;; esac; }
assert_ok "EE operator + EDITION=ee" env OPERATOR_IMAGE=quay.io/kubermatic/kubermatic-ee:v2.31.4 bash -c "source lib/common.sh; source lib/edition.sh; $(declare -f kubectl); verify_edition_running /kc ee"
out="$(OPERATOR_IMAGE=quay.io/kubermatic/kubermatic:v2.31.4 verify_edition_running /kc ee 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a CE operator after an EE install fails loudly"
assert_contains "$out" "kubermatic-ee" "naming the image that should be running"
assert_contains "$out" "quay.io/kubermatic/kubermatic:v2.31.4" "and the one that is"
assert_ok "CE + EDITION=ce" env OPERATOR_IMAGE=quay.io/kubermatic/kubermatic:v2.31.4 bash -c "source lib/common.sh; source lib/edition.sh; $(declare -f kubectl); verify_edition_running /kc ce"
unset -f kubectl

# --- I1 + I4: overlay edge cases
EXAMPLE="$(dirname "$0")/../secrets/kubermatic-overlay.yaml.example"
cp "$tmp/before.yaml" "$tmp/k0.yaml"
kubermatic_overlay_apply "$tmp/k0.yaml" "$EXAMPLE" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "the shipped overlay example (all comments) is a no-op, not an error"
assert_eq "$(cat "$tmp/before.yaml")" "$(cat "$tmp/k0.yaml")" "and changes nothing"
printf '' >"$tmp/empty-overlay.yaml"; printf '\n\n# only comments\n' >"$tmp/comments.yaml"
for f in "$tmp/empty-overlay.yaml" "$tmp/comments.yaml"; do
  cp "$tmp/before.yaml" "$tmp/k0.yaml"; kubermatic_overlay_apply "$tmp/k0.yaml" "$f" >/dev/null 2>&1
  assert_eq "0" "$?" "an overlay without content is a no-op ($(basename "$f"))"
done

PS='{"auths":{"quay.io/kubermatic":{"auth":"dXNlcjp0b2tlbg=="}}}'
cat >"$tmp/ee-base.yaml" <<EOT
apiVersion: kubermatic.k8c.io/v1
kind: KubermaticConfiguration
metadata:
  name: kubermatic
  namespace: kubermatic
spec:
  ingress:
    domain: kkp.example.com
  imagePullSecret: |
    $PS
EOT
try_overlay() { # <overlay content> [expected pull secret]
  printf '%s\n' "$1" >"$tmp/ov.yaml"; cp "$tmp/ee-base.yaml" "$tmp/ee.yaml"
  kubermatic_overlay_apply "$tmp/ee.yaml" "$tmp/ov.yaml" "${2:-}" >/dev/null 2>"$tmp/ov.err"
}
try_overlay $'spec:\n  auth:\n    skipTokenIssuerTLSVerify: true' "$PS"; rc=$?
assert_eq "0" "$rc" "a normal overlay passes with the EE pull secret check on"
assert_contains "$(cat "$tmp/ee.yaml")" "skipTokenIssuerTLSVerify: true" "and is applied"
try_overlay $'spec:\n  imagePullSecret: null' "$PS"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "an overlay that deletes the pull secret is refused for EE"
assert_contains "$(cat "$tmp/ov.err")" "imagePullSecret" "naming it"
assert_eq "$(cat "$tmp/ee-base.yaml")" "$(cat "$tmp/ee.yaml")" "and the config is untouched"
try_overlay $'spec:\n  imagePullSecret: |\n    {"auths":{"quay.io":{"auth":"b3RoZXI6dG9rZW4="}}}' "$PS"
assert_eq "1" "$([ $? -ne 0 ] && echo 1 || echo 0)" "an overlay that replaces the pull secret with another is refused for EE"
try_overlay $'spec:\n  imagePullSecret: null' ""; rc=$?
assert_eq "0" "$rc" "for CE (no expected secret) the overlay may do that"
try_overlay $'kind: Secret\napiVersion: v1' "$PS"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "an overlay that changes kind/apiVersion is refused"
try_overlay $'metadata:\n  name: other' "$PS"
assert_eq "1" "$([ $? -ne 0 ] && echo 1 || echo 0)" "an overlay that renames the object is refused"
try_overlay $'spec:\n  auth: {a: 1}\n---\nspec:\n  auth: {b: 2}' "$PS"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a multi-document overlay is refused (the second would be silently ignored)"
assert_contains "$(cat "$tmp/ov.err")" "one YAML document" "saying so"

unset -f kubectl
rm -rf "$tmp"
finish
