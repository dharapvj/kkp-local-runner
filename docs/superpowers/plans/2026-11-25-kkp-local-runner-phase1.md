# kkp-local-runner Phase 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `./kkp-local.sh up` brings up KKP 2.31+ (master+seed on one kind cluster, no user clusters) using `kubermatic-installer deploy`, for a tag or commit sha, reachable from Windows at `https://kkp.<WSL-IP>.nip.io:8443`.

**Architecture:** Bash, split into focused `lib/*.sh` files sourced by `kkp-local.sh`. Rootful podman + kind (`KIND_EXPERIMENTAL_PROVIDER=podman`). Installer and charts are fetched into `.cache/<version>/`. Config and secrets are rendered from `templates/2.31/` into a gitignored `.rendered/` dir. Pull-through registry mirrors persist across `down`.

**Tech Stack:** bash, podman, kind v0.29, helm, kubectl, shellcheck. Tests are plain bash scripts under `tests/` (no framework), run with `tests/run.sh`.

**Spec:** [docs/design.md](../../design.md)

## Global Constraints

- KKP 2.31+ only. Gateway API / Envoy Gateway; no nginx, no ArgoCD.
- Rootful podman. `kkp-local.sh` re-execs itself via `sudo -E` when not root (as the old `run-local-kind.sh` did). Kubeconfig is chowned back to the invoking user.
- kind cluster name `kkp-local`; kubeconfig at `./kkp-local-kubeconfig` (gitignored). All kubectl calls in the scripts use `--kubeconfig`/`KUBECONFIG`, never the current context.
- Domain is `kkp.<WSL-IP>.nip.io` (WSL IP auto-detected, overridable by `DOMAIN` in `config.env`); host ports 8080 (HTTP) / 8443 (HTTPS).
- Nothing sensitive is ever committed. `secrets/`, `.rendered/`, `.cache/`, `*kubeconfig*`, `config.env` are gitignored. **Do not copy values from `/opt/kubermatic/temp-argocd-testing/dev/*/k8cConfig.yaml` (contains real pull secrets); only copy structure.**
- Where PR #15979 added `existingSecret` (iap, minio, grafana, telemetry, kubermatic-operator), pre-create the Secret and reference it by name in helm values. Everything else is rendered into `.rendered/`.
- Registry mirrors (`kind-registry-{docker,quay,registryk8s,ghcr}` on the podman network `kind`) are never removed by `down`.
- Match the style of `temp-argocd-testing/kind-install/*.sh`: `echodate` log lines, `retry N cmd`, idempotent steps.

## Review Focus

1. Re-running `up` on an existing cluster (idempotent, no duplicate CoreDNS rewrite, no failing `kubectl create`).
2. `VERSION` that is neither a valid tag nor an existing image tag: fails fast with a clear message, leaves `.cache/` clean (no half-extracted dirs).
3. `secrets/` file missing or still containing `CHANGEME`: `up` refuses before creating any cluster.
4. WSL IP detection returns nothing (no `eth0`) and `DOMAIN` unset: fails with instruction, not a malformed domain like `kkp..nip.io`.
5. Installer waits for dex/Gateway readiness while the CA ClusterIssuer cannot exist yet (cert-manager not yet installed): must not deadlock.

---

### Task 1: Scaffold, logging helpers, secrets guard

**Files:**
- Create: `.gitignore`, `lib/common.sh`, `lib/guard.sh`, `tests/run.sh`, `tests/lib.sh`, `tests/test_guard.sh`

**Interfaces:**
- Produces (`lib/common.sh`): `echodate <msg...>`; `retry <tries> <cmd...>` (5s sleep, returns 1 after exhaustion); `require_bins <bin...>` (exits 1 naming the missing one).
- Produces (`lib/guard.sh`): `assert_gitignored <repo_root> <path...>` returns 1 and prints the offending path if `git check-ignore -q` fails for any path.
- Produces (`tests/lib.sh`): `assert_eq <expected> <actual> <label>`, `assert_fail <label> <cmd...>` (passes when cmd exits non-zero). `tests/run.sh` runs every `tests/test_*.sh`, non-zero exit if any fails.

- [ ] **Step 1:** `git init` in `/opt/kubermatic/kkp-local-runner`; write `.gitignore` containing `secrets/*` with `!secrets/*.example`, `.rendered/`, `.cache/`, `*kubeconfig*`, `config.env`.
- [ ] **Step 2: Write failing test** `tests/test_guard.sh`: in a temp git repo with only `.gitignore: secrets/*`, `assert_gitignored` succeeds for `secrets/a.env` and `assert_fail` for `rendered/b.yaml`.
- [ ] **Step 3: Run** `tests/run.sh`. Expected: FAIL (function not defined).
- [ ] **Step 4: Implement** the three libs as per Interfaces.
- [ ] **Step 5: Run** `tests/run.sh` and `shellcheck lib/*.sh tests/*.sh`. Expected: PASS, no findings.
- [ ] **Step 6: Commit** `chore: scaffold kkp-local-runner with secrets guard`.

