#!/usr/bin/env python3
"""List and delete images cached in the kind-registry-* pull-through mirrors.

Works on the podman volumes directly: a registry in proxy mode refuses DELETE through its API, and
`registry garbage-collect --delete-untagged` can break multi-arch images that are kept. Deleting is
always safe for the cluster: a deleted image is fetched from upstream again when it is next pulled.
Needs root (rootful podman); normally started through `./kkp-local.sh registry ...`.
"""
import argparse
import hmac
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REGISTRIES = {
    "docker": "docker.io",
    "registryk8s": "registry.k8s.io",
    "ghcr": "ghcr.io",
    "quay": "quay.io",
}
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
MAX_MANIFEST = 8 * 1024 * 1024


class Error(Exception):
    pass


def podman(*args):
    try:
        res = subprocess.run(["podman", *args], capture_output=True, text=True, check=False)
    except FileNotFoundError:
        raise Error("podman not found") from None
    if res.returncode != 0:
        raise Error(f"podman {' '.join(args)}: {res.stderr.strip()}")
    return res.stdout.strip()


def read_link(path):
    """Digest stored in a registry link file, or None when missing or malformed."""
    try:
        with open(path, encoding="ascii") as f:
            digest = f.read(200).strip()
    except (OSError, UnicodeDecodeError):
        return None
    return digest if DIGEST.fullmatch(digest) else None


def mtime(path):
    try:
        return os.stat(path).st_mtime
    except OSError:
        return 0


def subdirs(path):
    try:
        return sorted(e.name for e in os.scandir(path) if e.is_dir(follow_symlinks=False))
    except FileNotFoundError:
        return []


class Repo:
    """One repository: its tags, manifest revisions and layer links."""

    def __init__(self, store, name):
        self.name = name
        self.path = os.path.join(store.repos_dir, name)
        self.tags = {}
        for tag in subdirs(self.tag_path()):
            link = self.tag_path(tag, "current", "link")
            digest = read_link(link)
            if digest:
                self.tags[tag] = (digest, mtime(link))
        self.revs = self._links("_manifests", "revisions")
        self.layers = self._links("_layers")
        self.children = {}  # manifest -> cached child manifests (multi-arch index)
        self.blobs = {}  # manifest -> config and layer digests
        for rev in self.revs:
            refs = store.manifest_refs(rev)
            self.children[rev] = {d for d in refs if d in self.revs and d != rev}
            self.blobs[rev] = refs - self.children[rev]

    def tag_path(self, *parts):
        return os.path.join(self.path, "_manifests", "tags", *parts)

    def link_dir(self, kind, digest):
        base = ("_layers",) if kind == "layer" else ("_manifests", "revisions")
        return os.path.join(self.path, *base, "sha256", digest[7:])

    def _links(self, *parts):
        base = os.path.join(self.path, *parts, "sha256")
        found = {}
        for name in subdirs(base):
            link = os.path.join(base, name, "link")
            digest = read_link(link)
            if digest == "sha256:" + name:
                found[digest] = mtime(link)
        return found

    def closure(self, roots):
        seen, todo = set(), list(roots)
        while todo:
            digest = todo.pop()
            if digest not in seen:
                seen.add(digest)
                todo.extend(self.children.get(digest, ()))
        return seen

    def untagged(self):
        """Manifests that no tag and no multi-arch index points to (e.g. pulled by digest)."""
        used = {d for d, _ in self.tags.values()}
        for kids in self.children.values():
            used |= kids
        return set(self.revs) - used

    def linked(self):
        return set(self.revs) | set(self.layers) | {d for d, _ in self.tags.values()}


