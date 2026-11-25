# Memory budget (target: 11 GB WSL VM)

Measured 2026-11-25 on v2.31.4 (rootless kind, single node, everything at 1
replica): phase 1 base + `SEED_MLA` + `USERCLUSTER_MLA`, 74 pods, all Running,
all five UIs (grafana, alertmanager, prometheus, grafana-user, alertmanager-user)
answering through IAP. Numbers: `podman exec kkp-local-control-plane crictl stats -o json`
(working set) and pod resource requests.

| | defaults (nothing tuned) | tuned values (this repo) |
|---|---|---|
| Sum of memory requests | ~13.9 GB (minio pod `Pending: Insufficient memory`) | ~4.0 GB |
| Actual working set, whole kind node | ~4.4 GB (seed MLA only, partly up) | ~4.5 GB (base + both MLA stacks) |

Where the memory goes (tuned, working set MiB):

| Part | MiB | Biggest consumers |
|---|---|---|
| base cluster (kube-system, kubermatic, envoy, cert-manager, dex) | ~2160 | kube-apiserver 739, etcd 139, operator 115, controller-manager 113 |
| `SEED_MLA` (monitoring + logging) | ~1250 | prometheus 529, alloy 174, loki 131+74, grafana 111 |
| `USERCLUSTER_MLA` (mla ns) | ~1120 | grafana-0 351, minio 121, consul 55, loki-distributed ~40 each |
| user cluster control plane + worker | not yet measured (estimate 2500) | to be measured in a rootful run |

What was tuned (templates/2.31/values-*-mla.yaml.tmpl):
- prometheus: 2 replicas -> 1, request 3Gi -> 512Mi (limit 1Gi), 2d retention, 5Gi volume.
- alertmanager 3 -> 1 replica; loki single binary 128Mi request.
- mla minio request 4Gi -> 256Mi; consul 3 -> 1 server; loki-distributed and cortex
  components to 1 replica, replication factor 1, small volumes (from the earlier ArgoCD overlay).
- IAP deployments 1 replica each.

Remaining candidates (not applied, measure before trusting):
- `mla/grafana-0` (351 MiB) is larger than the seed grafana (111 MiB): check its sidecars/limits.
- prometheus working set is ~529 MiB against a 512Mi request: reducing scrape targets
  or series would be the next lever.
- alloy (174 MiB, a DaemonSet) and the optional karma / helm-exporter (~35 MiB) could be trimmed.
- cortex components are not in the top list at idle; revisit once a user cluster
  with MLA enabled is sending data.

Preflight (`lib/memory.sh`) warns, and never refuses, when `MemAvailable` is below
the sum of: base 2600 + `SEED_MLA` 1500 + `USERCLUSTER_MLA` 1400 + `USERCLUSTER` 2500
(each is the measured working set plus ~20%; the user-cluster figure is an estimate).
Override with `KKP_MEM_NEEDED_MB`.
