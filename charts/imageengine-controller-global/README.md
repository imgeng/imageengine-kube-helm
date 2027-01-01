# ImageEngine global Controller

This chart installs a **global Controller**: one place to configure many
ImageEngine Kube clusters.

Every ImageEngine Kube deployment runs its own Controller (see the
imageengine-kube chart's [docs/CONTROLLER.md](../imageengine-kube/docs/CONTROLLER.md)).
A cluster's Controller can register with a global Controller. From then on it
takes its configuration from the global Controller and applies it to its own
cluster.

The global Controller runs the same image as a cluster's Controller, with
`IE_CONTROLLER_ROLE=global`. It has its own NATS, which holds the fleet's
configuration. It runs no edge, backend or cache.

```
                     +-------------------------------+
  operators -------> | global Controller             |
  (port-forward)     |   127.0.0.1:8080  REST/UI/MCP |
                     |   :8443           link (TLS)  | <---- clusters dial in
                     |   NATS (its own)              |       (HTTPS, outbound
                     +-------------------------------+        from each cluster)
```

- **Clusters dial out.** A global Controller never connects to a cluster, so
  clusters behind NAT can register. Each cluster's NATS stays private to that
  cluster.
- **The link listener is the only published interface.** It serves
  registered clusters on port 8443, over HTTPS. The REST API, web UI and MCP
  endpoint listen on the pod's loopback address only, as they do in a cluster.

## Requirements

- Kubernetes 1.30 or later, and Helm 3.
- A volume for NATS: 2 GiB by default, 4 GiB with `provider: gke` (`nats.persistence`).
- The image-pull Secret `ie-kube-image-pull`, created as for the
  imageengine-kube chart. To use another Secret, set `secrets.imagePullSecretName`
  to its name. Set it to `""` to omit `imagePullSecrets` if the cluster can
  pull the Controller, bootstrap Job and NATS images without it.
- In `web-managed` mode, the API-key Secret `ie-kube-api-key` (key `KEY`).
  An unmanaged global Controller does not need it.
- A TLS certificate for the address the clusters will use (see
  [TLS for the link](#tls-for-the-link)).
- For license-aware images, an [offline license](#offline-license) for the
  fleet, separate from the registry and API credentials.

## Install

```bash
kubectl create namespace ie-global

kubectl create secret docker-registry ie-kube-image-pull -n ie-global \
  --docker-server=https://docker.scientiamobile.com/v2/ \
  --docker-username=<your-email> \
  --docker-password=<your-api-key> \
  --docker-email=<your-email>

# The link certificate, for controller.example.com (see "TLS for the link").
kubectl create secret tls global-controller-link-tls -n ie-global \
  --cert=tls.crt --key=tls.key

helm install global-controller imageengine/imageengine-controller-global \
  --namespace ie-global \
  --set link.tls.secretName=global-controller-link-tls \
  --set link.service.type=LoadBalancer
```

The chart has a pre-install and pre-upgrade Job that generates the NATS
passwords and the key that encrypts origin credentials (see
[The generated Secrets](#the-generated-secrets)). The Controller starts once
these Secrets and the link certificate exist.

To reach the operator interfaces:

```bash
kubectl -n ie-global port-forward deploy/global-controller-imageengine-controller-global-controller 8080:8080
# Web UI: http://localhost:8080/   REST API: http://localhost:8080/api/v1/   MCP: http://localhost:8080/mcp
```

## Modes

| `controller.mode` | Where the fleet's configuration comes from |
|---|---|
| `unmanaged` (default) | You edit it through the REST API, web UI or MCP endpoint, or load a seed file (`controller.seed.configMap`). Nothing leaves the cluster to fetch configuration. |
| `web-managed` | The ImageEngine Control Panel, read through the emitter and the ImageEngine API with the `ie-kube-api-key` Secret. The interfaces show it read-only. |

The mode applies at first start. After that the Controller keeps the mode it
has stored.

## Offline license

The pinned images predate licensing. For license-aware images, sign in to
the [Control Panel](https://control.imageengine.io/) and choose **Subscription
→ License → Download License**. The license must allow `global_controller`
and, for split releases, `split_topology`.

Before installing or upgrading the global Controller, create a dedicated
Secret in its namespace. For renewal, download the new `imageengine.jws`
and repeat the same command:

```bash
kubectl -n ie-global create secret generic ie-fleet-license \
  --from-file=license=./imageengine.jws --dry-run=client -o yaml |
  kubectl -n ie-global apply --server-side --field-manager=imageengine-license -f -
```

Add `--set controller.licenseSecret=ie-fleet-license` to the global chart's
Helm command, never the token. Only the Controller mounts the `license` key,
read-only at `/etc/imageengine/license/license`. It checks the file every 60
seconds after Kubernetes projects changes. Keep the Secret mutable and its
name unchanged to rotate without a restart.

Upgrade the global Controller first, then each cluster's NATS permissions
and Controller. Leave `controller.licenseSecret` empty on the linked clusters:
they receive the license over the existing TLS link, not through shared NATS.
Verify the ID and dates on each cluster's `GET /api/v1/license` after rotation
and **before** rolling out enforcing backends and edges. See the cluster
chart's [offline licensing procedure](../imageengine-kube/docs/CONTROLLER.md#offline-licensing).

## Joining a cluster

1. On the global Controller, create a join key. It is shown once, works only
   once, and expires after 24 hours by default:

   ```bash
   curl -X POST http://localhost:8080/api/v1/clusters/join-keys   # through the port-forward
   ```

   The key also carries the fingerprint of the global Controller's
   certificate authority. A cluster can then verify a certificate that is not
   from a public authority when it first connects.

2. On the cluster, through a port-forward to that cluster's Controller, join
   with the global Controller's link address and the key:

   ```bash
   curl -X POST http://localhost:8080/api/v1/link/join \
     -H 'Content-Type: application/json' \
     -d '{"url": "https://controller.example.com", "join_key": "<key>"}'
   ```

   The cluster's Controller exchanges the key for a credential of its own and
   stores it, encrypted, in its NATS. Its mode becomes `global-managed`.

3. **Joining replaces the cluster's configuration with the global one.** The
   two are not merged. Apps side-loaded on the cluster are kept.

To detach a cluster, *leave* it from the cluster's Controller
(`POST /api/v1/link/leave`), or *revoke* it from the global Controller
(`DELETE /api/v1/clusters/{id}`). A cluster that loses the link, or whose
credential is revoked, keeps its last configuration and stays managed until
it leaves. The exact request bodies are in the Controller's API reference.

## TLS for the link

The Controller terminates TLS on the link itself. Its certificate and key come
from the `kubernetes.io/tls` Secret named in `link.tls.secretName` (default
`<release fullname>-link-tls`). The Secret is mounted into the Controller only.
The certificate must be valid for the address the clusters use.

**Your own certificate.** Create the Secret before installing, or at any time
after. The pod waits for it:

```bash
kubectl create secret tls global-controller-link-tls -n ie-global --cert=tls.crt --key=tls.key
```

A certificate from a private authority works: the join key carries that
authority's fingerprint. For that, the authority's certificate must be in the
Secret: put it last in the chain in `tls.crt`, or add it as the key `ca.crt`.
If the Secret holds only the server's own certificate, the join key carries
that certificate's fingerprint, and keys issued before a renewal stop working
after it.

**cert-manager.** Let cert-manager write the same Secret. With an Ingress
(below), annotate it and name the Secret in both places:

```yaml
link:
  tls:
    secretName: global-controller-link-tls
  ingress:
    enabled: true
    className: nginx
    host: controller.example.com
    annotations:
      cert-manager.io/cluster-issuer: letsencrypt
      nginx.ingress.kubernetes.io/ssl-passthrough: "true"
    tls:
      - secretName: global-controller-link-tls
        hosts: [controller.example.com]
```

Without an Ingress, create a cert-manager `Certificate` whose `secretName` is
`link.tls.secretName`. cert-manager writes the authority as `ca.crt`, which the
Controller uses for the join keys' fingerprint. A renewal needs no restart: the
Controller reads the new certificate within about 10 seconds of the mounted
files changing.

## Publishing the link

| How | Values | Notes |
|---|---|---|
| LoadBalancer | `link.service.type: LoadBalancer` | Clusters connect to the load balancer's address on `link.service.port` (443). The Controller's certificate is the one clusters see. Restrict sources with `link.service.loadBalancerSourceRanges`. |
| Ingress, TLS passthrough | `link.ingress.enabled: true` with passthrough (ingress-nginx: `nginx.ingress.kubernetes.io/ssl-passthrough: "true"`, which the controller must run with `--enable-ssl-passthrough`) | The Controller's certificate is the one clusters see. |
| Ingress, re-encrypting | `link.ingress.enabled: true` with `nginx.ingress.kubernetes.io/backend-protocol: "HTTPS"` and `link.ingress.tls` | Clusters see the Ingress's certificate, not the Controller's. It must come from a public authority, or from the same authority as the Controller's certificate (the one in the join key); otherwise the join fails. The Ingress connects to the Controller over HTTPS. The feed is a long-lived response: raise the proxy read timeout (ingress-nginx: `nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"`) and turn off response buffering (`nginx.ingress.kubernetes.io/proxy-buffering: "off"`). |
| Inside the same Kubernetes cluster | default (`ClusterIP`) | `https://<release fullname>-link.<namespace>.svc` |

The link is the only interface to publish. Never publish port 8080.

## The generated Secrets

| Secret | Keys | Used by |
|---|---|---|
| `<release fullname>-nats-auth` | `controller`, `edge`, `backend`, `osc`: one NATS password each | NATS and the Controller. Only `controller` is used here; the others are generated by the same command as in a cluster. |
| `<release fullname>-credential-keys` | `k1` (later `k2`, ...): base64-encoded 32-byte keys | The Controller only. It encrypts origin credentials in NATS. |

The Job runs `ie-controller bootstrap` before every install and upgrade. It
creates a Secret that is absent and adds missing keys, and never changes a key
that exists. The Secrets are not part of the release, so `helm uninstall`
leaves them; a reinstall over a kept NATS volume can still read it. To manage
them yourself, create them with the keys above and name them in
`controller.existingSecrets`; the Job then skips them.

**Back up the credential-key Secret and export the configuration.** An
unmanaged global Controller holds the only copy of the fleet's configuration.
The NATS volume without the credential key has lost its origin credentials.

## Network policies

Off by default. `nats.networkPolicy.enabled` lets only this release's
Controller reach NATS. `controller.networkPolicy.enabled` allows the link port
from `controller.networkPolicy.linkFrom` (any source when empty), and metrics
only from `metricsFrom`. Kubelet probes and `kubectl port-forward` keep
working.

## Monitoring

The Controller serves Prometheus metrics on port 9464 (`metrics`). NATS has no
Prometheus endpoint of its own. `nats.metrics.exporter.enabled: true` adds the
NATS Prometheus exporter beside it on the same port. `metrics.podMonitor.enabled: true`
creates a PodMonitor for both (Prometheus Operator).

## Values

See [values.yaml](values.yaml); every key is documented there. The most used:

| Key | Default | |
|---|---|---|
| `controller.mode` | `unmanaged` | `unmanaged` or `web-managed` |
| `controller.replicaCount` | `1` | 2 with `nats.replicas: 3` |
| `controller.interfaces.{rest,ui,mcp}.enabled` | `true` | Turn off any operator interface |
| `controller.interfaces.mcp.readOnly` | `false` | MCP without operations that change something |
| `controller.seed.configMap` | `""` | A seed file, read at first start |
| `controller.licenseSecret` | `""` | Existing offline license Secret; empty omits the mount |
| `controller.existingSecrets.{natsAuth,credentialKeys}` | `""` | Your own Secrets |
| `link.tls.secretName` | `""` | The link certificate |
| `link.service.type` | `ClusterIP` | `LoadBalancer` to publish the link |
| `link.ingress.enabled` | `false` | Publish the link through an Ingress |
| `nats.replicas` | `1` | `1` or `3` |
| `nats.persistence.size` | empty: `2Gi`, with `provider: gke` `4Gi` | The NATS volume. JetStream may use 80% of it; the purge stream may use half of it and discards its oldest purges beyond that. |

## Why the templates are copied

This chart's NATS templates, the bootstrap Job and most helpers are copies of
the imageengine-kube chart's, with the same helper names. A shared library
chart would add a third chart to version and release. It would also make each
chart harder to read on its own. The copies are kept identical apart from what
differs on purpose (the NATS users, the link listener, the role). A diff
between the two charts' files shows exactly those differences.
