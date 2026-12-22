#! /bin/bash
# scripts/registry_images.py against a small fake registry volume and a podman stub.
source "$(dirname "$0")/lib.sh"
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; ui_pid=""
trap '[ -z "$ui_pid" ] || kill "$ui_pid" 2>/dev/null; rm -rf "$tmp"' EXIT
export KKP_SKIP_SUDO=1 KKP_CONFIG_FILE=/nonexistent NO_COLOR=1 STUB_DIR="$tmp"

mkdir -p "$tmp/bin"
cat >"$tmp/bin/podman" <<'EOF'
#!/bin/bash
echo "$*" >>"$STUB_DIR/calls"
case "$1" in
  volume) v="${!#}"; [ -d "$STUB_DIR/$v" ] || { echo "no such volume $v" >&2; exit 1; }; echo "$STUB_DIR/$v" ;;
  inspect) echo "${RUNNING:-true}" ;;
esac
EOF
chmod +x "$tmp/bin/podman"; export PATH="$tmp/bin:$PATH"

# a/app:old and a/app:new are multi-arch and share one layer; a/app:alias = old's digest;
# a/app/nested shares a layer with a/app; one manifest was pulled by digest only
cat >"$tmp/fixture.py" <<'EOF'
import hashlib, json, os, sys, time
v2 = os.path.join(sys.argv[1], "docker/registry/v2")
def put(path, data, age=0):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f: f.write(data)
    t = time.time() - age * 86400; os.utime(path, (t, t))
def blob(data):
    h = hashlib.sha256(data).hexdigest()
    put(f"{v2}/blobs/sha256/{h[:2]}/{h}/data", data); return "sha256:" + h
def link(repo, sub, d, age=0): put(f"{v2}/repositories/{repo}/{sub}/link", d.encode(), age)
def image(repo, *layers, age=0):
    ds = [blob(x) for x in layers]
    for d in ds: link(repo, "_layers/sha256/" + d[7:], d)
    d = blob(json.dumps({"config": {"digest": ds[0]}, "layers": [{"digest": x} for x in ds[1:]]}).encode())
    link(repo, "_manifests/revisions/sha256/" + d[7:], d, age); return d
def index(repo, *kids):
    absent = "sha256:" + "0" * 64  # a platform nobody pulled
    d = blob(json.dumps({"manifests": [{"digest": k} for k in (*kids, absent)]}).encode())
    link(repo, "_manifests/revisions/sha256/" + d[7:], d); return d
def tag(repo, name, d, age=0): link(repo, f"_manifests/tags/{name}/current", d, age)
shared, old, new, nested = b"s" * 5000, b"o" * 3000, b"n" * 2000, b"e" * 1000
o = index("a/app", image("a/app", b"cfg-old", shared, old))
tag("a/app", "old", o, 90); tag("a/app", "alias", o, 80)
tag("a/app", "new", index("a/app", image("a/app", b"cfg-new", shared, new)), 1)
tag("a/app/nested", "v1", image("a/app/nested", b"cfg-nest", shared, nested), 40)
print(image("a/app", b"cfg-dig", b"d" * 700, age=50))
EOF
volume="$tmp/kind-registry-docker-data"
setup() { rm -rf "$volume" "$tmp/calls"; dig="$(python3 "$tmp/fixture.py" "$volume")"; }
reg() { "$root/kkp-local.sh" registry "$@" 2>&1; }
stored() { find "$volume" -name data -size "${1}c" | wc -l; }  # blobs of exactly N bytes
# every link of a remaining image must still have its blob
dangling() {
  local l d n=0
  while read -r l; do d="$(cat "$l")"; d="${d#sha256:}"
    [ -f "$volume/docker/registry/v2/blobs/sha256/${d:0:2}/$d/data" ] || n=$((n + 1))
  done < <(find "$volume" -name link)
  echo "$n"
}

setup
for r in registryk8s ghcr quay; do mkdir -p "$tmp/kind-registry-$r-data"; done
out="$(reg list)"
assert_eq "docker/a/app:old docker/a/app:alias docker/a/app@$dig docker/a/app/nested:v1 docker/a/app:new" \
  "$(grep -o 'docker/a.*' <<<"$out" | tr '\n' ' ' | sed 's/ $//')" "list: oldest first, children of an index not listed"
assert_eq "3" "$(reg list --older-than 45 | grep -c docker/a)" "list --older-than"
assert_eq "docker/a/app:alias docker/a/app:old docker/a/app:new docker/a/app/nested:v1 docker/a/app@$dig" \
  "$(reg list --sort size | grep -o 'docker/a.*' | sed 's/app:old/app:X/;s/app:alias/app:X/' | sed '1s/X/alias/;2s/X/old/' | tr '\n' ' ' | sed 's/ $//')" "list --sort size: biggest first"

