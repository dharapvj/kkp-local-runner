#! /bin/bash
# shellcheck disable=SC2034,SC2016,SC2088
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/../lib/common.sh"
source "$(dirname "$0")/../lib/remote.sh"

tmp="$(mktemp -d)"
stubs="$tmp/stubs"; mkdir -p "$stubs"
for b in rsync scp; do
  printf '#!/bin/sh\nprintf "%%s" "%s"  >> "%s/calls"\nfor a in "$@"; do printf "|%%s" "$a" >> "%s/calls"; done\necho >> "%s/calls"\n' "$b" "$tmp" "$tmp" "$tmp" >"$stubs/$b"
  chmod +x "$stubs/$b"
done
cat >"$stubs/ssh" <<EOT
#!/bin/sh
printf "ssh" >> "$tmp/calls"
for a in "\$@"; do printf "|%s" "\$a" >> "$tmp/calls"; done
echo >> "$tmp/calls"
case "\$*" in
  *"kkp-dir-check"*) exit \${MARKER_RC:-0} ;;
  *"tmux has-session"*) exit \${HAS_SESSION_RC:-1} ;;
  *"command -v tmux"*) exit \${HOST_TMUX_RC:-0} ;;
  *"command -v rsync"*) exit \${HOST_RSYNC_RC:-0} ;;
  *"tar -C"*) cat >/dev/null ;;
esac
exit 0
EOT
chmod +x "$stubs/ssh"
export PATH="$stubs:$PATH"
calls() { cat "$tmp/calls" 2>/dev/null; }
reset() { rm -f "$tmp/calls"; }

# a fake repo with secrets whose VALUES must never appear in any argv
export ROOT="$tmp/repo"; mkdir -p "$ROOT/secrets" "$ROOT/custom"
echo "DEX_STATIC_PASSWORD_HASH='TOPSECRETVALUE'" >"$ROOT/secrets/secrets.env"; chmod 600 "$ROOT/secrets/secrets.env"
echo "VERSION=v2.31.4" >"$ROOT/config.env"
echo "x: 1" >"$ROOT/custom/10-a.yaml"
echo '{"auths":{"quay.io/kubermatic":{"auth":"TOPSECRETVALUE"}}}' >"$ROOT/secrets/imagepullsecret.json"; chmod 600 "$ROOT/secrets/imagepullsecret.json"
echo "spec: {x: TOPSECRETVALUE}" >"$ROOT/secrets/kubermatic-overlay.yaml"; chmod 600 "$ROOT/secrets/kubermatic-overlay.yaml"
export REMOTE_DIR="~/kkp-local-runner"

# --- validation
assert_ok "plain host" valid_remote_host kkp-box
assert_ok "user@host.domain" valid_remote_host user@box-1.example.com
for h in "a b" '$(touch x)' ';ls' '-oProxyCommand=x' '' 'a|b' 'a&b'; do
  assert_fail "host '${h}' rejected" valid_remote_host "$h"
done
assert_ok "dir ~/x" valid_remote_dir '~/kkp-local-runner'
assert_ok "absolute dir with two components" valid_remote_dir /opt/kkp-local-runner
assert_ok "nested home dir" valid_remote_dir '~/a/b'
for d in '../x' 'a b' '-x' '$(x)' 'a;b' '' '/' '~' '~/' '.' './' '~root' '~/.' '/etc' '/home' '~-' '~/..' 'relative/dir'; do
  assert_fail "dir '${d}' rejected" valid_remote_dir "$d"
done
assert_ok "long: up" remote_is_long up
assert_ok "long: prereqs install" remote_is_long prereqs install
assert_ok "long: usercluster create" remote_is_long usercluster create demo
assert_fail "short: status" remote_is_long status
assert_fail "short: prereqs check" remote_is_long prereqs check

