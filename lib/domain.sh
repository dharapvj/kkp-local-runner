#! /bin/bash
# Domain selection for the local install. Meant to be sourced.

# The domain embeds the host's own IP rather than 127.0.0.1: a browser on another
# machine (or Windows, for WSL) cannot reach the host via localhost, and *.127.0.0.1.nip.io would
# resolve to the pod itself in-cluster.
#
# ip_from_route_output <text>: the `src` address from `ip route get` output.
ip_from_route_output() {
  awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<<"$1"
}

# detect_ip: the host's primary IPv4, from the default route (works on any
# interface name: WSL's eth0 or a native machine's enp5s0), else eth0.
# KKP_IP_CMD overrides the whole lookup (used by tests).
detect_ip() {
  local ip
  if [ -n "${KKP_IP_CMD:-}" ]; then
    bash -c "$KKP_IP_CMD" 2>/dev/null
    return 0
  fi
  ip="$(ip_from_route_output "$(ip -4 route get 1.1.1.1 2>/dev/null)")"
  if [ -z "$ip" ]; then
    ip="$(ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
  fi
  echo "$ip"
}

# detect_domain: prints $DOMAIN if set, else kkp.<primary-ipv4>.nip.io.
detect_domain() {
  if [ -n "${DOMAIN:-}" ]; then
    echo "$DOMAIN"
    return 0
  fi
  local ip
  ip="$(detect_ip)"
  if [ -z "$ip" ]; then
    echo "Error: could not detect the host IPv4 address; set DOMAIN=kkp.<ip>.nip.io in config.env." >&2
    return 1
  fi
  echo "kkp.${ip}.nip.io"
}
