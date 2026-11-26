#! /bin/bash
# Enterprise Edition support. Meant to be sourced; requires lib/common.sh and python3.
# The EE pull secret (Docker config JSON from Kubermatic) lives in secrets/imagepullsecret.json;
# nothing here ever prints its contents. See docs/design-ee.md.

valid_edition() {
  [ "$1" = ce ] || [ "$1" = ee ]
}

# pull_secret_check <file>: exists, private (no group/other access), valid JSON object with
# "auths" holding a quay.io entry. Never prints secret material.
pull_secret_check() {
  local f="$1" mode
  if [ ! -f "$f" ]; then
    echo "Error: EDITION=ee needs ${f} (the Docker-config JSON Kubermatic gave you: {\"auths\":{\"quay.io/kubermatic\":{...}}})." >&2
    return 1
  fi
  mode="$(stat -c %a "$f")"
  if [ $((8#$mode & 8#077)) -ne 0 ]; then
    echo "Error: ${f} is mode ${mode}; it holds credentials, run: chmod 600 ${f}" >&2
    return 1
  fi
  command -v python3 >/dev/null 2>&1 || { echo "Error: python3 is required to read ${f}." >&2; return 1; }
  python3 - "$f" <<'PY' || return 1
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    print("Error: %s is not valid JSON." % sys.argv[1], file=sys.stderr)
    sys.exit(1)
auths = data.get("auths") if isinstance(data, dict) else None
if not isinstance(auths, dict) or not any(k == "quay.io" or k.startswith("quay.io/") for k in auths):
    print("Error: %s has no \"auths\" entry for quay.io (expected quay.io or quay.io/kubermatic)." % sys.argv[1], file=sys.stderr)
    sys.exit(1)
PY
}

# pull_secret_compact <file>: the JSON on a single line (for a YAML block scalar)
pull_secret_compact() {
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), separators=(",", ":")))' "$1"
}

# pull_secret_quay_credentials <file>: prints the username and the password/token (two lines) of the
# most specific quay.io entry (quay.io/kubermatic before quay.io). The entry is either `auth` =
# base64(user:token) or explicit username/password fields. Use via mapfile; never echo the output.
pull_secret_quay_credentials() {
  python3 - "$1" <<'PY'
import base64, json, sys
auths = json.load(open(sys.argv[1])).get("auths", {})
keys = sorted((k for k in auths if k == "quay.io" or k.startswith("quay.io/")), key=len, reverse=True)
for k in keys:
    e = auths[k]
    if e.get("username") and e.get("password"):
        print(e["username"]); print(e["password"]); sys.exit(0)
    if e.get("auth"):
        try:
            user, tok = base64.b64decode(e["auth"]).decode().split(":", 1)
        except Exception:
            continue
        print(user); print(tok); sys.exit(0)
print("Error: no usable quay.io credentials (user:token) in the pull secret.", file=sys.stderr)
sys.exit(1)
PY
}

# _cfg_field <file> <jsonpath>: a field of a (Kubermatic) config file, offline. `kubectl get` has no
# --local, but an empty merge patch with --local reads the file without any cluster or CRD.
_cfg_field() {
  kubectl patch --local --type merge -f "$1" -p '{}' -o jsonpath="$2" 2>/dev/null
}

# kubermatic_overlay_apply <rendered_kubermatic_yaml> <overlay.yaml> [expected_pull_secret]
# Merge-patches the overlay (JSON merge: maps merge, lists replace) over the config, offline via
# kubectl. No overlay file, or one with only comments/blank lines (like the shipped example), is a
# no-op. The overlay may not turn the object into something else (apiVersion/kind/name) and, when
# an expected pull secret is given (EDITION=ee), may not change or remove it; it must be one YAML
# document. Any failure leaves the config untouched.
kubermatic_overlay_apply() {
  local cfg="$1" overlay="$2" want_ps="${3:-}" out docs got
  [ -f "$overlay" ] || return 0
  grep -qvE '^[[:space:]]*(#|$)' "$overlay" || return 0
  docs="$(awk 'function flush() { if (has) n++; has = 0 } /^---[ \t]*$/ { flush(); next } !/^[ \t]*(#|$)/ { has = 1 } END { flush(); print n + 0 }' "$overlay")"
  if [ "$docs" -gt 1 ]; then
    echo "Error: ${overlay} must be one YAML document (a second one would be silently ignored)." >&2
    return 1
  fi
  # same directory as the config (private, same filesystem: the rename is atomic)
  out="$(mktemp "${cfg}.XXXXXX")"
  if ! kubectl patch --local --type merge -f "$cfg" --patch-file "$overlay" -o yaml >"$out" 2>/dev/null; then
    rm -f "$out"
    echo "Error: could not merge ${overlay} into the KubermaticConfiguration (is kubectl installed, and is the overlay valid YAML with the same structure?)." >&2
    return 1
  fi
  if [ "$(_cfg_field "$cfg" '{.apiVersion}|{.kind}|{.metadata.name}')" != "$(_cfg_field "$out" '{.apiVersion}|{.kind}|{.metadata.name}')" ]; then
    rm -f "$out"
    echo "Error: ${overlay} may not change the apiVersion, kind or name of the KubermaticConfiguration." >&2
    return 1
  fi
  if [ -n "$want_ps" ]; then
    got="$(_cfg_field "$out" '{.spec.imagePullSecret}')"
    if [ "$got" != "$want_ps" ]; then
      rm -f "$out"
      echo "Error: ${overlay} may not change or remove spec.imagePullSecret (EDITION=ee: it is the pull secret that was checked)." >&2
      return 1
    fi
  fi
  chmod 600 "$out"
  mv "$out" "$cfg"
}

