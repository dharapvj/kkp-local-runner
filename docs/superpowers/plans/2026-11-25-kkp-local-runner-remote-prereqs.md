# kkp-local-runner: platform detection, prereqs, remote runs - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `./kkp-local.sh prereqs check|install` and `./kkp-local.sh remote <host> <cmd>`, with platform-aware preflight, working the same on WSL and a native Ubuntu host.

**Architecture:** Three new focused libs (`lib/platform.sh`, `lib/prereqs.sh`, `lib/remote.sh`) sourced by `kkp-local.sh`; everything that touches the system takes a path prefix / source override so it can be unit-tested with stubs; `remote` only wraps ssh/rsync/scp around the same script.

**Tech Stack:** bash, ssh/rsync/scp, tmux (on the remote host), apt (Debian/Ubuntu), sha256sum, shellcheck. Tests: `tests/run.sh`.

**Spec:** [docs/design-remote-prereqs.md](../../design-remote-prereqs.md)

## Global Constraints

- Debian/Ubuntu only for `prereqs install`; other distros get `check` plus instructions. Rootful podman; sudo asked once at the start (TTY), never assumed passwordless.
- `check` changes nothing. `install` prints every action first and asks `Proceed? [y/N]` unless `--yes`; never touches anything it did not list.
- Downloaded binaries are pinned and verified by SHA-256 before install; versions/URLs/hashes are looked up at build time and recorded in `lib/prereqs.sh` with their source URL. Default pins: kind v0.33.0 (`KIND_VERSION` overrides), a current helm 3.x, a current kubectl. `check` accepts kind >= v0.29.
- Secrets only travel by scp (mode 600), never in argv, git or logs. Host and path values are validated and quoted (no shell metacharacters).
- Same code path locally and remotely: `remote` runs `./kkp-local.sh ...` on the host. No SSH port-forward feature.
- Match phase 1/2 style (`echodate`, explicit args, shellcheck clean via `.shellcheckrc`, tests under `tests/`).
- Things only a real second machine can prove (apt installs, sudo prompt inside tmux, real rsync/ssh, firewall) are USER RUN steps, recorded as not verified.

## Review Focus

1. `prereqs install` with a declined prompt or a failed checksum changes nothing (no partial installs, no leftover temp files).
2. `prereqs check` on an already-correct host prints no WARN/FAIL and exits 0; on a host missing kind exits non-zero naming it.
3. `remote` with a hostile host or path (`a b`, `$(x)`, `;rm`, leading `-`) is rejected before any ssh/rsync runs.
4. `remote` never puts secret values in argv or the process list, and the copied files end up mode 600 on the host.
5. `up` on WSL vs native Linux gives the right platform-specific advice and no WSL wording on native Linux.

---

### Task 1: Platform detection and version helpers

**Files:**
- Create: `lib/platform.sh`, `tests/test_platform.sh`

**Interfaces:**
- Produces: `detect_platform` -> `wsl|linux` (reads `${KKP_PROC_VERSION:-/proc/version}`, "microsoft" case-insensitive => `wsl`); `detect_arch` -> `amd64|arm64` (from `${KKP_UNAME_M:-$(uname -m)}`, `x86_64`/`aarch64`, else returns 1); `detect_distro_family` -> `debian|other` (reads `${KKP_OS_RELEASE:-/etc/os-release}`, `ID` or `ID_LIKE` contains `debian` or `ubuntu`); `version_ge <have> <want>` -> returns 0 when semver-ish `have >= want` (accepts a leading `v`, compares numerically by field).

- [ ] **Step 1: Write failing tests:** fixtures for a WSL `/proc/version` line and a native one; os-release fixtures for ubuntu, debian, fedora; `uname -m` values; `version_ge v0.33.0 v0.29.0` ok, `v0.29.0 v0.33.0` fails, `v0.29.0 0.29.0` ok, `4.9.3 4.10.0` fails, `5.0.0 4.9` ok.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the four functions.
- [ ] **Step 4: Run** `tests/run.sh` + `shellcheck`. Expected: PASS, clean. **Commit** `feat: platform detection and version helpers`.

### Task 2: `prereqs check`

**Files:**
- Create: `lib/prereqs.sh`, `tests/test_prereqs.sh`
- Modify: `lib/preflight.sh`, `kkp-local.sh`

