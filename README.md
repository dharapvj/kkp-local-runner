# kkp-local-runner

KKP 2.31+ on local kind (rootful podman; WSL2 or native Linux), installed with
`kubermatic-installer deploy`. No ArgoCD, nothing compiled locally: the
installer and charts come from `quay.io/kubermatic/kubermatic:<tag-or-sha>`.

One cluster acting as master+seed (phase 1), plus optional seed/user-cluster MLA
and an optional bringyourown user cluster (phase 2). See
[docs/design.md](docs/design.md) and [docs/design-phase2.md](docs/design-phase2.md);
a second seed is the next phase.

## Quick start: pick your path, then run the steps in order

Two independent choices:

| Choice | Options | What it changes |
|---|---|---|
| **Edition** | **CE** (Community, default) or **EE** (Enterprise) | CE uses only public images. EE needs the image pull secret Kubermatic gave you (`secrets/imagepullsecret.json`) and `EDITION=ee` in `config.env`. Details: [Enterprise Edition](#enterprise-edition). An existing cluster cannot switch edition (`down`, then `up`). |
| **Where it runs** | **Local** (this machine) or **Remote** (another Ubuntu/Debian box over SSH) | Local: you run `./kkp-local.sh <cmd>`. Remote: you run `./kkp-local.sh remote <user@host> <cmd>` from your laptop, the repo and your config/secrets are copied to the box and the command runs there (long ones inside tmux, logged). Details: [Running on another machine](#running-on-another-machine). |

Every path needs a **real terminal** (sudo asks for a password; the script re-runs itself as root because it needs rootful podman).
Never commit `config.env`, `secrets/*` (except the `.example` files) or kubeconfigs; they are gitignored and `up` refuses to run if they are not.

### 1. Configure (same for all paths, on your laptop / local machine)
```
cp config.env.example config.env                       # set VERSION (release tag such as v2.31.4, or a FULL 40-char commit sha)
cp secrets/secrets.env.example secrets/secrets.env     # replace every CHANGEME (dex password hash, cookie keys, ...)
```
Optional in `secrets/secrets.env`: a second, non-admin login, see [A second, non-admin dashboard login](#a-second-non-admin-dashboard-login).
Optional in `config.env`: `DOMAIN`, `SEED_MLA`, `USERCLUSTER_MLA`, `USERCLUSTER=<name>`, `HOST_HTTP_PORT`/`HOST_HTTPS_PORT`
(see [Optional features](#optional-features-all-default-off) and [reverse proxy](#when-8043-are-taken-a-reverse-proxy-in-front)).
Either MLA switch needs the IAP keys in `secrets/secrets.env` filled in.

**EE only, additionally:**
```
# in config.env:  EDITION=ee
cp secrets/imagepullsecret.json.example secrets/imagepullsecret.json   # paste the real Docker-config JSON, then: chmod 600 secrets/imagepullsecret.json
```

### 2a. Local machine
```
./kkp-local.sh prereqs check      # read-only report, no sudo; fix every FAIL
./kkp-local.sh prereqs install    # optional, Debian/Ubuntu only: lists what it will change, asks, then installs
./kkp-local.sh prereqs check      # should be clean now
./kkp-local.sh up                 # sudo password, then fetch, create cluster, install, create the Seed (and the optional parts)
./kkp-local.sh status
./kkp-local.sh down               # when done: deletes the cluster (registry mirrors are kept)
```

### 2b. Remote machine (from your laptop)
The box needs Ubuntu/Debian, SSH access and sudo. `<host>` is `user@address`.
```
./kkp-local.sh remote <host> prereqs check      # same checks, on the box
./kkp-local.sh remote <host> prereqs install    # sudo password prompt; installs podman, tmux, rsync, kind, helm, kubectl, tuning
./kkp-local.sh remote <host> prereqs check      # should be clean now
./kkp-local.sh remote <host> up                 # syncs repo + config + secrets, runs in tmux, logged; survives a dropped SSH
./kkp-local.sh remote <host> attach             # reattach to the running session (Ctrl-b d detaches)
./kkp-local.sh remote <host> log                # last lines of the newest run log
./kkp-local.sh remote <host> fetch              # copy the user-cluster kubeconfig(s) and logs to ./remote/<host>/
./kkp-local.sh remote <host> down               # when done
```
Notes for remote runs: the SSH key passphrase is asked once per command (`ssh-add` beforehand avoids it); the
sudo password is asked on the box; the dashboard is at the box's address (`https://kkp.<box-IP>.nip.io`, or
your `DOMAIN` behind a reverse proxy). The seed's kubeconfig stays on the box (it points at its `127.0.0.1`):
use `./kkp-local.sh remote <host> kubectl get pods -A`, or an SSH tunnel to its API port. Only user-cluster
kubeconfigs are fetched; they work from your laptop without a tunnel as long as `<cluster-id>.<seed>.<domain>`
resolves to the box.

### 3. After `up`
- Dashboard URL and login are printed at the end of `up` (e-mail = `DASHBOARD_LOGIN_EMAIL` and password = the one you hashed, both from `secrets/secrets.env`; accept the self-signed CA warning).
- With `USERCLUSTER=<name>` set, `up` also creates and joins a user cluster. Otherwise: `./kkp-local.sh usercluster create <name>` then `usercluster join <name>` (prefix with `remote <host>` for a remote box).
- Re-running `up` reuses the existing cluster by default; set `RECREATE_CLUSTER=true` to delete and recreate it.
- If something fails, the log of a remote run is in `./remote/<host>/logs/` after `fetch`, and on the box in `~/kkp-local-runner/logs/`.

## Prerequisites
`./kkp-local.sh prereqs check` reports what is missing (it changes nothing and needs no
sudo); `./kkp-local.sh prereqs install` installs the missing pieces on Debian/Ubuntu
(apt for podman/curl/tmux, pinned and checksum-verified kind, helm and kubectl, host
tuning drop-ins) after listing the changes and asking. `up` runs the same checks and
stops on a FAIL. WSL gets its own advice (memory cap in `.wslconfig`); native Linux
gets a firewall check for 80/443.

- `kind`, `helm`, `kubectl`, `podman`, `curl`, run from a **real terminal**
  (sudo needs a TTY; the script re-executes itself as root).
- Host tuning (the script warns with the exact fix): `/sys/fs/bpf` mounted,
  podman `pids_limit = 16384` in `/etc/containers/containers.conf`.
- Host ports **80 and 443** on the machine must be free (the Gateway listens on
  fixed 80/443, so there is no port in any URL).

## Running on another machine
```
./kkp-local.sh remote <host> prereqs check       # same checks, on the host
./kkp-local.sh remote <host> prereqs install     # asks for the sudo password in a tmux session
./kkp-local.sh remote <host> up                  # syncs the repo, runs in tmux, survives a dropped SSH
./kkp-local.sh remote <host> attach              # reattach to the running session
./kkp-local.sh remote <host> fetch               # copy *-admin.kubeconfig to ./remote/<host>/
./kkp-local.sh remote <host> kubectl get pods -A # kubectl on the host (its seed kubeconfig is local to it)
```
Long remote runs (`up`, `prereqs install`, `usercluster create|join`) are logged to
`~/kkp-local-runner/logs/<timestamp>-<command>.log` on the host (output as shown, plus an `[exit N]`
footer; `logs/latest.log` points at the newest), so the output survives the tmux session. Read the
newest with `./kkp-local.sh remote <host> log [N]` (default 100 lines); `fetch` also copies all logs to
`./remote/<host>/logs/`. Any command can be wrapped the same way: `bash scripts/run-logged.sh logs <cmd>`.

Settings: `REMOTE_DIR` (default `~/kkp-local-runner`; must be `~/<name>` or an absolute path
with two components, and the sync refuses a non-empty directory that is not a runner checkout),
`REMOTE_SSH_OPTS` (use `-oPort=N`-style options, `-p`/`-P` are refused), `REMOTE_TMUX_SESSION`.
All ssh/scp/rsync calls of one `remote` command share a single SSH connection (ControlMaster,
socket in a private dir), so a key passphrase is asked **once**, after a message saying so;
`ssh-add` beforehand avoids it entirely. `REMOTE_SSH_MUX=false` turns sharing off.
A finished or running tmux session is never reused: `remote <host> up` refuses and points at
`attach`. Hosts without tmux run in the foreground; hosts without rsync get a tar copy
(`prereqs install` adds both).
`secrets/secrets.env`, `config.env` and `custom/` are copied with scp and made private (go-rwx) on the host;
stale copies of them are removed when you delete them locally; nothing
secret goes into a command line. The host needs sudo (asked once at the start, with a
terminal) and, for long runs, tmux. Open the dashboard at the host's LAN IP.
`REMOTE_SSH_OPTS` words and the command are validated; shell metacharacters are refused.

## Setup
```
cp config.env.example config.env            # set VERSION (tag or FULL 40-char sha)
cp secrets/secrets.env.example secrets/secrets.env   # replace every CHANGEME
```
`secrets/`, `.rendered/`, `.cache/`, `config.env` and kubeconfigs are
gitignored, and `up` refuses to run if they are not. Never commit them.

## Usage
```
./kkp-local.sh up       # fetch, create cluster, install, create Seed, wait Healthy
./kkp-local.sh status
./kkp-local.sh down     # deletes the cluster, keeps the registry mirrors
```
Dashboard: `https://kkp.<host-IP>.nip.io` (the host's primary IPv4; reachable from other machines on the LAN) (override with `DOMAIN` in
`config.env`); accept the self-signed CA warning. Use the kubeconfig
`./kkp-local-kubeconfig`, not your current context.

Re-run `up` as is to reuse the existing cluster (the default); set `RECREATE_CLUSTER=true` to recreate it.
The 4 pull-through registry mirrors (`kind-registry-*`) persist across `down`;
remove them with `podman rm -f kind-registry-{docker,quay,registryk8s,ghcr}`.

To clean up old cached images:
```
./kkp-local.sh registry ui                         # web page on port 8088: filter, select, delete
./kkp-local.sh registry list --older-than 30       # least recently used first
./kkp-local.sh registry list --sort size           # biggest first
./kkp-local.sh registry delete quay/kubermatic/kubermatic-ee:v2.31.0          # shows what it would free
./kkp-local.sh registry delete --yes quay/kubermatic/kubermatic-ee:v2.31.0    # deletes
```
`ui` prints a URL with a token (new on every start) that also works from other machines on the LAN (plain HTTP, so use it on a
trusted network and stop it with Ctrl-C when done; `--listen 127.0.0.1` keeps it on this machine, `--port` changes the port).
An image's size includes layers it shares with others, so deleting it can free less; the page and `delete` without
`--yes` show the space really freed. Names start with the mirror (`docker/`, `quay/`, `registryk8s/`, `ghcr/`). "Last used" is the last pull by tag
through the mirror; for an image without a tag it is when it was cached. Images a node already has are not pulled
again, so an image in use can look old. Deleting stops the affected mirror for a few seconds; layers shared with
other images are kept, and a deleted image is fetched from upstream again when next pulled.

## Optional features (all default off)
Set in `config.env` (or the environment, which wins):
```
SEED_MLA=true              # kubermatic-installer deploy seed-mla (prometheus, alertmanager, grafana, loki, alloy, IAP, ...)
USERCLUSTER_MLA=true       # kubermatic-installer deploy usercluster-mla (cortex, loki, grafana, minio, IAP, ...)
USERCLUSTER=kkp-demo       # `up` also creates and joins a bringyourown user cluster with this name
USERCLUSTER_K8S_VERSION=   # optional; default: newest offered patch of the kind node's kubelet minor
```
Either MLA switch needs the six commented IAP keys in `secrets/secrets.env`
filled in (`up` names any that are missing). UIs: `grafana.`, `prometheus.`,
`alertmanager.` plus the domain, and `grafana-user.`, `alertmanager-user.` plus
`<seed name>.<domain>` (seed name `kubermatic`; the dashboard builds those two), all behind
dex via IAP. Footprint and tuning: [docs/memory-budget.md](docs/memory-budget.md)
(full stack plus base is about 4.5 GB working set; `up` warns, never refuses,
when memory looks short).

When both MLA switches are on, the two stacks are installed **at the same time**, and so is
the user cluster (`[seed-mla]`, `[usercluster-mla]`, `[usercluster]` output prefixes): the cluster does
not need the stacks, so it is created without MLA and MLA is switched on once the stacks are up.
If a stack fails, nothing that depends on it runs. This shortens the install but raises the
CPU/memory peak: `PARALLEL_INSTALL=false` runs the cluster after the stacks instead.

Not included: velero and metrics-server (no installer command deploys them).

## A second, non-admin dashboard login
KKP makes the first user who logs in an admin, and admins take different code paths than
project members (for example, a cluster created by an admin in the dashboard is created with the
API's own credentials, a member's with the member's). To see what a plain user sees, add a second
dex login in `secrets/secrets.env` (both or neither; hash the password like the first one):
```
DASHBOARD_USER2_EMAIL='dev@example.com'
DEX_USER2_PASSWORD_HASH='$2a$10$...'
```
Log in with `DASHBOARD_LOGIN_EMAIL` **first**, then with the second one; that user starts with no
projects and can create one in the dashboard. The login is part of dex's helm values, so it is
added or removed by `up` (with `RECREATE_CLUSTER=false` to keep the cluster).

## User clusters
```
./kkp-local.sh usercluster create <name>      # Project + owner binding + Cluster, waits for Running
./kkp-local.sh usercluster join <name>        # worker container, kubeadm join, tunnels
./kkp-local.sh usercluster tunnels <name> start|stop|status
./kkp-local.sh usercluster delete <name>      # worker, tunnels, Cluster (the Project stays)
kubectl --kubeconfig ./<name>-admin.kubeconfig get nodes
```
The worker's kubelet is the kind node's version, so the cluster version must satisfy
`kubelet minor <= cluster minor <= kubelet minor + 3` (checked before anything is created). A re-run keeps an existing cluster's version
(e.g. after you upgraded it) unless `USERCLUSTER_K8S_VERSION` is set.
Joining needs rootful podman, `/sys/fs/bpf` mounted and unlimited memlock (cilium eBPF).
Names: lowercase letters, digits and `-` (1-32 chars). Tunnel PID files live in
`/run/kkp-local-tunnels` (root-only, cleared on reboot). Tunnels (apiserver, konnectivity and, with MLA, `mla-gateway`) last for the session; after a reboot (or WSL restart) run
`usercluster tunnels <name> start`. `down` and a recreating `up` remove workers and tunnels.

## Installing a commit sha: the dashboard needs its own

The dashboard is a separate repository with its own image tags, so a Kubermatic commit sha says nothing about which
dashboard to run. With a release tag the operator ships the matching dashboard tag; with `VERSION=<40-char sha>` you
must name it: `DASHBOARD_VERSION=<40-char commit sha of the dashboard image>` (a dashboard release tag also works),
otherwise `up` refuses to start. It is set as `spec.ui.dockerTag` and `spec.api.dockerTag` (the API is built into the dashboard repository's image,
so it takes the dashboard's tag, not Kubermatic's), and `up` ends by checking that both run exactly that tag. For a release tag it is optional and overrides the shipped one.

## Testing work in progress (your checkout or someone's fork)

Release tags and CI commit shas (`VERSION=<40-char sha>`) cover released and merged code. Commit images exist only
for commits the Kubermatic CI built (merged to main or a release branch), never for pull requests or forks. To run
anything else, build it from the kubermatic checkout (`KKP_SRC`, default `../kubermatic`):
```
./kkp-local.sh build                                     # the checkout as it is (uncommitted changes included)
./kkp-local.sh build --ref my-feature                    # a branch/commit of the checkout
./kkp-local.sh build --fork https://github.com/someone/kubermatic.git --ref their-branch
```
`build` runs as you (no sudo; the checkout never gets root-owned files), needs go, make, podman, git and yq, and
refuses to switch refs over uncommitted changes. It compiles with the EE build tag and builds the images the operator
derives from its own tag (kubermatic-ee, addons, etcd-launcher, nodeport-proxy, kubeletdnat-controller,
network-interface-manager, user-ssh-keys-agent) plus the installer and prepared charts, into `.cache/dev-<sha>[-dirty-<hash>]/`.
It prints the `VERSION` to use; a dirty tree gets a hash suffix so two edits of one commit never share a tag.
The dashboard is not built here: its newest published main build is used for the dashboard and the API (`DEV_UI_TAG=<tag>` to pick another; `up` pins it like `DASHBOARD_VERSION`).
```
# config.env:  VERSION=dev-0123456789ab   EDITION=ee      (EE only; needs secrets/imagepullsecret.json)
./kkp-local.sh up                       # loads the images into the kind node; nothing is pushed anywhere
./kkp-local.sh remote <host> up         # copies the build (rsync, incremental) to the host first
```
`up` ends by checking that the operator and the API run exactly `VERSION`. Known limit: the images are loaded into the
kind node only; a user-cluster worker that itself pulls a KKP image (e.g. kubeletdnat-controller) would pull it from quay,
where the dev tag does not exist.

## Enterprise Edition
```
EDITION=ee                                   # config.env
cp secrets/imagepullsecret.json.example secrets/imagepullsecret.json   # then paste the real JSON, chmod 600
```
`secrets/imagepullsecret.json` is the Docker-config JSON Kubermatic provides (`{"auths":{"quay.io/kubermatic":...}}`).
`up` checks it first (valid JSON, a quay.io entry, no group/other access) and then: injects it as
`spec.imagePullSecret`, and gives the quay mirror the robot account from it, so the private images pull
through the cache. The mirror then holds credentials (in its container environment, root-readable) and
caches EE images on disk, which is why this suits internal machines. Changing the credentials recreates
the mirror (the cache volume is kept); running CE again drops them. Anything else secret or EE-specific
goes in `secrets/kubermatic-overlay.yaml`, merged over the KubermaticConfiguration last
(`kubectl patch --local --type merge`, offline). `remote` copies both files like `secrets.env`.
For a release tag the installer and charts come from the **official EE release tarball** on GitHub
(`kubermatic-ee-<version>-linux-<arch>.tar.gz`, public, cached as `.cache/<version>-ee-rel`): its operator
chart already names the `kubermatic-ee` image, so nothing besides `spec.imagePullSecret` is needed and the
operator (which decides the image of every other component) comes up as EE. For a commit sha there is no
tarball: the private `kubermatic-ee` image is used (`.cache/<sha>-ee-img`) and the same one-line chart switch
the release script applies is done on its charts. After the install `up` checks that the operator really runs
the wanted edition and fails loudly otherwise. (Older `.cache/<version>-ee` directories came from the image
without that switch and are no longer used; delete them.)
An existing cluster cannot change edition: `./kkp-local.sh down`, then `up`, or move it in place with
`ALLOW_EDITION_CHANGE=true` (the installer's own `--allow-edition-change`; use once, then unset).

## When 80/443 are taken: a reverse proxy in front
If another service owns 80/443 on the machine (e.g. Nginx Proxy Manager), run KKP on other host
ports and let the proxy serve the real URL:
```
HOST_HTTP_PORT=18080
HOST_HTTPS_PORT=18443
DOMAIN=kkp.lab.example.com      # required: the public name the proxy serves on 443
```
The proxy forwards `https://kkp.lab.example.com` (and, with the MLA switches on, `grafana.`,
`prometheus.`, `alertmanager.` in front of the domain, and `grafana-user.` / `alertmanager-user.` in front of `<seed name>.<domain>`, e.g. `grafana-user.kubermatic.kkp.lab.example.com`) to
`https://<machine-ip>:18443`. `up` prints the exact list. Each proxy host needs Websockets on, SNI
sent upstream (`proxy_ssl_server_name on; proxy_ssl_name $host;`, because the Gateway listener is
bound to the hostname) and no upstream certificate verification (it is signed by the local CA); the
proxy's own certificate is what browsers see. The URLs inside KKP carry no port, so opening
`https://<ip>:18443` directly does not work. User-cluster API servers and the tunnels use their own
random ports and are not affected. The host ports are fixed when the kind cluster is created, so
changing them means recreating it.

## Helm dependency cache
The KKP image ships every chart with its dependency archives already inside, but the installer
would otherwise run `helm dependency build` before each chart and download them again from GitHub
release assets, which is slow and often times out. Here they are used as they are
(`--skip-dependencies`); before an install `up` checks every chart and downloads, with retries,
only a dependency that is actually missing. The archives live in `.cache/<version>/charts`, next to
the registry-mirror image cache, and survive `down` and re-runs. `INSTALLER_BUILD_DEPS=true`
restores the installer's own download.

## Retries
The installer steps (`deploy kubermatic-master`, `seed-mla`, `usercluster-mla`) are retried when
they fail with a network error (chart download timeouts, connection resets, DNS, registry rate
limits or 5xx). Real errors (bad values, rendering failures) are not retried. Releases that
already succeeded are skipped on a retry. `INSTALL_RETRIES` (default 3) and `INSTALL_RETRY_SLEEP`
(default 15 s, times the attempt number) tune it; `INSTALL_RETRIES=1` disables retrying.

### If the worker join fails with a kubeadm `v1beta3` error
KKP 2.31 writes the user cluster's join config as `kubeadm.k8s.io/v1beta3`, which newer kubeadm
versions can no longer read, and the worker uses the kubeadm from the kind node. Find the highest
kubeadm that still reads it with `bash scripts/probe-kubeadm.sh` (downloads and checksum-verifies
each one; no cluster needed), then set `KIND_NODE_IMAGE=kindest/node:<that version>` in
`config.env`, delete the cluster (`./kkp-local.sh down`) and run `up` again.

### MLA data from a user cluster
The monitoring/logging agents in the user cluster push to
`https://<cluster-id>.<seed>.<domain>:<NodePort>` (the seed's `mla-gateway-ext`, TLS with client
certificates). That NodePort only exists inside the seed, so the `mla-gateway` tunnel exposes it on the
host like the apiserver one; the name must resolve to the host (the same wildcard DNS as for the
apiserver). Without the tunnel the agents log `connection refused` and Grafana stays empty. Check with
`./kkp-local.sh usercluster tunnels <name> status`; add it with `... tunnels <name> start`. The host
firewall must let the worker (on the same machine) reach that port, as it does for the apiserver one.

**MLA race.** KKP's datasource controller needs the project's annotation `mla.k8c.io/organization` (set once
Grafana created the project's org) when MLA is enabled on a cluster; if it is missing it gives up without
retrying, and `mla-gateway-ext` never appears. So a new cluster is created without MLA and MLA is switched on
only after that annotation exists (`MLA_ORG_WAIT_ATTEMPTS`, default 60, × `MLA_ORG_WAIT_SLEEP`, default 10s;
on timeout MLA is left off and the reason is printed). If the service still is missing, the cluster gets
`mla-force-reconcile=<ts>` at most twice while the tunnel step waits. This is a workaround for KKP behaviour.

## Colored output and kubeconfigs
When output goes to a terminal, errors are red, warnings yellow and `ok` lines green (`scripts/colorize.sh`;
`NO_COLOR=1` or `KKP_COLOR=never` turn it off, `KKP_COLOR=always` forces it). Logs written by the remote
runs stay plain text; only the display is coloured.

Getting the user-cluster kubeconfig: `usercluster join` writes `<name>-admin.kubeconfig` on the machine that
runs the stack; `./kkp-local.sh remote <host> fetch` copies it (and the logs) to `./remote/<host>/`. If it is
missing, `./kkp-local.sh usercluster kubeconfig <name>` (or `remote <host> usercluster kubeconfig <name>`,
then `fetch`) writes it again. It points at `<cluster-id>.<seed>.<domain>:<nodeport>`, so that name must
resolve to the machine and the tunnels must be running (`usercluster tunnels <name> status`).

## Machine tuning
```
KIND_CPUS=8                              # cap the node's and worker's CPU (podman update --cpus)
KIND_NODE_IMAGE=kindest/node:v1.37.0     # Kubernetes version of the seed AND of the worker's kubelet
```
The user-cluster version defaults to the newest offered patch of the kubelet's own minor,
so a newer `KIND_NODE_IMAGE` gives a newer default user cluster (needs a kind release that
supports that image; node images up to v1.37 exist). The domain uses the host's primary
IPv4 from the default route (any interface name), or `DOMAIN` if set.

## Customizing
- **Defaults** live in `templates/2.31/` (committed, so no real secrets there):
  `helm-values.yaml.tmpl` (`--helm-values`) and `kubermatic.yaml.tmpl`
  (`--config`, the KubermaticConfiguration). `__KKP_DOMAIN__` and
  `__SECRET_<NAME>__` tokens are substituted (secrets come from `secrets/secrets.env`).
- **Your own overrides**: create a `custom/` directory (gitignored). Every
  `custom/*.yaml` is passed as an extra `--helm-values` file, in sorted order,
  after the rendered one, so later files win (e.g. `custom/10-resources.yaml`).
  `custom/*.yaml.tmpl` files are rendered first and may use the tokens above.
  There is no overlay for the KubermaticConfiguration (the installer takes a
  single `--config`); edit `templates/2.31/kubermatic.yaml.tmpl` for that.

## Tests
`tests/run.sh` (unit tests, no cluster needed) and `shellcheck kkp-local.sh lib/*.sh tests/*.sh`.

## Notes
- CE uses public images only. EE needs the pull secret, see [Enterprise Edition](#enterprise-edition).
- The installer blocks at Gateway readiness until `ca-issuer` exists, so the
  issuer is applied concurrently (see `docs/spike-gateway.md`).
- Maintainer/test knob: `KKP_HOST_HTTP_PORT` / `KKP_HOST_HTTPS_PORT` change the
  kind host port mapping (default 80/443), e.g. for a rootless trial run.
