# kkp-local-runner: design

## Intent
Bring up KKP 2.31+ on local kind clusters (rootful podman, WSL2) using
`kubermatic-installer deploy` only. No ArgoCD. Fast, repeatable, testable
against a released tag or any commit hash. Successor to
`temp-argocd-testing/kind-install`, reusing its architecture.

## Goals
- `VERSION=<tag|commit sha>` selects the KKP build; nothing is compiled locally.
- Phase 1: one cluster acting as master+seed, zero user clusters.
- Later phases: optional second (separate) seed; optional `bringyourown` user
  cluster per seed.
- Dashboard reachable from Windows via `kkp.<WSL-IP>.nip.io`.
- Idempotent `up`; `down` that keeps registry caches.

## Non-goals / anti-goals
- KKP < 2.31 (no nginx templates). No ArgoCD, no cloud providers, no HA.
- Anti-goal: secrets ever landing in git (public repo).

## Constraints
- Rootful podman, host prerequisites from the old HANDOFF (bpffs, memlock, pids_limit).
- Installer on 2.31+ uses Gateway API/Envoy Gateway, not nginx.

## Approaches considered
1. **Own kind clusters + `kubermatic-installer deploy`** (chosen): supports
   2 clusters, registry mirrors, WSL domain handling.
2. `kubermatic-installer local`: single cluster only, no mirrors, fixed domain
   logic; kept only as a reference for endpoint detection.
3. Port the ArgoCD flow: rejected by the user.

## Design
```
kkp-local-runner/
  kkp-local.sh          up | down | status   (later: usercluster <seed>)
  lib/                  common.sh registry.sh kind.sh fetch.sh secrets.sh
  templates/2.31/       KubermaticConfiguration, helm values, Seed, CA issuer
  config.env.example    VERSION, SEEDS, DOMAIN overrides
  secrets/              GITIGNORED; *.example files are committed
  .cache/               GITIGNORED; installer + charts per version
```
`up` flow, phase 1: preflight, registry mirrors (podman network, survive
`down`), fetch installer+charts for VERSION, kind cluster with mirror
containerd patches, render templates, `deploy kubermatic-master`, CA issuer,
CoreDNS rewrite for the nip.io domain, Seed CR, print URL/login.

Fetch: tag -> GitHub release tarball. Commit sha -> extract
`kubermatic-installer` + `charts/` from `quay.io/kubermatic/kubermatic:<sha>`;
**unverified**, first task is a spike to confirm the image contains both.
Fallback: `git checkout` of /opt/kubermatic/kubermatic at the sha.

Secrets: everything sensitive (registry/pull secrets, dex static password,
minio credentials, preset, image pull secret, pre-existing seed kubeconfigs)
lives in `secrets/`, gitignored, with committed `.example` files. Where
PR #15979 added `existingSecret` (iap, minio, grafana, telemetry,
kubermatic-operator), `secrets.sh` pre-creates the Kubernetes Secret and the
rendered helm values only reference it by name. The PR does not cover dex,
MLA, or KubermaticConfiguration, so for those the rendered output goes to a
gitignored `.rendered/` dir. A pre-commit/`up` check refuses to run if
`secrets/` or `.rendered/` is not covered by .gitignore.

## Left to the builder
Exact template contents per chart, readiness waits, MetalLB vs NodePort for
phase 2 seed reachability (spike then), BYO worker join port from
`join-usercluster-node.sh`.

## My calls (not yet agreed)
- Phase 1 scope above (single cluster, no user cluster).
- Secrets dir layout and the `.rendered/` approach for non-`existingSecret` parts.
- Default login stays a dummy local-only credential supplied via `secrets/`.
