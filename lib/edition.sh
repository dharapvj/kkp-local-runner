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

# kubermatic_overlay_apply <rendered_kubermatic_yaml> <overlay.yaml>: merge-patches the overlay
# (JSON merge: maps merge, lists replace) over the config, offline via kubectl. No overlay file =
# nothing to do; an invalid overlay fails and leaves the config untouched.
kubermatic_overlay_apply() {
  local cfg="$1" overlay="$2" out
  [ -f "$overlay" ] || return 0
  out="$(mktemp)"
  if ! kubectl patch --local --type merge -f "$cfg" --patch-file "$overlay" -o yaml >"$out" 2>/dev/null; then
    rm -f "$out"
    echo "Error: could not merge ${overlay} into the KubermaticConfiguration (is it valid YAML with the same structure?)." >&2
    return 1
  fi
  chmod 600 "$out"
  mv "$out" "$cfg"
}

# cluster_edition <kubeconfig>: ee | ce | "" (no operator yet), from the operator's image
cluster_edition() {
  local image
  image="$(kubectl --kubeconfig "$1" get deploy -n kubermatic kubermatic-operator \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)" || return 0
  case "$image" in
    *kubermatic-ee*) echo ee ;;
    "") ;;
    *) echo ce ;;
  esac
}

# edition_guard <kubeconfig> <wanted>: an existing cluster must already run the wanted edition
edition_guard() {
  local have
  have="$(cluster_edition "$1")"
  if [ -n "$have" ] && [ "$have" != "$2" ]; then
    echo "Error: the cluster runs the ${have} edition but EDITION=${2}. Switching in place is not supported: recreate the cluster (./kkp-local.sh down, then up)." >&2
    return 1
  fi
}
