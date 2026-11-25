# Design: run anywhere (WSL or native Linux), prerequisites, remote runs

Builds on [design.md](design.md) and [design-phase2.md](design-phase2.md).

## Intent
The same `kkp-local.sh` should work on this WSL box and on a dedicated Ubuntu machine,
including starting the whole thing on that machine from the laptop over SSH, with the
prerequisites checked (and optionally installed) the same way in both places.

## Goals
- Platform detection (WSL vs native Linux) so preflight gives the right advice and the
  README/messages stop assuming WSL.
- `./kkp-local.sh prereqs check|install`: one script, local or remote. `check` never changes
  anything; `install` lists what it will change, asks, then does it (Debian/Ubuntu only;
  other distros get check-only plus instructions). `up` runs the checks first.
- `./kkp-local.sh remote <host> <cmd...>`: sync the repo and config to the host, run the
  command there inside tmux (survives a dropped SSH session), stream output, and fetch
  results back. The dashboard is reached directly at `https://kkp.<host-LAN-IP>.nip.io`
  (the user confirmed ports 80/443/22 are reachable); no SSH port-forwarding is built.

## Non-goals / anti-goals
- No SSH tunnel mode, no rootless mode, no non-Debian package installs.
- Secrets never go into git or into the process list (copied with scp, mode 600).
- `prereqs install` must never run unattended unless `--yes` is given, and never touches
  anything it did not list first.

## Constraints
- Rootful podman stays (cilium eBPF worker, ports 80/443); sudo is needed on the host for
  `up`, `down`, `usercluster *` and `prereqs install`. The script asks for the password
  once at the start (design for a TTY, so passwordless sudo is not required).
- Same code path locally and remotely: `remote` just runs `./kkp-local.sh ...` on the host.
- Downloaded binaries are pinned and verified by SHA-256 before installation.

## Design

### Platform (`lib/platform.sh`)
`detect_platform` -> `wsl` (kernel string contains "microsoft") or `linux`; `detect_arch`
-> `amd64|arm64`; `detect_distro_family` -> `debian` (ID/ID_LIKE debian or ubuntu) or `other`.
WSL-only advice: warn when MemTotal < 16 GB and point to `.wslconfig`. Native-only checks:
firewall (ufw active with 80/443 not allowed -> warning), nothing else is skipped.

### Checks (`lib/prereqs.sh`)
Fatal: kind, helm, kubectl, podman, curl present; podman >= 4.9; cgroup v2; ports 80/443 free
(`ss -ltn`, unless our own kind node holds them). Warnings with the exact fix: bpffs mounted,
podman `pids_limit` >= 16384, `fs.inotify.max_user_instances` >= 512 and
`max_user_watches` >= 524288, `net.ipv4.ip_forward=1`, free disk >= 40 GB under
`/var/lib/containers`, MemTotal vs `memory_estimate_mb` for the enabled switches. `check`
prints one line per item (ok / WARN / FAIL) and exits non-zero on any FAIL.

### Install (`prereqs install`, Debian/Ubuntu)
apt: podman, curl, jq, tmux (tmux needed on remote hosts), uidmap-free (rootful). Pinned
binaries to /usr/local/bin with SHA-256 verification: kind (default v0.29.0, the tested
version; overridable via `KIND_VERSION`), helm 3.x, kubectl. Host tuning written as
drop-ins: `/etc/sysctl.d/99-kkp-local.conf` (inotify, ip_forward),
`/etc/containers/containers.conf.d/99-kkp-local.conf` (`pids_limit`), and mounting bpffs
when missing. Prints the plan, asks `Proceed? [y/N]` (skipped with `--yes`), is idempotent.

### Remote (`lib/remote.sh`)
`remote <host> <cmd...>` with `REMOTE_DIR` (default `~/kkp-local-runner`) and optional
`REMOTE_SSH_OPTS`:
1. rsync the repo excluding `.git`, `.cache`, `.rendered`, `*kubeconfig*`, `secrets/`,
   `config.env`, `custom/`; then scp `secrets/secrets.env` and `config.env` (and `custom/`
   if present) with mode 600.
2. Long commands (`up`, `prereqs install`, `usercluster create|join`) run as
   `ssh -t host "tmux new-session -A -s kkp 'cd DIR && ./kkp-local.sh CMD; read'"` so the
   sudo password prompt works and a dropped connection leaves the run alive;
   `remote <host> attach` reattaches. Short commands (`status`, `prereqs check`) run
   directly over `ssh -t`.
3. `remote <host> fetch` copies `*-admin.kubeconfig` back to `./remote/<host>/` (gitignored).
   The seed kubeconfig points at 127.0.0.1 on the host, so seed `kubectl` is run on the host:
   `remote <host> kubectl ...`.
Host names/paths are validated (no shell metacharacters) and quoted.

## Approaches considered
1. **Same script everywhere + `remote` wrapper** (chosen).
2. Ansible/cloud-init for the host: more moving parts for a dev tool; rejected.
3. Containerize the runner: it needs rootful podman and host kernel features; rejected.

## Left to the builder
Exact pinned versions/URLs/SHA-256 values (look them up at build time, record the source),
check output formatting, tmux session naming for multiple clusters on one host.

## My calls (not agreed yet)
- Design for sudo with a password at a TTY (works with passwordless sudo too).
- kind pinned at the tested v0.29.0 by `install`; `check` accepts any kind >= v0.29.
- `up` treats FAIL items as fatal and WARN items as warnings (same as today's preflight).
- No SSH port-forward feature; the dashboard is reached at the host's LAN IP.
