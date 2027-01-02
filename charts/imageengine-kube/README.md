# ImageEngine Kube

ImageEngine Kube deploys the [ImageEngine](https://imageengine.io) image-optimization and delivery platform inside your own Kubernetes cluster — device-aware image transformation, multi-tier caching, and edge delivery, all running on infrastructure you control. See [imageengine.io/why-kube/](https://imageengine.io/why-kube/) for what the platform does and why you might want to self-host it.

**New in 1.10: Edge Warm Start.** A cache normally starts empty on every new server, so each deploy, scale-up or restart costs a dip in cache hit rate while it relearns. ImageEngine's edges size every image for the device asking for it, and to do that they learn each image's original dimensions. With Edge Warm Start, a new or restarted edge copies what the running edges already know before it takes traffic, so it serves the same cached variants from its first request; running edges keep sharing what they learn, so adding edges doesn't add cache misses either. In testing, a rolling deploy with Warm Start kept the cache hit rate steady where a deploy without it lost 18 points. It is opt-in in this release and planned to be on by default in a future one: see [How do I turn on Edge Warm Start?](docs/CUSTOMIZATIONS.md#how-do-i-turn-on-edge-warm-start).

**New in 1.13: the ImageEngine Controller.** Every deployment now runs one Controller and its own NATS. You configure your engines and their origins and purge images in its web UI, its REST API or its MCP endpoint, and the edge, backend and cache take all of that from it. Nothing leaves the cluster for it, so air-gapped installs work the same way. Through the Controller you can also add **apps**: containers of your own that ImageEngine calls while it processes images, such as a watermark or a classifier (see [docs/APPS.md](docs/APPS.md)). Upgrading from an earlier version removes some component settings, and you add your engines in the Controller: see [docs/CONTROLLER.md](docs/CONTROLLER.md#moving-from-an-earlier-chart-version).

**New in 1.13: ImageEngine Detail AI.** ImageEngine Detail AI mimics human vision: it finds the details that people would notice losing, such as text and fine texture, and gives each image the quality it needs to keep them. Behind it is `ImageEngineNetCompV4-Nano-TextV2-Nano`, ImageEngine's own neural network: 1.9 million parameters in at most 8 MB, small enough to run on the CPUs of your own cluster, without a GPU or internet access. It is part of the processor and on by default. See [docs/SIZING.md](docs/SIZING.md#imageengine-detail-ai) for what it costs and how to tune it.

ImageEngine Kube runs on both **arm64** and **x86-64** nodes. arm64 is recommended wherever your provider offers it, since it gives the best price/performance (see [docs/REQUIREMENTS.md](docs/REQUIREMENTS.md#cpu-architecture)).

The chart is published to the Helm repository at `https://kube.imageengine.io`. Source and issue tracking live at [`imgeng/imageengine-kube-helm`](https://github.com/imgeng/imageengine-kube-helm) on GitHub.

> **Active trial or subscription required.** The chart's container images are pulled from `docker.scientiamobile.com` with your ImageEngine API key. See [imageengine.io](https://imageengine.io) to get your key.

> **A license is required, too.** Since chart 1.13.0, ImageEngine delivers images only with a valid license file. Sign in to the [Control Panel](https://control.imageengine.io/), open your subscription, and choose **License details → Download license**. The license is checked inside your cluster, without a connection to ImageEngine. See [docs/LICENSING.md](docs/LICENSING.md).

For anything beyond the quick-start below, see the docs linked in [Where to next](#where-to-next) at the bottom of this page.

## Quick start

1. **Add the Helm repository**
   ```bash
   helm repo add imageengine https://kube.imageengine.io
   helm repo update
   ```

2. **Create the namespace and the image pull secret** (the chart does not create it for you — it must exist in the install namespace before `helm install`):
   ```bash
   kubectl create namespace imageengine

   kubectl create secret docker-registry ie-kube-image-pull -n imageengine \
     --docker-server=https://docker.scientiamobile.com/v2/ \
     --docker-username=<your-email> \
     --docker-password=<your-api-key> \
     --docker-email=<your-email>
   ```
   The password is your ImageEngine API key. You need an **active** ImageEngine Kube trial or subscription to create it. The chart generates its own internal secrets (NATS passwords, the origin-credential key) during the install.

3. **Create the license Secret** from the file `imageengine.jws` that you downloaded. The same command updates it later:
   ```bash
   kubectl -n imageengine create secret generic ie-license \
     --from-file=license=./imageengine.jws --dry-run=client -o yaml |
     kubectl -n imageengine apply --server-side --field-manager=imageengine-license -f -
   ```

4. **Write a minimal `imageengine-values.yaml`** — on a cloud provider this exposes the edge via a public LoadBalancer:
   ```yaml
   provider: aws
   controller:
     licenseSecret: ie-license   # the name of the Secret, never the license itself
   ```
   On a cluster without a preset (`provider: custom`), also set [your storage class](docs/providers/CUSTOM.md#imageengine-values), for both volumes.

   Prefer hostname routing through an Ingress or a Gateway API `HTTPRoute` instead? See your provider doc for the
   right `service.type` / `ingress` / `httpRoute` combination (e.g. [AWS](docs/providers/AWS.md)).

5. **Install**
   ```bash
   helm install imageengine-kube imageengine/imageengine-kube \
     --namespace imageengine \
     -f imageengine-values.yaml
   ```

6. **Verify** — pods should settle within a minute or two, and the LoadBalancer service gets an external IP from your cloud provider:
   ```bash
   kubectl get pods -n imageengine
   kubectl get svc -n imageengine -l 'app=imageengine-kube,tier=edge'
   ```

7. **Add your first engine** — a new install has none. Open the Controller's web UI:
   ```bash
   kubectl port-forward -n imageengine deploy/imageengine-kube-controller 8080:8080
   ```
   Go to `http://localhost:8080`, choose **Engines → New engine**, and enter the hostname that your image URLs will use (such as `images.example.com`) and the URL of your origin (such as `https://origin.example.com/`).

   To install with your engines already in place, use a [seed file](docs/GETTING_STARTED.md#or-install-with-a-seed-file) instead.

8. **Request an image** — use the address from step 6 and the hostname of your engine:
   ```bash
   curl -sS -o /dev/null -D - -H "Host: images.example.com" \
     "http://<edge-address>/path/to/your/image.jpg?imgeng=/w_100"
   ```
   When it works, point the DNS of the hostname at the edge.

For the full step-by-step, see [docs/GETTING_STARTED.md](docs/GETTING_STARTED.md).

## Verifying the chart signature (optional)

Every published chart `.tgz` is GPG-signed. A matching `.prov` provenance file is published alongside each release, and our public key is available at [kube.imageengine.io/pubkey.asc](https://kube.imageengine.io/pubkey.asc).

**Fingerprint:** `C3A5 5111 ED91 FEDE 4A82 A4B4 4632 6606 0957 C4B3`

To verify a chart before installing:

```bash
# Import the key into a dedicated legacy-format keyring (one-time setup)
# The gnupg-ring: prefix forces the classic OpenPGP keyring format that
# Helm's --verify can read. Without it, GPG 2.1+ creates a keybox (KBX)
# file that Helm rejects with "tag byte does not have MSB set".
curl -fsSL https://kube.imageengine.io/pubkey.asc \
   | gpg --no-default-keyring --no-options \
         --keyring gnupg-ring:$HOME/.gnupg/imageengine-pubring.gpg --import

# Confirm the fingerprint matches what's published above
gpg --no-default-keyring --no-options \
   --keyring gnupg-ring:$HOME/.gnupg/imageengine-pubring.gpg \
   --fingerprint releases@imageengine.io

# Pull, verify, and install in one step
helm install imageengine-kube imageengine/imageengine-kube \
  --namespace imageengine \
  --verify --keyring ~/.gnupg/imageengine-pubring.gpg \
  -f imageengine-values.yaml
```

`helm install --verify` (or `helm upgrade --verify`) will fail if the chart's signature doesn't match. To verify without installing, use `helm pull --verify imageengine/imageengine-kube --keyring ~/.gnupg/imageengine-pubring.gpg`.

## Verifying image signatures (optional)

The signature above covers the chart; the **container images** it deploys are signed separately with [cosign](https://github.com/sigstore/cosign) and ship an SBOM + SLSA build provenance. The image-signing public key is at [kube.imageengine.io/cosign.pub](https://kube.imageengine.io/cosign.pub) — distinct from the GPG chart key.

```bash
curl -fsSLO https://kube.imageengine.io/cosign.pub
cosign verify --key cosign.pub \
  docker.scientiamobile.com/iekube/imageengine-backend.server:<tag>
```

Full details — verifying every image, reading the SBOM/provenance, the vulnerability-scan posture, and optional admission enforcement — are in [docs/SECURITY.md](docs/SECURITY.md).

## Provider presets

Setting `provider:` auto-configures the right storage class for that platform, the I/O budget of the OSC's cache cleaner (about a tenth of that storage class's baseline, so it never competes with cache reads; see [docs/SIZING.md](docs/SIZING.md#object-storage-cache-osc)), and the ingress class where the platform ships its own Ingress controller. Elsewhere the chart leaves the class unset, so the cluster's default IngressClass serves the Ingress. Explicit values in your file always take precedence. Cloud-LB-specific annotations (LB name, NLB type, scheme, etc.) live under `service.annotations` — see your provider doc ([AWS](docs/providers/AWS.md), [Azure](docs/providers/AZURE.md), [DigitalOcean](docs/providers/DIGITALOCEAN.md), [GKE](docs/providers/GKE.md), [Linode](docs/providers/LINODE.md), or [self-managed](docs/providers/CUSTOM.md)) for the right keys.

| Provider | Storage Class | OSC cleaner budget | Ingress Class | Doc |
|----------|--------------|--------------------|---------------|-----|
| `aws` | `gp3` | 300 IOPS, 6 MiB/s | `alb` | [docs/providers/AWS.md](docs/providers/AWS.md) |
| `azure` | `managed-csi-premium-v2` | 300 IOPS, 6 MiB/s | cluster default | [docs/providers/AZURE.md](docs/providers/AZURE.md) |
| `digitalocean` | `do-block-storage` | 500 IOPS, 10 MiB/s | cluster default | [docs/providers/DIGITALOCEAN.md](docs/providers/DIGITALOCEAN.md) |
| `gke` | `dynamic-rwo` | 300 IOPS, 7 MiB/s | `gce` | [docs/providers/GKE.md](docs/providers/GKE.md) |
| `linode` | `linode-block-storage-retain` | 600 IOPS, 15 MiB/s | cluster default | [docs/providers/LINODE.md](docs/providers/LINODE.md) |
| `custom` | `standard` | 100 IOPS, 4 MiB/s | cluster default | [docs/providers/CUSTOM.md](docs/providers/CUSTOM.md) — bare metal, on-premise, self-managed |

## Upgrading

**From a version before 1.13.0,** create the [license Secret](docs/LICENSING.md#install-the-license) first, and read [Moving from an earlier chart version](docs/CONTROLLER.md#moving-from-an-earlier-chart-version).

[Export your configuration](docs/BACKUP.md#1-export-the-configuration) before an upgrade. How to go back is in [Roll back an upgrade](docs/BACKUP.md#roll-back-an-upgrade).

```bash
helm repo update
helm upgrade imageengine-kube imageengine/imageengine-kube \
  --namespace imageengine \
  -f imageengine-values.yaml
```

To pin a specific chart version: `helm upgrade ... --version 1.2.3 -f imageengine-values.yaml`. List available versions with `helm search repo imageengine/imageengine-kube --versions`.

## Where to next

- [docs/GETTING_STARTED.md](docs/GETTING_STARTED.md) — full first-deployment walkthrough.
- [docs/REQUIREMENTS.md](docs/REQUIREMENTS.md) — Kubernetes version, CPU architecture (arm64 / x86-64), storage, network, and compute minimums.
- [docs/LICENSING.md](docs/LICENSING.md) — the license: trial, Developer and paid, install, update, and what happens at its end.
- [docs/AIR_GAPPED.md](docs/AIR_GAPPED.md) — install and update in a cluster without internet access, with the images in your own registry.
- [docs/BACKUP.md](docs/BACKUP.md) — backup, restore, rollback and uninstall.
- [docs/SIZING.md](docs/SIZING.md) — recommended footprints for low / medium / high traffic, and what Detail AI needs.
- [docs/CUSTOMIZATIONS.md](docs/CUSTOMIZATIONS.md) — Edge Warm Start, replicas, autoscaling, ingress, Gateway API, TLS, HTTP/3, OSC sizing, Varnish tuning, OpenTelemetry tracing, and the rest.
- [docs/CONTROLLER.md](docs/CONTROLLER.md) — the Controller and NATS: reaching the REST API / web UI / MCP endpoint, seed files, the generated Secrets, and upgrading from earlier versions.
- [docs/APPS.md](docs/APPS.md) — apps: your own containers that ImageEngine calls while it processes images (a watermark, a background remover, a classifier). Deploying, registering and enabling one, URL directives, uploads, time limits and network policies.
- [docs/TOPOLOGIES.md](docs/TOPOLOGIES.md) — running the full pipeline (default) vs. splitting it into frontend-only / backend-only tiers across clusters or regions.
- [docs/MONITORING.md](docs/MONITORING.md) — scraping the Prometheus metrics, what to watch, example dashboard and alerts.
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) — common issues and fixes.
- Platform-specific guidance: [AWS](docs/providers/AWS.md), [Azure](docs/providers/AZURE.md), [DigitalOcean](docs/providers/DIGITALOCEAN.md), [GKE](docs/providers/GKE.md), [Linode](docs/providers/LINODE.md), [self-managed / bare metal](docs/providers/CUSTOM.md).