# cluster_edition <kubeconfig>: ee | ce | "" (the operator is really absent: a fresh cluster).
# Fails if the cluster cannot be read at all: an unreadable API is NOT a fresh cluster.
# _operator_image <kubeconfig>: the kubermatic-operator image ("" if it really is absent); fails if unreadable
_operator_image() {
  kubectl --kubeconfig "$1" get deploy -n kubermatic kubermatic-operator --ignore-not-found \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null
}

cluster_edition() {
  local image
  image="$(_operator_image "$1")" || return 1
  case "$image" in
    *kubermatic-ee*) echo ee ;;
    "") ;;
    *) echo ce ;;
  esac
}

# edition_guard <kubeconfig> <wanted>: an existing cluster must already run the wanted edition
edition_guard() {
  local have
  if [ "${ALLOW_EDITION_CHANGE:-false}" = true ]; then
    return 0
  fi
  if ! have="$(cluster_edition "$1")"; then
    echo "Error: could not read the cluster's edition (is its API up?); not continuing, so a different edition is never applied by accident." >&2
    return 1
  fi
  if [ -n "$have" ] && [ "$have" != "$2" ]; then
    echo "Error: the cluster runs the ${have} edition but EDITION=${2}. Switching in place is not supported: recreate the cluster ($(kkp_cmd down), then $(kkp_cmd up))." >&2
    return 1
  fi
}

# edition_guard_existing <kind_cluster_name> <wanted> <recreate>: the same check for a REUSED
# cluster (RECREATE_CLUSTER=false), run before anything is changed (the mirrors, the fetch).
edition_guard_existing() {
  local name="$1" wanted="$2" recreate="$3" kc rc have
  [ "$recreate" = false ] || return 0
  kind get clusters 2>/dev/null | grep -qx "$name" || return 0
  kc="$(mktemp)"
  if ! kind get kubeconfig --name "$name" >"$kc" 2>/dev/null; then
    rm -f "$kc"
    echo "Error: could not read the kubeconfig of the existing kind cluster '${name}'." >&2
    return 1
  fi
  if [ "${ALLOW_EDITION_CHANGE:-false}" = true ]; then
    have="$(cluster_edition "$kc" 2>/dev/null || true)"
    if [ -n "$have" ] && [ "$have" != "$wanted" ]; then
      echodate "ALLOW_EDITION_CHANGE=true: moving the existing ${have} cluster to the ${wanted} edition in place (the installer's --allow-edition-change)."
    fi
    rm -f "$kc"
    return 0
  fi
  edition_guard "$kc" "$wanted"
  rc=$?
  rm -f "$kc"
  return "$rc"
}

# verify_edition_running <kubeconfig> <wanted>: after the install the operator must really run the
# wanted edition's image. (The operator's compiled-in defaults decide the image of every other
# component, so a CE operator silently means a CE stack.) Fails loudly otherwise.
verify_edition_running() {
  local image want="quay.io/kubermatic/kubermatic"
  [ "$2" != ee ] || want="quay.io/kubermatic/kubermatic-ee"
  if ! image="$(_operator_image "$1")"; then
    echo "Error: could not read the kubermatic-operator image to verify the edition." >&2
    return 1
  fi
  case "$2:$image" in
    ee:*kubermatic-ee*) return 0 ;;
    ce:*kubermatic-ee*) ;;
    ce:*kubermatic*) return 0 ;;
  esac
  echo "Error: EDITION=${2} but the kubermatic-operator runs '${image:-nothing}' (expected ${want}); every other component's image would follow the operator's." >&2
  return 1
}