**Interfaces:**
- Consumes: Task 1 functions, `require_bins`, `memory_available_mb`/`memory_estimate_mb`.
- Produces (`lib/prereqs.sh`): each check is a function printing exactly one line `ok|WARN|FAIL: <item> - <detail/fix>` and returning 0/1 (FAIL only); `prereqs_check` runs all, prints them, returns 1 if any FAIL. Checks: `check_binaries` (kind helm kubectl podman curl jq: FAIL naming each missing one), `check_kind_version` (>= v0.29, parsed from `kind version`), `check_podman_version` (>= 4.9), `check_cgroup_v2` (`${KKP_CGROUP_FS:-/sys/fs/cgroup}/cgroup.controllers` exists), `check_ports_free` (80/443 via `ss -ltn`; passes if our `kkp-local-control-plane` holds them), `check_bpffs` (WARN), `check_pids_limit` (WARN, reuses the phase 1 logic), `check_inotify` (`fs.inotify.max_user_instances` >= 512, `max_user_watches` >= 524288, read from `${KKP_PROC_SYS:-/proc/sys}`; WARN), `check_ip_forward` (WARN), `check_disk` (>= 40 GB free under `${KKP_DISK_PATH:-/var/lib/containers}` falling back to `/`; WARN), `check_memory` (MemTotal vs `memory_estimate_mb` for enabled switches; on WSL the WARN names `.wslconfig`), `check_firewall` (native only: `ufw status` active and 80/443 not allowed -> WARN; skipped on WSL).
- CLI: `./kkp-local.sh prereqs check` (needs no sudo); `up` calls `prereqs_check`, fatal on FAIL, warnings kept; the duplicated checks in `preflight_host` are removed in favour of this.

- [ ] **Step 1: Write failing tests** with PATH stubs and fixture dirs for every injectable source: all-good fixture => no `WARN`/`FAIL` lines and rc 0; missing `kind` => `FAIL: binaries` naming it and rc 1; old kind (`v0.28.0`) => FAIL; low inotify => `WARN` naming the sysctl and the fix command; non-cgroup-v2 => FAIL; WSL fixture with 8 GB MemTotal and `SEED_MLA=true` => WARN mentioning `.wslconfig`; native fixture does not mention WSL anywhere in its output.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the checks and `prereqs_check`; wire the `prereqs` subcommand and `up`.
- [ ] **Step 4: Run** `tests/run.sh` + `shellcheck`; also run `./kkp-local.sh prereqs check` on this machine and read the output for false positives. Expected: PASS, clean, sensible output. **Commit** `feat: prereqs check and platform-aware preflight`.

### Task 3: `prereqs install`

**Files:**
- Modify: `lib/prereqs.sh`, `kkp-local.sh`, `config.env.example`
- Test: `tests/test_prereqs_install.sh`

**Interfaces:**
- Produces: `verify_sha256 <file> <expected>`; `prereqs_plan` -> prints one line per action that is actually needed (apt packages missing, each binary missing or outdated, sysctl drop-in differences, containers.conf drop-in, bpffs mount); `prereqs_install [--yes]`: refuses unless Debian/Ubuntu (prints manual instructions otherwise), prints the plan, asks `Proceed? [y/N]` (no read from non-TTY without `--yes`), then applies. Every write goes under `${KKP_PREFIX:-}` (`/usr/local/bin`, `/etc/sysctl.d/99-kkp-local.conf`, `/etc/containers/containers.conf.d/99-kkp-local.conf`) so tests use a temp prefix; downloads go to a temp dir removed on any exit; install happens only after `verify_sha256` passes. Pin table in `lib/prereqs.sh`: name, version, URL template (per arch), SHA-256 per arch, and a comment with the source URL each hash was copied from.
- Drop-in content (pure functions, tested): `sysctl_dropin` (`fs.inotify.max_user_instances=512`, `fs.inotify.max_user_watches=524288`, `net.ipv4.ip_forward=1`), `containers_dropin` (`[containers]\npids_limit = 16384`).

