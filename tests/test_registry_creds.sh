#! /bin/bash
# shellcheck disable=SC2034,SC2016
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/registry.sh"

tmp="$(mktemp -d)"; stubs="$tmp/stubs"; mkdir -p "$stubs"
PASS_VALUE="tok-SECRET-123"
# podman stub: containers are state files (exists, running, label); `run` records argv and the
# environment values it was given; `rm` forgets the container (volumes are never touched here)
cat >"$stubs/podman" <<EOT
#!/bin/bash
echo "\$*" >> "$tmp/calls"
case "\$1" in
  container) [ -f "$tmp/exists" ] ;;
  inspect)
    case "\$*" in
      *Labels*) cat "$tmp/label" 2>/dev/null ;;
      *Running*) echo "\${RUNNING:-true}" ;;
    esac ;;
  start) echo started >> "$tmp/events" ;;
  rm) echo removed >> "$tmp/events"; rm -f "$tmp/exists" "$tmp/label" ;;
  run)
    echo created >> "$tmp/events"; touch "$tmp/exists"
    echo "USER=\${REGISTRY_PROXY_USERNAME:-} PASS=\${REGISTRY_PROXY_PASSWORD:-}" >> "$tmp/runenv"
    for a in "\$@"; do case "\$a" in kkp-local.proxy-cred=*) echo "\${a#*=}" > "$tmp/label" ;; esac; done ;;
esac
exit 0
EOT
chmod +x "$stubs/podman"; export PATH="$stubs:$PATH"
calls() { cat "$tmp/calls" 2>/dev/null; }
reset() { rm -f "$tmp/calls" "$tmp/events" "$tmp/runenv" "$tmp/exists" "$tmp/label"; }

# --- quay with credentials: password through the environment only, never argv
reset
KKP_QUAY_PROXY_USER="kubermatic+robot" KKP_QUAY_PROXY_PASS="$PASS_VALUE" ensure_registry_mirror quay https://quay.io >/dev/null 2>&1
run="$(grep '^run' "$tmp/calls")"
assert_contains "$run" "-e REGISTRY_PROXY_USERNAME" "username passed via -e VAR (no value)"
assert_contains "$run" "-e REGISTRY_PROXY_PASSWORD" "password passed via -e VAR (no value)"
assert_eq "0" "$(grep -c "$PASS_VALUE" "$tmp/calls")" "the token never appears in any podman argument"
assert_contains "$(cat "$tmp/runenv")" "PASS=$PASS_VALUE" "but podman received it through the environment"
assert_contains "$run" "kkp-local.proxy-cred=" "a credential fingerprint label is recorded"
assert_eq "0" "$(grep -c "$PASS_VALUE" "$tmp/label")" "the label holds a hash, not the token"
assert_contains "$run" "REGISTRY_PROXY_REMOTEURL=https://quay.io" "still a pull-through mirror of quay.io"
assert_contains "$run" "kind-registry-quay-data:/var/lib/registry" "same persistent cache volume"

# --- same credentials again: nothing is recreated
rm -f "$tmp/calls" "$tmp/events"
KKP_QUAY_PROXY_USER="kubermatic+robot" KKP_QUAY_PROXY_PASS="$PASS_VALUE" ensure_registry_mirror quay https://quay.io >/dev/null 2>&1
assert_eq "0" "$(grep -c '^run\|^rm' "$tmp/calls")" "unchanged credentials: the mirror is left alone"

# --- a rotated token (same user) recreates it, keeping the volume
rm -f "$tmp/calls" "$tmp/events" "$tmp/runenv"
KKP_QUAY_PROXY_USER="kubermatic+robot" KKP_QUAY_PROXY_PASS="new-token-456" ensure_registry_mirror quay https://quay.io >/dev/null 2>&1
assert_eq "removed created" "$(tr '\n' ' ' <"$tmp/events" | sed 's/ $//')" "a changed token: removed, then created again"
assert_eq "0" "$(grep -c 'volume rm' "$tmp/calls")" "the cache volume is never removed"

# --- CE after EE: credentials are dropped again (least privilege)
rm -f "$tmp/calls" "$tmp/events" "$tmp/runenv"
( unset KKP_QUAY_PROXY_USER KKP_QUAY_PROXY_PASS; ensure_registry_mirror quay https://quay.io >/dev/null 2>&1 )
assert_eq "removed created" "$(tr '\n' ' ' <"$tmp/events" | sed 's/ $//')" "CE run recreates the mirror without credentials"
assert_eq "0" "$(grep '^run' "$tmp/calls" | grep -c 'PROXY_PASSWORD')" "no password option for CE"
assert_eq "" "$(tr -d '\n' <"$tmp/label")" "empty fingerprint label"

# --- a mirror created before this feature (no label) is fine for CE, recreated for EE
reset; touch "$tmp/exists"
( unset KKP_QUAY_PROXY_USER KKP_QUAY_PROXY_PASS; ensure_registry_mirror quay https://quay.io >/dev/null 2>&1 )
assert_eq "0" "$(grep -c '^run\|^rm' "$tmp/calls")" "old unlabeled mirror + CE: untouched"
rm -f "$tmp/calls" "$tmp/events"
KKP_QUAY_PROXY_USER=u KKP_QUAY_PROXY_PASS=p ensure_registry_mirror quay https://quay.io >/dev/null 2>&1
assert_eq "removed created" "$(tr '\n' ' ' <"$tmp/events" | sed 's/ $//')" "old unlabeled mirror + EE: recreated with credentials"

# --- the other mirrors never get quay's credentials
reset
KKP_QUAY_PROXY_USER=u KKP_QUAY_PROXY_PASS=p ensure_registry_mirror docker https://registry-1.docker.io >/dev/null 2>&1
assert_eq "0" "$(grep '^run' "$tmp/calls" | grep -c 'PROXY_PASSWORD')" "docker mirror gets no credentials"
reset
KKP_QUAY_PROXY_USER=u KKP_QUAY_PROXY_PASS=p ensure_registry_mirror ghcr https://ghcr.io >/dev/null 2>&1
assert_eq "0" "$(grep '^run' "$tmp/calls" | grep -c 'PROXY_PASSWORD')" "ghcr mirror gets no credentials"

rm -rf "$tmp"
finish
