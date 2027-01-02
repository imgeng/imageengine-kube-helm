#!/usr/bin/env bash
#
# CI release gate (release.yml, verify-images.yml): for each chart under
# charts/ whose version has not been released yet, log in to the image
# registry and run verify-images.sh, which fails unless every image is pinned
# by digest and signed. A chart version that is already released is skipped:
# chart-releaser would publish nothing for it.
#
# Env: REGISTRY_USER, REGISTRY_TOKEN (read access to the image registry).
set -euo pipefail

git fetch -q --tags origin || true

pending=()
for chart in charts/*/; do
  chart=${chart%/}
  [ -f "$chart/Chart.yaml" ] || continue
  name=$(sed -n 's/^name: *//p' "$chart/Chart.yaml")
  version=$(sed -n 's/^version: *//p' "$chart/Chart.yaml")
  if git rev-parse -q --verify "refs/tags/$name-$version" >/dev/null; then
    echo "$name $version is already released; nothing to verify."
  else
    pending+=("$chart")
  fi
done
[ "${#pending[@]}" -gt 0 ] || exit 0

if [ -z "${REGISTRY_USER:-}" ] || [ -z "${REGISTRY_TOKEN:-}" ]; then
  echo "error: the IMAGE_REGISTRY_USER and IMAGE_REGISTRY_TOKEN secrets are needed to verify the images of ${pending[*]}" >&2
  exit 1
fi
printf '%s' "$REGISTRY_TOKEN" | docker login docker.scientiamobile.com -u "$REGISTRY_USER" --password-stdin >/dev/null

failed=0
for chart in "${pending[@]}"; do
  name=$(sed -n 's/^name: *//p' "$chart/Chart.yaml")
  version=$(sed -n 's/^version: *//p' "$chart/Chart.yaml")
  echo "Verifying the images of $name $version:"
  scripts/verify-images.sh "$chart" || failed=1
done
exit $failed