### Task 2: Version resolution and installer fetch (starts with a spike)

**Files:**
- Create: `lib/fetch.sh`, `tests/test_fetch.sh`, `docs/spike-fetch.md`

**Interfaces:**
- Consumes: `echodate`, `require_bins`.
- Produces: `classify_version <string>` → prints `tag` (matches `^v[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$`), `sha` (`^[0-9a-f]{7,40}$`), else returns 1.
- Produces: `fetch_kkp <version> <cache_dir>` → ensures `<cache_dir>/<version>/kubermatic-installer` (executable) and `<cache_dir>/<version>/charts/` exist; prints that directory on stdout. Cached: second call does no network.

- [ ] **Step 1 (spike):** with rootful podman, run `podman create --name probe quay.io/kubermatic/kubermatic:<a recent main sha>` then `podman cp probe:/` listing for `kubermatic-installer` and `charts`. Also check `quay.io/kubermatic/kubermatic-ee` and the GitHub release tarball name for tag `v2.31.0`. Record exact image name, in-image paths, and whether a pull secret is needed in `docs/spike-fetch.md`. **If the image lacks installer or charts**, record the git-checkout fallback (`git -C /opt/kubermatic/kubermatic worktree add .cache/src-<sha> <sha>` + `make build` of the installer or `go build ./cmd/kubermatic-installer`) and implement that instead in Step 4.
- [ ] **Step 2: Write failing tests** `tests/test_fetch.sh`: `classify_version v2.31.0`→`tag`, `v2.31.0-rc.1`→`tag`, `20e33de77`→`sha`, `main` and `2.31.0` and `""` → non-zero. Also `fetch_kkp bogus-version` fails and leaves no directory under a temp cache dir.
- [ ] **Step 3: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 4: Implement** per the spike result. Extract to `<cache>/<version>.tmp` and `mv` to the final name only on success (this makes failure leave nothing behind).
- [ ] **Step 5: Run** `tests/run.sh`, then manually `fetch_kkp v2.31.0 .cache` and `.cache/v2.31.0/kubermatic-installer version`. Expected: prints a 2.31 version.
- [ ] **Step 6: Commit** `feat: fetch installer and charts by tag or sha`.

### Task 3: Registry mirrors

**Files:**
- Create: `lib/registry.sh`, `tests/test_registry.sh`

**Interfaces:**
- Produces: `REGISTRY_MIRRORS` (assoc array name→upstream URL), `REGISTRY_MIRROR_HOSTS` (name→hostname), `registry_containerd_patch` (prints the four `registry.mirrors` stanzas, same content as `registryMirrorContainerdConfig()` in the old `registry-mirror.sh`), `ensure_registry_mirrors`, `connect_registry_mirrors_to_kind_network` (idempotent).

- [ ] **Step 1: Write failing test:** `registry_containerd_patch` output contains `endpoint = ["http://kind-registry-quay:5000"]` for `quay.io` and has exactly 4 `registry.mirrors` lines.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Port** `registry-mirror.sh` to `lib/registry.sh` with those names (keep `REGISTRY_PROXY_TTL=0s` and the named volumes). Create the `kind` podman network if absent (`podman network create kind`) so mirrors can attach before the first cluster exists.
- [ ] **Step 4: Run** `tests/run.sh` and manually `ensure_registry_mirrors; podman ps --filter name=kind-registry`. Expected: 4 running containers; second call changes nothing.
- [ ] **Step 5: Commit** `feat: persistent pull-through registry mirrors`.

### Task 4: kind cluster

**Files:**
- Create: `lib/kind.sh`, `tests/test_kind.sh`

**Interfaces:**
- Consumes: `registry_containerd_patch`, `connect_registry_mirrors_to_kind_network`.
- Produces: `render_kind_config <out_file>` writes a single control-plane config with the containerd patch and `extraPortMappings` hostPort 8080→containerPort 30080 and 8443→30443 (NodePorts, which Task 6 pins on the Envoy Gateway Service); `create_kind_cluster <name> <kubeconfig_path> <recreate:true|false>`; `delete_kind_cluster <name>`.

