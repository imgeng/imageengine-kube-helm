#!/usr/bin/env bash
#
# Release gate: every image the chart deploys must be pinned by digest
# (repository:tag@sha256:...) and carry a valid cosign signature from the
# ImageEngine image-signing key. Exits non-zero, naming each failing image, if
# any is not.
#
#   scripts/verify-images.sh [chart dir]   (default: charts/imageengine-kube)
#
# The chart is rendered with its defaults and once with each
# <chart>/ci/*-values.yaml, which turn on the optional components (such as the
# NATS metrics exporter), so that every image the chart can deploy is checked.
#
# COSIGN_PUB: public key file (default: downloaded from
# https://kube.imageengine.io/cosign.pub). Needs helm and cosign, and read
# access to the image registry (docker login).
set -euo pipefail

chart="${1:-charts/imageengine-kube}"
for tool in helm cosign; do
  command -v "$tool" >/dev/null || { echo "error: $tool not found on PATH" >&2; exit 2; }
done

key="${COSIGN_PUB:-}"
if [ -z "$key" ]; then
  key=$(mktemp)
  trap 'rm -f "$key"' EXIT
  curl -fsSL https://kube.imageengine.io/cosign.pub -o "$key"
fi

render() {
  helm template verify "$chart" || return 1
  local f
  for f in "$chart"/ci/*-values.yaml; do
    [ -e "$f" ] || continue
    helm template verify "$chart" -f "$f" || return 1
  done
}
rendered=$(render)
images=$(printf '%s\n' "$rendered" | sed -n 's/^[[:space:]]*image:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' | sort -u)
[ -n "$images" ] || { echo "error: no images rendered from $chart" >&2; exit 2; }

failed=0
for img in $images; do
  if [[ "$img" != *@sha256:* ]]; then
    echo "NOT PINNED  $img (run scripts/pin-digests.py)" >&2
    failed=1
    continue
  fi
  # Keep cosign's stderr: "no signatures found" and a registry 401 both
  # fail the gate, but the fix is different.
  if err=$(cosign verify --key "$key" "$img" 2>&1 >/dev/null); then
    echo "ok          $img"
  else
    echo "NOT SIGNED  $img" >&2
    echo "            $(printf '%s\n' "$err" | grep -v '^$' | tail -1)" >&2
    failed=1
  fi
done
exit $failed
