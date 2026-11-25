#! /bin/bash
# shellcheck disable=SC2029  # remote words/dirs are validated and meant to expand client-side
# Run kkp-local.sh on another machine over SSH. Meant to be sourced; requires
# lib/common.sh and $ROOT (repo root). Secrets travel only by scp (never in argv or
# git). Every value that ends up in a remote command line is validated first.
#   remote_run <host> <command...>   sync the repo + config, run kkp-local.sh <command...> there
#   remote_run <host> attach         reattach to the tmux session of a long run
#   remote_run <host> fetch          copy *-admin.kubeconfig back to ./remote/<host>/
#   remote_run <host> kubectl ...    run kubectl on the host with its seed kubeconfig

valid_remote_host() {
  [[ "$1" =~ ^[A-Za-z0-9._@][A-Za-z0-9._@-]*$ ]]
}

valid_remote_dir() {
  [[ "$1" =~ ^[A-Za-z0-9._~/][A-Za-z0-9._~/-]*$ ]] && [[ "$1" != *..* ]]
}

# a word of a remote command or an ssh option: no whitespace/shell metacharacters
_valid_remote_word() {
  [[ "$1" =~ ^[A-Za-z0-9._=:/@,+~-]+$ ]]
}

# remote_is_long <command...>: runs that take minutes and need sudo/tmux
remote_is_long() {
  case "${1:-}" in
    up) return 0 ;;
    prereqs) [ "${2:-}" = install ] ;;
    usercluster) [ "${2:-}" = create ] || [ "${2:-}" = join ] ;;
    *) return 1 ;;
  esac
}

# _remote_opts: fills REMOTE_OPTS from $REMOTE_SSH_OPTS (word-split, each word validated)
_remote_opts() {
  local w
  REMOTE_OPTS=()
  # shellcheck disable=SC2086  # word-splitting REMOTE_SSH_OPTS is intended
  for w in ${REMOTE_SSH_OPTS:-}; do
    _valid_remote_word "$w" || { echo "Error: invalid REMOTE_SSH_OPTS word '${w}'." >&2; return 1; }
    REMOTE_OPTS+=("$w")
  done
}

# remote_sync <host>: repo by rsync (without secrets/config), secrets and config by scp, mode 600.
remote_sync() {
  local host="$1" dir="$REMOTE_DIR"
  local -a excludes=(--exclude=.git --exclude=.cache --exclude=.rendered '--exclude=*kubeconfig*'
    --exclude=secrets/ --exclude=config.env --exclude=custom/ --exclude=remote/ --exclude=.superpowers)
  echodate "Syncing the repo to ${host}:${dir}."
  rsync -az --delete -e "ssh ${REMOTE_OPTS[*]}" "${excludes[@]}" "${ROOT}/" "${host}:${dir}/" || return 1
  ssh "${REMOTE_OPTS[@]}" "$host" "mkdir -p ${dir}/secrets && chmod 700 ${dir}/secrets" || return 1
  [ ! -f "${ROOT}/secrets/secrets.env" ] || scp "${REMOTE_OPTS[@]}" "${ROOT}/secrets/secrets.env" "${host}:${dir}/secrets/secrets.env" || return 1
  [ ! -f "${ROOT}/config.env" ] || scp "${REMOTE_OPTS[@]}" "${ROOT}/config.env" "${host}:${dir}/config.env" || return 1
  [ ! -d "${ROOT}/custom" ] || scp -r "${REMOTE_OPTS[@]}" "${ROOT}/custom" "${host}:${dir}/" || return 1
  ssh "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && chmod 600 secrets/secrets.env config.env 2>/dev/null; true"
}

remote_fetch() {
  local host="$1" dir="$REMOTE_DIR" out="${ROOT}/remote/${1}"
  mkdir -p "$out" && chmod 700 "$out" || return 1
  scp "${REMOTE_OPTS[@]}" "${host}:${dir}/*-admin.kubeconfig" "${out}/" || echodate "No admin kubeconfigs found on ${host} (no user cluster joined yet?)."
  chmod 600 "$out"/*-admin.kubeconfig 2>/dev/null || true
  echodate "Fetched into ${out}/ (use: kubectl --kubeconfig ${out}/<name>-admin.kubeconfig ...)."
}

remote_run() {
  local host="${1:-}" w session="${REMOTE_TMUX_SESSION:-kkp}" dir
  shift || true
  valid_remote_host "$host" || { echo "Error: invalid host '${host}'." >&2; return 1; }
  dir="${REMOTE_DIR:-~/kkp-local-runner}"
  REMOTE_DIR="$dir"
  valid_remote_dir "$dir" || { echo "Error: invalid REMOTE_DIR '${dir}'." >&2; return 1; }
  [[ "$session" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Error: invalid REMOTE_TMUX_SESSION." >&2; return 1; }
  [ $# -gt 0 ] || { echo "Error: no command given for remote." >&2; return 1; }
  _remote_opts || return 1
  for w in "$@"; do
    _valid_remote_word "$w" || { echo "Error: invalid character in remote command word '${w}'." >&2; return 1; }
  done

  case "$1" in
    attach)
      ssh -t "${REMOTE_OPTS[@]}" "$host" "tmux attach -t ${session}"
      return
      ;;
    fetch)
      remote_fetch "$host"
      return
      ;;
    kubectl)
      shift
      ssh -t "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && kubectl --kubeconfig ./kkp-local-kubeconfig $*"
      return
      ;;
  esac

  remote_sync "$host" || return 1
  if remote_is_long "$@"; then
    # tmux keeps the run alive if the SSH connection drops; the sudo prompt appears in the session
    ssh -t "${REMOTE_OPTS[@]}" "$host" "tmux new-session -A -s ${session} 'cd ${dir} && ./kkp-local.sh $*; echo \"[exit \$?] press Enter\"; read'"
  else
    ssh -t "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && ./kkp-local.sh $*"
  fi
}
