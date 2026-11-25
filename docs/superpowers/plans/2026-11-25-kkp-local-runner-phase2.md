# kkp-local-runner Phase 2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `config.env`/CLI-controlled seed MLA, user-cluster MLA (both via `kubermatic-installer deploy`), and an optional `bringyourown` user cluster with a joined cilium worker, all fitting the current 11 GB WSL VM.

**Architecture:** Extends phase 1 (bash `lib/*.sh` sourced by `kkp-local.sh`, templates rendered into `.rendered/`, tests under `tests/`). New: `lib/mla.sh`, `lib/usercluster.sh`, `lib/memory.sh`, new templates, a `usercluster` subcommand group.

**Tech Stack:** bash, podman (rootful), kind, kubectl, helm, kubermatic-installer 2.31, shellcheck. Tests: `tests/run.sh` (plain bash).

**Spec:** [docs/design-phase2.md](../../design-phase2.md) (builds on [docs/design.md](../../design.md))

## Global Constraints

- KKP 2.31+, Gateway API, rootful podman, host ports 80/443, port-free URLs. Domain `kkp.<WSL-IP>.nip.io`.
- All charts via `kubermatic-installer deploy {seed-mla,usercluster-mla}` only; velero and metrics-server are out of scope.
- All new features default OFF (`SEED_MLA=false`, `USERCLUSTER_MLA=false`, `USERCLUSTER=`); environment variables win over `config.env`.
- Never copy `preset.yaml` or any `k8cConfig.yaml` from `/opt/kubermatic/temp-argocd-testing`. Borrow structure/tuning only; `dev/local-kind/self/clusters/{project,cluster}.yaml` and `dev/local-kind/values-usermla.yaml` are the allowed sources. Real secret values never enter committed files.
- Target VM is 11 GB: every component at 1 replica with small requests/limits; budget recorded in `docs/memory-budget.md`.
- Kubelet on the worker is the kind node's version; cluster version minor must be <= the kind node's minor.
- Fixed names: kind cluster `kkp-local`, node `kkp-local-control-plane`, podman network `kind`, mirrors `kind-registry-*`, datacenter `byo-local`, worker container `kkp-worker-<cluster>`.
- Match phase 1 style: `echodate`, `retry`, explicit `--kubeconfig`, idempotent steps, shellcheck clean (`.shellcheckrc` present).
- Rootful steps (join, bpffs, memlock) cannot be run by the agent (sudo needs a TTY): those verifications are listed as "USER RUN" steps and recorded as such, never claimed as passed.

## Review Focus

1. `up` with every new switch off must behave exactly as phase 1 (no extra installer calls, no new required secrets).
2. A switch on with its secrets still `CHANGEME`/missing: refuse before touching the cluster, naming the missing keys.
3. `USERCLUSTER_K8S_VERSION` newer than the kind node, or no offered version satisfying the rule: fail before creating Project/Cluster.
4. Re-run (`RECREATE_CLUSTER=false`) with an existing Cluster, a stopped worker, or stale tunnel PID files: converges, no duplicate worker, no second tunnel.
5. `down` / recreate with a worker and tunnels present: all removed, no orphaned container, volume or background process.

---

### Task 1: Config keys, secrets and the `usercluster` subcommand skeleton

**Files:**
- Modify: `kkp-local.sh`, `config.env.example`, `secrets/secrets.env.example`, `lib/preflight.sh`, `lib/secrets.sh`
- Test: `tests/test_cli.sh`, `tests/test_secrets_required.sh`

**Interfaces:**
- Produces (`lib/secrets.sh`): `required_secret_names` -> prints the secret variable names required for the current switches (base six always; `IAP_*` set when `SEED_MLA` or `USERCLUSTER_MLA` is `true`); `check_required_secrets` -> returns 1 naming every missing/CHANGEME one.
- New secret names: `DEX_IAP_GRAFANA_SECRET`, `DEX_IAP_ALERTMANAGER_SECRET`, `DEX_IAP_PROMETHEUS_SECRET`, `DEX_IAP_GRAFANA_USER_SECRET`, `DEX_IAP_ALERTMANAGER_USER_SECRET`, `IAP_COOKIE_SECRET`.
- Produces (`kkp-local.sh`): dispatch of `usercluster <create|join|tunnels|delete> <name> [start|stop|status]`; unknown verb or missing name exits non-zero with usage. Verbs call `cmd_usercluster_<verb>` (stubs printing "not implemented" until Tasks 5-6).

