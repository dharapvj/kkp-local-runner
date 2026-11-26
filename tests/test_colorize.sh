#! /bin/bash
source "$(dirname "$0")/lib.sh"
root="$(cd "$(dirname "$0")/.." && pwd)"
ESC=$'\033'
RED="${ESC}[1;31m"; YEL="${ESC}[1;33m"; GRN="${ESC}[32m"; OFF="${ESC}[0m"
col() { KKP_COLOR=always bash "$root/scripts/colorize.sh"; }

out="$(printf '%s\n' \
  '[11-26 10:00:00] Error: no cluster found' \
  'time="2026" level=error msg="boom"' \
  'FAIL: kind - missing' \
  'Error from server (Forbidden): nope' \
  '❌ Operation failed' \
  '[11-26 10:00:00] WARNING: bpffs not mounted' \
  'WARN: inotify - low' \
  'time="x" level=warning msg="careful"' \
  'ok: binaries - present' \
  '✅ Success.' \
  'just a normal line' \
  '[seed-mla] Deploying Grafana' | col)"
line() { sed -n "${1}p" <<<"$out"; }
assert_eq "${RED}[11-26 10:00:00] Error: no cluster found${OFF}" "$(line 1)" "Error: is red (whole line)"
assert_contains "$(line 2)" "${RED}" "level=error is red"
assert_contains "$(line 3)" "${RED}" "FAIL: is red"
assert_contains "$(line 4)" "${RED}" "kubectl 'Error from server' is red"
assert_contains "$(line 5)" "${RED}" "❌ is red"
assert_contains "$(line 6)" "${YEL}" "WARNING: is yellow"
assert_contains "$(line 7)" "${YEL}" "WARN: is yellow"
assert_contains "$(line 8)" "${YEL}" "level=warning is yellow"
assert_contains "$(line 9)" "${GRN}" "ok: is green"
assert_contains "$(line 10)" "${GRN}" "✅ is green"
assert_eq "just a normal line" "$(line 11)" "ordinary lines are untouched (no escape codes at all)"
assert_eq "[seed-mla] Deploying Grafana" "$(line 12)" "prefixed ordinary lines too"
assert_eq "12" "$(wc -l <<<"$out" | tr -d ' ')" "one output line per input line"

# an error word that is not an error report must not light up
out="$(printf '%s\n' 'no errors found' 'Terror of the deep' 'errorless run' | col)"
assert_eq "0" "$(grep -c "$ESC" <<<"$out")" "no false positives on words merely containing 'error'"

# switches: NO_COLOR and KKP_COLOR=never pass everything through unchanged
assert_eq "Error: x" "$(echo 'Error: x' | NO_COLOR=1 KKP_COLOR=always bash "$root/scripts/colorize.sh")" "NO_COLOR wins"
assert_eq "Error: x" "$(echo 'Error: x' | KKP_COLOR=never bash "$root/scripts/colorize.sh")" "KKP_COLOR=never passes through"
# a final line without a newline is not lost
assert_contains "$(printf 'Error: last' | col)" "Error: last" "a last line without newline is kept"

# streaming: a line must come out before the input ends (live output, not buffered to the end)
start="$(date +%s)"
{ echo 'Error: early'; sleep 2; } | KKP_COLOR=always bash "$root/scripts/colorize.sh" | { read -r _; echo "$(( $(date +%s) - start ))" >"$(dirname "$0")/.lat.$$"; cat >/dev/null; }
assert_eq "1" "$([ "$(cat "$(dirname "$0")/.lat.$$")" -le 1 ] && echo 1 || echo 0)" "lines are flushed immediately (live output)"
rm -f "$(dirname "$0")/.lat.$$"
finish
