# Azure (AKS)

ImageEngine Kube on Azure Kubernetes Service with `provider: azure`.

> ## ⚠️ Required: Premium SSD v2 (`managed-csi-premium-v2`)
>
> **`provider: azure` puts the OSC and NATS volumes on the `managed-csi-premium-v2` StorageClass (Premium SSD v2), and that class must exist before you install — otherwise those pods stay `Pending`.**
>
> **AKS 1.35 and later create it for you.** On earlier versions, create it yourself before `helm install`:
>
> ```yaml
> # managed-csi-premium-v2.yaml
> apiVersion: storage.k8s.io/v1
> kind: StorageClass
> metadata:
>   name: managed-csi-premium-v2
> provisioner: disk.csi.azure.com
> parameters:
>   skuName: PremiumV2_LRS
>   cachingMode: None          # the only mode Premium SSD v2 supports
> reclaimPolicy: Delete
> volumeBindingMode: WaitForFirstConsumer
> allowVolumeExpansion: true
> ```
>
> ```bash
> kubectl apply -f managed-csi-premium-v2.yaml
> ```
>
> Premium SSD v2 attaches only to VMs in an availability zone, in regions that offer it: run the node pools in zones, in a region that supports it. Why it is required, and how to upgrade an install that uses Premium SSD, are in [Storage](#storage) below.

## Recommended cluster

- **AKS, Kubernetes 1.35+**, which creates the Premium SSD v2 StorageClass the chart uses. AKS deprecated 1.32 in early 2026, and the chart minimum is 1.30; before 1.35, create the class yourself (see the callout above).
- Worker nodes: **arm64 (Cobalt) is recommended where your region offers it.** It's fully supported and gives the best price/performance. The chart's images are multi-arch, so no extra configuration is needed.
  - `Standard_D4ps_v6` (Cobalt 100, 4 vCPU / 16 GiB) as the default.
  - `Standard_D2ps_v6` for PoC clusters.
  - x86-64 is also fully supported. Use `Standard_D4as_v6` (AMD, 4 vCPU / 16 GiB) where Cobalt isn't offered, or is offered in fewer zones than you need. For a pool that runs only the processor, consider `Standard_F4as_v6` or `Standard_F4as_v7`: each vCPU is a full core, at a higher price. `Standard_D2as_v6` is enough for a PoC.
- **Enough vCPU quota.** A new subscription can be limited to 10 vCPUs per VM family and region, too few for three 4-vCPU nodes. Request more under **Quotas** in the Azure portal before you create the cluster.
- At least 3 nodes across 3 AZs (`--zones 1 2 3`), so the chart's topology-spread is meaningful. Node pools in availability zones are also what Premium SSD v2 needs; [check that the zones have both the disk and your VM size](#storage).
- Use the **Azure Disk CSI driver** (the in-tree driver was removed in k8s 1.26) and the **Azure CNI** networking plugin.

See [SIZING.md](../SIZING.md) for traffic-tier specific guidance.

## What `provider: azure` configures for you

- **Storage class:** `managed-csi-premium-v2` (Premium SSD v2 via the Azure Disk CSI driver, locally redundant). **AKS creates it only from 1.35; see the callout at the top.**
- **Ingress class:** none. AKS's controllers each use their own class, so set `ingress.className` for the one you run; without it, the cluster's default IngressClass serves the Ingress.
- **External DNS provider:** `azure` (used by metric tagging only — the chart doesn't deploy ExternalDNS itself).
- **OSC cache cleaner I/O budget:** 300 IOPS and 6 MiB/s per shard, about a tenth of Premium SSD v2's 3,000 IOPS and 125 MB/s baseline. If you provision more IOPS for the disks, or keep the cache on a Premium SSD, set `objectStorageCache.expirer.maxIOPS` / `maxMiBps` to about a tenth of what the disk sustains (a 10 GiB Premium SSD sustains only 120 IOPS); see [SIZING.md](../SIZING.md#object-storage-cache-osc).

You can override any of these explicitly — see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md).

## Storage

`provider: azure` uses **Premium SSD v2** (`managed-csi-premium-v2`), the counterpart of `gp3` on AWS. The object storage cache is on the path of every cache miss in Varnish, and the purge and expiry work of every shard runs on its disk, so it needs steady IOPS:

| Disk | Sustained IOPS | Sustained throughput | Above that |
|---|---|---|---|
| **Premium SSD v2** (`managed-csi-premium-v2`), any size | 3,000 | 125 MB/s | provision more IOPS and throughput, independent of size |
| Premium SSD (`managed-csi-premium`), 10 GiB (P3) | 120 | 25 MB/s | burst credits: 3,500 IOPS for up to 30 minutes |
| Premium SSD, 128 GiB (P10) | 500 | 100 MB/s | burst credits |
| Premium SSD, 512 GiB (P20) | 2,300 | 150 MB/s | burst credits |

A Premium SSD's performance follows its size, and below 1 TiB it leans on burst credits. A small cache disk serves its first half hour well, then falls to its baseline, and a cold shard, which needs the most I/O, is exactly when the credits run out. Premium SSD v2 is billed by size, with the 3,000 IOPS and 125 MB/s baseline included at every size.

**Requirements:**

- The `managed-csi-premium-v2` StorageClass: AKS creates it from 1.35; before that, create it (callout at the top).
- Node pools in availability zones that offer **both** Premium SSD v2 and your VM size. The two lists can differ within a region. On a node in a zone without Premium SSD v2, an OSC or NATS pod stays `Pending`, because its disk can't be created. In December 2026, Premium SSD v2 was in zones 1, 2 and 3 of 18 of the 19 US and European regions we checked; Belgium Central didn't offer it. Many VM sizes are in fewer zones, and in East US 2 some are also in a zone 4 without Premium SSD v2. Compare them before you create the node pool, and pass only the zones in both lists to `--zones`:

  ```bash
  az vm list-skus --location <region> --resource-type disks \
    --query "[?name=='PremiumV2_LRS'] | [0].locationInfo[0].zones" -o tsv
  az vm list-skus --location <region> --resource-type virtualMachines \
    --query "[?name=='<vm-size>'] | [0].locationInfo[0].zones" -o tsv
  ```

- Premium SSD v2 is locally redundant (LRS) and has no host caching. For the object storage cache neither matters: each shard is a cache on its own disk. A single NATS node (`nats.replicas: 1`) cannot move to another zone while its own zone is down; `nats.replicas: 3` keeps working when one is lost (see [CONTROLLER.md](../CONTROLLER.md)).

**Another class.** To use another one, for example on a region without Premium SSD v2, set it explicitly; size Premium SSD at 512 GiB or more:

```yaml
objectStorageCache:
  persistence:
    storageClass: managed-csi-premium
    size: "512Gi"
nats:
  persistence:
    storageClass: managed-csi-premium
```

### Upgrading an install that uses Premium SSD

Charts before 1.13.0 put the OSC volumes on `managed-csi-premium`. A StatefulSet's volume template cannot change, so `helm upgrade` stops with a message naming the volume's current class instead of moving it. Choose one:

- **Keep the current disks:** set `objectStorageCache.persistence.storageClass: managed-csi-premium`. NATS, new in 1.13.0, still uses the preset, so create `managed-csi-premium-v2` too, or set `nats.persistence.storageClass` as well.
- **Move to Premium SSD v2:** the cache starts empty, as after any new disk. Create the StorageClass, then delete the OSC StatefulSet and its volume claims, and upgrade:

  ```bash
  kubectl -n <namespace> delete statefulset <release>-imageengine-kube-osc
  kubectl -n <namespace> get pvc -l tier=object-storage     # this release's osc-storage-* claims
  kubectl -n <namespace> delete pvc <each osc-storage-* claim of this release>
  helm upgrade <release> ... -f values.yaml
  ```

  Until the upgrade has created the new shards, the backend, fetcher and processor get no answers from the object storage cache and work from the origin, so do this at a quiet time.

## LoadBalancer (the edge Service)

Azure's cloud controller provisions a Standard SKU Azure Load Balancer for `Service type: LoadBalancer`. Useful annotations:

```yaml
service:
  type: LoadBalancer
  annotations:
    service.beta.kubernetes.io/azure-load-balancer-resource-group: my-aks-rg
    service.beta.kubernetes.io/azure-pip-name: imageengine-prod-pip   # use a pre-created static public IP
    service.beta.kubernetes.io/azure-pip-tags: "env=prod,team=images"
```

Combine with `service.loadBalancerSourceRanges` to lock down inbound CIDRs.

**Client IP:** Azure's Standard Load Balancer can't send PROXY headers, so with a LoadBalancer Service `provider: azure` sets `externalTrafficPolicy: Local` and the edge uses the connection's source address. Behind an Ingress controller, a Gateway or Application Gateway, the edge trusts the `X-Forwarded-For` entry they append instead. See [How do I preserve the client IP?](../CUSTOMIZATIONS.md#how-do-i-preserve-the-client-ip).

## Ingress options

The chart's default LoadBalancer Service needs no Ingress controller. If you want hostname routing in the cluster, three reasonable choices:

1. **AKS application routing add-on** — Microsoft installs and manages the controller. Its class is `webapprouting.kubernetes.azure.com`, so set `ingress.className` to that. The add-on is built on ingress-nginx, which was retired upstream in March 2026, so check Microsoft's support plans for it before you standardize on it.
2. **A Gateway API implementation** (for example Envoy Gateway or Istio) — leave `ingress.enabled: false` and attach the chart's `HTTPRoute` to your Gateway; see [How do I route through a Gateway?](../CUSTOMIZATIONS.md#how-do-i-route-through-a-gateway-gateway-api).
3. **Application Gateway Ingress Controller (AGIC)** — Azure-native, integrates with Application Gateway / WAF. Override:
   ```yaml
   service:
     type: ClusterIP

   ingress:
     enabled: true
     className: azure-application-gateway
     hosts:
       - images.example.com
   ```

## TLS

- **AGIC:** terminate TLS on Application Gateway with a certificate from Key Vault — see Microsoft's AGIC docs for the annotation syntax.
- **Application routing, or your own controller or Gateway:** cert-manager with the DNS-01 solver pointed at Azure DNS (use Workload Identity for credentials), or HTTP-01 once your hostname resolves to the LB.

## Workload Identity (replacing AAD Pod Identity)

**Azure Workload Identity** (federated workload identity using OIDC) is the current path for giving cluster pods access to Azure resources such as Key Vault and Azure DNS. The legacy AAD Pod Identity is **deprecated** and removed from new AKS clusters.

Enable Workload Identity on your AKS cluster (`--enable-workload-identity --enable-oidc-issuer`), then federate a Microsoft Entra ID app to a Kubernetes ServiceAccount and add the `azure.workload.identity/client-id` annotation. Used by ExternalDNS and cert-manager.

**Private Azure Blob Storage origins are not supported yet.** The fetcher can't authenticate to Azure Storage, with Workload Identity or otherwise, so it reads Blob Storage only as a plain HTTP(S) origin, such as a container that allows anonymous read access. The chart can give the fetcher its own ServiceAccount and pod labels (`fetcher.serviceAccount`, `fetcher.podLabels`; see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md#how-do-i-give-the-fetcher-a-cloud-identity)), but no current fetcher release uses an Azure identity.

## DNS

[ExternalDNS](https://github.com/kubernetes-sigs/external-dns) on Azure uses Workload Identity bound to a managed identity with `DNS Zone Contributor` on your zone. Once installed, it picks up Ingress hosts automatically.

## Sample minimal values

With no `service` or `ingress` settings, the edge gets a public Azure Load Balancer.

```yaml
provider: azure

objectStorageCache:
  persistence:
    size: "500Gi"
    # storageClass left empty -> uses the chart's azure preset (managed-csi-premium-v2)

processor:
  autoscaling:
    enabled: true
    minReplicas: 3
    maxReplicas: 16
    targetCPUUtilizationPercentage: 80

identity:
  region: eastus         # provider label follows the top-level `provider: azure`
  availabilityZone: eastus-1
```

## Next

- [GETTING_STARTED.md](../GETTING_STARTED.md) — install steps.
- [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md) — every override you might want.
- [TROUBLESHOOTING.md](../TROUBLESHOOTING.md) — common issues and fixes.
