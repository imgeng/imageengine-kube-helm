# Getting Started

This guide walks you through your first ImageEngine Kube deployment end-to-end. Plan on about 10 minutes once you have a cluster ready.

If you just want a one-page reference, the chart [README.md](../README.md) has a quick-start. This document is the slow, step-by-step version.

## Prerequisites

You need:

- A Kubernetes cluster you can install into. [REQUIREMENTS.md](REQUIREMENTS.md) has the supported versions and the other minimums.
- `kubectl` configured for that cluster.
- `helm` 3.x.
- An **active** ImageEngine Kube subscription or trial. Without it you cannot create the API key and download the license for step 2.

## Step 1 — Pick your provider

ImageEngine Kube ships with presets for the major managed Kubernetes services. Setting `provider:` in your values file auto-configures the right storage class, ingress class (where the platform ships a controller), and load balancer annotations for that platform. Pick the doc that matches your cluster:

- [providers/AWS.md](providers/AWS.md)
- [providers/AZURE.md](providers/AZURE.md)
- [providers/DIGITALOCEAN.md](providers/DIGITALOCEAN.md)
- [providers/GKE.md](providers/GKE.md)
- [providers/LINODE.md](providers/LINODE.md)
- [providers/CUSTOM.md](providers/CUSTOM.md) — for bare metal, on-premise, or any other self-managed cluster.

Your provider doc will note any platform-specific prep (LB controller, storage CSI, etc.) that you should do before continuing.

Does your cluster have no internet access? Follow [Air-gapped install](AIR_GAPPED.md) instead. It comes back here for step 6.

## Step 2 — Create the namespace and supply credentials

These examples install everything into a dedicated `imageengine` namespace. Create it first so the secrets land in the same place the chart installs into:

```bash
kubectl create namespace imageengine
```

> **Use one namespace for each installation.** Two full releases in the same
> namespace mix their traffic, because several Services select pods by component
> and not by release. To run a second one, for example for staging, install it
> into a namespace of its own.