# I2: ssh options that mean something else to scp are refused; -oPort works everywhere
reset
REMOTE_SSH_OPTS="-p 22" remote_run kkp-box status >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "-p refused (scp reads it as preserve-times)"
assert_eq "" "$(calls)" "nothing ran for -p"
reset
REMOTE_SSH_OPTS="-oPort=22 -oIdentityFile=~/.ssh/id_ed25519" remote_run kkp-box status >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "-oPort / -oIdentityFile accepted"
assert_contains "$(calls)" "-oPort=22" "option passed to ssh/scp/rsync"
assert_contains "$(grep -c example "$(dirname "$0")/../config.env.example" >/dev/null; grep REMOTE_DIR "$(dirname "$0")/../config.env.example")" "'~/kkp-local-runner'" "config example quotes the tilde (I3)"

# connection sharing: ONE authentication for all ssh/scp/rsync calls (no passphrase per call)
export KKP_SSH_CONTROL_DIR="$tmp/ctl"
reset
out="$(remote_run kkp-box status 2>&1)"
c="$(calls)"
assert_contains "$c" "-oControlMaster=auto" "ControlMaster enabled"
assert_contains "$c" "-oControlPersist=" "master connection persists between calls"
assert_contains "$c" "-oControlPath=$tmp/ctl/%C" "control socket in the private dir"
assert_eq "700" "$(stat -c %a "$tmp/ctl")" "control dir is mode 700"
assert_eq "ssh|-oControlMaster=auto|-oControlPersist=10m|-oControlPath=$tmp/ctl/%C|kkp-box|true" "$(head -n1 <<<"$c")" "the very first call opens the shared connection"
assert_contains "$out" "passphrase" "the user is told a passphrase prompt may follow"
assert_eq "0" "$(grep -v ControlPath <<<"$c" | grep -cE '^(ssh|scp|rsync)')" "every ssh/scp/rsync call carries the sharing options"
assert_contains "$(grep '^rsync' <<<"$c")" "ControlPath" "rsync's inner ssh shares the connection too"
reset; REMOTE_SSH_MUX=false remote_run kkp-box status >/dev/null 2>&1
assert_eq "0" "$(calls | grep -c ControlMaster)" "REMOTE_SSH_MUX=false turns sharing off"
assert_eq "0" "$(calls | head -n1 | grep -c '|true$')" "no connect step without sharing"

# --- hostile input never reaches ssh/rsync/scp
reset
for h in "a b" '$(touch x)' ';ls' '-oProxyCommand=x'; do
  remote_run "$h" status >/dev/null 2>&1
done
REMOTE_DIR='../x' remote_run kkp-box status >/dev/null 2>&1
REMOTE_SSH_OPTS='-oProxyCommand=evil;x' remote_run kkp-box status >/dev/null 2>&1
remote_run kkp-box 'up;rm' >/dev/null 2>&1
assert_eq "" "$(calls)" "no ssh/rsync/scp ran for hostile host, dir, ssh opts or command"

# --- sync: excludes, secrets by scp only, mode 600, nothing secret in argv
reset
remote_run kkp-box status >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "status over remote succeeds"
c="$(calls)"
for ex in .git .cache .rendered '*kubeconfig*' secrets/ config.env custom/ remote/ logs/; do
  assert_contains "$c" "--exclude=${ex}" "rsync excludes ${ex}"
done
assert_contains "$c" "scp|" "scp is used"
assert_contains "$c" "secrets/secrets.env" "secrets.env copied by scp"
assert_contains "$c" "config.env" "config.env copied by scp"
assert_contains "$c" "chmod 600" "files are chmod 600 on the host"
assert_eq "0" "$(grep -c TOPSECRETVALUE <<<"$c")" "secret VALUES never appear in any argv"
assert_eq "0" "$(grep '^rsync' <<<"$c" | grep -c 'secrets.env')" "rsync itself never carries secrets.env"
assert_contains "$c" "kkp-box:" "target host used"