- [ ] **Step 1: Write failing test:** `render_kind_config` output contains `hostPort: 8443`, `containerPort: 30443`, and the quay mirror endpoint.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.** `create_kind_cluster` mirrors old `createKindCluster` (reuse when `recreate=false` and cluster exists), then connects mirrors. Export `KIND_EXPERIMENTAL_PROVIDER=podman`.
- [ ] **Step 4: Run** `tests/run.sh`; manually create and delete a cluster, confirm `kubectl --kubeconfig ./kkp-local-kubeconfig get nodes` shows Ready.
- [ ] **Step 5: Commit** `feat: kind cluster with registry mirror patch and gateway nodeports`.

### Task 5: Domain detection, secrets, template rendering

**Files:**
- Create: `lib/domain.sh`, `lib/secrets.sh`, `templates/2.31/kubermatic.yaml.tmpl`, `templates/2.31/helm-values.yaml.tmpl`, `templates/2.31/ca-issuer.yaml`, `templates/2.31/seed.yaml.tmpl`, `secrets/secrets.env.example`, `config.env.example`, `tests/test_render.sh`

**Interfaces:**
- Produces (`lib/domain.sh`): `detect_domain` → prints `kkp.<ip>.nip.io` using `DOMAIN` if set, else the first IPv4 of `eth0`; returns 1 with an instruction message when neither exists.
- Produces (`lib/secrets.sh`): `load_secrets <file>` (sources it; returns 1 if missing or any value equals `CHANGEME`), `render_templates <tmpl_dir> <out_dir>` (substitutes `__KKP_DOMAIN__` and every `__SECRET_<NAME>__` for variables loaded; fails if any `__[A-Z_]+__` token remains), `create_existing_secrets <kubeconfig>` (kubectl-applies the pre-created Secrets for the `existingSecret` charts in the namespaces they live in).
- `secrets.env.example` keys: `DEX_STATIC_PASSWORD_HASH`, `DEX_ISSUER_CLIENT_SECRET`, `ISSUER_COOKIE_KEY`, `MINIO_ACCESS_KEY`, `MINIO_SECRET_KEY`, `IMAGE_PULL_SECRET_JSON` (optional for CE images), `DASHBOARD_LOGIN_EMAIL`, all `CHANGEME`.

- [ ] **Step 1: Write failing tests** `tests/test_render.sh`: (a) `detect_domain` with `DOMAIN=kkp.1.2.3.4.nip.io` prints that value; (b) with `DOMAIN` unset and no eth0 (stub via env `KKP_IP_CMD=true`) it fails and output does not contain `..`; (c) `load_secrets` fails on a file with `CHANGEME`; (d) `render_templates` on a tmp template `a: __KKP_DOMAIN__ b: __SECRET_X__` yields no `__` tokens, and fails when `X` is unset.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the libs. Source templates from `/opt/kubermatic/kubermatic/charts/kubermatic.example.ce.yaml` and `values.example.ce.yaml` (structure only). `kubermatic.yaml.tmpl` sets `ingress.domain: __KKP_DOMAIN__`, `ingress.certificateIssuer: {kind: ClusterIssuer, name: ca-issuer}`, `auth.tokenIssuer: https://__KKP_DOMAIN__:8443/dex`, `skipTokenIssuerTLSVerify: true`, feature gates as in the old config. `helm-values.yaml.tmpl` sets dex ingress/HTTPRoute host, dex static user, and the envoy-gateway-controller `envoyService.patch` as JSONMerge pinning `http`→30080 and `https`→30443 and `type: NodePort` (see `charts/envoy-gateway-controller/values.yaml` ~L128-146 for the key path; confirm with `helm template`). Copy `ca-issuer.yaml` unchanged from `temp-argocd-testing/dev/local-kind/ca-issuer.yaml` (the self-signed leaf-is-not-a-CA fix) plus a `selfsigned-issuer` ClusterIssuer.
- [ ] **Step 4: Run** `tests/run.sh` and `helm template charts/envoy-gateway-controller -f .rendered/helm-values.yaml | grep nodePort`. Expected: PASS, both nodePorts present.
- [ ] **Step 5: Commit** `feat: domain detection, secrets loading, template rendering`.

### Task 6: Install flow

**Files:**
- Create: `lib/install.sh`, `docs/spike-gateway.md`

**Interfaces:**
- Consumes: `fetch_kkp`, `render_templates`, `create_existing_secrets`, `retry`.
- Produces: `install_issuers_when_ready <kubeconfig> <rendered_dir>` (background-safe: waits for the `clusterissuers.cert-manager.io` CRD and cert-manager webhook, then applies `ca-issuer.yaml`, then waits for `certificate/local-kind-ca` Ready); `deploy_master <installer> <charts_dir> <kubeconfig> <rendered_dir>`; `patch_coredns_for_domain <kubeconfig> <domain>`; `apply_seed <installer> <kubeconfig> <rendered_dir>`; `wait_seed_healthy <kubeconfig> <timeout>`.

