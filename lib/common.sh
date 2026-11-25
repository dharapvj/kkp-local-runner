#! /bin/bash
# Shared helpers. Meant to be sourced.

echodate() {
  echo "[$(date '+%m-%d %H:%M:%S')] $*"
}

# retry <tries> <cmd...>: runs cmd until it succeeds, sleeping 5s between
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
    echodate "Attempt ${i}/${tries} failed, retrying in 5s: $*"
    sleep 5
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
