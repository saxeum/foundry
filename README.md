# foundry

The platform: Terraform, one generic Helm chart, the Argo CD tree, the runtime
Go module, the app template and the operational baseline. `app1` is the
reference application built on it. The legacy application is what the platform
was extracted from; it is frozen and nothing here imports it.

**Status:** plan approved 2026-11-28. P1 (Terraform) in progress. Same AWS
account as the legacy app; see [`docs/plan.md`](docs/plan.md) §7.0 for the
coexistence rules.

Start here: [`docs/plan.md`](docs/plan.md).

## The shape

```
foundry  (platform)        foundry-argo  (definitions)   app1  (product)
  terraform/                 apps/<app>-<env>.yaml         cmd/ internal/ spec/ ui/
  charts/app-api, app-web    clusters/staging/             migrations/
  templates/app/             environments/ · profiles/     deploy/values*.yaml
  go/            (module)     root/                         .github/workflows/
```

Two repos, three read-only links between them:

1. the chart, consumed by a version (git tag; OCI if the repo is private);
2. an ECR repository and an OIDC push role, one per app;
3. an Argo CD Application that reads the app repo's `deploy/values*.yaml`.

The app team owns its repository, tests, CI and image digest. The platform owns
the envelope: identity, data, edge, network, probes, alarms and the promotion
gate.

## Repos

| repo | role | state |
|---|---|---|
| `foundry` | platform | this repository |
| `app1` | reference snippet app, instantiated from `templates/app` | not created yet |
| the legacy app | implementation the platform came from, source material | frozen |

## Configuration

Host targets (`make plan`, `init`, `apply`, `eks-tunnel`, `eks-kubeconfig`)
source `.env` when it exists. Copy the platform example and fill it:

```
cp .env.example .env
```

Only platform values belong there: `CLOUDFLARE_API_TOKEN`,
`TF_VAR_alert_email`, and optionally `AWS_PROFILE`. An app's `DATABASE_URL`,
`GOOGLE_*` and `SNIPPET_ADDR` belong in that app repo's `.env`; Terraform
ignores them.

`.env` is gitignored; it should be mode 600. Charts, tests, `validate` and
`check-argocd` do not need it.

## Rules

- One app per repo. One platform. No shared working tree.
- The platform is not a library the app edits; it is a version the app consumes.
- Every phase ends with a PR, evidence in a comment, and a human merge.
  The author does not verify; the verifier does not merge.
- A decision is corrected in this repository, not in a comment about it.

## License

MIT — see [`LICENSE`](LICENSE).
