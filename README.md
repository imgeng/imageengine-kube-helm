# imageengine-kube-helm

Helm chart repository for [ImageEngine](https://imageengine.io) Kube — the
self-hosted, Kubernetes-native image optimization and delivery platform.

The chart is published to **`https://kube.imageengine.io`** via GitHub
Pages, and a copy of the index is also reachable at
`https://imgeng.github.io/imageengine-kube-helm/`.

## Install

You need an ImageEngine Kube trial, Developer license or subscription. Sign up at
[imageengine.io](https://imageengine.io). In the
[Control Panel](https://control.imageengine.io/), create an API key, which your cluster pulls
the images with, and download your
[license](charts/imageengine-kube/docs/LICENSING.md), `imageengine.jws`. Without the
license, no images are delivered.

```bash
helm repo add imageengine https://kube.imageengine.io
helm repo update

# Everything lives in its own namespace. Create it up front so the secrets
# below land in the same place the chart installs into.
kubectl create namespace imageengine

# Create the required secret for pulling the images — the chart does NOT create
# it for you, and the pods can't start without it.
kubectl create secret docker-registry ie-kube-image-pull -n imageengine \
  --docker-server=https://docker.scientiamobile.com/v2/ \
  --docker-username=<your-email> \
  --docker-password=<your-api-key> \
  --docker-email=<your-email>

# The license. The same command updates it later.
kubectl -n imageengine create secret generic ie-license \
  --from-file=license=./imageengine.jws --dry-run=client -o yaml |
  kubectl -n imageengine apply --server-side --field-manager=imageengine-license -f -

cat > imageengine-values.yaml <<'YAML'
provider: aws                 # or azure, digitalocean, gke, linode, custom
controller:
  licenseSecret: ie-license
YAML

helm install imageengine-kube imageengine/imageengine-kube \
  --namespace imageengine \
  -f imageengine-values.yaml
```

A new install has no engines. Add the first one in the web UI of its
Controller; the chart's
[Quick start](charts/imageengine-kube/README.md#quick-start) shows how. With
`provider: custom`, also set
[your storage class](charts/imageengine-kube/docs/providers/CUSTOM.md#imageengine-values).
For a cluster without internet access, see
[Air-gapped install](charts/imageengine-kube/docs/AIR_GAPPED.md).

The repository also publishes **`imageengine/imageengine-controller-global`**, a
global Controller that configures many ImageEngine Kube clusters from one place;
see [`charts/imageengine-controller-global/README.md`](charts/imageengine-controller-global/README.md).

For the full quick-start, provider presets, customization options, and
troubleshooting, see [`charts/imageengine-kube/README.md`](charts/imageengine-kube/README.md)
and the docs under [`charts/imageengine-kube/docs/`](charts/imageengine-kube/docs/).

## Verifying chart signatures

Every chart `.tgz` is GPG-signed with key `releases@imageengine.io`
(fingerprint `C3A5 5111 ED91 FEDE 4A82 A4B4 4632 6606 0957 C4B3`). The public
key is published at
[`https://kube.imageengine.io/pubkey.asc`](https://kube.imageengine.io/pubkey.asc),
and a `.prov` provenance file is published alongside every release.

See the chart's [Verifying the chart signature](charts/imageengine-kube/README.md#verifying-the-chart-signature-optional)
section for a step-by-step.

## Verifying image signatures

Beyond the chart, every **container image** it deploys is cosign-signed and ships an SBOM +
SLSA build provenance. The cosign public key is published at
[`https://kube.imageengine.io/cosign.pub`](https://kube.imageengine.io/cosign.pub) — separate
from the GPG chart key above.

```bash
curl -fsSLO https://kube.imageengine.io/cosign.pub
cosign verify --key cosign.pub \
  docker.scientiamobile.com/iekube/imageengine-backend.server:<tag>
```

See [`charts/imageengine-kube/docs/SECURITY.md`](charts/imageengine-kube/docs/SECURITY.md) for
verifying every image, inspecting the SBOM/provenance, the vulnerability-scan posture, and
optional in-cluster signature enforcement (Kyverno / sigstore policy-controller).

## Releases and source

- **Releases:** see [Releases](../../releases) — each tagged release has a
  signed `.tgz` package as an asset, mirrored to the `gh-pages` branch.
- **Source of truth:** this public repository is the canonical source for the
  chart. Issues, feature requests, and pull requests against the chart are
  welcome here.

## Releasing (maintainers)

Every image a chart release deploys must be pinned by digest and cosign-signed:

1. Set the new tags in `images:` in `charts/imageengine-kube/values.yaml` and bump the chart
   `version`. A new Controller, NATS or exporter tag also goes into
   `charts/imageengine-controller-global/values.yaml`, whose version is bumped the same way.
2. Run `scripts/pin-digests.py <chart>/values.yaml` for each changed chart (needs PyYAML, cosign, and crane or docker). It resolves each tag to its digest, checks the image's
   signature with the published key, and rewrites the values as `<tag>@sha256:…`. It refuses,
   and changes nothing, if any image is missing or unsigned. Commit the result.
3. The "Verify chart images" check runs `scripts/verify-images.sh` on the pull request, and
   the release workflow runs it again before publishing: a chart version whose images are not
   all pinned and signed is not released. Both check every chart whose version is not yet
   released, and need the `IMAGE_REGISTRY_USER` and `IMAGE_REGISTRY_TOKEN` repository
   secrets (read access to the image registry).
4. `make test` lints and renders both charts with each value set in `tests/values/`, validates
   the renders with kubeconform, checks the chart's security invariants
   (`scripts/check-render.py`) and compares them with the golden renders in `tests/golden/`.
   The value sets in `tests/negative/` must be refused, and those in `tests/accepted/` must not.
   Each file in the chart's `examples/` must render, and `examples/images.yaml` must name every image.
   After an intended change, `make golden` rewrites the golden renders; review their diff.
   The "Chart tests" workflow runs the same on every pull request.

## Repository layout

```
charts/imageengine-kube/                # the main chart: templates, values, docs
charts/imageengine-controller-global/   # the global Controller chart
.github/workflows/                      # release pipeline, image verification, chart tests
scripts/                                # pin-digests.py, verify-images.sh, release-gate.sh,
                                        # test-charts.sh, check-render.py
tests/                                  # chart test value sets and golden renders
```

The `gh-pages` branch hosts the served Helm repo: `index.yaml`, signed `.tgz`
packages and `.prov` files, the public key, and the landing page.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