class Store:
    """The on-disk storage of one registry (the volume's root directory)."""

    def __init__(self, registry, root):
        self.registry = registry
        v2 = os.path.join(root, "docker", "registry", "v2")
        self.repos_dir = os.path.join(v2, "repositories")
        self.blobs_dir = os.path.join(v2, "blobs", "sha256")
        self.blob_sizes = {}
        for prefix in subdirs(self.blobs_dir):
            for name in subdirs(os.path.join(self.blobs_dir, prefix)):
                digest = "sha256:" + name
                if DIGEST.fullmatch(digest):
                    try:
                        self.blob_sizes[digest] = os.stat(self.blob_path(digest, "data")).st_size
                    except FileNotFoundError:
                        pass
        self.repos = {}
        for path, dirs, _ in os.walk(self.repos_dir):
            if "_manifests" in dirs or "_layers" in dirs:
                name = os.path.relpath(path, self.repos_dir)
                self.repos[name] = Repo(self, name)
            dirs[:] = [d for d in dirs if not d.startswith("_")]

    def blob_path(self, digest, *parts):
        return os.path.join(self.blobs_dir, digest[7:9], digest[7:], *parts)

    def manifest_refs(self, digest):
        if not 0 < self.blob_sizes.get(digest, 0) <= MAX_MANIFEST:
            return set()
        try:
            with open(self.blob_path(digest, "data"), "rb") as f:
                doc = json.load(f)
            items = [doc.get("config"), *(doc.get("layers") or []), *(doc.get("manifests") or []),
                     *(doc.get("fsLayers") or [])]
            refs = {i.get("digest") or i.get("blobSum") for i in items if i}
        except (OSError, ValueError, AttributeError, TypeError):
            return set()
        return {r for r in refs if isinstance(r, str) and DIGEST.fullmatch(r)}

    def images(self):
        out = []
        for repo in self.repos.values():
            entries = [(f"{repo.name}:{tag}", tag, digest, when) for tag, (digest, when) in repo.tags.items()]
            entries += [(f"{repo.name}@{d}", None, d, repo.revs[d]) for d in repo.untagged()]
            for ref, tag, digest, when in entries:
                blobs = set()
                for rev in repo.closure([digest]):
                    blobs |= {rev} | repo.blobs.get(rev, set())
                out.append({
                    "ref": f"{self.registry}/{ref}", "registry": self.registry, "repo": repo.name,
                    "tag": tag, "digest": digest, "last_used": int(when),
                    "size": sum(self.blob_sizes.get(b, 0) for b in blobs),
                })
        return sorted(out, key=lambda i: i["ref"])

    def plan(self, refs):
        """What deleting these images removes. Everything another image still needs is kept."""
        known = {i["ref"]: i for i in self.images()}
        missing = sorted(set(refs) - set(known))
        if missing:
            raise Error("not in the cache: " + ", ".join(missing))
        chosen = {}
        for ref in set(refs):
            chosen.setdefault(known[ref]["repo"], []).append(known[ref])

        paths, whole_repos, linked = [], [], set()
        for repo in self.repos.values():
            if repo.name not in chosen:
                linked |= repo.linked()
                continue
            gone_tags = {i["tag"] for i in chosen[repo.name] if i["tag"]}
            gone_untagged = {i["digest"] for i in chosen[repo.name] if not i["tag"]}
            tags_left = {d for t, (d, _) in repo.tags.items() if t not in gone_tags}
            keep = repo.closure(tags_left | (repo.untagged() - gone_untagged))
            drop = (repo.closure(i["digest"] for i in chosen[repo.name]) & set(repo.revs)) - keep
            revs_left = set(repo.revs) - drop
            if not revs_left and not tags_left:
                whole_repos.append(repo)
                continue
            needed = set().union(*(repo.blobs[r] for r in revs_left))
            layers = (set().union(*(repo.blobs[r] for r in drop)) & set(repo.layers)) - needed
            paths += [repo.tag_path(t) for t in sorted(gone_tags)]
            paths += [repo.link_dir("rev", d) for d in sorted(drop)]
            paths += [repo.link_dir("layer", d) for d in sorted(layers)]
            linked |= revs_left | tags_left | (set(repo.layers) - layers)
        # A blob no repository links to cannot be served, so leftovers of earlier cleanups go too.
        blobs = sorted(set(self.blob_sizes) - linked)
        return {"paths": paths, "repos": whole_repos, "blobs": blobs,
                "freed": sum(self.blob_sizes[b] for b in blobs)}

    def apply(self, plan):
        # links first: an interruption leaves unlinked blobs, which the next delete picks up
        for path in plan["paths"]:
            shutil.rmtree(path)
        for repo in plan["repos"]:
            for sub in ("_manifests", "_layers", "_uploads"):
                path = os.path.join(repo.path, sub)
                if os.path.isdir(path):
                    shutil.rmtree(path)
            path = repo.path
            while path != self.repos_dir and not os.listdir(path):
                os.rmdir(path)
                path = os.path.dirname(path)
        for digest in plan["blobs"]:
            shutil.rmtree(self.blob_path(digest))


