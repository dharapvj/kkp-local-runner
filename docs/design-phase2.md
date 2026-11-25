# kkp-local-runner phase 2: MLA stack + optional user cluster

Builds on [design.md](design.md) (phase 1: master+seed on one kind cluster via
`kubermatic-installer deploy kubermatic-master`). Same repo, same conventions.

## Intent
Make the local KKP useful for testing real workloads: the full monitoring and
logging stack on the seed, user-cluster MLA, and an optional `bringyourown`
user cluster with a joined cilium worker, all driven by the installer where the
installer can do it. A second seed comes after this phase.

## Goals
- Optional seed stack via `kubermatic-installer deploy seed-mla`
  (prometheus, alertmanager, grafana, loki, alloy, node-exporter,
  kube-state-metrics, blackbox-exporter, karma, helm-exporter, IAP).
- Optional user-cluster MLA via `kubermatic-installer deploy usercluster-mla`
  (cortex, loki-distributed, minio, consul, alertmanager-proxy, grafana,
  mla-secrets, IAP via `--mla-include-iap`). Seed MLA and user-cluster MLA are
  separate switches; "full" means both on.
- Optional project + `bringyourown` user cluster in the existing seed, created
  without ArgoCD, with a worker container joined to it, plus the background
  tunnels needed to use it from WSL.
- Everything controlled by `config.env` keys and by CLI subcommands; nothing is
  on by default, so phase 1 behaviour is unchanged.
- Reuse the tuning from `temp-argocd-testing` (single replicas, small volumes,
  cilium/eBPF cluster spec, konnectivity settings) as templates.

## Non-goals / anti-goals
- No second seed (next phase). No ArgoCD. No cloud providers.
- Do NOT copy `preset.yaml` or any `k8cConfig.yaml` from `temp-argocd-testing`;
  never put secrets into committed templates (public repo).
- velero and metrics-server (both in the old ArgoCD stack) are not deployed:
  no installer command covers them and charts are to be installed only through
  installer commands. Revisit later; say so in the README.
- Anti-goal: leaving the cluster in a state `up` cannot re-run against.

## Constraints
- KKP 2.31+, rootful podman, Gateway API; no ports in URLs (host 80/443).
- Hostnames for MLA UIs live under the same domain, e.g.
  `grafana.<domain>`, `grafana-user.<domain>`, `prometheus.<domain>`,
  `alertmanager.<domain>`. The Gateway must serve them (installer wires
  HTTPRoutes for these); the nip.io wildcard already resolves them.
- Dex needs static clients for every IAP deployment (grafana, alertmanager,
  prometheus, grafana_user_self, alertmanager_user_self; see
  `temp-argocd-testing/dev/local-kind/values.yaml`) with redirect URIs on the
  port-free domain, and their secrets come from `secrets/secrets.env`.