- [ ] **Step 1 (spike, record in `docs/spike-gateway.md`):** run the installer once by hand against a fresh kind cluster and record: (a) the Envoy Gateway proxy Service name/namespace that CoreDNS must rewrite the domain to (`kubectl get svc -A -l gateway.envoyproxy.io/owning-gateway-name`); (b) whether the installer blocks waiting for dex/Gateway while no issuer exists (decides if the background issuer apply in Step 3 is required, or merely safe); (c) required `--skip-charts`/flags (`--storageclass copy-default`, `--disable-telemetry` were used before); (d) how a sha-built installer behaves with an unreleased chart set.
- [ ] **Step 2:** Implement `deploy_master` as `"$installer" deploy kubermatic-master --charts-directory <charts> --config <rendered>/kubermatic.yaml --helm-values <rendered>/helm-values.yaml --storageclass copy-default --disable-telemetry`, with flags adjusted per the spike.
- [ ] **Step 3:** Implement `install_issuers_when_ready` and run it in the background (`&`, with `wait` after `deploy_master`) so Review Focus 5 cannot deadlock. Implement `patch_coredns_for_domain` idempotently (skip when the Corefile already contains `rewrite name <domain>`; rewrite target from spike (a)). Implement `apply_seed`: `installer convert-kubeconfig` on a copy of the kubeconfig, replace the server with `kubernetes.default.svc.cluster.local.`, create Secret `kind-local-seed-kubeconfig` in `kubermatic`, apply `seed.yaml` (the structure from `temp-argocd-testing/dev/local-kind/seed.yaml`, datacenter `byo-local` with `bringyourown: {}` so Phase 3 needs no Seed change).
- [ ] **Step 4: Verify manually** against a fresh cluster: `kubectl get seed -n kubermatic` shows `Healthy`; `curl -k https://<domain>:8443/` returns 200 from the WSL host; run Steps 2-3 a second time and confirm no errors and a single rewrite line in the Corefile.
- [ ] **Step 5: Commit** `feat: kubermatic-installer based master+seed install`.

### Task 7: CLI, README, end-to-end

**Files:**
- Create: `kkp-local.sh`, `lib/preflight.sh`, `README.md`, `tests/test_cli.sh`

**Interfaces:**
- Consumes: everything above.
- Produces: `./kkp-local.sh up|down|status`. Config from `config.env` (`VERSION` required, `DOMAIN`, `RECREATE_CLUSTER=true`). `preflight` checks bins (kind, helm, kubectl, podman, curl), `/sys/fs/bpf` mounted, memlock/pids_limit per the old HANDOFF (warn with the exact fix command), `assert_gitignored` for `secrets/ .rendered/ .cache/ config.env`, and `load_secrets`, all before any cluster is touched. `down` = delete kind cluster + remove kubeconfig; mirrors untouched. `status` prints cluster, seed phase, dashboard URL.

- [ ] **Step 1: Write failing tests** `tests/test_cli.sh`: `kkp-local.sh` with no args exits non-zero and prints usage; `up` with `VERSION` unset exits non-zero mentioning `VERSION`; `up` with `secrets/secrets.env` absent exits non-zero before any `kind`/`podman` call (PATH-stub both to fail loudly if invoked).
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** `kkp-local.sh` (sudo re-exec, source libs, dispatch) and `lib/preflight.sh`. `up` order: preflight → ensure_registry_mirrors → fetch_kkp → create_kind_cluster → load_secrets/render_templates → create_existing_secrets → (background issuers) deploy_master → patch_coredns → apply_seed → wait_seed_healthy → print summary and login.
- [ ] **Step 4: Run** `tests/run.sh`, `shellcheck kkp-local.sh lib/*.sh`. Expected: PASS.
- [ ] **Step 5: End-to-end:** with `VERSION=v2.31.0` (or newest 2.31 tag) run `./kkp-local.sh up` from a real terminal, open the dashboard from Windows via the nip.io URL and log in. Then repeat with `VERSION=<a main commit sha>`. Then `./kkp-local.sh down` and confirm the 4 mirror containers still run.
- [ ] **Step 6:** Write `README.md` (prereqs from the old HANDOFF, `secrets/` setup, usage, troubleshooting). Confirm `git status` shows no secrets, rendered files or kubeconfigs, and commit `feat: kkp-local.sh up/down/status`.

---

## Later phases (not in this plan)

Phase 2: second separate seed (shared `kind` podman network, `deploy kubermatic-seed --separate-seed`, reachability spike: MetalLB vs NodePort). Phase 3: `bringyourown` user cluster per seed, ported from `kind-install/join-usercluster-node.sh` and `manage-usercluster-tunnels.sh`.