def open_store(registry):
    return Store(registry, podman("volume", "inspect", "-f", "{{.Mountpoint}}", f"kind-registry-{registry}-data"))


def scan(registries):
    """(images, {registry: bytes on disk}, [errors]); one missing mirror does not hide the others."""
    images, usage, errors = [], {}, []
    for registry in registries:
        try:
            store = open_store(registry)
        except (Error, OSError) as e:
            errors.append(f"{registry}: {e}")
            continue
        images += store.images()
        usage[registry] = sum(store.blob_sizes.values())
    return images, usage, errors


def by_registry(refs):
    groups = {}
    for ref in refs:
        registry = ref.split("/", 1)[0]
        if registry not in REGISTRIES or "/" not in ref:
            raise Error(f"'{ref}' must start with one of: " + ", ".join(f"{r}/" for r in REGISTRIES))
        groups.setdefault(registry, []).append(ref)
    return groups


def preview(refs):
    return sum(open_store(r).plan(group)["freed"] for r, group in by_registry(refs).items())


DELETE_LOCK = threading.Lock()


def delete(refs):
    """Delete the images and return the bytes freed. Each affected mirror is stopped meanwhile."""
    freed = 0
    with DELETE_LOCK:
        groups = by_registry(refs)
        for registry, group in groups.items():
            open_store(registry).plan(group)  # reject unknown images before anything is stopped
        for registry, group in groups.items():
            container = f"kind-registry-{registry}"
            running = podman("inspect", "-f", "{{.State.Running}}", container) == "true"
            try:
                if running:
                    podman("stop", container)
                store = open_store(registry)  # nothing writes to it any more
                plan = store.plan(group)
                store.apply(plan)
                freed += plan["freed"]
            finally:
                if running:
                    podman("start", container)
    return freed


def human(size):
    for unit in ("B", "KB", "MB", "GB"):
        if size < 1000 or unit == "GB":
            return f"{size:.0f} {unit}" if unit in ("B", "KB") else f"{size:.1f} {unit}"
        size /= 1000
    return ""


class Handler(BaseHTTPRequestHandler):
    token = ""

    def log_message(self, *args):
        pass

    def send(self, status, body, ctype="application/json"):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        # This runs as root and listens on the network: only the page opened with the printed URL may use it.
        return hmac.compare_digest(self.headers.get("X-Token", "").encode(), self.token.encode())

    def do_GET(self):
        if self.path == "/":
            self.send(200, PAGE, "text/html")
        elif self.path != "/api/images":
            self.send(404, {"error": "not found"})
        elif not self.allowed():
            self.send(403, {"error": "Wrong or missing token: open the URL printed in the terminal."})
        else:
            images, usage, errors = scan(REGISTRIES)
            self.send(200, {"images": images, "usage": usage, "errors": errors})

    def do_POST(self):
        action = {"/api/preview": preview, "/api/delete": delete}.get(self.path)
        if not action:
            self.send(404, {"error": "not found"})
            return
        if not self.allowed():
            self.send(403, {"error": "Wrong or missing token: open the URL printed in the terminal."})
            return
        try:
            refs = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))["refs"]
            if not isinstance(refs, list) or not refs or not all(isinstance(r, str) for r in refs):
                raise ValueError
        except (ValueError, KeyError, TypeError):
            self.send(400, {"error": "expected {\"refs\": [...]}"})
            return
        try:
            self.send(200, {"freed": action(refs)})
        except (Error, OSError) as e:
            self.send(500, {"error": str(e)})


