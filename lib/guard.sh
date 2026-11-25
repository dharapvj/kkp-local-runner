#! /bin/bash
# Refuses to proceed unless secret-bearing paths are covered by .gitignore
# (this repo is public). Meant to be sourced.

# assert_gitignored <repo_root> <path...>
assert_gitignored() {
  local root="$1" path rc=0
  shift
  # A copy that is not a git work tree (e.g. synced by `remote`, which excludes .git)
  # cannot commit anything, so there is nothing to guard.
  git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  for path in "$@"; do
    if ! git -C "$root" check-ignore -q "$path"; then
      echo "Error: '${path}' is not covered by .gitignore in ${root}; refusing to continue." >&2
      rc=1
    fi
  done
  return "$rc"
}
