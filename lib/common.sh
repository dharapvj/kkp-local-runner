#! /bin/bash
# Shared helpers. Meant to be sourced.

echodate() {
  echo "[$(date '+%m-%d %H:%M:%S')] $*"
}

# retry <tries> <cmd...>: runs cmd until it succeeds, sleeping ${RETRY_SLEEP:-5}s between
# attempts; returns 1 after <tries> failures.
retry() {
  local tries=$1
  shift
  local i=0
  until "$@"; do
    i=$((i + 1))
    if [ "$i" -ge "$tries" ]; then
      echodate "Command failed after ${tries} attempts: $*"
      return 1
    fi
    echodate "Attempt ${i}/${tries} failed, retrying in ${RETRY_SLEEP:-5}s: $*"
    sleep "${RETRY_SLEEP:-5}"
  done
}

# kkp_cmd <args...>: how to type a follow-up command in a message. A run that was started through
# `./kkp-local.sh remote <host> ...` has KKP_REMOTE_HOST set, and the command must then be the remote form
# (the user copies it from the message and runs it on their own machine).
kkp_cmd() {
  if [ -n "${KKP_REMOTE_HOST:-}" ]; then
    printf './kkp-local.sh remote %s %s' "$KKP_REMOTE_HOST" "$*"
  else
    printf './kkp-local.sh %s' "$*"
  fi
}

# require_bins <bin...>: returns 1 naming the first binary not on PATH.
require_bins() {
  local bin
  for bin in "$@"; do
    if ! command -v "$bin" >/dev/null 2>&1; then
      echodate "Error: '${bin}' is not installed/on PATH."
      return 1
    fi
  done
}

# hand_back_ownership <user> <path...>: after running as root via sudo, gives
# existing paths back to the invoking user (user and primary group). No-op when
# <user> is empty (not started through sudo).
hand_back_ownership() {
  local user="$1" path group
  shift
  [ -n "$user" ] || return 0
  group="$(id -gn "$user")"
  for path in "$@"; do
    [ -e "$path" ] && chown -R "${user}:${group}" "$path"
  done
  return 0
}

# is_transient_error <logfile>: the output looks like network trouble (worth retrying),
# not like a real chart/config error (which would fail the same way every time).
is_transient_error() {
  grep -qiE 'context deadline exceeded|Client\.Timeout|i/o timeout|connection reset|connection refused|TLS handshake timeout|no such host|server misbehaving|unexpected EOF|temporary failure|toomanyrequests|HTTP status 5[0-9][0-9]|Service Unavailable|cannot be reached|Operation timed out|Connection timed out|returned error: 5[0-9][0-9]|Could not resolve host|SSL_connect|Empty reply from server' "$1"
}

# retry_transient <label> <command...>: runs the command (output streams through), retrying
# when it failed with a transient network error. INSTALL_RETRIES attempts in total
# (default 3), INSTALL_RETRY_SLEEP seconds (default 15) times the attempt number between them.
retry_transient() {
  local label="$1" max="${INSTALL_RETRIES:-3}" attempt=1 rc log wait errexit=0
  shift
  log="$(mktemp)"
  [[ $- == *e* ]] && errexit=1
  while :; do
    # the command's own status, whatever pipefail/errexit say about the pipeline
    set +e
    "$@" 2>&1 | tee "$log"
    rc="${PIPESTATUS[0]}"
    [ "$errexit" = 1 ] && set -e
    [ "$rc" -ne 0 ] || break
    if ! is_transient_error "$log"; then
      break
    fi
    if [ "$attempt" -ge "$max" ]; then
      echodate "Error: ${label} failed with a network error on all ${max} attempts; giving up."
      break
    fi
    wait=$(( ${INSTALL_RETRY_SLEEP:-15} * attempt ))
    attempt=$((attempt + 1))
    echodate "Transient network error in ${label}; retrying (attempt ${attempt}/${max}) in ${wait}s."
    sleep "$wait"
  done
  rm -f "$log"
  return "$rc"
}