PAGE = r"""<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Cached images</title>
<style>
:root { color-scheme: light dark; --line: #8884; --accent: light-dark(#0b5cad, #7db8f5); --bar: light-dark(#f3f4f6, #22262b); }
body { font: 14px/1.45 system-ui, sans-serif; margin: 0 auto; max-width: 1200px; padding: 20px 20px 110px; }
h1 { font-size: 20px; margin: 0 0 12px; }
.row { display: flex; flex-wrap: wrap; gap: 10px 16px; align-items: center; margin-bottom: 12px; }
input, button, select { font: inherit; padding: 5px 9px; }
#search { flex: 1 1 240px; } #days { width: 5em; }
table { width: 100%; border-collapse: collapse; }
th, td { text-align: left; padding: 5px 8px; border-bottom: 1px solid var(--line); }
th button { all: unset; cursor: pointer; font-weight: 600; } th button:focus-visible { outline: 2px solid var(--accent); }
td.name { overflow-wrap: anywhere; } td.num, th.num { text-align: right; white-space: nowrap; font-variant-numeric: tabular-nums; }
tbody tr { cursor: pointer; } tbody tr.on { background: color-mix(in srgb, var(--accent) 14%, transparent); }
#bar { position: fixed; inset: auto 0 0; background: var(--bar); border-top: 1px solid var(--line); padding: 12px 20px; display: flex; gap: 14px; align-items: center; }
#summary { flex: 1; } #msg { white-space: pre-wrap; } #msg.err { color: light-dark(#b00020, #ff8a8a); }
#go2, #del { background: #b3261e; color: #fff; border: 0; border-radius: 5px; } button:disabled { opacity: .45; }
dialog { max-width: 720px; border: 1px solid var(--line); border-radius: 8px; } pre { max-height: 40vh; overflow: auto; white-space: pre-wrap; overflow-wrap: anywhere; background: var(--bar); padding: 10px; }
</style>
<h1>Cached images</h1>
<div class="row">
  <select id="reg" aria-label="Registry"></select>
  <input id="search" type="search" placeholder="Filter by name or tag" aria-label="Filter by name or tag">
  <label>Not used for <input id="days" type="number" min="0" value="0"> days</label>
  <button id="reload">Reload</button>
</div>
<p id="msg" role="status">Loading…</p>
<table><thead><tr>
  <th><input id="all" type="checkbox" aria-label="Select all shown images"></th>
  <th><button data-k="ref">Image</button></th>
  <th class="num"><button data-k="last_used">Last used</button></th>
  <th class="num"><button data-k="size">Size</button></th>
</tr></thead><tbody id="rows"></tbody></table>
<div id="bar"><span id="summary"></span><button id="clear">Clear selection</button><button id="del">Delete…</button></div>
<dialog id="dlg"><h2 id="q"></h2>
  <p>The affected registries stop for a few seconds. Deleted images are fetched from upstream again when next pulled.</p>
  <p>Same thing from the terminal:</p><pre id="cmd"></pre>
  <div class="row"><button id="cancel">Cancel</button><button id="go2">Delete</button></div></dialog>
<script>
const $ = id => document.getElementById(id), token = location.hash.slice(1);
let images = [], usage = {}, picked = new Set(), sort = {k: "size", dir: -1}, seq = 0, freed = null;
const human = n => { for (const u of ["B", "KB", "MB", "GB"]) { if (n < 1000 || u === "GB") return n.toFixed(u === "B" || u === "KB" ? 0 : 1) + " " + u; n /= 1000; } };
const say = (t, err) => { $("msg").textContent = t; $("msg").className = err ? "err" : ""; };
async function api(path, refs) {
  const res = await fetch(path, {method: refs ? "POST" : "GET", headers: {"X-Token": token}, body: refs && JSON.stringify({refs})});
  const data = await res.json();
  if (!res.ok) throw new Error(data.error);
  return data;
}
function shown() {
  const q = $("search").value.toLowerCase(), reg = $("reg").value, cut = Date.now() / 1000 - 86400 * (+$("days").value || 0);
  return images.filter(i => (!reg || i.registry === reg) && i.ref.toLowerCase().includes(q) && i.last_used <= cut)
    .sort((a, b) => (a[sort.k] < b[sort.k] ? -1 : a[sort.k] > b[sort.k] ? 1 : 0) * sort.dir);
}
function draw() {
  const list = shown();
  $("rows").replaceChildren(...list.map(i => {
    const tr = document.createElement("tr"), on = picked.has(i.ref); tr.className = on ? "on" : "";
    const box = document.createElement("input"); box.type = "checkbox"; box.checked = on; box.setAttribute("aria-label", i.ref);
    const days = Math.floor((Date.now() / 1000 - i.last_used) / 86400);
    const cells = [box, i.tag ? i.ref : i.ref.replace(/(@sha256:.{12}).*/, "$1… (no tag)"),
                   days < 1 ? "today" : days === 1 ? "1 day ago" : days + " days ago", human(i.size)];
    cells.forEach((c, n) => { const td = document.createElement("td"); td.className = ["", "name", "num", "num"][n]; td.append(c); tr.append(td); });
    tr.title = i.ref + "\n" + i.digest + "\n" + new Date(i.last_used * 1000).toLocaleString();
    tr.onclick = () => { on ? picked.delete(i.ref) : picked.add(i.ref); changed(); };
    return tr;
  }));
  const n = list.filter(i => picked.has(i.ref)).length;
  $("all").checked = n > 0 && n === list.length; $("all").indeterminate = n > 0 && n < list.length;
  document.querySelectorAll("th button").forEach(b => b.parentNode.setAttribute("aria-sort", b.dataset.k !== sort.k ? "none" : sort.dir > 0 ? "ascending" : "descending"));
  summary(list);
}
function summary(list = shown()) {
  const hidden = picked.size - list.filter(i => picked.has(i.ref)).length;
  $("summary").textContent = !picked.size ? `${list.length} of ${images.length} images shown. Select some to delete.`
    : `${picked.size} selected${hidden ? ` (${hidden} hidden by the filter)` : ""}, ` + (freed === null ? "calculating space…" : `frees ${human(freed)}`);
  $("del").disabled = !picked.size || freed === null; $("clear").disabled = !picked.size;
}
let timer;
function changed() {
  const mine = ++seq; freed = null; draw(); clearTimeout(timer);
  if (picked.size) timer = setTimeout(async () => {
    try { const r = await api("/api/preview", [...picked]); if (mine === seq) { freed = r.freed; summary(); } }
    catch (e) { if (mine === seq) say(e.message, true); }
  }, 250);
}
async function load(note = "") {
  try {
    const d = await api("/api/images"); images = d.images; usage = d.usage;
    const reg = $("reg").value, total = Object.values(usage).reduce((a, b) => a + b, 0);
    $("reg").replaceChildren(new Option(`All registries (${human(total)})`, ""), ...Object.keys(usage).sort((a, b) => usage[b] - usage[a]).map(r => new Option(`${r} (${human(usage[r])})`, r)));
    $("reg").value = reg in usage ? reg : "";
    const have = new Set(images.map(i => i.ref)); picked = new Set([...picked].filter(r => have.has(r)));
    say([note, ...d.errors].filter(Boolean).join("\n"), d.errors.length); changed();
  } catch (e) { say(e.message, true); }
}
$("search").oninput = $("days").oninput = $("reg").onchange = draw;
$("reload").onclick = () => load(); $("clear").onclick = () => { picked.clear(); changed(); };
$("all").onclick = () => { const l = shown(), on = l.every(i => picked.has(i.ref)); l.forEach(i => on ? picked.delete(i.ref) : picked.add(i.ref)); changed(); };
document.querySelectorAll("th button").forEach(b => b.onclick = () => { sort = {k: b.dataset.k, dir: sort.k === b.dataset.k ? -sort.dir : b.dataset.k === "size" ? -1 : 1}; draw(); });
$("del").onclick = () => {
  $("q").textContent = `Delete ${picked.size} image${picked.size > 1 ? "s" : ""} and free ${human(freed)}?`;
  $("cmd").textContent = "./kkp-local.sh registry delete --yes " + [...picked].join(" \\\n  "); $("dlg").showModal();
};
$("cancel").onclick = () => $("dlg").close();
$("go2").onclick = async () => {
  $("dlg").close(); const refs = [...picked]; say("Deleting…"); $("del").disabled = $("clear").disabled = true;
  try { const r = await api("/api/delete", refs); picked.clear(); await load(`Deleted ${refs.length} image${refs.length > 1 ? "s" : ""}, freed ${human(r.freed)}.`); }
  catch (e) { const m = e.message; await load(); say(m, true); }
};
load();
</script></html>
"""


