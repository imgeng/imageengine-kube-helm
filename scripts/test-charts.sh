#!/usr/bin/env bash
#
# Chart tests (make test, .github/workflows/chart-tests.yml). Offline apart
# from kubeconform's schema downloads; needs no cluster.
#
# For each chart under charts/ and each value set in tests/values/<chart>/:
#   1. helm lint with the value set;
#   2. helm template, with the release name "t" in namespace "ie";
#   3. kubeconform -strict on the render (CRDs such as PodMonitor are checked
#      against the community CRD catalog, and skipped when not there);
#   4. scripts/check-render.py: the chart's security and wiring invariants;
#   5. a comparison with the golden render tests/golden/<chart>/<set>.yaml.
# Each value set in tests/negative/<chart>/ must make helm template fail. Each one
# in tests/accepted/<chart>/ must render and pass check-render.py; it has no golden
# render, because only the fact that the chart accepts it matters.
# Each file in the chart's examples/ must pass helm lint and render, and with
# examples/images.yaml no image may come from our registry any more.
#
#   scripts/test-charts.sh            run the tests
#   scripts/test-charts.sh --update   rewrite the golden renders (make golden);
#                                     review the diff before committing it
#
# Needs helm, kubeconform and python3 with PyYAML.
set -euo pipefail

cd "$(dirname "$0")/.."
update=false
[ "${1:-}" = "--update" ] && update=true

for tool in helm kubeconform python3; do
  command -v "$tool" >/dev/null || { echo "error: $tool not found on PATH" >&2; exit 2; }
done

kube_version=1.30.0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0
set_failed=0
fail() { echo "FAIL  $*" >&2; failed=1; set_failed=1; }

for chart_dir in charts/*/; do
  chart_dir=${chart_dir%/}
  chart=$(basename "$chart_dir")
  [ -d "tests/values/$chart" ] || continue

  for values in "tests/values/$chart"/*.yaml; do
    set_name=$(basename "$values" .yaml)
    label="$chart/$set_name"
    set_failed=0
    out="$tmp/$chart-$set_name.yaml"

    if ! helm lint "$chart_dir" -f "$values" --quiet >"$tmp/lint.log" 2>&1; then
      fail "$label: helm lint"; cat "$tmp/lint.log" >&2; continue
    fi
    if ! helm template t "$chart_dir" --namespace ie --kube-version "$kube_version" -f "$values" >"$out" 2>"$tmp/render.log"; then
      fail "$label: helm template"; cat "$tmp/render.log" >&2; continue
    fi
    if ! kubeconform -strict -summary -kubernetes-version "$kube_version" \
        -schema-location default \
        -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
        -ignore-missing-schemas "$out" >"$tmp/kc.log" 2>&1; then
      fail "$label: kubeconform"; cat "$tmp/kc.log" >&2
    fi
    if ! python3 scripts/check-render.py --chart "$chart" --set "$set_name" "$out"; then
      fail "$label: invariants"
    fi

    golden="tests/golden/$chart/$set_name.yaml"
    if $update; then
      mkdir -p "$(dirname "$golden")"
      cp "$out" "$golden"
    elif [ ! -f "$golden" ]; then
      fail "$label: no golden render $golden (run make golden)"
    elif ! diff -u "$golden" "$out" >"$tmp/diff.log"; then
      fail "$label: differs from $golden (if intended, run make golden and review the diff)"
      head -100 "$tmp/diff.log" >&2
    fi
    if [ "$set_failed" = 0 ]; then echo "ok    $label"; fi
  done

  for values in "tests/accepted/$chart"/*.yaml; do
    [ -e "$values" ] || continue
    set_name=$(basename "$values" .yaml)
    label="$chart/accepted/$set_name"
    out="$tmp/$chart-accepted-$set_name.yaml"
    if ! helm template t "$chart_dir" --namespace ie --kube-version "$kube_version" -f "$values" >"$out" 2>"$tmp/render.log"; then
      fail "$label: refused, but should have rendered"; cat "$tmp/render.log" >&2
    elif ! python3 scripts/check-render.py --chart "$chart" --set "$set_name" "$out"; then
      fail "$label: invariants"
    else
      echo "ok    $label"
    fi
  done

  for values in "$chart_dir/examples"/*.yaml; do
    [ -e "$values" ] || continue
    name=$(basename "$values" .yaml)
    label="$chart/examples/$name"
    out="$tmp/$chart-examples-$name.yaml"
    if ! helm lint "$chart_dir" -f "$values" --quiet >"$tmp/lint.log" 2>&1; then
      fail "$label: helm lint"; cat "$tmp/lint.log" >&2; continue
    fi
    # The ci values turn on every optional image, as verify-images.sh does.
    ci_values=()
    if [ "$name" = images ]; then ci_values=(-f "$chart_dir/ci/all-images-values.yaml"); fi
    if ! helm template t "$chart_dir" --namespace ie --kube-version "$kube_version" ${ci_values[@]+"${ci_values[@]}"} -f "$values" >"$out" 2>"$tmp/render.log"; then
      fail "$label: helm template"; cat "$tmp/render.log" >&2; continue
    fi
    if [ "$name" = images ] && grep -E '^[[:space:]-]*image:' "$out" | grep -v 'registry\.example\.com/' >&2; then
      fail "$label: these images don't come from registry.example.com: add their repository"; continue
    fi
    echo "ok    $label"
  done

  for values in "tests/negative/$chart"/*.yaml; do
    [ -e "$values" ] || continue
    label="$chart/negative/$(basename "$values" .yaml)"
    if helm template t "$chart_dir" --namespace ie -f "$values" >/dev/null 2>"$tmp/neg.log"; then
      fail "$label: rendered, but should have failed"
    else
      echo "ok    $label (refused: $(grep -m1 -E "ImageEngine:|must be" "$tmp/neg.log" | sed "s/^[[:space:]-]*//" | cut -c1-110))"
    fi
  done
done

if $update; then
  echo "Golden renders updated under tests/golden/."
fi
exit $failed
