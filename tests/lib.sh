#! /bin/bash
# Minimal assertion helpers for tests/test_*.sh. Source, don't execute.

FAILED=0

assert_eq() {
  local expected="$1" actual="$2" label="$3"
  if [ "$expected" = "$actual" ]; then
    echo "  ok: ${label}"
  else
    echo "  FAIL: ${label} (expected '${expected}', got '${actual}')"
    FAILED=1
  fi
}

# Passes when the given command exits non-zero.
assert_fail() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "  FAIL: ${label} (command succeeded, expected failure)"
    FAILED=1
  else
    echo "  ok: ${label}"
  fi
}

assert_ok() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "  ok: ${label}"
  else
    echo "  FAIL: ${label} (command failed)"
    FAILED=1
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if grep -qF -- "$needle" <<<"$haystack"; then
    echo "  ok: ${label}"
  else
    echo "  FAIL: ${label} (missing '${needle}')"
    FAILED=1
  fi
}

finish() {
  exit "$FAILED"
}