def primary_ip():
    """The host's primary IPv4 address (connecting a UDP socket sends nothing)."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("192.0.2.1", 9))
            return s.getsockname()[0]
        except OSError:
            return "127.0.0.1"


def cmd_ui(args):
    Handler.token = secrets.token_urlsafe(24)
    try:
        server = ThreadingHTTPServer((args.listen, args.port), Handler)
    except OSError as e:
        raise Error(f"cannot listen on {args.listen}:{args.port}: {e.strerror} (see --listen and --port)") from None
    server.daemon_threads = True
    host = primary_ip() if args.listen == "0.0.0.0" else args.listen
    print(f"Open http://{host}:{server.server_address[1]}/#{Handler.token}")
    print("Anyone with this URL can delete cached images; it is plain HTTP and changes on every start.")
    print("Ctrl-C stops it.", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        with DELETE_LOCK:  # let a running delete finish and restart its registry
            pass


def cmd_list(args):
    images, usage, errors = scan([args.registry] if args.registry else REGISTRIES)
    cutoff = time.time() - args.older_than * 86400
    images = sorted((i for i in images if i["last_used"] <= cutoff),
                    key=lambda i: -i["size"] if args.sort == "size" else i["last_used"])
    for i in images:
        print(f"{time.strftime('%Y-%m-%d', time.localtime(i['last_used']))}  {human(i['size']):>9}  {i['ref']}")
    for registry, size in sorted(usage.items(), key=lambda u: -u[1]):
        print(f"# {registry}: {human(size)} on disk", file=sys.stderr)
    if errors:
        raise Error("; ".join(errors))


def cmd_delete(args):
    if args.yes:
        print(f"Deleted {len(set(args.image))} image(s), freed {human(delete(args.image))}.")
    else:
        print(f"Would delete {len(set(args.image))} image(s) and free {human(preview(args.image))}. "
              "Add --yes to do it.")


def main():
    parser = argparse.ArgumentParser(prog="kkp-local.sh registry", description="Images cached in the registry mirrors.")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("ui", help="web page to select and delete images")
    p.add_argument("--listen", default="0.0.0.0", metavar="IP", help="127.0.0.1: this machine only (default: %(default)s)")
    p.add_argument("--port", type=int, default=8088)
    p.set_defaults(func=cmd_ui)
    p = sub.add_parser("list", help="list images with their size and last use")
    p.add_argument("--registry", choices=list(REGISTRIES))
    p.add_argument("--older-than", type=float, default=0, metavar="DAYS")
    p.add_argument("--sort", choices=["age", "size"], default="age", help="oldest or biggest first (default: age)")
    p.set_defaults(func=cmd_list)
    p = sub.add_parser("delete", help="delete images, named as `list` prints them")
    p.add_argument("--yes", action="store_true", help="really delete (default: only show what it would free)")
    p.add_argument("image", nargs="+")
    p.set_defaults(func=cmd_delete)
    args = parser.parse_args()
    try:
        args.func(args)
    except (Error, OSError) as e:
        sys.exit(f"Error: {e}")


if __name__ == "__main__":
    main()