# --- EE: the pull secret and the overlay travel like secrets.env (scp, private), and stale ones are removed
assert_contains "$c" "secrets/imagepullsecret.json" "imagepullsecret.json copied by scp"
assert_contains "$c" "secrets/kubermatic-overlay.yaml" "kubermatic-overlay.yaml copied by scp"
assert_eq "0" "$(grep '^rsync' <<<"$c" | grep -c 'imagepullsecret\|kubermatic-overlay')" "rsync never carries them"
rm -f "$ROOT/secrets/imagepullsecret.json" "$ROOT/secrets/kubermatic-overlay.yaml"; reset
remote_run kkp-box status >/dev/null 2>&1
assert_contains "$(calls)" "rm -f" "files deleted locally are removed on the host too"
assert_contains "$(calls | grep 'rm -f')" "imagepullsecret.json" "including the EE pull secret"
echo '{"auths":{"quay.io/kubermatic":{"auth":"TOPSECRETVALUE"}}}' >"$ROOT/secrets/imagepullsecret.json"; chmod 600 "$ROOT/secrets/imagepullsecret.json"
echo "spec: {x: TOPSECRETVALUE}" >"$ROOT/secrets/kubermatic-overlay.yaml"; chmod 600 "$ROOT/secrets/kubermatic-overlay.yaml"

# the tar fallback must not carry (or clobber) the host's logs either
printf '#!/bin/sh\necho "$@" > "%s/tar.args"\n' "$tmp" >"$stubs/tar"; chmod +x "$stubs/tar"
reset; HOST_RSYNC_RC=1 remote_run kkp-box status >/dev/null 2>&1
assert_contains "$(cat "$tmp/tar.args")" "--exclude=logs" "tar fallback excludes the host's logs"
assert_contains "$(cat "$tmp/tar.args")" "--exclude=secrets" "and still the secrets"
rm -f "$stubs/tar"

# the run on the host knows which host it came from (so its messages can print copy-pasteable commands)
reset; remote_run kkp-box up >/dev/null 2>&1
assert_contains "$(calls)" "KKP_REMOTE_HOST=kkp-box" "tmux run: KKP_REMOTE_HOST is set"
reset; remote_run kkp-box status >/dev/null 2>&1
assert_contains "$(calls)" "KKP_REMOTE_HOST=kkp-box" "short run: KKP_REMOTE_HOST is set"
reset; HOST_TMUX_RC=1 remote_run kkp-box prereqs install >/dev/null 2>&1
assert_contains "$(calls)" "KKP_REMOTE_HOST=kkp-box" "no-tmux fallback: KKP_REMOTE_HOST is set"

# --- long vs short commands
reset; remote_run kkp-box up >/dev/null 2>&1
c="$(calls)"
assert_contains "$c" "tmux -u new-session -s kkp" "up runs inside tmux in UTF-8 mode (-u)"
assert_contains "$c" "LANG=C.UTF-8" "a UTF-8 locale is forced (servers often have none, which turns emoji into underscores)"
assert_contains "$c" "LC_ALL=C.UTF-8" "LC_ALL too"
assert_contains "$c" "./kkp-local.sh up" "up command passed through"
assert_contains "$c" "scripts/run-logged.sh logs ./kkp-local.sh up" "long runs are logged to ~/kkp-local-runner/logs (survives the tmux session)"
assert_contains "$c" "|-t|" "ssh -t for the sudo prompt"
reset; remote_run kkp-box status >/dev/null 2>&1
assert_eq "0" "$(calls | grep -c tmux)" "status does not use tmux"
assert_contains "$(calls)" "./kkp-local.sh status" "status passed through"
reset; remote_run kkp-box prereqs check >/dev/null 2>&1
assert_eq "0" "$(calls | grep -c tmux)" "prereqs check is a short command"
reset; remote_run kkp-box prereqs install >/dev/null 2>&1
assert_contains "$(calls)" "tmux -u new-session" "prereqs install runs in tmux"

# C2: --delete never runs into a directory that is not ours
reset
MARKER_RC=3 remote_run kkp-box status >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "non-empty foreign directory refused"
assert_eq "0" "$(calls | grep -c '^rsync')" "rsync --delete never ran against a foreign directory"
assert_eq "0" "$(calls | grep -c '^scp')" "no scp either"
reset; remote_run kkp-box status >/dev/null 2>&1
assert_contains "$(calls)" "kkp-dir-check" "directory check runs before the sync"

