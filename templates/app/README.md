# __APP_NAME__

An app from the foundry template. `scripts/new-app.sh` in the platform repo
copied this directory and replaced `__APP_NAME__`; the rest is yours.

This repository builds and tests the images. Everything about deploying them --
the chart tag, the digests, the environment envelope and this app's own values
-- lives in `saxeum/foundry-argo`. Argo does not read this repository at all.

## First steps

1. Create the app with the platform: ECR repositories and the OIDC push role
   (`terraform/registry`), the database and roles (`scripts/onboard-app.sh`),
   and the registry entry, values file and AppProject in `saxeum/foundry-argo`.
2. Set `AWS_PUSH_ROLE_ARN` and `ECR_REGISTRY` as repository variables.
3. Push to `main`. The workflow tests and publishes an image by SHA, and fails
   with the digest to paste into `apps/__APP_NAME__-dev.yaml` in
   `saxeum/foundry-argo`.

## Local

```
make test
```

```
make build
```

```
make image
```

## Layout

| Path | |
|---|---|
| `spec/openapi.yaml` | the wire contract; `make codegen` rewrites `internal/api/openapi.gen.go` |
| `internal/api/` | the strict handler and its tests |
| `cmd/web/` | config → pool → generated contract → platform middleware → server |
| `cmd/migrate/` | the embedded migration runner; `/app-migrate` in the image |
| `migrations/` | forward-only SQL, checksummed by the runner |

The image is distroless and nonroot. `/healthz`, `/readyz` and `/metrics` come
from `foundry/go/httpkit`; the migration Job comes from the chart.

This template has no SPA, so the platform registry entry for it sets
`web: false`. An app with a UI adds `apps/values/<app>-web.yaml` to
`saxeum/foundry-argo` and the web chart source is the same pattern.
