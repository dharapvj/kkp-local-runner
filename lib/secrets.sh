#! /bin/bash
# Secrets loading and template rendering. Meant to be sourced.
# Secret files live in the gitignored secrets/ dir; rendered output goes to the
# gitignored .rendered/ dir (see lib/guard.sh).

# load_secrets <file>: exports every variable in <file>. Fails when the file
# is missing or any value is still the CHANGEME placeholder.
load_secrets() {
  local file="$1"
  if [ ! -f "$file" ]; then
    echo "Error: ${file} not found; copy secrets/secrets.env.example to it and fill it in." >&2
    return 1
  fi
  # only uncommented assignments count; the example's header comment mentions the word
  if grep -qE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*CHANGEME' "$file"; then
    echo "Error: ${file} still contains CHANGEME placeholders." >&2
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "$file"
  set +a
}

# required_secret_names: the variables that must be set (and not CHANGEME) for
# the current switches. IAP/dex-client secrets are needed once any MLA stack is on.
required_secret_names() {
  printf '%s\n' DASHBOARD_LOGIN_EMAIL DEX_STATIC_PASSWORD_HASH DEX_KUBERMATIC_CLIENT_SECRET \
    DEX_ISSUER_CLIENT_SECRET ISSUER_COOKIE_KEY SERVICE_ACCOUNT_KEY
  if [ "${SEED_MLA:-false}" = true ] || [ "${USERCLUSTER_MLA:-false}" = true ]; then
    printf '%s\n' DEX_IAP_GRAFANA_SECRET DEX_IAP_ALERTMANAGER_SECRET DEX_IAP_PROMETHEUS_SECRET \
      DEX_IAP_GRAFANA_USER_SECRET DEX_IAP_ALERTMANAGER_USER_SECRET IAP_COOKIE_SECRET
  fi
}

# check_required_secrets: returns 1, naming every required variable that is
# unset, empty or still CHANGEME.
check_required_secrets() {
  local name rc=0
  for name in $(required_secret_names); do
    if [ -z "${!name:-}" ] || [ "${!name}" = CHANGEME ]; then
      echo "Error: secret ${name} is missing or still CHANGEME in secrets/secrets.env." >&2
      rc=1
    fi
  done
  return "$rc"
}

# check_second_user: the optional second dashboard login. DASHBOARD_USER2_EMAIL and
# DEX_USER2_PASSWORD_HASH must both be set or both be empty, and the e-mail must differ from
# DASHBOARD_LOGIN_EMAIL. Exports DEX_USER2=true|false for the {{#IF DEX_USER2}} block of the
# helm values (dex static password).
check_second_user() {
  local email="${DASHBOARD_USER2_EMAIL:-}" hash="${DEX_USER2_PASSWORD_HASH:-}"
  export DEX_USER2=false
  [ -n "$email" ] || [ -n "$hash" ] || return 0
  if [ -z "$email" ] || [ -z "$hash" ] || [ "$email" = CHANGEME ] || [ "$hash" = CHANGEME ]; then
    echo "Error: set both DASHBOARD_USER2_EMAIL and DEX_USER2_PASSWORD_HASH in secrets/secrets.env, or neither." >&2
    return 1
  fi
  if [ "${email,,}" = "${DASHBOARD_LOGIN_EMAIL,,}" ]; then
    echo "Error: DASHBOARD_USER2_EMAIL must differ from DASHBOARD_LOGIN_EMAIL." >&2
    return 1
  fi
  export DEX_USER2=true
}

# apply_conditionals <text>: drops lines between `{{#IF NAME}}` and `{{/IF}}`
# unless $NAME is "true", and removes the directive lines. Blocks do not nest.
apply_conditionals() {
  local skip=0 line name
  while IFS= read -r line; do
    if [[ $line =~ ^[[:space:]]*\{\{#IF[[:space:]]+([A-Z0-9_]+)\}\}[[:space:]]*$ ]]; then
      name="${BASH_REMATCH[1]}"
      [ "${!name:-false}" = true ] || skip=1
      continue
    fi
    if [[ $line =~ ^[[:space:]]*\{\{/IF\}\}[[:space:]]*$ ]]; then
      skip=0
      continue
    fi
    [ "$skip" = 1 ] || printf '%s\n' "$line"
  done <<<"$1"
}

# render_templates <tmpl_dir> <out_dir>: *.tmpl files are rendered (suffix
# dropped), other files copied. __KKP_DOMAIN__ comes from $KKP_DOMAIN and
# __SECRET_<NAME>__ / __VAR_<NAME>__ from $<NAME>. {{#IF NAME}}...{{/IF}} line blocks are kept
# only when $NAME is true (see apply_conditionals). Fails if a referenced variable is unset or a
# __TOKEN__ remains.
render_templates() {
  local tmpl_dir="$1" out_dir="$2" f name content token var
  mkdir -p "$out_dir"
  for f in "$tmpl_dir"/*; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    case "$name" in
      *.tmpl) ;;
      *) cp "$f" "${out_dir}/${name}"; continue ;;
    esac
    content="$(apply_conditionals "$(cat "$f")")"
    while read -r token; do
      [ -n "$token" ] || continue
      if [ "$token" = "__KKP_DOMAIN__" ]; then
        var=KKP_DOMAIN
      else
        var="${token#__}"
        var="${var#SECRET_}"
        var="${var#VAR_}"
        var="${var%__}"
      fi
      if [ -z "${!var:-}" ]; then
        echo "Error: ${name} needs \$${var}, which is unset." >&2
        return 1
      fi
      content="${content//"$token"/"${!var}"}"
    done < <(grep -oE '__((SECRET|VAR)_[A-Z0-9_]+|KKP_DOMAIN)__' <<<"$content" | sort -u)
    printf '%s\n' "$content" >"${out_dir}/${name%.tmpl}"
  done
}
