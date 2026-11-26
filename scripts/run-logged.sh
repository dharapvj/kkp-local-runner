#!/bin/bash
#
# run-logged.sh <log_dir> <command> [args...]
#
# Runs the command with its output (stdout and stderr) shown live AND appended to
# <log_dir>/<timestamp>-<command words>.log, keeps latest.log pointing at the newest, writes an
# "[exit N]" footer, and exits with the command's own status. Used for every long remote run so the
# log survives the tmux session. Always runs under bash (pipeline status handling).
#   bash scripts/run-logged.sh logs ./kkp-local.sh up
set -uo pipefail
umask 077

if [ $# -lt 2 ]; then
  echo "Usage: $0 <log_dir> <command> [args...]" >&2
  exit 1
fi
dir="$1"
shift
prog="$1"
shift

# the slug: the command's arguments (not the program path), reduced to [a-z0-9-]
slug="$(printf '%s' "$*" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//' | cut -c1-40)"
[ -n "$slug" ] || slug="run"
ts="${KKP_LOG_TS:-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$dir" && chmod 700 "$dir" || exit 1
log="${dir}/${ts}-${slug}.log"
ln -sfn "$(basename "$log")" "${dir}/latest.log"

# colours decorate the DISPLAY only; the log file stays plain text
cdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
use_color=0
if [ -z "${NO_COLOR:-}" ] && [ "${KKP_COLOR:-auto}" != never ] && { [ -t 1 ] || [ "${KKP_COLOR:-}" = always ]; }; then
  use_color=1
fi
display() { if [ "$use_color" = 1 ]; then bash "${cdir}/colorize.sh"; else cat; fi; }

# kkp-local.sh: have sudo's password prompt asked now, on the terminal; behind the pipes below it would not show
if [ "$(basename "$prog")" = kkp-local.sh ]; then
  "$prog" --sudo-preauth "$@" || exit 1
fi

echo "Logging to ${log}" | tee -a "$log" | display
"$prog" "$@" 2>&1 | tee -a "$log" | display
rc="${PIPESTATUS[0]}"
echo "[exit ${rc}]" | tee -a "$log" | display
exit "$rc"