- IAP's oauth2-proxy must trust dex: keep using the CA issuer
  (`ca-issuer`) and distribute its CA to IAP/MLA (the old
  `createIapTrustedCaSecret` idea; the installer's `customProviderCA` value).
- Memory: the target VM is 11 GB (see "Memory" below); every component is
  tuned for a small footprint and the result is documented.

## Approaches considered
1. **Subcommands plus a config-driven `up`** (chosen): `up` deploys what
   `config.env` enables, and `usercluster create|join|tunnels|delete` also work
   on their own on an existing cluster. Matches "optional via CLI flag or config".
2. A separate script per feature (as in the old `kind-install/`): rejected,
   more entry points, duplicated preflight.
3. User cluster as a rendered YAML the user applies by hand: rejected, the
   join step needs scripting anyway.

## Design

### Config (`config.env`)
```
SEED_MLA=false            # deploy seed-mla
USERCLUSTER_MLA=false     # deploy usercluster-mla (+ IAP)
USERCLUSTER=              # empty: none. A name (e.g. kkp-demo): up also creates + joins it
USERCLUSTER_K8S_VERSION=  # optional; default: newest version the cluster's KubermaticConfiguration offers
```
Environment variables win over `config.env` (phase 1 fix).

### CLI
```
./kkp-local.sh up
./kkp-local.sh usercluster create <name>   # Project + owner binding + Cluster CR, wait until control plane Running
./kkp-local.sh usercluster join <name>     # start worker container, kubeadm join, start tunnels
./kkp-local.sh usercluster tunnels <name> start|stop|status
./kkp-local.sh usercluster delete <name>   # tunnels, worker container + volume, Cluster CR (project kept)
```
`down` additionally removes any worker containers/tunnels it knows about.

### Templates (`templates/2.31/`)
- `values-seed-mla.yaml.tmpl`, `values-usercluster-mla.yaml.tmpl`: reduced
  replicas/volume sizes from the old overlays, IAP deployments with
  port-free hosts, `customProviderCA`.
- Dex static clients for the MLA IAP deployments are added to
  `helm-values.yaml.tmpl` only when the corresponding stack is enabled (or
  always, harmless; builder's call).
- `usercluster.yaml.tmpl`: Project, UserProjectBinding (email from
  `DASHBOARD_LOGIN_EMAIL`), Cluster. The Cluster spec is the proven BYO spec
  from `temp-argocd-testing/dev/local-kind/self/clusters/cluster.yaml`
  (cilium 1.18.2, `proxyMode: ebpf`, `exposeStrategy: NodePort`,
  `apiserverNetworkPolicy`, konnectivity, apiserver/controller-manager/
  scheduler replicas 1, etcd 3 members of 5Gi, MLA on when the matching stack
  is on), with the datacenter changed to this repo's `byo-local`.
  `proxyMode: ebpf` needs the rootful/bpffs/memlock prerequisites phase 1
  already warns about.
- KubermaticSettings (`globalsettings`) with customLinks to the enabled UIs.

### Install flow additions (in `up`, after the Seed is Healthy)
1. If `SEED_MLA`: render values, `deploy seed-mla` with `--helm-values` for the
   rendered base values, the seed-mla values and `custom/*.yaml`.
2. If `USERCLUSTER_MLA`: `deploy usercluster-mla` (with `--mla-include-iap`)
   likewise. Both reuse `--skip-seed-validation kubermatic` logic where the
   flag applies.
3. If `USERCLUSTER` set: `usercluster create` then `join` then tunnels.
Each step idempotent so `up` with `RECREATE_CLUSTER=false` can re-run.

### Join/tunnel logic (port of `kind-install/join-usercluster-node.sh` and
`manage-usercluster-tunnels.sh`)
Worker = `kindest/base` container on the `kind` podman network, `--privileged`,
bpffs bind-mounted, memlock unlimited, same containerd registry-mirror patch as
the kind node, kubeadm/kubelet/kubectl copied from the seed node
(`kkp-local-control-plane`), kubelet args for running in a container, join with
a fresh token while a temporary port-forward exposes the apiserver NodePort on
the WSL host IP. Persistent tunnels: apiserver-external and konnectivity-server,
setsid-detached with PID files under a state dir. Admin kubeconfig for the user
cluster is written next to the seed kubeconfig as `<name>-admin.kubeconfig`
(gitignored like other kubeconfigs, handed back to the sudo user).

### Spikes the builder must do first (answers decide details)
1. How the Cluster CR's `spec.version` is chosen and validated, and whether
   the dex user is already allowed to see the Project (binding sufficient).
2. Which Gateway/HTTPRoute hostnames the MLA stacks create, and whether the
   self-signed `ca-issuer` is wired for them (the old setup patched
   per-ingress issuers; Gateway TLS may be a wildcard on the existing
   Gateway).
3. Peak memory of the full stack on this VM; adjust defaults if it does not fit.

## Left to the builder
Chart value details beyond the old overlays; whether dex clients are always or
conditionally added; wait/timeout values; state-dir location for tunnel PIDs;
exact worker naming (`kkp-worker-<cluster>` as before is fine).

## My calls (not agreed yet)
- All new features default off; `config.env.example` shows them commented.
- velero and metrics-server dropped for now (no installer command).
- The `usercluster` subcommand group and `<name>-admin.kubeconfig` naming.
- Worker count is 1 per user cluster.

## Calls made after the builder check (mine; marked so you can overrule)
- **Kubelet/version skew.** The worker's kubelet is the kind node's version
  (kind v0.29 node: K8s 1.33.x). `usercluster create` defaults the cluster
  version to the newest version KKP offers whose minor is <= the kind node's
  minor, and refuses (before creating anything) a `USERCLUSTER_K8S_VERSION`
  whose minor is greater than the kind node's. Downloading matching binaries is
  out of scope.
- **Memory (agreed with the user).** Target is the current 11 GB WSL VM, no
  increase for now. Reducing memory is an explicit goal of this phase: every
  component gets requests/limits and replicas sized for a test setup (single
  replica, small caches/volumes, disable what is not needed such as karma,
  helm-exporter or loki/cortex components where the chart allows, short
  retention). The builder measures actual usage (`kubectl top`/cgroup via
  `podman stats`) per component after the stack is up, records it in
  `docs/memory-budget.md`, and iterates on the values until the full stack plus
  one user cluster fits with headroom. `up` warns (does not refuse) when
  MemAvailable is below the measured threshold and names switches to turn off.
- **Routes.** If the spike shows `seed-mla`/`usercluster-mla` do not create
  Gateway HTTPRoutes/TLS for the UIs on a master==seed cluster, this repo
  renders its own HTTPRoutes (config, not charts), keeping the UIs.
  Dashboard/dex namespaces stay out of any watched-namespace list.
- **MLA enablement.** Conditional on `USERCLUSTER_MLA`: the rendered
  KubermaticConfiguration gets `featureGates.UserClusterMLA: true` and the Seed
  gets `mla.userClusterMLAEnabled: true`; both are re-applied (apply is
  idempotent) before the MLA deploy and before any Cluster CR is created.
- **Join/tunnels.** Reuse the old mechanism: the worker reaches the apiserver
  NodePort and konnectivity through port-forwards bound on the WSL host IP.
  Contracts relied on: kind cluster name `kkp-local` (node container
  `kkp-local-control-plane`), podman network `kind`, mirror containers
  `kind-registry-*`. Tunnels last for the session only; after a WSL restart run
  `usercluster tunnels <name> start`.
- **Re-runs.** `RECREATE_CLUSTER=true` removes workers, tunnels and PID files
  before replacing the kind cluster (a recreate wipes all cluster data).
  With `false`: Project/Cluster are applied, a worker whose node is already
  Ready is skipped, a stopped worker container is replaced, stale PID files
  are cleaned. An existing Cluster that is not Running is waited on, not
  recreated.
- **Secrets.** `secrets.env.example` gains the dex/IAP static-client secrets
  (grafana, alertmanager, prometheus, grafana_user_self, alertmanager_user_self)
  and the oauth2-proxy cookie secrets, all CHANGEME, only required when the
  matching switch is on.
