#! /bin/bash
# Running KKP on non-default host ports behind a reverse proxy (e.g. Nginx Proxy Manager) that
# serves the real hostname on 443. Meant to be sourced.

# valid_port <n>: 1-65535
valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# ports_are_default <http> <https>
ports_are_default() {
  [ "$1" = 80 ] && [ "$2" = 443 ]
}

# proxy_hint <domain> <http_port> <https_port> <backend_ip> <seed_mla> <usercluster_mla> <seed_name>
# Prints what to configure in the reverse proxy. (The dashboard builds the user-cluster MLA URLs
# as <prefix>.<seed name>.<domain>, hence the seed name in those two hostnames.) The Gateway's listeners are bound to the
# hostname (pkg/controller/operator/master/resources/kubermatic/gateway.go), so the proxy must
# send it as SNI; the certificate behind it comes from the local CA, so it must not be verified
# (the proxy serves its own, real certificate to browsers).
proxy_hint() {
  local domain="$1" http="$2" https="$3" ip="$4" seed="$5" ucl="$6" seedname="$7" h
  local -a hosts=("$domain")
  if [ "$seed" = true ]; then hosts+=("grafana.${domain}" "prometheus.${domain}" "alertmanager.${domain}"); fi
  if [ "$ucl" = true ]; then hosts+=("grafana-user.${seedname}.${domain}" "alertmanager-user.${seedname}.${domain}"); fi
  cat <<EOT

Reverse proxy: KKP listens on ${ip}:${https} (HTTPS) and ${ip}:${http} (HTTP), not on 80/443.
Create one proxy host per name below, forwarding to the HTTPS port:

EOT
  for h in "${hosts[@]}"; do printf '  %-40s -> https://%s:%s\n' "$h" "$ip" "$https"; done
  cat <<'EOT'

For each proxy host:
  - Scheme https, Websockets Support ON.
  - Advanced / custom config (the Gateway matches the hostname via SNI, so it must be sent):
        proxy_ssl_server_name on;
        proxy_ssl_name $host;
        proxy_read_timeout 3600s;
  - Do not verify the upstream certificate (it is signed by this tool's local CA).
  - Browsers get the proxy's own certificate for the name, so give it one (e.g. Let's Encrypt;
    a wildcard for the MLA names works too).
The names must resolve (DNS) to the proxy. Changing the host ports later means recreating the
kind cluster (the port mapping is fixed when it is created).
EOT
}
