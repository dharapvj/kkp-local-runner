#! /bin/bash
# shellcheck disable=SC2034
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/mla.sh"
source "$(dirname "$0")/../lib/install.sh"

tmp="$(mktemp -d)"
export INSTALL_RETRY_SLEEP=0

# --- is_transient_error: network trouble yes, real chart/config errors no
w() { printf '%s\n' "$1" >"$tmp/log"; }
# the real failure from a seed-mla run (URL shortened)
w 'level=error msg="Operation failed: failed to deploy Node Exporter: failed to download dependencies: Error: could not download https://github.com/x/prometheus-node-exporter-4.44.0.tgz: Get \"https://release-assets.githubusercontent.com/a?b=c\": context deadline exceeded (Client.Timeout exceeded while awaiting headers)."'
assert_ok "chart download timeout is transient" is_transient_error "$tmp/log"
for msg in 'dial tcp 140.82.1.1:443: i/o timeout' 'read tcp: connection reset by peer' 'net/http: TLS handshake timeout' \
  'dial tcp: lookup github.com: no such host' 'unexpected EOF' 'Error: looks like "https://x" is not a valid chart repository or cannot be reached: Get "https://x/index.yaml": dial tcp: lookup x on 1.1.1.1:53: server misbehaving' \
  'curl: (28) Operation timed out after 30001 milliseconds' 'curl: (22) The requested URL returned error: 503' 'curl: (6) Could not resolve host: github.com' 'curl: (35) OpenSSL SSL_connect: Connection reset by peer' 'curl: (52) Empty reply from server' 'toomanyrequests: You have reached your pull rate limit' 'received HTTP status 503 Service Unavailable' 'failed to pull image: connection refused'; do
  w "$msg"; assert_ok "transient: ${msg:0:50}" is_transient_error "$tmp/log"
done
for msg in 'curl: (22) The requested URL returned error: 404' 'Error: values don'"'"'t meet the specifications of the schema' 'Error: rendered manifests contain a resource that already exists' \
  'Error: INSTALLATION FAILED: cannot re-use a name that is still in use' 'level=error msg="⛔ Cannot proceed with the installation: no Seed found"' 'Error: YAML parse error on iap/templates/deployments.yaml'; do
  w "$msg"; assert_fail "not transient: ${msg:0:50}" is_transient_error "$tmp/log"
done

# --- retry_transient <label> <cmd...>
cat >"$tmp/flaky" <<EOT
#!/bin/bash
n=\$(cat "$tmp/n" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n >"$tmp/n"
if [ "\$n" -le "\${FAILS:-2}" ]; then echo "\${MSG:-Client.Timeout exceeded while awaiting headers}" >&2; exit 1; fi
echo "worked on attempt \$n"
EOT
chmod +x "$tmp/flaky"
runf() { rm -f "$tmp/n"; "$@"; }

out="$(runf retry_transient demo "$tmp/flaky" 2>&1)"; rc=$?
assert_eq "0" "$rc" "succeeds after two transient failures"
assert_eq "3" "$(cat "$tmp/n")" "ran three times"
assert_contains "$out" "worked on attempt 3" "command output is passed through"
assert_contains "$out" "retrying" "a retry message is shown"
assert_contains "$out" "attempt 2/3" "with the attempt counter"

out="$(FAILS=9 runf retry_transient demo "$tmp/flaky" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "gives up after the maximum attempts"
assert_eq "3" "$(cat "$tmp/n")" "default is 3 attempts"
assert_contains "$out" "giving up" "says it gave up"

out="$(FAILS=9 MSG='Error: values do not match the schema' runf retry_transient demo "$tmp/flaky" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a real error fails"
assert_eq "1" "$(cat "$tmp/n")" "a real error is NOT retried"

out="$(INSTALL_RETRIES=1 FAILS=9 runf retry_transient demo "$tmp/flaky" 2>&1)"
assert_eq "1" "$(cat "$tmp/n")" "INSTALL_RETRIES=1 means a single attempt"
INSTALL_RETRIES=5 FAILS=4 runf retry_transient demo "$tmp/flaky" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "INSTALL_RETRIES=5 allows four failures"
assert_eq "5" "$(cat "$tmp/n")" "five attempts used"

# strict mode (the real CLI): a failing command must neither abort the retry loop nor be lost
out="$(bash -c "set -euo pipefail; source lib/common.sh; export INSTALL_RETRY_SLEEP=0 FAILS=1; rm -f $tmp/n; retry_transient demo $tmp/flaky; echo after-\$?" 2>&1)"
assert_contains "$out" "after-0" "retry loop survives set -euo pipefail"

# --- the installer wrappers use it
inst="$tmp/installer"
cat >"$inst" <<EOT
#!/bin/bash
n=\$(cat "$tmp/in" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n >"$tmp/in"
[ "\$n" -ge 2 ] || { echo 'could not download chart: context deadline exceeded' >&2; exit 1; }
echo ok
EOT
chmod +x "$inst"
rm -f "$tmp/in"; mkdir -p "$tmp/r"
deploy_seed_mla "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "deploy_seed_mla retries a transient download failure"
assert_eq "2" "$(cat "$tmp/in")" "installer called twice"
rm -f "$tmp/in"
deploy_usercluster_mla "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1
assert_eq "2" "$(cat "$tmp/in")" "deploy_usercluster_mla too"
rm -f "$tmp/in"
deploy_master "$inst" /charts /kc "$tmp/r" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "deploy_master retries too"
assert_eq "2" "$(cat "$tmp/in")" "master installer called twice"

rm -rf "$tmp"
finish
