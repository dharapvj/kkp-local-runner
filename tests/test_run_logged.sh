#! /bin/bash
source "$(dirname "$0")/lib.sh"
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"

cat >"$tmp/fake.sh" <<'EOT'
#!/bin/bash
echo "line one"
echo "to stderr" >&2
echo "line three: $*"
exit "${FAKE_EXIT:-0}"
EOT
chmod +x "$tmp/fake.sh"

# a failing command: output kept, exit status preserved, footer written
out="$(FAKE_EXIT=3 KKP_LOG_TS=20261126-101500 bash "$root/scripts/run-logged.sh" "$tmp/logs" "$tmp/fake.sh" up --yes 2>&1)"; rc=$?
assert_eq "3" "$rc" "the command's exit status is the script's exit status"
log="$tmp/logs/20261126-101500-up-yes.log"
assert_eq "yes" "$([ -f "$log" ] && echo yes || echo no)" "log file named <timestamp>-<command words>.log"
assert_contains "$(cat "$log")" "line one" "stdout captured"
assert_contains "$(cat "$log")" "to stderr" "stderr captured too (2>&1)"
assert_contains "$(cat "$log")" "line three: up --yes" "arguments reach the command"
assert_contains "$(cat "$log")" "[exit 3]" "an exit footer is written to the log"
assert_contains "$out" "line one" "the output is still shown live"
assert_contains "$out" "$log" "the log path is announced"
assert_eq "600" "$(stat -c %a "$log")" "log is private (it may hold hostnames/IPs)"
assert_eq "700" "$(stat -c %a "$tmp/logs")" "log dir is private"
assert_eq "$log" "$(readlink -f "$tmp/logs/latest.log")" "latest.log points at the newest run"

# success + a second run: both kept, latest moves
FAKE_EXIT=0 KKP_LOG_TS=20261126-101600 bash "$root/scripts/run-logged.sh" "$tmp/logs" "$tmp/fake.sh" prereqs check >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "success is propagated too"
assert_eq "2" "$(find "$tmp/logs" -name '2026*.log' | wc -l)" "earlier logs are never overwritten"
assert_eq "yes" "$([ -f "$tmp/logs/20261126-101600-prereqs-check.log" ] && echo yes || echo no)" "second log named after its command"
assert_contains "$(cat "$tmp/logs/latest.log")" "[exit 0]" "latest.log follows"

# hostile words never reach the file name
KKP_LOG_TS=20261126-101700 bash "$root/scripts/run-logged.sh" "$tmp/logs" "$tmp/fake.sh" 'a/../b;c d' >/dev/null 2>&1
assert_eq "0" "$(find "$tmp/logs" -name '*..*' -o -name '*;*' | wc -l)" "the slug only keeps [a-z0-9-]"
assert_eq "yes" "$([ -f "$tmp/logs/20261126-101700-a-b-c-d.log" ] && echo yes || echo no)" "sanitised name"

# colors only decorate the display: the LOG FILE stays plain text
cat >"$tmp/fake2.sh" <<'EOT'
#!/bin/bash
echo "Error: something failed"
echo "WARNING: careful"
echo "fine"
EOT
chmod +x "$tmp/fake2.sh"
out="$(KKP_COLOR=always KKP_LOG_TS=20261126-102000 bash "$root/scripts/run-logged.sh" "$tmp/logs" "$tmp/fake2.sh" color 2>&1)"
assert_contains "$out" $'\033[1;31m' "the displayed output has color"
assert_eq "0" "$(grep -c $'\033' "$tmp/logs/20261126-102000-color.log")" "but the log file has no escape codes"
assert_contains "$(cat "$tmp/logs/20261126-102000-color.log")" "Error: something failed" "the log still has the text"
out="$(KKP_COLOR=never KKP_LOG_TS=20261126-102100 bash "$root/scripts/run-logged.sh" "$tmp/logs" "$tmp/fake2.sh" nocolor 2>&1)"
assert_eq "0" "$(grep -c $'\033' <<<"$out")" "KKP_COLOR=never: plain display"
FAKE_EXIT=4 KKP_COLOR=always KKP_LOG_TS=20261126-102200 bash "$root/scripts/run-logged.sh" "$tmp/logs" "$tmp/fake.sh" rc >/dev/null 2>&1
assert_eq "4" "$?" "the command's exit status survives the color filter"

# no command: usage error, nothing created
out="$(bash "$root/scripts/run-logged.sh" "$tmp/none" 2>&1)"; rc=$?
assert_eq "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "no command is an error"
assert_eq "no" "$([ -d "$tmp/none" ] && echo yes || echo no)" "and creates nothing"

# works when started from zsh (the pipeline status handling is bash-specific, so the script pins bash)
if command -v zsh >/dev/null; then
  FAKE_EXIT=5 KKP_LOG_TS=20261126-101800 zsh -c "bash '$root/scripts/run-logged.sh' '$tmp/logs' '$tmp/fake.sh' z" >/dev/null 2>&1; rc=$?
  assert_eq "5" "$rc" "exit status survives when started from zsh"
fi
# kkp-local.sh is asked to authenticate sudo BEFORE the output is piped (the prompt would be held back there);
# other programs are not
mkdir -p "$tmp/kk"; printf '#!/bin/bash\necho "ARGS $*" >> "%s/kk/calls"\n' "$tmp" >"$tmp/kk/kkp-local.sh"; chmod +x "$tmp/kk/kkp-local.sh"
bash "$root/scripts/run-logged.sh" "$tmp/logs2" "$tmp/kk/kkp-local.sh" up >/dev/null 2>&1
assert_eq "ARGS --sudo-preauth up" "$(head -n1 "$tmp/kk/calls")" "kkp-local.sh: sudo pre-auth runs first"
assert_eq "ARGS up" "$(sed -n 2p "$tmp/kk/calls")" "then the real command"
rm -rf "$tmp"
finish
