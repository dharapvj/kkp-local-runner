# Spike: fetching installer + charts (2026-11-25)

- Image: `quay.io/kubermatic/kubermatic:<tag-or-sha>` is public (CE). `kubermatic-ee` needs auth (401); EE is out of scope.
- Contents (checked on `v2.31-latest`): installer at `/usr/local/bin/kubermatic-installer`, charts at `/opt/charts/`.
- Image tags exist for release tags (`v2.31.x`), `v2.31-latest`/`latest`, and full 40-char commit shas (short shas are not tags).
- Entrypoint is `/bin/sh`, so `podman create` + `podman cp` works without running anything.
- Decision: use the image for both tags and shas (one code path); the GitHub tarball and git-checkout fallback are not needed.
