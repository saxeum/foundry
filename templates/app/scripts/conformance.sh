#!/usr/bin/env bash
#
# The same render Argo does, against the chart release the app declares. If the
# platform's contract changes, this fails in the app's CI before a deploy.
set -euo pipefail
cd "$(dirname "$0")/.."

app="${APP:-__APP_NAME__}"
version="${CHART_VERSION:-0.4.1}"

command -v helm >/dev/null || { echo "helm is required"; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# The chart is a release; the environment and profile values ship in the same
# The chart is a release. The environment and profile values are not: they live
# in foundry-config and Argo reads them at main, so this render does too. A chart
# tag that also carried the envelope would force a release for every value
# change, which is what this split removes.
#
# In an app's CI the chart is the tag it pins. Inside the platform repo the next
# tag does not exist yet, so the platform passes its checkout instead.
if [ -n "${FOUNDRY_ROOT:-}" ]; then
  chart_root=$FOUNDRY_ROOT
else
  curl -fsSL "https://github.com/saxeum/foundry/archive/refs/tags/v${version}.tar.gz" -o "$tmp/chart.tgz"
  tar -xzf "$tmp/chart.tgz" -C "$tmp"
  chart_root="$tmp/foundry-${version}"
fi
[ -d "$chart_root" ] || { echo "no foundry tree at $chart_root"; exit 1; }

# Same reasoning for the configuration, and the same escape hatch: a caller that
# already has the tree does not need to fetch it.
if [ -n "${FOUNDRY_CONFIG_ROOT:-}" ]; then
  config_root=$FOUNDRY_CONFIG_ROOT
else
  curl -fsSL "https://github.com/saxeum/foundry-config/archive/refs/heads/main.tar.gz" -o "$tmp/config.tgz"
  tar -xzf "$tmp/config.tgz" -C "$tmp"
  config_root="$tmp/foundry-config-main"
fi
[ -d "$config_root" ] || { echo "no configuration tree at $config_root"; exit 1; }

args=(
  --kube-version 1.37.0
  -f deploy/api/values.yaml
  -f deploy/api/values-dev.yaml
  -f "$config_root/profiles/internal/values.yaml"
  -f "$config_root/environments/dev/values.yaml"
  --set app.name="${app}"
  --set image.repository="example.com/${app}-api"
  --set migrations.ownerSecret.name="${app}-owner"
  --set caSecret.name=foundry-rds-ca
)

helm template "$app" "$chart_root/charts/app-api" "${args[@]}" > "$tmp/rendered.yaml"

grep -q 'kind: Deployment' "$tmp/rendered.yaml" || { echo "no Deployment rendered"; exit 1; }
grep -q 'kind: Service' "$tmp/rendered.yaml" || { echo "no Service rendered"; exit 1; }
grep -q 'kind: Job' "$tmp/rendered.yaml" || { echo "no migration Job rendered"; exit 1; }
grep -q 'kind: NetworkPolicy' "$tmp/rendered.yaml" || { echo "no NetworkPolicy rendered"; exit 1; }
grep -q '@sha256:' "$tmp/rendered.yaml" || { echo "image is not a digest"; exit 1; }

# The chart schema is a gate only if it can reject. An app-owned key the schema
# does not define must fail the render.
if helm template "$app" "$chart_root/charts/app-api" "${args[@]}" --set app.notAKey=no >/dev/null 2>&1; then
  echo "the chart schema accepted an unknown app key; the gate is gone" >&2
  exit 1
fi

echo "conformance ok: ${app} at chart v${version}"
