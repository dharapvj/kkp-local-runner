#! /bin/bash
# Domain selection for the local install. Meant to be sourced.

# The domain embeds the WSL VM's own IP rather than 127.0.0.1: Windows can't
# reach WSL via localhost on managed machines, and *.127.0.0.1.nip.io would
# resolve to the pod itself in-cluster.
#
# detect_domain: prints $DOMAIN if set, else kkp.<eth0-ipv4>.nip.io.
# KKP_IP_CMD overrides how the IP is discovered (used by tests).
detect_domain() {
  if [ -n "${DOMAIN:-}" ]; then
    echo "$DOMAIN"
    return 0
  fi
  local ip
  ip="$(bash -c "${KKP_IP_CMD:-ip -4 -o addr show dev eth0 | awk '{print \$4}' | cut -d/ -f1 | head -n1}" 2>/dev/null)"
  if [ -z "$ip" ]; then
    echo "Error: could not detect an IPv4 address on eth0; set DOMAIN=kkp.<ip>.nip.io in config.env." >&2
    return 1
  fi
  echo "kkp.${ip}.nip.io"
}
