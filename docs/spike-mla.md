# Spike: MLA stacks (2026-11-25, v2.31.4, rootless kind, phase 1 base)

Method: phase 1 `up`, then `deploy seed-mla --mla-include-iap` and
`deploy usercluster-mla --mla-include-iap` with only IAP/dex values added and
every other chart value at its default.

## (a) Routing and TLS: the installer does it
- `deploy seed-mla` creates HTTPRoutes `grafana-iap`, `alertmanager-iap`,
  `prometheus-iap` in namespace `monitoring`, attached to the `kubermatic`
  Gateway, and labels the namespace `kubermatic.io/gateway-access=true`.
- Per-host TLS: Certificates `monitoring-<name>-iap` appear in `kubermatic`
  (Gateway cert-manager integration, issuer = the configured `ca-issuer`) and are Ready.
- All three UIs answer through IAP: HTTP 302 to `https://<domain>/dex/auth?...client_id=<name>`.
  => no custom HTTPRoutes are needed.
- The `iap` chart's per-deployment keys are `name, replicas, client_id,
  client_secret, encryption_key, config{...}, upstream_service, upstream_port,
  ingress.host` (host only; no ingress class/TLS needed with HTTPRoutes).
  Dex needs a static client per IAP `client_id` with redirect
  `https://<host>.<domain>/oauth2/callback`.
- **IAP must trust dex's CA**: `iap.customProviderCA: {secretName, secretKey}`
  refers to a Secret *in the IAP release namespace* holding the CA cert.
  Namespaces `monitoring` and `mla` and that Secret (key `ca.crt`, from
  `cert-manager/local-kind-ca-secret`) were created before the installer ran;
  the IAP pods mount it. `up` must do this too.
- `iap.deployments` differs between the two stacks (seed: grafana,
  alertmanager, prometheus; user: grafana, alertmanager), so each stack needs its own values file.

## (b) Enablement
- `deploy usercluster-mla` succeeded without `UserClusterMLA` in the
  KubermaticConfiguration; the gate/Seed setting matter for Clusters with MLA
  and are verified in Task 5/7 (kept conditional, as in the old config).

## (c) Memory (defaults, nothing tuned)
Scheduler requests are the blocker, not actual usage:
- Node allocatable ~11.8 GB; requests were 9.9 GB (83%) when the `minio` pod
  (request 4096Mi) went `Pending: Insufficient memory`.
- Biggest requests: minio 4096Mi, prometheus 3160Mi **x2 replicas**, loki 256Mi.
- Actual working set of the whole node at that point: ~4.4 GB total
  (kube-apiserver 792, prometheus ~480 x2, alloy 221, etcd 157, grafana 154, loki 135+75).
- => Tuning: prometheus `replicas: 1` and sane requests, minio request ~256Mi
  (as in the old overlay), then re-measure. A user cluster's control plane adds
  apiserver/etcd/etc. on top; Task 4 must measure with one user cluster too.
- `kubectl top` was not available (no metrics-server); numbers come from
  `crictl stats` inside the kind node (`podman exec kkp-local-control-plane crictl stats -o json`).

## Other findings
- Extracted charts contain 26 dangling `test/*.sh` symlinks (pointing at the
  repo's `hack/`), which makes the helm dependency step fail for
  `monitoring/kube-state-metrics` ("error evaluating symlink"). `fetch_kkp`
  must delete dangling symlinks (`find charts -xtype l -delete`).
- `deploy seed-mla` takes ~10 minutes cold here; `usercluster-mla` several more.
  Use `--helm-timeout 15m`.