find "$volume" | sort >"$tmp/before"
assert_contains "$(reg delete docker/a/app:old docker/a/app:alias)" "Would delete 2" "delete without --yes only previews"
assert_eq "" "$(find "$volume" | sort | diff "$tmp/before" -)" "preview changes nothing"
assert_eq "0" "$(grep -cE '^(stop|start)' "$tmp/calls")" "preview does not stop the registry"

assert_ok "delete one of two tags of an image" reg delete --yes docker/a/app:old
assert_eq "1" "$(stored 3000)" "the image stays while another tag uses it"
assert_ok "delete the other tag" reg delete --yes docker/a/app:alias
assert_eq "0" "$(stored 3000)" "its own layer is gone"
assert_eq "1" "$(stored 5000)" "the shared layer stays"
assert_eq "1" "$(stored 2000)" "the other multi-arch image stays complete"
assert_eq "0" "$(dangling)" "no link points to a missing blob"
assert_eq "stop start stop start" "$(grep -oE '^(stop|start)' "$tmp/calls" | tr '\n' ' ' | sed 's/ $//')" "registry stopped and started again"

assert_ok "delete everything left in a repository" reg delete --yes docker/a/app:new "docker/a/app@$dig"
assert_contains "$(reg list)" "docker/a/app/nested:v1" "a repository nested below it stays"
assert_eq "1" "$(stored 5000)" "with the layer it shared"
assert_ok "delete the last image" reg delete --yes docker/a/app/nested:v1
assert_eq "0" "$(find "$volume" -type f | wc -l)" "nothing left behind"

setup
assert_fail "unknown image is refused" reg delete --yes docker/a/app:old docker/a/app:nope
assert_fail "path traversal is refused" reg delete --yes docker/../../x:y
assert_fail "unknown registry is refused" reg delete --yes other/a/app:old
assert_eq "0" "$(grep -c '^stop' "$tmp/calls")" "refused before the registry is stopped"
RUNNING=false reg delete --yes docker/a/app:old >/dev/null
assert_eq "0" "$(grep -cE '^(stop|start)' "$tmp/calls")" "a stopped registry stays stopped"

# --- web page
python3 "$root/scripts/registry_images.py" ui --port 0 >"$tmp/ui" 2>&1 & ui_pid=$!
for _ in $(seq 50); do grep -q Open "$tmp/ui" && break; sleep 0.1; done
url="$(sed -n 's/^Open \(.*\)#.*/\1/p' "$tmp/ui")"; token="$(sed -n 's/^Open .*#//p' "$tmp/ui")"
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
assert_contains "$(curl -s "$url")" "<title>Cached images" "page is served"
assert_eq "403" "$(code "${url}api/images")" "no token: refused"
assert_eq "403" "$(code -H "X-Token: wrong" "${url}api/images")" "wrong token: refused"
assert_eq "403" "$(code -d '{"refs":["docker/a/app:new"]}' "${url}api/delete")" "delete without token: refused"
assert_eq "400" "$(code -H "X-Token: $token" -d '[]' "${url}api/delete")" "malformed request: refused"
assert_contains "$(curl -s -H "X-Token: $token" "${url}api/images")" '"ref": "docker/a/app:new"' "images are listed"
want="$(curl -s -H "X-Token: $token" -d '{"refs":["docker/a/app:new"]}' "${url}api/preview")"
assert_contains "$want" '"freed": 2' "preview counts only unshared data"
assert_eq "$want" "$(curl -s -H "X-Token: $token" -d '{"refs":["docker/a/app:new"]}' "${url}api/delete")" "delete frees what the preview said"
assert_eq "0" "$(reg list | grep -c 'app:new')" "and the image is gone"
port="${url##*:}"; port="${port%/}"
assert_eq "200" "$(code "http://127.0.0.2:$port/")" "listens on all addresses by default"
kill "$ui_pid"; wait "$ui_pid" 2>/dev/null
python3 "$root/scripts/registry_images.py" ui --listen 127.0.0.1 --port 0 >"$tmp/ui" 2>&1 & ui_pid=$!
for _ in $(seq 50); do grep -q Open "$tmp/ui" && break; sleep 0.1; done
port="$(sed -n 's|^Open http://127.0.0.1:\([0-9]*\)/.*|\1|p' "$tmp/ui")"
assert_eq "200 000" "$(code "http://127.0.0.1:$port/") $(code "http://127.0.0.2:$port/")" "--listen 127.0.0.1 is local only"
finish
