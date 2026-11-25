# Spike: installer + Gateway behaviour (2026-11-25, v2.31.4, rootless kind)

- Run with `KUBECONFIG=<file>`; `--kubeconfig <file>` alone failed ("no configuration has been provided").
- Flags that work: `deploy kubermatic-master --charts-directory --config --helm-values --storageclass copy-default --disable-telemetry`.
- Order: StorageClass, envoy-gateway-controller, cert-manager, dex, kubermatic-operator + KubermaticConfiguration, then "Verifying Gateway API readiness".
- **The installer blocks at Gateway readiness** until `ClusterIssuer/ca-issuer` exists (Certificate `kubermatic/kubermatic-tls` stays False). Applying `templates/2.31/ca-issuer.yaml` from another shell unblocks it within ~1 min and the install completes. => the issuer MUST be applied concurrently while `deploy` runs.
- Envoy proxy Service: name has a hash suffix (`envoy-kubermatic-kubermatic-<hash>` in ns `envoy-gateway-controller`); find it with label `gateway.envoyproxy.io/owning-gateway-name=kubermatic`. Ports `http-80`/`https-443`.
- The StrategicMerge patch in helm-values pinned them: `80:30080/TCP,443:30443/TCP`, type NodePort.
- Installer warns it sets `dex.ingress.hosts[0].host` itself; harmless (ingress disabled).
