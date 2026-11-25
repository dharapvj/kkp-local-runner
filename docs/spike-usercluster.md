# Spike: user cluster creation (2026-11-25, v2.31.4, rootless kind, full MLA stack up)

## Offered Kubernetes versions
- `KubermaticConfiguration.spec.versions` is `{}`: defaults are applied in the
  binary and not persisted, so they cannot be read from the object.
- The cluster admission webhook (`clusters.kubermatic.io`) rejects an unsupported
  version with the full list, e.g.
  `version: Unsupported value: "1.33.30": supported values: "1.33.0", "1.33.2", ... "1.37.2"`.
  So: `kubectl apply --dry-run=server` of the Cluster with a deliberately invalid
  version and parse the quoted `x.y.z` values after `supported values:`.
  (The list on 2.31.4 spans 1.33.0 ... 1.37.2; 1.33.1, the kind node's kubelet, is itself NOT offered.)
- Skew rule (corrected from the first design draft): the worker's kubelet is the
  kind node's version (v1.33.1). A kubelet must not be newer than the apiserver and
  may be up to 3 minors older, so `kubelet_minor <= cluster_minor <= kubelet_minor + 3`.
  Default: the newest offered patch of the kubelet's own minor.

## Creation
- Project + UserProjectBinding + Cluster (`templates/2.31/usercluster/`) apply cleanly
  (`kkplocalp1` / `kkplocalb1` / a 10-char cluster id); the Cluster is reconciled
  (`status.phase: Creating`, namespace `cluster-<id>` with the control plane pods).
- With MLA on the Cluster also gets an `mla-gateway` pod.

## Not verifiable rootless
The control plane never reached `Running` on the rootless spike: containers failed
with `unable to join session keyring: ... disk quota exceeded` (per-user kernel key
quota, exhausted by the ~90 containers inside the rootless node). Rootful podman
(the supported mode) is not subject to that quota. Reaching `Running`, the worker
join and the node `Ready` check are USER RUN verifications.
