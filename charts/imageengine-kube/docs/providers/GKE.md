# Google Cloud (GKE)

ImageEngine Kube on Google Kubernetes Engine with `provider: gke`.

## Recommended cluster

- **GKE Standard, Kubernetes 1.34+** (chart minimum is 1.30). GKE Autopilot also works but constrains pod resource shapes — verify the chart's defaults pass Autopilot validation before committing to it.
- Worker nodes: **arm64 (Axion) is recommended where your region offers it.** It's fully supported and gives the best price/performance. The chart's images are multi-arch.
  - `c4a-standard-4` (Axion, 4 vCPU / 16 GiB) as the default. C4A supports only Hyperdisk, so **the OSC and NATS need another storage class than the default** (see [Storage](#storage) below).
  - `t2a-standard-4` (Ampere Altra) in regions without C4A. T2A works with the default `standard-rwo` class.
  - x86-64 is also fully supported if arm64 isn't available: `n2-standard-4` for general use, `c4-standard-4` for processor pools needing more CPU per pod, `e2-standard-4` for cost-sensitive deployments.
- At least 3 nodes across 3 zones so the chart's topology-spread is meaningful.

See [SIZING.md](../SIZING.md) for traffic-tier sizing.

## What `provider: gke` configures for you

- **arm64 nodes:** GKE puts the taint `kubernetes.io/arch=arm64:NoSchedule` on them. With `provider: gke`, every pod of the chart tolerates it. In a cluster with both kinds of nodes, pin a component to one of them with a `kubernetes.io/arch` `nodeSelector` (see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md#how-do-i-pin-pods-to-specific-nodes)).
- **Storage class:** `standard-rwo` (the GKE Persistent Disk CSI default — Balanced PD).
- **Ingress class:** `gce` (the built-in GKE Ingress controller, which provisions a Google Cloud HTTP(S) Load Balancer).
- **External DNS provider:** `google` (used by metric tagging only — the chart doesn't deploy ExternalDNS itself).
- **OSC cache cleaner I/O budget:** 300 IOPS and 7 MiB/s per shard, about a tenth of Balanced PD's 3,000 IOPS and 140 MB/s baseline. On a Hyperdisk class with provisioned IOPS, raise `objectStorageCache.expirer.maxIOPS` / `maxMiBps` to about a tenth of what you provision; see [SIZING.md](../SIZING.md#object-storage-cache-osc).

You can override any of these explicitly — see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md).

## Storage

- `standard-rwo` is the default and is fine for most deployments on Persistent Disk-capable nodes (`t2a`, `n2`, `e2`).
- **On Axion (`c4a`) nodes, set the class `dynamic-rwo` for the OSC and NATS,** and give NATS at least 4 GiB. C4A doesn't support Persistent Disk, so with `standard-rwo` or `premium-rwo` these pods don't start. `dynamic-rwo` creates a Hyperdisk Balanced on C4A nodes and a Balanced PD on others. The smallest Hyperdisk Balanced has 4 GiB:

  ```yaml
  objectStorageCache:
    persistence:
      storageClass: dynamic-rwo
  nats:
    persistence:
      storageClass: dynamic-rwo
      size: "4Gi"
  ```

  Check that your cluster has it with `kubectl get storageclass`. Dynamic disk selection needs GKE 1.35.0-gke.2232000 or later. On an earlier version, create a Hyperdisk class as described next.
- For higher OSC IO performance, consider `premium-rwo` (PD-SSD) or a **Hyperdisk** type. GKE has no StorageClass for a specific Hyperdisk type, so create one, then name it in `objectStorageCache.persistence.storageClass`:

  ```yaml
  apiVersion: storage.k8s.io/v1
  kind: StorageClass
  metadata:
    name: hyperdisk-balanced
  provisioner: pd.csi.storage.gke.io
  parameters:
    type: hyperdisk-balanced     # provisionable IOPS and throughput
  volumeBindingMode: WaitForFirstConsumer
  allowVolumeExpansion: true
  ```

  Other values for `type`:
  - `hyperdisk-throughput`: higher sustained throughput for sequential workloads.
  - `hyperdisk-extreme`: highest IOPS for latency-sensitive workloads.
  - `hyperdisk-balanced-high-availability`: replication across two zones (GKE 1.33+).

## LoadBalancer (the edge Service)

GKE's cloud controller creates a Google Cloud Load Balancer for `Service type: LoadBalancer` automatically. Useful annotations:

```yaml
service:
  type: LoadBalancer
  annotations:
    cloud.google.com/load-balancer-type: "External"
    networking.gke.io/internal-load-balancer-allow-global-access: "true"   # if internal
```

GKE picks the LB name from the Service name; there's no separate "name" annotation to set.

Combine with `service.loadBalancerSourceRanges` to lock down inbound CIDRs.

**Client IP:** GKE's passthrough load balancer can't send PROXY headers, so with a LoadBalancer Service `provider: gke` sets `externalTrafficPolicy: Local` and the edge uses the connection's source address. With GCE ingress the edge instead trusts the two `X-Forwarded-For` entries the ingress appends (client and load balancer). See [How do I preserve the client IP?](../CUSTOMIZATIONS.md#how-do-i-preserve-the-client-ip).

## Ingress options

Three reasonable choices:

1. **GCE Ingress (default preset)** — uses Google's HTTP(S) Load Balancer. Pairs well with Google-managed certificates.
2. **Gateway API** — mature on GKE 1.35.2+ (the GKE Gateway controller passes core conformance tests as of v1.5). An alternative to GCE Ingress, especially if you've standardized on Gateway API across the cluster. Leave `ingress.enabled: false`, set `service.type: ClusterIP`, and attach the chart's `HTTPRoute` to your Gateway with `httpRoute.enabled` and `httpRoute.parentRefs`. The GKE Gateway's load balancer appends two `X-Forwarded-For` entries, like GCE Ingress, so also set `clientIP.forwardedHops: 2`. See [How do I route through a Gateway?](../CUSTOMIZATIONS.md#how-do-i-route-through-a-gateway-gateway-api).
3. **An Ingress controller you install**, such as [Traefik](https://doc.traefik.io/traefik/), with its class set explicitly:
   ```yaml
   ingress:
     enabled: true
     className: traefik
     hosts:
       - images.example.com
   ```

## TLS

- **GCE Ingress:** use [Google-managed certificates](https://cloud.google.com/kubernetes-engine/docs/how-to/managed-certs) — create a `ManagedCertificate` resource and reference it via the `networking.gke.io/managed-certificates` annotation on the Ingress.
- **Gateway API:** pair Gateway with `Certificate` resources; cert-manager works with Gateway API too.
- **Your own Ingress controller:** cert-manager with the DNS-01 solver pointed at Cloud DNS, or HTTP-01 if your hostname already resolves to the LB.

## Workload Identity

**Workload Identity Federation for GKE** is the current way to give cluster pods access to Google Cloud resources (for example Cloud DNS for cert-manager / ExternalDNS). Bind a Google Service Account to a Kubernetes ServiceAccount via the `iam.gke.io/gcp-service-account` annotation.

**Private Cloud Storage (GCS) origins are not supported.** The fetcher can't authenticate to Cloud Storage, with Workload Identity or otherwise, so it reads GCS only as a plain HTTP(S) origin, such as a bucket that allows public read access. The chart can give the fetcher its own ServiceAccount (`fetcher.serviceAccount`; see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md#how-do-i-give-the-fetcher-a-cloud-identity)), but no current fetcher release uses a Google identity.

GKE 1.33.0-gke.2248000+ also offers **managed workload identities** (Google-managed workload identity pool, certificates issued via Certificate Authority Service) — a next-gen path that removes a lot of the manual binding setup. Worth investigating for new deployments.

## DNS

[ExternalDNS](https://github.com/kubernetes-sigs/external-dns) on GKE uses Workload Identity Federation to call Cloud DNS. Bind a service account with `roles/dns.admin` to the ExternalDNS pod and it picks up Ingress / Gateway hosts automatically.

## Sample minimal values

With no `service` or `ingress` settings, the edge gets a public passthrough load balancer with `externalTrafficPolicy: Local`.

```yaml
provider: gke

objectStorageCache:
  persistence:
    storageClass: dynamic-rwo     # Hyperdisk where the node supports it (see Storage)
    size: "1Ti"

nats:
  persistence:
    storageClass: dynamic-rwo
    size: "4Gi"

processor:
  autoscaling:
    enabled: true
    minReplicas: 3
    maxReplicas: 16
    targetCPUUtilizationPercentage: 80
```

## Next

- [GETTING_STARTED.md](../GETTING_STARTED.md) — install steps.
- [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md) — every override you might want.
- [TROUBLESHOOTING.md](../TROUBLESHOOTING.md) — common issues and fixes.