- [ ] **Step 1: Write failing tests.** `test_secrets_required.sh`: with both switches off `required_secret_names` outputs exactly the 6 base names; with `SEED_MLA=true` it also outputs all six IAP names; `check_required_secrets` fails and prints `DEX_IAP_GRAFANA_SECRET` when it is unset while `SEED_MLA=true`. `test_cli.sh`: `usercluster` with no verb, `usercluster bogus x`, and `usercluster create` (no name) each exit non-zero and print `Usage`.
- [ ] **Step 2: Run** `tests/run.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the functions and dispatch; update both `.example` files (new config keys commented with defaults; new secrets as `'CHANGEME'`). `preflight_secrets` now calls `check_required_secrets` after `load_secrets`. The `load_secrets` CHANGEME check stays but must only ignore unrequired keys: base behaviour unchanged when switches are off.
- [ ] **Step 4: Run** `tests/run.sh` and `shellcheck kkp-local.sh lib/*.sh tests/*.sh`. Expected: PASS, clean.
- [ ] **Step 5: Commit** `feat: phase 2 config keys, conditional secrets, usercluster subcommand skeleton`.

### Task 2: Spike - MLA stack on a throwaway cluster (no committed code besides notes)

**Files:**
- Create: `docs/spike-mla.md`

**Interfaces:** Produces answers used by Tasks 3-4: (a) hostnames and Gateway/HTTPRoute/TLS objects created by `deploy seed-mla` and `deploy usercluster-mla` on a master==seed cluster, (b) what must be enabled on KubermaticConfiguration/Seed for user-cluster MLA, (c) per-pod memory at idle.

- [ ] **Step 1:** Bring up phase 1 on a rootless kind cluster exactly as in the phase 1 e2e (`KKP_SKIP_SUDO=1 ... KKP_HOST_HTTP_PORT=18080 KKP_HOST_HTTPS_PORT=18443`, throwaway secrets file under the scratchpad).
- [ ] **Step 2:** Run `deploy seed-mla --mla-include-iap` then `deploy usercluster-mla --mla-include-iap` with the phase 1 rendered values plus a hand-written minimal values file (1 replica); capture installer logs.
- [ ] **Step 3:** Record in `docs/spike-mla.md`: `kubectl get httproute,gateway,certificate,svc -A` for the MLA namespaces; whether UIs answer (`curl -k --resolve`); which gates/settings the installer or chart required; `kubectl top pods -A` (install metrics-server temporarily in the throwaway cluster only) sorted by memory.
- [ ] **Step 4:** Delete the throwaway cluster, mirrors and temp files. **Commit** `docs: MLA spike results`.

### Task 3: MLA templates, conditional config and deploy functions

**Files:**
- Create: `lib/mla.sh`, `templates/2.31/values-seed-mla.yaml.tmpl`, `templates/2.31/values-usercluster-mla.yaml.tmpl`, `templates/2.31/settings.yaml.tmpl`, `tests/test_mla.sh`
- Modify: `templates/2.31/kubermatic.yaml.tmpl`, `templates/2.31/seed.yaml.tmpl`, `templates/2.31/helm-values.yaml.tmpl`, `lib/secrets.sh` (conditional blocks), `kkp-local.sh`

**Interfaces:**
- Consumes: spike results (Task 2), `render_templates`, `deploy_master`-style custom overlay.
- Produces (`lib/mla.sh`): `deploy_seed_mla <installer> <charts> <kubeconfig> <rendered> <custom_dir>` and `deploy_usercluster_mla <same>`: each runs `installer deploy <stack> --charts-directory ... --config <rendered>/kubermatic.yaml --helm-values <rendered>/helm-values.yaml --helm-values <rendered>/values-<stack>.yaml [custom/*.yaml] --mla-include-iap --disable-telemetry` with `KUBECONFIG` set.
- Produces (`lib/secrets.sh`): `render_templates` supports `{{#IF NAME}}...{{/IF}}` line-block conditionals evaluated on `$NAME == true`, so one `kubermatic.yaml.tmpl`/`seed.yaml.tmpl` adds `featureGates.UserClusterMLA: true` and `mla.userClusterMLAEnabled: true` only when `USERCLUSTER_MLA=true`. If the spike shows the installer does not create UI HTTPRoutes, add `templates/2.31/mla-httproutes.yaml.tmpl` rendered only when an MLA switch is on and applied by `up`.

- [ ] **Step 1: Write failing tests** (`test_mla.sh`): rendering the templates with `USERCLUSTER_MLA=true` yields `UserClusterMLA: true` and `userClusterMLAEnabled: true`, and with it unset yields neither; with both switches off `helm-values.yaml` contains no `grafana` dex client; `deploy_seed_mla` and `deploy_usercluster_mla` called with a stub installer record args containing the stack name, `--mla-include-iap`, the rendered values file and sorted custom files in that order; IAP dex redirect URIs contain `https://grafana.__` rendered as the domain with no `:` port.
- [ ] **Step 2: Run** `tests/test_mla.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** conditionals in `render_templates` (unset/`false` hides the block; must not leave tokens), the templates (single replica and small PVC sizes borrowed from `temp-argocd-testing/dev/local-kind/values-usermla.yaml`; IAP deployments for grafana, alertmanager, prometheus and the two user-cluster ones with hosts `grafana.<domain>` etc., `customProviderCA` from the `ca-issuer` CA; dex static clients added to `helm-values.yaml.tmpl` inside `{{#IF}}` blocks; `settings.yaml.tmpl` = `KubermaticSetting globalsettings` with customLinks to the enabled UIs, no `:8443`), and the two deploy functions. In `kkp-local.sh` `cmd_up`, after the Seed is Healthy: `if SEED_MLA` deploy seed MLA, `if USERCLUSTER_MLA` deploy usercluster MLA, then apply `settings.yaml` when either is on; re-apply Seed/KubermaticConfiguration rendered files before the MLA deploys.
- [ ] **Step 4: Run** `tests/run.sh` and shellcheck. Expected: PASS, clean. Then `helm template` each affected chart with the rendered values (as in phase 1 Task 5 Step 4) to catch bad keys.
- [ ] **Step 5: Commit** `feat: seed-mla and usercluster-mla via kubermatic-installer`.

### Task 4: Memory budget, tuning and preflight warning

**Files:**
- Create: `lib/memory.sh`, `docs/memory-budget.md`, `tests/test_memory.sh`
- Modify: the two MLA values templates, `lib/preflight.sh`

**Interfaces:**
- Produces (`lib/memory.sh`): `memory_available_mb` (reads `MemAvailable` from `${KKP_MEMINFO:-/proc/meminfo}`); `memory_warning <available_mb> <needed_mb> <enabled_switches>` -> prints a warning naming the switches to disable when `available < needed`, prints nothing otherwise, always returns 0. `needed_mb` comes from `KKP_MEM_NEEDED_MB` (default from `docs/memory-budget.md`'s measured value).
- Consumed by `preflight_host`.

- [ ] **Step 1: Write failing tests:** `memory_available_mb` against a fixture meminfo file; `memory_warning 3000 6000 "SEED_MLA USERCLUSTER_MLA"` output contains `SEED_MLA` and `USERCLUSTER_MLA`; `memory_warning 8000 6000 ...` prints nothing; both return 0.
- [ ] **Step 2: Run** `tests/test_memory.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** `lib/memory.sh`; call it from `preflight_host` only when an MLA switch or `USERCLUSTER` is set.
- [ ] **Step 4:** Using a rootless throwaway cluster (as Task 2), install the full stack, record per-component memory in `docs/memory-budget.md` (table: component, request, limit, observed), then iterate the values templates: `replicas: 1`, small `resources.requests/limits`, shorter retention, and disabling chart components that are optional (karma, helm-exporter, blackbox-exporter, minio-lifecycle-mgr, consul replicas) where the chart's values allow it. Stop when total observed is comfortably under the VM's 11 GB with phase 1 stack included; set the default `KKP_MEM_NEEDED_MB` to the measured total plus a margin.
- [ ] **Step 5: Run** `tests/run.sh` and shellcheck. Expected: PASS. **Commit** `feat: memory budget, tuned MLA values, low-memory warning`.

### Task 5: Project and Cluster creation, version selection

**Files:**
- Create: `lib/usercluster.sh`, `templates/2.31/usercluster.yaml.tmpl`, `docs/spike-usercluster.md`, `tests/test_usercluster.sh`
- Modify: `kkp-local.sh` (`cmd_usercluster_create`, `cmd_usercluster_delete`)

**Interfaces:**
- Produces (`lib/usercluster.sh`): `cluster_id_for <name>` -> deterministic 10-char id `[a-z0-9]` derived from the name (stable across recreates); `pick_k8s_version <kind_node_version> <requested> <offered_versions...>` -> prints the version or returns 1 with a message: if `requested` set it must be in `offered` and have minor <= the kind node's minor; else the newest offered with minor <= the kind node's minor; `usercluster_render <name> <version> <rendered_dir>`; `usercluster_create <kubeconfig> <rendered_dir> <name>`; `usercluster_delete <kubeconfig> <name>`.
- Template tokens: `__USERCLUSTER_NAME__`, `__USERCLUSTER_ID__`, `__USERCLUSTER_VERSION__`, `__SECRET_DASHBOARD_LOGIN_EMAIL__`; content = Project + UserProjectBinding + Cluster from `temp-argocd-testing/dev/local-kind/self/clusters/{project,cluster}.yaml` with `dc: byo-local`, `kubernetesDashboard`/`kyverno`/`kubelb` blocks kept as there, `mla.loggingEnabled/monitoringEnabled` inside `{{#IF USERCLUSTER_MLA}}`.

- [ ] **Step 1 (spike, `docs/spike-usercluster.md`):** on the throwaway cluster find the source of "offered versions" (KubermaticConfiguration `spec.versions` or defaulted value, or `kubectl get` of a Version resource) and confirm Project + binding + Cluster apply is enough for the dex user to see the cluster and the control plane to reach `Running`.
- [ ] **Step 2: Write failing tests:** `pick_k8s_version v1.33.1 "" v1.32.9 v1.33.11 v1.34.2` -> `v1.33.11`; requested `v1.34.2` against kind `v1.33.1` returns 1 with output containing `newer than`; requested not offered returns 1; `cluster_id_for demo` is 10 chars `[a-z0-9]` and identical on two calls; `usercluster_render` output has no `__` tokens, `dc: byo-local`, and no `mla:` block unless `USERCLUSTER_MLA=true`.
- [ ] **Step 3: Run** `tests/test_usercluster.sh`. Expected: FAIL.
- [ ] **Step 4: Implement** the functions and the two commands (`create` also waits until the Cluster's control plane is Running with a timeout; `delete` removes tunnels/worker via the Task 6 functions when present, then the Cluster CR and waits for it to disappear; the Project stays).
- [ ] **Step 5: Run** `tests/run.sh`, shellcheck, then manually `usercluster create demo` on a throwaway cluster until `Running` (control plane only; join is Task 6). Expected: PASS and Cluster Running. **Commit** `feat: usercluster create/delete`.

### Task 6: Worker join and tunnels

**Files:**
- Modify: `lib/usercluster.sh`, `kkp-local.sh`, `.gitignore`
- Create: `tests/test_join.sh`

**Interfaces:**
- Produces (`lib/usercluster.sh`): `worker_name <cluster>` -> `kkp-worker-<cluster>`; `tunnel_state_dir <cluster>` -> `${KKP_STATE_DIR:-/tmp/kkp-local-tunnels}/<cluster>`; `worker_containerd_config` (reuses `registry_containerd_patch`); `usercluster_join <kubeconfig> <name>`; `tunnels_start|stop|status <kubeconfig> <name>`; `worker_remove <name>` (container + volume); `usercluster_admin_kubeconfig <kubeconfig> <name> <out>` writes `<repo>/<name>-admin.kubeconfig` (gitignored via `*kubeconfig*`).
- Behaviour contracts: join is skipped when the node is already Ready in the user cluster; a stopped worker container is replaced; `tunnels_start` removes stale PID files (PID not alive) and never starts a second tunnel for a live PID.
- Port source: `temp-argocd-testing/kind-install/join-usercluster-node.sh` and `manage-usercluster-tunnels.sh` (host WSL-IP port-forward for apiserver NodePort and konnectivity; worker = `kindest/base` container, privileged, `--net kind`, bpffs, memlock, kubelet/kubeadm copied from `kkp-local-control-plane`; `KUBELET_EXTRA_ARGS` as in the old script).

- [ ] **Step 1: Write failing tests** (pure parts only): `worker_name`, `tunnel_state_dir` with `KKP_STATE_DIR`; `tunnels_status` reports stale for a PID file holding a dead PID and `tunnels_start`'s stale-cleanup helper removes it while keeping a live one (use `$$`); `worker_containerd_config` contains the quay mirror endpoint.
- [ ] **Step 2: Run** `tests/test_join.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the functions by porting the scripts (drop the `kind-install` paths, use the explicit kubeconfig, `echodate`, kubeconfig ownership via `hand_back_ownership`). Wire `cmd_usercluster_join` and `cmd_usercluster_tunnels`.
- [ ] **Step 4: Run** `tests/run.sh` and shellcheck. Expected: PASS, clean.
- [ ] **Step 5: USER RUN (needs a real terminal, rootful):** `./kkp-local.sh usercluster create demo && ./kkp-local.sh usercluster join demo && ./kkp-local.sh usercluster tunnels demo status`; then `kubectl --kubeconfig ./demo-admin.kubeconfig get nodes` shows the worker `Ready` and cilium, coredns, konnectivity-agent `Running`. Record the result (or the failure output) in the ledger; do not mark passed otherwise.
- [ ] **Step 6: Commit** `feat: bringyourown worker join and tunnels`.

### Task 7: Wire into `up`/`down`, re-run semantics, README

**Files:**
- Modify: `kkp-local.sh`, `README.md`, `config.env.example`
- Test: `tests/test_cli.sh`

**Interfaces:** `cmd_up` runs, after Task 3's steps: if `USERCLUSTER` is set -> `usercluster_create`, `usercluster_join`, `tunnels_start`. `cmd_down` and the recreate path remove every `kkp-worker-*` container (+ volume) and stop all tunnels in the state dir before deleting the kind cluster.

- [ ] **Step 1: Write failing tests (stubs on PATH for podman/kind/kubectl):** with all switches off, `up` (stub environment, stopping at the first stubbed cluster call) invokes none of the new functions - assert via a marker file; `down` calls `worker_remove` for each worker container listed by a stub `podman ps` and `tunnels_stop` for each state-dir entry.
- [ ] **Step 2: Run** `tests/test_cli.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the wiring and the teardown in both `down` and the `RECREATE_CLUSTER=true` path of `up`; README gains sections: switches, `usercluster` commands, memory budget, "velero/metrics-server not included", re-run behaviour.
- [ ] **Step 4: Run** `tests/run.sh` and shellcheck. Expected: PASS, clean.
- [ ] **Step 5: Agent e2e (rootless, high ports):** `SEED_MLA=true USERCLUSTER_MLA=true ./kkp-local.sh up` reaches the summary; MLA UIs answer via `curl -k --resolve`; a re-run with `RECREATE_CLUSTER=false` converges; `down` leaves no cluster, then clean up rootless artifacts.
- [ ] **Step 6: USER RUN (rootful):** `USERCLUSTER=demo SEED_MLA=true USERCLUSTER_MLA=true ./kkp-local.sh up`, open the dashboard and the MLA UIs from Windows via the nip.io hosts and log in; run `down`. Record results in the ledger as user-verified or not.
- [ ] **Step 7: Commit** `feat: phase 2 wiring, teardown and docs`.

---

## Later (not in this plan)
Phase 3: second separate seed (`deploy kubermatic-seed --separate-seed`, reachability spike) with its own optional user cluster.