# I4: a running/finished tmux session is never silently reused
reset
HAS_SESSION_RC=0 remote_run kkp-box up >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "existing tmux session: up refused"
assert_eq "0" "$(calls | grep -c '^rsync')" "no sync over a running install"
reset
out="$(HAS_SESSION_RC=0 remote_run kkp-box up 2>&1)"
assert_contains "$out" "attach" "message points at attach"

# I5: bootstrap hosts without tmux or rsync
reset
HOST_TMUX_RC=1 remote_run kkp-box prereqs install >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "no tmux on the host: still runs (plain ssh -t)"
assert_eq "0" "$(calls | grep -c 'tmux -u new-session')" "no tmux session without tmux"
assert_contains "$(calls)" "LANG=C.UTF-8" "the foreground fallback also forces a UTF-8 locale"
assert_contains "$(calls)" "./kkp-local.sh prereqs install" "install command still runs"
reset
HOST_RSYNC_RC=1 remote_run kkp-box status >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "no rsync on the host: falls back to tar over ssh"
assert_eq "0" "$(calls | grep -c '^rsync')" "rsync not used"
assert_contains "$(calls)" "tar -C" "tar stream used"

# I8: custom/ and stale remote config never linger or stay readable
reset; remote_run kkp-box status >/dev/null 2>&1
assert_contains "$(calls)" "rm -rf" "stale remote custom/ removed before the copy"
assert_contains "$(calls)" "chmod -R go-rwx" "custom/ and secrets made private on the host"
rm -f "$ROOT/config.env"; reset; remote_run kkp-box status >/dev/null 2>&1
assert_contains "$(calls)" "rm -f" "a config.env deleted locally is removed on the host too"
echo "VERSION=v2.31.4" >"$ROOT/config.env"

# the foreground fallback (no tmux) is logged too; short commands are not
reset; HOST_TMUX_RC=1 remote_run kkp-box prereqs install >/dev/null 2>&1
assert_contains "$(calls)" "scripts/run-logged.sh logs ./kkp-local.sh prereqs install" "no-tmux fallback logs as well"
reset; remote_run kkp-box status >/dev/null 2>&1
assert_eq "0" "$(calls | grep -c run-logged)" "short commands (status) are not logged"

# remote log [N]: read the newest log without attaching
reset; remote_run kkp-box log >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "log works"
assert_contains "$(calls)" "tail -n 100" "default: the last 100 lines"
assert_contains "$(calls)" "logs/*.log" "of the newest log"
assert_eq "0" "$(calls | grep -c '^rsync')" "reading a log does not sync"
reset; remote_run kkp-box log 300 >/dev/null 2>&1
assert_contains "$(calls)" "tail -n 300" "N lines on request"
reset; remote_run kkp-box log 'abc' >/dev/null 2>&1; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "a non-numeric N is refused"
reset; remote_run kkp-box log '5;rm' >/dev/null 2>&1
assert_eq "" "$(calls)" "and nothing runs"

# fetch also brings the logs back
reset; remote_run kkp-box fetch >/dev/null 2>&1
assert_contains "$(calls)" "logs/*.log" "fetch copies the logs"
assert_eq "700" "$(stat -c %a "$ROOT/remote/kkp-box/logs")" "into a private local dir"

# --- attach, kubectl, fetch
reset; remote_run kkp-box attach >/dev/null 2>&1
assert_contains "$(calls)" "tmux -u attach -t kkp" "attach in UTF-8 mode"
assert_eq "0" "$(calls | grep -c rsync)" "attach does not sync"
reset; remote_run kkp-box kubectl get pods -A >/dev/null 2>&1
assert_contains "$(calls)" "kubectl --kubeconfig ./kkp-local-kubeconfig get pods -A" "kubectl runs on the host with its seed kubeconfig"
reset; remote_run kkp-box fetch >/dev/null 2>&1
assert_contains "$(calls)" "-admin.kubeconfig" "fetch copies admin kubeconfigs"
assert_eq "700" "$(stat -c %a "$ROOT/remote/kkp-box")" "fetched dir is mode 700"

rm -rf "$tmp"
finish