- [ ] **Step 1: Write failing tests:** `verify_sha256` ok/mismatch; `sysctl_dropin` and `containers_dropin` exact content; `prereqs_plan` on a host whose stubs say "everything present" prints nothing and on a host missing `jq` and `kind` lists exactly those; `prereqs_install` answering `n` (stdin) leaves the temp prefix empty and no downloader stub was called; a download stub returning a file with the wrong hash installs nothing and leaves no temp dir; with `--yes` and good hashes the temp prefix gets the binaries (mode 755) and both drop-ins, and running it twice changes nothing the second time; non-Debian os-release prints instructions and does nothing.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** Look up current pinned versions/URLs/SHA-256 values from the projects' official release/checksum files at build time (kind v0.33.0, helm 3.x, kubectl) and record sources. apt via `apt-get install -y` of only the missing packages (`podman curl jq tmux`).
- [ ] **Step 4: Run** `tests/run.sh` + `shellcheck`. Expected: PASS, clean. **USER RUN:** `./kkp-local.sh prereqs install` on a fresh Ubuntu host. **Commit** `feat: prereqs install with pinned, verified binaries`.

### Task 4: `remote`

**Files:**
- Create: `lib/remote.sh`, `tests/test_remote.sh`
- Modify: `kkp-local.sh`, `.gitignore` (`remote/`), `config.env.example` (`REMOTE_DIR`, `REMOTE_SSH_OPTS`)

**Interfaces:**
- Produces: `valid_remote_host <h>` (`user@host` or `host`, `^[A-Za-z0-9._@-]+$`, no leading `-`), `valid_remote_dir <d>` (`^[A-Za-z0-9._/~-]+$`, no `..`), `remote_is_long <cmd>` -> true for `up`, `prereqs install`, `usercluster create|join`; `remote_run <host> <cmd...>`: validate, sync, then run; `remote_sync <host>`; `remote_fetch <host>`; `remote_attach <host>`.
- Behaviour: sync = `rsync -az --delete` of the repo excluding `.git .cache .rendered *kubeconfig* secrets/ config.env custom/ remote/` to `host:REMOTE_DIR/`, then `scp` of `secrets/secrets.env`, `config.env`, and `custom/` when present; files are chmod 600 on the host in the same ssh call. Long commands run as `ssh -t host "tmux new-session -A -s kkp 'cd DIR && ./kkp-local.sh CMD; read'"` (CMD single-quoted and re-validated); short ones as `ssh -t host "cd DIR && ./kkp-local.sh CMD"`; `fetch` copies `*-admin.kubeconfig` into `./remote/<host>/` (dir 700, files 600); `kubectl ...` runs `ssh -t host "cd DIR && kubectl --kubeconfig ./kkp-local-kubeconfig ..."`. `REMOTE_SSH_OPTS` is word-split into ssh/rsync/scp `-e`/`-o` options (validated like the host).

- [ ] **Step 1: Write failing tests** with `ssh`, `rsync`, `scp` stubs on PATH recording argv: hostile hosts/dirs (`"a b"`, `'$(touch x)'`, `';ls'`, `-oProxyCommand=x`, `../x`) are rejected and no stub ran; the rsync argv contains every exclude and not `secrets.env`; no recorded argv contains any value from a fixture `secrets.env`; scp is called with `secrets/secrets.env` and the follow-up ssh contains `chmod 600`; `up` produces a tmux command, `status` does not; `fetch` creates `remote/<host>` mode 700.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** and wire `remote <host> <cmd...>|attach|fetch|kubectl ...` into the CLI dispatch (no sudo re-exec locally for `remote`).
- [ ] **Step 4: Run** `tests/run.sh` + `shellcheck`. Expected: PASS, clean. **USER RUN:** `./kkp-local.sh remote <host> prereqs check`, then `remote <host> up` and reattach with `remote <host> attach`. **Commit** `feat: remote runs over ssh with tmux`.

### Task 5: Docs and WSL wording

**Files:** Modify `README.md`, `config.env.example`, `lib/domain.sh`, `lib/worker.sh` (comments only).

- [ ] **Step 1:** README: replace WSL-only wording with "WSL2 or native Linux"; add sections for `prereqs` and `remote` (what runs where, sudo prompt, tmux reattach, dashboard at the host's LAN IP, secrets travel by scp, the kind version note: `KIND_VERSION`, newer `KIND_NODE_IMAGE` needs kind >= the version that supports it).
- [ ] **Step 2: Verify** `grep -ri wsl` shows WSL mentioned only where it is genuinely platform-specific (platform detection, `.wslconfig` advice, the README note). Run `tests/run.sh` + `shellcheck`. **Commit** `docs: platform-neutral README, prereqs and remote usage`.

---

## Later (not in this plan)
Second separate seed (`deploy kubermatic-seed --separate-seed`), and the deferred minors listed after phase 2.
