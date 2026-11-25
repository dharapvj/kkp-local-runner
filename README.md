# kkp-local-runner

KKP 2.31+ on local kind (rootful podman, WSL2), installed with
`kubermatic-installer deploy`. No ArgoCD, nothing compiled locally: the
installer and charts come from `quay.io/kubermatic/kubermatic:<tag-or-sha>`.

Phase 1: one cluster acting as master+seed, no user clusters. See
[docs/design.md](docs/design.md); later phases (second seed, bringyourown user
clusters) are listed at the end of the plan in `docs/superpowers/plans/`.

## Prerequisites
- `kind`, `helm`, `kubectl`, `podman`, `curl`, run from a **real terminal**
  (sudo needs a TTY; the script re-executes itself as root).
- Host tuning (the script warns with the exact fix): `/sys/fs/bpf` mounted,
  podman `pids_limit = 16384` in `/etc/containers/containers.conf`.
- Host ports **80 and 443** on the WSL VM must be free (the Gateway listens on
  fixed 80/443, so there is no port in any URL).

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
Dashboard: `https://kkp.<WSL-eth0-IP>.nip.io` (override with `DOMAIN` in
`config.env`); accept the self-signed CA warning. Use the kubeconfig
`./kkp-local-kubeconfig`, not your current context.

Re-run `up` with `RECREATE_CLUSTER=false` to reuse the existing cluster.
The 4 pull-through registry mirrors (`kind-registry-*`) persist across `down`;
remove them with `podman rm -f kind-registry-{docker,quay,registryk8s,ghcr}`.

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
- Only public CE images are supported (no pull secret handling yet).
- The installer blocks at Gateway readiness until `ca-issuer` exists, so the
  issuer is applied concurrently (see `docs/spike-gateway.md`).
- Maintainer/test knob: `KKP_HOST_HTTP_PORT` / `KKP_HOST_HTTPS_PORT` change the
  kind host port mapping (default 80/443), e.g. for a rootless trial run.
