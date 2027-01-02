# AWS (EKS)

ImageEngine Kube on Amazon EKS with `provider: aws`.

> ## ⚠️ Required: a `gp3` StorageClass
>
> **`provider: aws` puts the volumes of the OSC and of NATS on the `gp3` StorageClass, and a `gp3` StorageClass must exist in the cluster before you install — otherwise those pods stay `Pending` and the deployment never becomes ready.**
>
> **EKS does not create `gp3` for you.** A fresh cluster typically ships only a legacy `gp2` class, so you must create `gp3` yourself (or point the chart at an existing class). This is the single most common cause of a stuck first install.
>
> Create it before `helm install`:
>
> ```yaml
> # gp3-storageclass.yaml
> apiVersion: storage.k8s.io/v1
> kind: StorageClass
> metadata:
>   name: gp3
>   annotations:
>     storageclass.kubernetes.io/is-default-class: "true"   # optional
> # EKS Auto Mode: use provisioner ebs.csi.eks.amazonaws.com (built in)
> # Standard EKS: use provisioner ebs.csi.aws.com (enable the AWS EBS CSI add-on first)
> provisioner: ebs.csi.eks.amazonaws.com
> volumeBindingMode: WaitForFirstConsumer
> allowVolumeExpansion: true
> parameters:
>   type: gp3
> ```
>
> ```bash
> kubectl apply -f gp3-storageclass.yaml
> ```
>
> Full details (provisioner per cluster type, reusing an existing class) are in [Storage](#storage) below.

## Recommended cluster

- **EKS, Kubernetes 1.33+** (a release in standard support saves you the EKS extended-support surcharge).
- Cluster mode: **EKS Standard** for full control, or **EKS Auto Mode** if you want AWS to manage node provisioning, scaling, and add-ons (Karpenter, AWS LB Controller, EBS CSI driver) for you.
- Worker nodes: **arm64 (Graviton) is recommended.** It's fully supported and gives the best price/performance. The chart's images are multi-arch, so no extra configuration is needed.
  - `m7g.xlarge` (Graviton3, 4 vCPU / 16 GiB) as the default. Use `m8g.xlarge` (Graviton4) where it's available in your region.
  - `c7g.xlarge` / `c8g.xlarge` for processor pools that need more CPU per pod.
  - `t4g.large` for PoC clusters.
  - x86-64 is also fully supported if you need it: `m7i.xlarge` (Sapphire Rapids) as the default, `c7i.xlarge` for processor pools, `t3.large` for PoC.
- At least 3 nodes in 3 AZs so the chart's topology-spread constraint is meaningful.
- **Root volumes of at least 50 GiB.** Each Varnish pod requests 30 GiB of the node's own disk. A managed node group created without a disk size gets 20 GiB, where the pod stays `Pending`.
- **Karpenter** is the standard cluster autoscaler in 2026 — install it (or use EKS Auto Mode, which embeds it) and let it provision nodes on demand based on pod requests.

See [SIZING.md](../SIZING.md) for traffic-tier specific guidance — most importantly, OSC wants a fast disk and Varnish wants a lot of RAM.

## What `provider: aws` configures for you

- **Storage class:** `gp3` (general-purpose SSD; preferred over `gp2` for performance and cost). **You must create the `gp3` StorageClass yourself — EKS does not ship one. See the required-storage callout at the top and [Storage](#storage) below.**
- **Edge LoadBalancer scheme:** `internet-facing`. EKS (especially Auto Mode) provisions `type: LoadBalancer` Services as **internal** by default; the preset adds `service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing` so the edge gets a public address out of the box. Set it back to `internal` via `service.annotations` for private deployments.
- **Ingress class:** `alb` (only used if you set `ingress.enabled: true`). EKS provides the ALB ingress controller natively in Auto Mode, or via the AWS Load Balancer Controller add-on on standard EKS. The preset also defaults the ALB to `internet-facing` with `target-type: ip`.
- **External DNS provider:** `aws` (used by metric tagging only — the chart doesn't deploy ExternalDNS itself).
- **OSC cache cleaner I/O budget:** 300 IOPS and 6 MiB/s per shard, about a tenth of a `gp3` volume's 3,000 IOPS and 125 MiB/s baseline, so expiry and eviction never compete with cache reads. Provision a `gp3` class with more IOPS (or `io2`) and raise `objectStorageCache.expirer.maxIOPS` / `maxMiBps` to match; see [SIZING.md](../SIZING.md#object-storage-cache-osc).

You can override any of these explicitly — see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md).

> **This chart assumes your cluster has AWS load balancer support** — i.e. EKS Auto Mode, or standard EKS with the [AWS Load Balancer Controller](https://kubernetes-sigs.github.io/aws-load-balancer-controller/) installed. That's the norm on modern EKS. If yours has neither, see [No ALB/NLB support](#no-albnlb-support-self-managed-ingress) below.

## Storage

`provider: aws` sets the storage class to **`gp3`** by default — SSD performance with provisionable IOPS/throughput, and the right answer for most deployments. The OSC and NATS volumes request this class, so a `gp3` StorageClass must exist in the cluster or those pods stay `Pending`.

> **EKS does not create a `gp3` StorageClass out of the box.** A fresh cluster typically only has a legacy `gp2` class, so you have to create `gp3` yourself (or override the chart to use an existing class). This catches most first-time deployments.

**Option A — create a `gp3` StorageClass (recommended).** The provisioner differs depending on cluster type:

- **EKS Auto Mode** uses the built-in EBS provisioner `ebs.csi.eks.amazonaws.com` (no add-on to install):

  ```yaml
  apiVersion: storage.k8s.io/v1
  kind: StorageClass
  metadata:
    name: gp3
  provisioner: ebs.csi.eks.amazonaws.com
  volumeBindingMode: WaitForFirstConsumer
  allowVolumeExpansion: true
  parameters:
    type: gp3
  ```

- **Standard EKS** uses the **AWS EBS CSI driver** managed add-on (provisioner `ebs.csi.aws.com`). Enable the add-on first (EKS console, `eksctl`, or Terraform), then create the same StorageClass with `provisioner: ebs.csi.aws.com`.

Apply it with `kubectl apply -f gp3-storageclass.yaml` before (or right after) `helm install`. Optionally make it the cluster default by adding the `storageclass.kubernetes.io/is-default-class: "true"` annotation.

**Option B — reuse an existing class.** If you'd rather use the class your cluster already has (e.g. the default `gp2`), override the preset for both volumes:

```yaml
objectStorageCache:
  persistence:
    storageClass: gp2
nats:
  persistence:
    storageClass: gp2
```

**Other notes:**

- For very high traffic deployments where OSC is the bottleneck, consider `io2` (provisioned IOPS) or instance-store-backed nodes for OSC pods, and raise the cache cleaner's I/O budget to about a tenth of what the disk sustains.
- Optionally add `mountOptions: [lazytime]` to the StorageClass to cut the disk writes of access-time updates. Don't use `noatime`: the cache cleaner reads access times to spare recently read objects ([SIZING.md](../SIZING.md#object-storage-cache-osc)).
- `WaitForFirstConsumer` binding (as above) is recommended so the volume is created in the same AZ as the pod that mounts it.

## Exposing the edge — two paths

There are two ways to give the edge a public address. **You only need one.** The default (and simplest) is the LoadBalancer Service; the Ingress is opt-in.

### Path 1 — LoadBalancer Service / NLB (default, recommended)

This is what you get out of the box: the edge Service is `type: LoadBalancer`, and `provider: aws` adds the `internet-facing` scheme so it's publicly reachable. On EKS Auto Mode (or standard EKS with the AWS Load Balancer Controller) this provisions a Network Load Balancer; no Ingress controller and no extra config required.

Leave `ingress.enabled: false` (the default) and you're done. If you want to tune the NLB further — a stable name, IP targets, cross-zone balancing — add the modern annotation set:

```yaml
service:
  type: LoadBalancer
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-name: imageengine-prod
    service.beta.kubernetes.io/aws-load-balancer-type: external
    service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing   # already set by the aws preset
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
    service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled: "true"
```

For internal-only access, override the scheme back to `internal` and combine with `service.loadBalancerSourceRanges` to lock down inbound CIDRs:

```yaml
service:
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-scheme: internal
```

**Client IP:** on this path `provider: aws` has the load balancer send a PROXY header (`aws-load-balancer-proxy-protocol: "*"`, understood by EKS Auto Mode, the AWS Load Balancer Controller and the in-tree provider) and the edge read it, so fair-share admission and the access log see real client addresses. Restrict the NodePort range on the node security group to the load balancer. On the ALB path below the edge instead trusts the one `X-Forwarded-For` entry the ALB appends. See [How do I preserve the client IP?](../CUSTOMIZATIONS.md#how-do-i-preserve-the-client-ip), including the two-step upgrade for existing installs.

> Without the AWS Load Balancer Controller (and not on Auto Mode), a plain `type: LoadBalancer` falls back to the legacy in-tree provider, which creates a **Classic Load Balancer** (deprecated but functional). Adding `aws-load-balancer-type: external` forces a modern NLB, but **only works if the controller is installed** — otherwise no load balancer is created at all.

### Path 2 — ALB Ingress

If you want hostname-based routing, native AWS WAF integration, or ACM-managed certificates, use an ALB Ingress instead. With `provider: aws` the ingress class already defaults to `alb` and the ALB is already set to `internet-facing` / `target-type: ip`, so the minimal config is:

```yaml
service:
  type: ClusterIP          # ALB fronts everything; no LB on the Service

ingress:
  enabled: true
  hosts:
    - images.example.com
  # className defaults to "alb" via the provider preset
  # annotations default to scheme: internet-facing + target-type: ip
  # + load-balancer-attributes: idle_timeout.timeout_seconds=75
```

Switch the Service to `ClusterIP` so you don't pay for an NLB *and* an ALB. Add more ALB annotations as needed, e.g.:

```yaml
ingress:
  annotations:
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80},{"HTTPS":443}]'
    alb.ingress.kubernetes.io/certificate-arn: <acm-arn>
```

> **ALB idle timeout:** the preset sets it to 75s (the ALB default is 60s), because a cache miss can take as long as the edge waits for it. `load-balancer-attributes` holds every ALB attribute, so if you set it yourself (for example to enable access logs), include `idle_timeout.timeout_seconds=75`.

> **ALB health checks:** the ALB health-checks the edge target and expects a 2xx. Until a matching origin config exists, the edge may answer `/` with a 403 and the ALB will mark targets unhealthy. Point the health check at a path the edge always answers, e.g. `alb.ingress.kubernetes.io/healthcheck-path: /healthz` (or your configured probe path).

### No ALB/NLB support (self-managed ingress)

If your cluster has neither EKS Auto Mode nor the AWS Load Balancer Controller, install another Ingress controller, such as [Traefik](https://doc.traefik.io/traefik/), and set its class explicitly:

```yaml
service:
  type: ClusterIP

ingress:
  enabled: true
  className: traefik        # override the aws preset's "alb" default
  hosts:
    - images.example.com
```

If you run a Gateway API implementation instead (for example Envoy Gateway), leave `ingress.enabled: false` and attach the chart's `HTTPRoute` to your Gateway; see [How do I route through a Gateway?](../CUSTOMIZATIONS.md#how-do-i-route-through-a-gateway-gateway-api).

## TLS

Two common paths:

- **ALB + ACM:** request a certificate in ACM, then add `alb.ingress.kubernetes.io/certificate-arn: <arn>` to the ingress annotations.
- **Your own Ingress controller or Gateway + cert-manager + Route53:** install cert-manager, configure a `ClusterIssuer` with the DNS-01 solver pointed at Route53.

## IAM for cluster-side workloads (ExternalDNS, cert-manager, fetcher S3)

EKS supports two IAM-for-pods mechanisms:

- **EKS Pod Identity** — the modern, recommended path for new clusters. Associate an IAM role with a namespace and ServiceAccount through the EKS API (`aws eks create-pod-identity-association`); no annotations or OIDC trust dance required. Needs the EKS Pod Identity Agent add-on.
- **IAM Roles for Service Accounts (IRSA)** — the older mechanism, still fully supported. Uses the cluster's OIDC provider and an `eks.amazonaws.com/role-arn` annotation on the ServiceAccount.

Both work for ExternalDNS and cert-manager. Prefer Pod Identity on greenfield clusters. For private `s3://` origins, see next.

### Private S3 origins with IRSA or Pod Identity

> **Use keys with this chart version.** Its origin fetcher, 1.37.0, doesn't support an IAM role yet and ignores the setting below. See [How do I fetch images from a private bucket?](../CUSTOMIZATIONS.md#how-do-i-fetch-images-from-a-private-bucket).

The fetcher reads private `s3://` origins with static keys from the optional `ie-kube-fetcher` Secret. A later fetcher can use the pod's AWS identity instead, given all of:

- a fetcher image that supports `IE_ORIGINFETCHER_AWS_USE_DEFAULT_CREDENTIALS`. Others ignore the variable and use only static keys.
- `IE_ORIGINFETCHER_AWS_USE_DEFAULT_CREDENTIALS: true` in `fetcher.env`. It is off by default, so the fetcher never picks up a node's instance role on its own.
- no AWS keys in `ie-kube-fetcher`: when keys are set, they win.
- a fetcher ServiceAccount the role is bound to (`fetcher.serviceAccount`, see [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md#how-do-i-give-the-fetcher-a-cloud-identity)).

With IRSA, annotate the ServiceAccount the chart creates:

```yaml
fetcher:
  serviceAccount:
    create: true
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::111122223333:role/imageengine-fetcher
  env:
    IE_ORIGINFETCHER_AWS_USE_DEFAULT_CREDENTIALS: true
```

With Pod Identity, give the ServiceAccount a fixed name and associate the role with it:

```yaml
fetcher:
  serviceAccount:
    create: true
    name: imageengine-fetcher
  env:
    IE_ORIGINFETCHER_AWS_USE_DEFAULT_CREDENTIALS: true
```

```bash
aws eks create-pod-identity-association --cluster-name <cluster> \
  --namespace <release-namespace> --service-account imageengine-fetcher \
  --role-arn arn:aws:iam::111122223333:role/imageengine-fetcher
```

Every `s3://` origin in the deployment is fetched with this role, so grant it read-only access (`s3:GetObject`) to your origin buckets and nothing else. `wasabi://` origins never use the AWS identity; they keep using the Wasabi keys in `ie-kube-fetcher`. At startup the fetcher logs `credentials_source` for each scheme and, with the AWS identity, the provider that answered (for example `WebIdentityCredentials`).

## DNS

[ExternalDNS](https://github.com/kubernetes-sigs/external-dns) for AWS needs `route53:ChangeResourceRecordSets`, `route53:GetChange`, and `route53:ListHostedZonesByName` permissions on the role attached via Pod Identity / IRSA. Once installed and pointed at your hosted zone, it picks up Ingress hosts (or `external-dns.alpha.kubernetes.io/hostname` annotations) and creates/updates the right records automatically.

## Sample minimal values

The smallest config for a publicly reachable deployment — `provider: aws` alone gives you an internet-facing NLB (Path 1), so you don't even need to touch `service` or `ingress`:

```yaml
provider: aws

objectStorageCache:
  persistence:
    size: "500Gi"

processor:
  autoscaling:
    enabled: true
    minReplicas: 3
    maxReplicas: 16
    targetCPUUtilizationPercentage: 80
```

If you'd rather front the edge with an ALB Ingress (Path 2), swap the exposure to:

```yaml
provider: aws

service:
  type: ClusterIP

ingress:
  enabled: true
  hosts:
    - images.example.com
  # className "alb" + internet-facing ALB come from the provider preset
```

## Next

- [GETTING_STARTED.md](../GETTING_STARTED.md) — install steps.
- [CUSTOMIZATIONS.md](../CUSTOMIZATIONS.md) — every override you might want.
- [TROUBLESHOOTING.md](../TROUBLESHOOTING.md) — common issues and fixes.
