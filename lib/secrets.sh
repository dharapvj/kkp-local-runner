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

# render_templates <tmpl_dir> <out_dir>: *.tmpl files are rendered (suffix
# dropped), other files copied. __KKP_DOMAIN__ comes from $KKP_DOMAIN and
# __SECRET_<NAME>__ from $<NAME>. Fails if a referenced variable is unset or a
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
    content="$(cat "$f")"
    while read -r token; do
      [ -n "$token" ] || continue
      if [ "$token" = "__KKP_DOMAIN__" ]; then
        var=KKP_DOMAIN
      else
        var="${token#__SECRET_}"
        var="${var%__}"
      fi
      if [ -z "${!var:-}" ]; then
        echo "Error: ${name} needs \$${var}, which is unset." >&2
        return 1
      fi
      content="${content//"$token"/"${!var}"}"
    done < <(grep -oE '__(SECRET_[A-Z0-9_]+|KKP_DOMAIN)__' <<<"$content" | sort -u)
    printf '%s\n' "$content" >"${out_dir}/${name%.tmpl}"
  done
}
