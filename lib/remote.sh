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

# valid_remote_dir <d>: `~/<name>...` or an absolute path with at least two components
# (never `/`, `~`, `.`, `~user`, `/etc`): the sync runs rsync --delete into it.
valid_remote_dir() {
  [[ "$1" =~ ^[A-Za-z0-9._~/-]+$ ]] || return 1
  [[ "$1" != *..* ]] || return 1
  [[ "$1" =~ ^~/[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] && return 0
  [[ "$1" =~ ^/[A-Za-z0-9_.-]+/[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] && return 0
  return 1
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
    case "$w" in
      -p | -P) echo "Error: use -oPort=N instead of ${w} in REMOTE_SSH_OPTS (ssh, scp and rsync disagree on -p/-P)." >&2; return 1 ;;
    esac
    REMOTE_OPTS+=("$w")
  done
}

# _remote_mux_opts: share ONE ssh connection between every ssh/scp/rsync call, so a key
# passphrase (or 2FA prompt) is asked once instead of once per call. Disabled with
# REMOTE_SSH_MUX=false. Sets REMOTE_MUX=1 when active.
_remote_mux_opts() {
  local dir="${KKP_SSH_CONTROL_DIR:-${XDG_RUNTIME_DIR:-/tmp}/kkp-local-ssh-$(id -u)}"
  REMOTE_MUX=0
  [ "${REMOTE_SSH_MUX:-true}" != false ] || return 0
  if ! [[ "$dir" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
    echodate "WARNING: control socket directory '${dir}' has unsupported characters; not sharing the ssh connection."
    return 0
  fi
  mkdir -p "$dir" && chmod 700 "$dir" || return 0
  if [ "$(stat -c %u "$dir")" != "$(id -u)" ] || [ "$(stat -c %a "$dir")" != 700 ]; then
    echodate "WARNING: ${dir} is not private (owner/mode 700); not sharing the ssh connection."
    return 0
  fi
  REMOTE_OPTS+=(-oControlMaster=auto -oControlPersist=10m "-oControlPath=${dir}/%C")
  REMOTE_MUX=1
}

# remote_connect <host>: opens the shared connection up front, with a message, so the
# one passphrase prompt is expected instead of appearing in the middle of a sync.
remote_connect() {
  [ "${REMOTE_MUX:-0}" = 1 ] || return 0
  echodate "Opening the SSH connection to ${1} (a key passphrase prompt may appear once; running ssh-add beforehand avoids it)."
  ssh "${REMOTE_OPTS[@]}" "$1" true
}

# remote_sync <host>: repo by rsync (tar over ssh when the host has no rsync yet), without
# secrets/config; secrets, config and custom/ by scp, private on the host.
remote_sync() {
  local host="$1" dir="$REMOTE_DIR" rc=0
  local -a excludes=(--exclude=.git --exclude=.cache --exclude=.rendered '--exclude=*kubeconfig*'
    --exclude=secrets/ --exclude=config.env --exclude=custom/ --exclude=remote/ --exclude=logs/ --exclude=.superpowers)
  echodate "Syncing the repo to ${host}:${dir}."

  # rsync --delete / tar must never run into a directory that is not a runner checkout
  ssh "${REMOTE_OPTS[@]}" "$host" ": kkp-dir-check; d=${dir}; if [ -d \"\$d\" ] && [ -n \"\$(ls -A \"\$d\" 2>/dev/null)\" ] && [ ! -f \"\$d/kkp-local.sh\" ]; then exit 3; fi" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "Error: ${host}:${dir} exists, is not empty and is not a kkp-local-runner checkout; refusing to sync into it. Pick another REMOTE_DIR." >&2
    return 1
  fi

  if ssh "${REMOTE_OPTS[@]}" "$host" "command -v rsync >/dev/null 2>&1"; then
    rsync -az --delete -e "ssh ${REMOTE_OPTS[*]}" "${excludes[@]}" "${ROOT}/" "${host}:${dir}/" || return 1
  else
    echodate "WARNING: no rsync on ${host}; copying with tar (files deleted locally are not removed there). prereqs install adds rsync."
    tar -C "$ROOT" --exclude=.git --exclude=.cache --exclude=.rendered '--exclude=*kubeconfig*' \
      --exclude=secrets --exclude=config.env --exclude=custom --exclude=remote --exclude=logs --exclude=.superpowers -cf - . \
      | ssh "${REMOTE_OPTS[@]}" "$host" "mkdir -p ${dir} && tar -C ${dir} -xf -" || return 1
  fi

  ssh "${REMOTE_OPTS[@]}" "$host" "mkdir -p ${dir}/secrets && chmod 700 ${dir}/secrets && rm -rf ${dir}/custom" || return 1
  if [ -f "${ROOT}/secrets/secrets.env" ]; then
    scp "${REMOTE_OPTS[@]}" "${ROOT}/secrets/secrets.env" "${host}:${dir}/secrets/secrets.env" || return 1
  else
    ssh "${REMOTE_OPTS[@]}" "$host" "rm -f ${dir}/secrets/secrets.env" || return 1
  fi
  # EE: the pull secret and the optional KubermaticConfiguration overlay travel like secrets.env
  local ee
  for ee in imagepullsecret.json kubermatic-overlay.yaml; do
    if [ -f "${ROOT}/secrets/${ee}" ]; then
      scp "${REMOTE_OPTS[@]}" "${ROOT}/secrets/${ee}" "${host}:${dir}/secrets/${ee}" || return 1
    else
      ssh "${REMOTE_OPTS[@]}" "$host" "rm -f ${dir}/secrets/${ee}" || return 1
    fi
  done
  if [ -f "${ROOT}/config.env" ]; then
    scp "${REMOTE_OPTS[@]}" "${ROOT}/config.env" "${host}:${dir}/config.env" || return 1
  else
    ssh "${REMOTE_OPTS[@]}" "$host" "rm -f ${dir}/config.env" || return 1
  fi
  [ ! -d "${ROOT}/custom" ] || scp -r "${REMOTE_OPTS[@]}" "${ROOT}/custom" "${host}:${dir}/" || return 1
  ssh "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && chmod -R go-rwx secrets custom 2>/dev/null; chmod 600 secrets/secrets.env config.env 2>/dev/null; true"
}

remote_fetch() {
  local host="$1" dir="$REMOTE_DIR" out="${ROOT}/remote/${1}"
  mkdir -p "$out" && chmod 700 "$out" || return 1
  # list first, so the outcome is explicit: which kubeconfigs exist there, whether they are readable, what was copied
  local listing f
  listing="$(ssh "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && ls -l *-admin.kubeconfig 2>&1; true")" || listing=""
  if [[ "$listing" != *-admin.kubeconfig* ]] || [[ "$listing" == *"No such file"* ]]; then
    echodate "WARNING: no user-cluster kubeconfig (*-admin.kubeconfig) in ${dir} on ${host}: the cluster was not created/joined yet, or the run failed before that. See ${out}/logs/latest.log."
  else
    echodate "On ${host}:"
    printf '  %s\n' "$listing"
    while read -r f; do
      [ -n "$f" ] || continue
      if scp "${REMOTE_OPTS[@]}" "${host}:${dir}/${f}" "${out}/"; then
        chmod 600 "${out}/${f}" 2>/dev/null || true
        echodate "Fetched ${out}/${f}"
      else
        echodate "Error: could not copy ${f} from ${host} (owned by root? run: ssh ${host} sudo chown \$USER ${dir}/${f})" >&2
      fi
    done < <(awk '{print $NF}' <<<"$listing" | grep -- '-admin.kubeconfig$' || true)
  fi
  mkdir -p "${out}/logs" && chmod 700 "${out}/logs" || return 1
  scp "${REMOTE_OPTS[@]}" "${host}:${dir}/logs/*.log" "${out}/logs/" 2>/dev/null || echodate "No run logs on ${host} yet."
  chmod 600 "${out}/logs"/*.log 2>/dev/null || true
  echodate "Fetched into ${out}/ (use: kubectl --kubeconfig ${out}/<name>-admin.kubeconfig ...)."
}

# _remote_ship_if_dev <host> <command...>: `up` of a local build (VERSION=dev-...) needs the build on the host,
# and .cache is not part of the repo sync.
_remote_ship_if_dev() {
  local host="$1"
  shift
  [ "${1:-}" = up ] || return 0
  [ "$(classify_version "${VERSION:-}" 2>/dev/null)" = dev ] || return 0
  dev_ship "$host" "$VERSION" "$CACHE_DIR"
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
  _remote_mux_opts
  remote_connect "$host" || { echo "Error: could not connect to ${host}." >&2; return 1; }

  case "$1" in
    attach)
      ssh -t "${REMOTE_OPTS[@]}" "$host" "tmux -u attach -t ${session}"
      return
      ;;
    fetch)
      remote_fetch "$host"
      return
      ;;
    log)
      # the newest run log on the host (long runs are logged by scripts/run-logged.sh)
      local n="${2:-100}"
      [[ "$n" =~ ^[0-9]+$ ]] || { echo "Error: 'log' takes a number of lines, got '${n}'." >&2; return 1; }
      ssh -t "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && f=\$(ls -t logs/*.log 2>/dev/null | head -n1); if [ -n \"\$f\" ]; then echo \"== \$f\"; tail -n ${n} \"\$f\"; else echo 'no logs yet'; fi"
      return
      ;;
    kubectl)
      shift
      ssh -t "${REMOTE_OPTS[@]}" "$host" "cd ${dir} && kubectl --kubeconfig ./kkp-local-kubeconfig $*"
      return
      ;;
  esac

  if remote_is_long "$@" && ssh "${REMOTE_OPTS[@]}" "$host" "command -v tmux >/dev/null 2>&1"; then
    # a run (or its finished-but-open session) must never be silently reused or synced over
    if ssh "${REMOTE_OPTS[@]}" "$host" "tmux has-session -t ${session} 2>/dev/null"; then
      echo "Error: tmux session '${session}' already exists on ${host}; use: ./kkp-local.sh remote ${host} attach (or end it first)." >&2
      return 1
    fi
    remote_sync "$host" && _remote_ship_if_dev "$host" "$@" || return 1
    # tmux keeps the run alive if the SSH connection drops; the sudo prompt appears in the session
    ssh -t "${REMOTE_OPTS[@]}" "$host" "tmux -u new-session -s ${session} 'export LANG=C.UTF-8 LC_ALL=C.UTF-8 KKP_REMOTE_HOST=${host}; cd ${dir} && bash scripts/run-logged.sh logs ./kkp-local.sh $*; echo \"[exit \$?] press Enter\"; read'"
  else
    if remote_is_long "$@"; then
      echodate "WARNING: no tmux on ${host}; running in the foreground (a dropped connection will stop the run)."
    fi
    remote_sync "$host" && _remote_ship_if_dev "$host" "$@" || return 1
    if remote_is_long "$@"; then
      ssh -t "${REMOTE_OPTS[@]}" "$host" "export LANG=C.UTF-8 LC_ALL=C.UTF-8 KKP_REMOTE_HOST=${host}; cd ${dir} && bash scripts/run-logged.sh logs ./kkp-local.sh $*"
    else
      ssh -t "${REMOTE_OPTS[@]}" "$host" "export LANG=C.UTF-8 LC_ALL=C.UTF-8 KKP_REMOTE_HOST=${host}; cd ${dir} && ./kkp-local.sh $*"
    fi
  fi
}
