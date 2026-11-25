# Design: Enterprise Edition (EE) support

Builds on the earlier designs. The user confirmed option (a) for the registry mirror (internal infra only).

## Intent
Run the same local KKP with the EE build to test EE features, with the EE credentials kept in the
gitignored `secrets/` folder and superimposed onto the KubermaticConfiguration.

## Goals
- `EDITION=ee` (default `ce`) in `config.env`: fetch `quay.io/kubermatic/kubermatic-ee` (private, needs auth) and
  inject the pull secret into the KubermaticConfiguration.
- `secrets/imagepullsecret.json`: the Docker-config JSON from Kubermatic (single source of the pull secret).
- `secrets/kubermatic-overlay.yaml` (optional): any other secret-bearing fields, merged over the rendered
  KubermaticConfiguration last with `kubectl patch --local --type merge` (verified to work offline).
- The persistent quay mirror authenticates to quay.io with the robot credentials from that JSON, so the
  cluster can pull private images through the cache (option a). The mirror's credentials follow the edition:
  recreated (cache volume kept) when they change, and removed again for CE.

## Non-goals / anti-goals
- No license handling (no license field exists in the KubermaticConfiguration types); the overlay can carry one.
- Secrets never in git, argv, or logs; files must be private (no group/other access).
- No in-place CE<->EE switch of an existing cluster: refuse and tell the user to recreate (installer
  `--allow-edition-change` is not used).

## Design
`lib/edition.sh`: validate the pull secret (python3 json), compact it, read the quay robot credentials
(`auth` = base64(user:token) or username/password fields), render injection (`{{#IF EDITION_EE}}` block in
`kubermatic.yaml.tmpl`), apply the overlay, detect the edition of an existing cluster (operator image).
`fetch_kkp` takes the edition and an authfile (`podman create --authfile`). `ensure_registry_mirror quay`
takes optional credentials via environment (`-e VAR` without value, so nothing is in argv) and records the
username in a label to detect drift. `remote` copies the two files by scp like `secrets.env`.

## Unverified
Real EE image contents (installer path), the private pull through the mirror, and the EE installer
behaviour need real credentials; unit tests use fake JSON and stubs.
