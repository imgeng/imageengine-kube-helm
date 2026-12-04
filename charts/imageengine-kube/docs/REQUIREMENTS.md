# Requirements

The hard minimums for running ImageEngine Kube. If your environment doesn't meet all of these, the install either won't proceed or will misbehave at runtime. For "what should I provision?" guidance instead, see [SIZING.md](SIZING.md).

## Kubernetes

- **Kubernetes 1.30 or newer** (the chart's `kubeVersion` constraint will reject older clusters at install time). **1.33+ is recommended** — as of April 2026, 1.30 / 1.31 / 1.32 are all upstream-EOL. Cloud providers offer paid extended-support tiers for older versions, but new deployments should land on a still-active release.
- **Helm 3.x.** Helm 2 is not supported.

## CPU architecture

- **`linux/arm64` and `linux/amd64` (x86-64) are both fully supported for production.** Every component has been validated on arm64.
- **arm64 is the recommended choice wherever your provider offers it.** It gives the best price/performance for ImageEngine Kube, especially for the CPU-bound processor. Examples are Graviton on AWS, Cobalt on Azure, and Axion on GCP. Your provider doc lists specific node types.
- **No configuration is needed.** The chart's images are multi-arch manifests, so each node pulls the right variant automatically. You can run all-arm64, all-x86-64, or mixed node pools. To keep a component on one architecture in a mixed cluster, use a `kubernetes.io/arch` `nodeSelector` (see [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-pin-pods-to-specific-nodes)).

## Storage

- **A `StorageClass` with dynamic provisioning** that supports `ReadWriteOnce` PersistentVolumeClaims. Only the Object Storage Cache (OSC) needs persistent storage; the chart creates **one PVC per OSC shard** (default 4), rather than one shared PVC. Each cache shard uses a separate `ReadWriteOnce` volume.
- If you set `provider:` to one of the supported clouds (`aws`, `azure`, `digitalocean`, `gke`, `linode`), the right storage class is picked automatically. Otherwise, set `objectStorageCache.persistence.storageClass` explicitly.
- The OSC needs to be **fast** (the cache is on the hot path for every request that misses Varnish) and **large** (it holds origin images plus every processed variant). 40 GiB is fine for a smoke test; production deployments will want hundreds of GiB to multiple TiB. See [SIZING.md](SIZING.md).

## External access

The chart's edge is exposed via a single Service whose type you choose with `service.type` (rendered by [templates/services.yaml](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/templates/services.yaml)). The default is `LoadBalancer`, which means **if you keep that default, your cluster must have a working LoadBalancer integration**:

- On managed Kubernetes (EKS / GKE / AKS / DOKS / LKE), the cloud's LB controller is built in.
- On self-managed clusters (bare metal, on-prem, hybrid), install MetalLB or front the cluster with an external load balancer. See [providers/CUSTOM.md](providers/CUSTOM.md).

Without a working LB integration the Service sits in `<pending>` forever and there's no way to reach the edge from outside the cluster. If you don't want a cloud LB at all, set `service.type: ClusterIP` and pair it with an Ingress (`ingress.enabled: true`) or a Gateway API `HTTPRoute` (`httpRoute.enabled: true`), so an ingress controller or Gateway you've installed handles external traffic. See [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md) for the full set of options.

## Network egress

Worker nodes need outbound network access to:

- `https://docker.scientiamobile.com` (image pull for all components).
- `https://control-api.imageengine.io` (origin configuration API consumed by the edge and backend).
- `https://emitter.eleven45.net` (config updates and purges from WebUI).
- The server(s) that ImageEngine Kube will pull your images from.

If your cluster sits behind an egress proxy or strict firewall, allow-list those hosts before installing.

## Pre-existing secrets

The chart references two Kubernetes Secrets by name and **does not create them for you**. They must exist in the install namespace before `helm install` runs:

- `ie-kube-api-key` — opaque secret with key `KEY` set to your ImageEngine API key.
- `ie-kube-image-pull` — `kubernetes.io/dockerconfigjson` for `docker.scientiamobile.com`.

The exact `kubectl create secret` commands are in [GETTING_STARTED.md](GETTING_STARTED.md). The image-pull secret name can be overridden via `secrets.imagePullSecretName` if you'd rather use a name that fits your existing convention.

A third optional secret, `ie-kube-fetcher`, is referenced in [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml) as a place to store cloud-storage credentials (AWS / Wasabi keys) for the fetcher when your origins live in private buckets. It's only needed if you uncomment the corresponding env vars. On EKS, private S3 origins can use an IAM role instead of keys; see [AWS](providers/AWS.md#private-s3-origins-with-irsa-or-pod-identity).

## Compute footprint

At chart 1.10.0 defaults (**1 edge, 3 Varnish shards, 2 backend, 2 fetcher, 2 processor, 4 OSC shards**), the sum of component requests is approximately:

- **CPU requests:** ~8 vCPU total.
- **Memory requests:** ~12 GiB total.
- **Persistent OSC volumes:** 4 × 10 GiB = 40 GiB.
- **Varnish ephemeral-storage requests:** 3 × 10 GiB = 30 GiB.

These sums exclude cluster-system overhead, pod surge headroom, logging/monitoring agents and any added sidecars. **There is no finite sum of chart memory limits:** OSC intentionally has no memory limit, relying on node-level sizing for filesystem page cache. Even small installations require enough suitable nodes for individual pod requests, scheduling and volume topology; do not treat a total resource sum as a guaranteed node shape. See [SIZING.md](SIZING.md) for practical tuning and [values.yaml](../values.yaml) for exact defaults.

For higher traffic tiers, see [SIZING.md](SIZING.md).

## Next

- [GETTING_STARTED.md](GETTING_STARTED.md) — install once requirements are met.
- [SIZING.md](SIZING.md) — pick a footprint for your traffic.
- Your provider doc for platform-specific prep: [AWS](providers/AWS.md), [Azure](providers/AZURE.md), [DigitalOcean](providers/DIGITALOCEAN.md), [GKE](providers/GKE.md), [Linode](providers/LINODE.md), [self-managed](providers/CUSTOM.md).