Create the following two Secrets before the install. The chart generates its own
[internal Secrets](CONTROLLER.md#the-generated-secrets).

### `ie-kube-image-pull` (Docker registry credentials)

The Docker password is your ImageEngine API key. Create one in your account in
the [Control Panel](https://control.imageengine.io/).

```bash
kubectl create secret docker-registry ie-kube-image-pull -n imageengine \
  --docker-server=https://docker.scientiamobile.com/v2/ \
  --docker-username=<your-email> \
  --docker-password=<your-api-key> \
  --docker-email=<your-email>
```

If your cluster can already pull all images, including the bootstrap Job's
image, you can skip this Secret by setting `secrets.imagePullSecretName` to
`""` in your values file.

### `ie-license` (your license)

ImageEngine delivers images only with a valid license. The registry credentials
above don't include it. Sign in to the [Control Panel](https://control.imageengine.io/),
open your subscription, and choose **License details → Download license**. Then
create the Secret from the file `imageengine.jws`:

```bash
kubectl -n imageengine create secret generic ie-license \
  --from-file=license=./imageengine.jws --dry-run=client -o yaml |
  kubectl -n imageengine apply --server-side --field-manager=imageengine-license -f -
```

The same command updates it later. See [The license](LICENSING.md) for the kinds of
license and what happens when one ends.

## Step 3 — Add the Helm repository

```bash
helm repo add imageengine https://kube.imageengine.io
helm repo update
```

List available chart versions:

```bash
helm search repo imageengine/imageengine-kube --versions
```

## Step 4 — Write a minimal values file

Create `imageengine-values.yaml`:

```yaml
provider: aws
controller:
  licenseSecret: ie-license
```

That's it: the edge gets a public LoadBalancer from your cloud, with no Ingress controller or Gateway to install. To route hostnames through an Ingress controller or a Gateway you already run instead, see [How do I add an Ingress in front of the Service?](CUSTOMIZATIONS.md#how-do-i-add-an-ingress-in-front-of-the-service) and [How do I route through a Gateway?](CUSTOMIZATIONS.md#how-do-i-route-through-a-gateway-gateway-api). Other settings have **compact evaluation defaults**, not production capacity guarantees. The current chart starts with one edge, three Varnish shards and four OSC shards; advanced HPA, tracing, monitoring and Edge Warm Start are opt-in. Before production, use [SIZING.md](SIZING.md) and [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md) to size and instrument the pipeline.

**With `provider: custom`,** also set the name of your storage class, for both volumes: see [providers/CUSTOM.md](providers/CUSTOM.md#imageengine-values).

## Step 5 — Install

```bash
helm install imageengine-kube imageengine/imageengine-kube \
  --namespace imageengine \
  -f imageengine-values.yaml
```

Watch the pods come up:

```bash
kubectl get pods -n imageengine -w
```

Before the pods start, a short `controller-bootstrap` Job generates the deployment's internal secrets; it is deleted when it succeeds. Then you should see the Controller, NATS and the six components (edge, varnish, backend, fetcher, processor, osc) settle into `Running` within a minute or two. NATS and the OSC are the slowest because they bind PersistentVolumes. The backend, fetcher, processor and app worker need the OSC to start: until its first pod is up they exit and Kubernetes restarts them, so a few restarts during the install are normal. The edge, backend and OSC become ready once the Controller has started and handed them their configuration, which is empty until you add an engine; see [CONTROLLER.md](CONTROLLER.md).

> Running only part of the pipeline? If you've split the deployment into a
> frontend-only or backend-only release (`frontend.enabled` / `backendStack.enabled`),
> you'll see only that tier's components here. See [TOPOLOGIES.md](TOPOLOGIES.md).

Get the external address of the edge load balancer:

```bash
kubectl get svc -n imageengine -l 'app=imageengine-kube,tier=edge'
```

This returns just the `*-edge` Service. With the default `service.type: LoadBalancer`, your cloud provider assigns it an external address in the `EXTERNAL-IP` column — that may take a minute. Depending on the provider this is either an **IP** (e.g. GKE, DigitalOcean) or a **hostname** (e.g. an AWS NLB like `k8s-...elb.amazonaws.com`). Either works for the test in step 7. If it stays `<pending>` for more than a couple minutes, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## Step 6 — Add your first engine

An engine connects a hostname, the one in your image URLs, to the origin that has your images. You configure engines in the Controller. Its web UI listens inside its pod only, so open a port-forward and keep it running:

```bash
kubectl port-forward -n imageengine deploy/imageengine-kube-controller 8080:8080
```

Open `http://localhost:8080` in your browser. If `kubectl` runs on another computer than the browser, see [Reaching the operator interfaces](CONTROLLER.md#reaching-the-operator-interfaces).

1. Choose **Engines**, then **New engine**.
2. **Hostname**: the hostname that your image URLs will use, such as `images.example.com`.
3. **How you use this engine**: a license limits the number of [production engines](LICENSING.md#production-engines), so choose the other option for development, QA and staging.
4. **Origin URL**: where your images are, such as `https://origin.example.com/` or `s3://bucket/path`. If a web address needs a header, a password or a query string, choose it under **How ImageEngine authenticates**. The keys of a private bucket don't go into this form: see [private buckets](CUSTOMIZATIONS.md#how-do-i-fetch-images-from-a-private-bucket).
5. Choose **Create engine**.

The edge and the backend have the engine within seconds. The same works through the REST API and the MCP endpoint: see [CONTROLLER.md](CONTROLLER.md).

### Or install with a seed file

To install with your engines already in place, write them to a file, `seed.json`:

```json
{
  "format": "imageengine-controller-export",
  "version": 1,
  "engines": {
    "images.example.com": {
      "params": {"params": []},
      "origin": {
        "type": "cnamed",
        "origin_conf": {
          "url": "https://origin.example.com/",
          "hostname": "origin.example.com"
        }
      }
    }
  }
}
```

Create a ConfigMap from it before step 5:

```bash
kubectl create configmap ie-controller-seed -n imageengine --from-file=seed.json
```

and name it in `imageengine-values.yaml`:

```yaml
controller:
  seed:
    configMap: ie-controller-seed
```

The Controller reads the file once, when it starts without any configuration. Later changes are made in the Controller. See [Seed file and air-gapped installs](CONTROLLER.md#seed-file-and-air-gapped-installs).

## Step 7 — Request an image

The edge decides which engine a request is for, and so which origin to fetch from, based on the **`Host`** header. So to test, you need two things:

- the **edge address** from step 5 (an IP or a hostname — both work), and
- the **hostname of your engine** from step 6.

Capture both into variables. The first command takes the IP. The second takes the hostname when your provider assigns no IP, as AWS does:

```bash
EDGE=$(kubectl get svc -n imageengine imageengine-kube-edge \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
EDGE=${EDGE:-$(kubectl get svc -n imageengine imageengine-kube-edge \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')}

ENGINE=images.example.com   # the hostname of your engine
```

Then send **one** request that connects straight to the edge, tells it which engine you mean, and forces a resize so you know processing actually ran:

```bash
curl -sS -o /dev/null -D - \
  -H "Host: $ENGINE" \
  -H "accept: image/avif,image/webp" \
  -H "imgeng-audit: true" \
  "http://$EDGE/path/to/your/image.jpg?imgeng=/w_100" \
  | grep -i "^imgeng-"
```

Why this shape:

- `-H "Host: $ENGINE"` is the trick that makes it work regardless of whether `$EDGE` is an IP or a hostname — you connect to the edge directly and just name your engine in the header. No `--resolve` or `/etc/hosts` edits.
- `?imgeng=/w_100` forces a 100px-wide resize, so a success proves the image actually flowed through the processor, not just that the edge answered.
- `imgeng-audit: true` asks the edge to emit its `imgeng-*` debug headers; `-o /dev/null -D -` throws away the image body and prints only the response headers.

**A successful run prints several `imgeng-*` headers** describing the device the edge detected, the transformations it applied, and which cache layer served the response. Seeing any of them means the full chain — edge → varnish → backend → fetcher → processor → OSC — is working. Run it a second time and `imgeng-image-source` should be `frontend`: the image came from the Varnish cache. (`imgeng-origin-cache` does not change. It describes how the cached copy was made.) If you instead get a 4xx/5xx or no `imgeng-*` headers at all, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

When it works, point the DNS of your engine's hostname at the edge address, and request the same path on that hostname.

## Next steps

- [REQUIREMENTS.md](REQUIREMENTS.md) — confirm your cluster meets the hard minimums.
- [SIZING.md](SIZING.md) — pick a sensible footprint for your traffic volume.
- [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md) — replicas, autoscaling, ingress, Gateway API, TLS, OSC sizing, and so on.
- [BACKUP.md](BACKUP.md) — back up your configuration, which has its only copy in your cluster. Also restore, rollback and uninstall.
- [LICENSING.md](LICENSING.md) — check and update the license.
- [CONTROLLER.md](CONTROLLER.md) — the Controller's interfaces, seed files and network policies.
- Running two or more edges? Turn on [Edge Warm Start](CUSTOMIZATIONS.md#how-do-i-turn-on-edge-warm-start) so deploys, scale-ups and restarts don't cost you cache hits.
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — when something doesn't work.

