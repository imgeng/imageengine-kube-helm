# Requirements

The hard minimums for running ImageEngine Kube. If your environment doesn't meet all of these, the install either won't proceed or will misbehave at runtime. For "what should I provision?" guidance instead, see [SIZING.md](SIZING.md).

## Kubernetes

- **Kubernetes 1.30 or newer** (the chart's `kubeVersion` constraint will reject older clusters at install time). **Use a version that the Kubernetes project still supports:** see [its releases](https://kubernetes.io/releases/). Cloud providers offer paid extended support for older ones. Some features of a provider need a newer version, as your [provider doc](#next) says.
- **Helm 3.x.** Helm 2 is not supported.

## CPU architecture

- **`linux/arm64` and `linux/amd64` (x86-64) are both fully supported for production.** Every component has been validated on arm64.
- **arm64 is the recommended choice wherever your provider offers it.** It gives the best price/performance for ImageEngine Kube, especially for the CPU-bound processor. Examples are Graviton on AWS, Cobalt on Azure, and Axion on GCP. Your provider doc lists specific node types.
- **No configuration is needed.** The chart's images are multi-arch manifests, so each node pulls the right variant automatically. You can run all-arm64, all-x86-64, or mixed node pools. To keep a component on one architecture in a mixed cluster, use a `kubernetes.io/arch` `nodeSelector` (see [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-pin-pods-to-specific-nodes)).
- **No GPU is needed.** ImageEngine Detail AI, which has a small neural network, runs on the CPU of the processor's pods on both architectures ([SIZING.md](SIZING.md#imageengine-detail-ai)).

## Storage

- **A `StorageClass` with dynamic provisioning** that supports `ReadWriteOnce` PersistentVolumeClaims, in **every** topology. Two components need persistent storage:
  - **NATS**, where the Controller keeps the deployment's configuration: one 2 GiB PVC per NATS node (4 GiB on GKE; `nats.persistence`; 1 node by default, 3 with `nats.replicas: 3`). A frontend-only install needs it too.
  - **The Object Storage Cache (OSC)**, with a backend stack: **one PVC per OSC shard** (default 4), rather than one shared PVC. Each cache shard uses a separate `ReadWriteOnce` volume.
- If you set `provider:` to one of the supported clouds (`aws`, `azure`, `digitalocean`, `gke`, `linode`), the right storage class is picked automatically. Otherwise, set `objectStorageCache.persistence.storageClass` and `nats.persistence.storageClass` explicitly.
- The OSC needs to be **fast** (the cache is on the hot path for every request that misses Varnish) and **large** (it holds origin images plus every processed variant). 40 GiB is fine for a smoke test; production deployments will want hundreds of GiB to multiple TiB. See [SIZING.md](SIZING.md).

## External access

The chart's edge is exposed via a single Service whose type you choose with `service.type` (rendered by [templates/services.yaml](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/templates/services.yaml)). The default is `LoadBalancer`, which means **if you keep that default, your cluster must have a working LoadBalancer integration**:

- On managed Kubernetes (EKS / GKE / AKS / DOKS / LKE), the cloud's LB controller is built in.
- On self-managed clusters (bare metal, on-prem, hybrid), install MetalLB or front the cluster with an external load balancer. See [providers/CUSTOM.md](providers/CUSTOM.md).

Without a working LB integration the Service sits in `<pending>` forever and there's no way to reach the edge from outside the cluster. If you don't want a cloud LB at all, set `service.type: ClusterIP` and pair it with an Ingress (`ingress.enabled: true`) or a Gateway API `HTTPRoute` (`httpRoute.enabled: true`), so an ingress controller or Gateway you've installed handles external traffic. See [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md) for the full set of options.

## Network egress

Worker nodes need outbound network access to:

- `https://docker.scientiamobile.com` (image pull for all components).
- The server(s) that ImageEngine Kube will pull your images from (the fetcher).

Nothing else leaves the cluster: you configure the deployment in its own [Controller](CONTROLLER.md). The [license](LICENSING.md) is checked inside the cluster, and the model of Detail AI is in the processor image. With the images in your own registry, the install needs no egress beyond your origins: see [Air-gapped install](AIR_GAPPED.md).

If your cluster sits behind an egress proxy or strict firewall, allow-list those hosts before installing.

## Pre-existing secrets

The chart needs two Kubernetes Secrets that it **does not create for you**. They must exist in the install namespace before `helm install` runs:

- `ie-kube-image-pull` — `kubernetes.io/dockerconfigjson` for `docker.scientiamobile.com`, with your ImageEngine API key as the password. If the cluster can pull the images without this Secret, [set `secrets.imagePullSecretName` to `""`](CUSTOMIZATIONS.md#how-do-i-use-my-own-image-pull-secret-name).
- `ie-license` — your license file under the key `license`. Name it in `controller.licenseSecret`. The pods start without it, but no images are delivered. [LICENSING.md](LICENSING.md) also has the alternatives: an upload in the Controller, and a global Controller.

The exact commands are in [GETTING_STARTED.md](GETTING_STARTED.md#step-2--create-the-namespace-and-supply-credentials). The chart generates two further Secrets itself, the NATS passwords and the origin-credential key, with a hook Job that needs permission to create Secrets in the namespace; see [CONTROLLER.md](CONTROLLER.md#the-generated-secrets). The image-pull secret name can be overridden via `secrets.imagePullSecretName` if you'd rather use a name that fits your existing convention.

An optional one, `ie-kube-fetcher`, has the keys of private `s3://` and `wasabi://` buckets. The origin fetcher uses it when it exists, without any setting: see [How do I fetch images from a private bucket?](CUSTOMIZATIONS.md#how-do-i-fetch-images-from-a-private-bucket).

## Compute footprint

At the chart defaults (**1 edge, 3 Varnish shards, 2 backend, 2 fetcher, 2 processor, 4 OSC shards**), the sum of component requests is approximately:

- **CPU requests:** ~8.5 vCPU total.
- **Memory requests:** ~13 GiB total.
- **Persistent OSC volumes:** 4 × 10 GiB = 40 GiB.
- **Varnish ephemeral-storage requests:** 3 × 30 GiB = 90 GiB on the nodes' own disks. Each pod creates 24 GiB of cache files when it starts. A node needs at least 30 GiB of allocatable ephemeral storage for one Varnish pod. On nodes with smaller disks the pod stays `Pending` with `Insufficient ephemeral-storage`; use larger disks, or lower the two file sizes and the request together ([CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#which-tier-holds-which-images)).

Since chart 1.13.0 every topology adds the Controller (100m CPU, 128 MiB requested, 512 MiB limit) and one NATS node (100m CPU, 128 MiB requested, 512 MiB limit) with a 2 GiB volume. A three-node NATS triples the NATS share. Where the backend runs, the app worker adds 100m CPU and 128 MiB requested (1 GiB limit); it uses the backend's image. With OSC 5 each OSC shard also runs its cache cleaner as a second container: 50m CPU and 64 MiB requested (128 MiB limit) per shard, 200m and 256 MiB at the default 4 shards.

These sums exclude cluster-system overhead, pod surge headroom, logging/monitoring agents and any added sidecars. **There is no finite sum of chart memory limits:** the OSC server intentionally has no memory limit, relying on node-level sizing for filesystem page cache. Even small installations require enough suitable nodes for individual pod requests, scheduling and volume topology; do not treat a total resource sum as a guaranteed node shape. See [SIZING.md](SIZING.md) for practical tuning and [values.yaml](../values.yaml) for exact defaults.

For higher traffic tiers, see [SIZING.md](SIZING.md).

## Next

- [GETTING_STARTED.md](GETTING_STARTED.md) — install once requirements are met.
- [SIZING.md](SIZING.md) — pick a footprint for your traffic.
- Your provider doc for platform-specific prep: [AWS](providers/AWS.md), [Azure](providers/AZURE.md), [DigitalOcean](providers/DIGITALOCEAN.md), [GKE](providers/GKE.md), [Linode](providers/LINODE.md), [self-managed](providers/CUSTOM.md).

