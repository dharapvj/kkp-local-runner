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
