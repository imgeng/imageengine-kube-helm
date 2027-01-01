# The ImageEngine Controller

Every ImageEngine Kube deployment runs one **Controller**. It is the only
place the deployment's configuration comes from: every engine's settings, WAF
rules, origin configuration and origin credentials, and purges.

The Controller keeps this configuration in the deployment's own **NATS**
server, in JetStream key-value buckets on a persistent volume. The edge, the
backend and the object storage cache read it from NATS and see each change
within moments. Nothing talks to anything outside the cluster for
configuration.

```
                 your operators
            (kubectl port-forward)
                       |
                       | REST API, web UI, MCP
                       v  (127.0.0.1:8080 in the pod)
     +--------------------------------------------+
     |              Controller                    |
     +--------------------------------------------+
                         | writes
                         v
     +--------------------------------------------+
     |       NATS (JetStream, on a volume)        |
     +--------------------------------------------+
          | reads              | reads             | reads
          v                    v                   v
        edge               backend        object storage cache
```

Both are always installed, in every topology. A frontend-only and a
backend-only install each have their own Controller and NATS. Each reads only
its own.

## Configuring your engines

A new deployment has no engines. Add them in one of these ways:

- **Web UI:** choose **Engines → New engine**. [Getting started](GETTING_STARTED.md#step-6--add-your-first-engine)
  shows it step by step.
- **REST API or MCP endpoint,** for scripts and agents. See
  [Reaching the operator interfaces](#reaching-the-operator-interfaces).
- **Import:** load the export of another Controller in the web UI (**Export and
  import**) or through the REST API.
- **Seed file,** to install with your engines already in place. See
  [Seed file and air-gapped installs](#seed-file-and-air-gapped-installs).

A deployment can also be managed by a **global Controller**, which configures
many clusters from one place. See the
[imageengine-controller-global chart](../../imageengine-controller-global/README.md).

## Offline licensing

Since chart 1.13.0, ImageEngine delivers images only with a valid license. The
license is a signed file, separate from the registry password. The Controller
hands it to the edge and the backend, which check it themselves. Nothing
connects to ImageEngine for it. **Install the license before you install or
upgrade the chart.**

### Download and install

Once your license is issued, sign in to the [Control Panel](https://control.imageengine.io/)
and choose **Subscription → License → Download License**. The notification
email links to that page, never to the file itself. Downloading `imageengine.jws`
again returns the same file and does not extend its term. The panel shows
what was issued, not what is installed. Keep the file out of Git, Helm values,
logs and command-line arguments.

Create a dedicated, mutable Secret in the release namespace from the
unmodified file. For an air-gapped installation, transfer it securely to your
administration machine first. Use this command for both initial installation and rotation:

```bash
kubectl -n imageengine create secret generic ie-offline-license \
  --from-file=license=./imageengine.jws --dry-run=client -o yaml |
  kubectl -n imageengine apply --server-side --field-manager=imageengine-license -f -
```

Set only the Secret's name in the release values:

```yaml
controller:
  licenseSecret: ie-offline-license
```

- **[Split deployment](TOPOLOGIES.md):** the license must allow `split_topology`.
  Install and rotate the same file in both release namespaces.
- **[Fleet](../../imageengine-controller-global/README.md#offline-license):**
  install and rotate the file on the Global Controller instead. It requires
  `global_controller` and, for split releases, `split_topology`. Leave
  `controller.licenseSecret` empty on linked clusters. Each local Controller
  receives the license over the TLS link and writes it to its own NATS.
- **Operator upload:** `controller.licenseSecret: ""` (the default) omits the
  mount and variable. A standalone Controller can then accept the file via
  its enabled UI or `PUT /api/v1/license` with a JSON `token` field. A configured
  Secret or global management takes precedence; uploads then return `409`.
  A missing Secret or key does not block startup, authorize traffic or enable
  upload fallback.

### Production engines

A license limits the number of production engines. **Every engine counts as a
production engine unless you mark it as non-production.** Non-production
engines are unlimited. They are for development, QA and staging.

To mark an engine as non-production:

- **Web UI:** "How you use this engine", on the engine.
- **REST API:** `"production": false` beside `params` in
  `PUT /api/v1/engines/{engine}/params`.
- **Import or seed file:** `engines.<engine>.params.production: false`.

Over the limit, the Controller refuses the license, or the change that would
exceed it. The License page and `problem` in `GET /api/v1/license` say why.

With a Developer license, every engine is a non-production engine.

The edge sends `Imgeng-License: non-production` with every response of a
non-production engine, and the web UI shows a notice on it. Nothing is slowed
down or refused.

### Installing and upgrading with a license

1. Create the Secret, and set its name in `controller.licenseSecret`. For a
   fleet, upgrade the Global Controller first, with the license, and then its
   clusters.
2. If you load engines from a seed file, mark those that are
   [not for production](#production-engines) in it, so that the others fit the
   license.
3. Install or upgrade the chart. The Controller reads the Secret when it starts
   and hands the license to the edge and the backend.
4. Check the license ID, state, features and dates on the **License** page of
   the web UI, or with `GET /api/v1/license` on the
   [operator REST interface](#reaching-the-operator-interfaces). The response
   omits the token. In a split deployment or a fleet, check it in every release.
   Then request an image.

**Ready pods don't prove that images are delivered.** The health checks don't
depend on the license, so `helm upgrade --wait` also succeeds without one.

**With an upload instead of a Secret, no images are delivered until you have
uploaded the file.** For an upgrade in place, use a Secret. Or install the new
version as a second release in its own namespace, upload the license there, and
then move your traffic to it.

If you upgrade the images one by one, start with the NATS permissions and the
Controller. When the license is there, go on with the backend, and then with the
origin fetcher, the processor and the edge.

### Renewal and expiry

On renewal or a change of rights, download the new `imageengine.jws`. Check
that the current configuration fits its features and limits on production
engines and enabled Apps before switching. Repeat the command above to update
the `license` key **in the same Secret** (or update its GitOps source).
Kubernetes projects just that key into a read-only directory on the Controller,
without `subPath`. Allow for projection time, then up to 60 seconds for the
leader to re-read `IE_CONTROLLER_LICENSE_FILE` at `/etc/imageengine/license/license`,
independent of `controller.reloadInterval`. No Helm upgrade or pod restart
is needed. Verify the new license ID and dates on every affected Controller.

If the new file is damaged or doesn't fit your configuration, the license
before it stays in effect, and the License page says why the new one was
refused. **Deleting the Secret or its `license` key removes the license, and
delivery stops.**

The edge checks the license before Varnish, including hits; the backend also
checks direct requests. Traffic continues through paid grace (normally 60
days). If the license is missing, invalid or has reached `grace_until`, image
requests return `403` with `Cache-Control: no-store`, and `/robots.txt` returns
`503`. Health probes are
unaffected and enabled operator interfaces remain available for renewal.
[MONITORING.md](MONITORING.md#the-license) has the metrics to alert on.

Trial and Developer include all released features and have no grace.
Developer is renewable annually and for non-production use only. Above
10 requests per second averaged over a **full minute** (more than 600
requests), the local Controller warns only. The advisory never delays or
rejects traffic, even if telemetry is incomplete.

## Reaching the operator interfaces

The REST API, web UI and MCP endpoint listen on the pod's **loopback
address**, `127.0.0.1:8080`. No Service, Ingress or route points at them.
The chart does not declare the port as a container port. Reach them with
port-forwarding:

```bash
kubectl -n imageengine port-forward deploy/<release>-imageengine-kube-controller 8080:8080
```

| | Address |
|---|---|
| Web UI | `http://localhost:8080/` |
| REST API | `http://localhost:8080/api/v1/` |
| MCP endpoint | `http://localhost:8080/mcp` |
| Log level | `http://localhost:8080/api/v1/loglevel` (`GET`, or `POST ?level=debug`) |

The Controller answers only requests for a loopback address, such as
`localhost` or `127.0.0.1`. Any other name gets `403 forbidden_host`, which
protects you from web pages that try to reach the Controller through your
browser. If you run `kubectl` on another computer than your browser, allow the
name or address of that computer, as you type it in the browser:

```yaml
controller:
  env:
    IE_CONTROLLER_OPERATOR_ALLOWED_HOSTS: "admin-host.example.com"   # comma-separated
```

```bash
kubectl -n imageengine port-forward --address 0.0.0.0 \
  deploy/<release>-imageengine-kube-controller 8080:8080
```

The interfaces have no login of their own: while this command runs, everyone
who can reach that computer on port 8080 can use them. An SSH tunnel to
`localhost:8080` needs neither the setting nor the open port.

For a test cluster, `IE_CONTROLLER_OPERATOR_ALLOWED_HOSTS: "*"` accepts any
name. This is less safe: while the port is open, a malicious website that you
visit could reach the Controller by pointing its own name at that computer.
Other websites are still refused. Do not use it in production.

The Controller image also holds `ie-controller`, a command-line client of
the REST API. Run in the Controller's pod, it reaches the loopback listener
with no port-forward:

```bash
kubectl -n imageengine exec deploy/<release>-imageengine-kube-controller -- ie-controller status
kubectl -n imageengine exec deploy/<release>-imageengine-kube-controller -- ie-controller engines list
```

Its commands are `status`, `engines`, `apps` and `purge` (`ie-controller
help`). Flags take two dashes (`--engine`, `--engine=<engine>`, `--json`);
the single-dash form (`-engine`) is refused with a hint. Scripts written for
Controller 1.3.1 or earlier that use single dashes need changing.

Anyone who can port-forward to the Controller pod, or exec in it, can change
the whole deployment's configuration. Control this with Kubernetes RBAC on the
`pods/portforward` and `pods/exec` subresources in the release namespace.

### Turning interfaces off

```yaml
controller:
  interfaces:
    rest:
      enabled: true
    ui:
      enabled: false        # no web UI
    mcp:
      enabled: true
      readOnly: true        # MCP without any operation that changes something
```

With all three off, the operator listener still answers the log-level
endpoint, and nothing else.

## The Controller's other listeners

| Port | | Reached by |
|---|---|---|
| 8081 (`internal`) | Only health (readiness and liveness) and the snapshot that the edge and the backend read when NATS is unavailable at their start. Nothing on it changes the Controller; the log level is on the loopback operator listener. | The `<release>-imageengine-kube-controller` ClusterIP Service: this release's edge and backend, and the kubelet |
| 9464 (`metrics`) | Prometheus metrics | Your Prometheus (see [MONITORING.md](MONITORING.md)) |

## Settings per pod

The chart sets these. Use `controller.licenseSecret`, not a component's
`env` map, to set `IE_CONTROLLER_LICENSE_FILE`.

| Pod | Variables |
|---|---|
| Controller | `IE_CONTROLLER_OPERATOR_ADDR=127.0.0.1:8080`, `_INTERNAL_ADDR=:8081`, `_METRICS_ADDR=:9464`, `_NATS_URL`, `_NATS_AUTH_DIR`, `_NATS_REPLICAS`, `_PURGE_MAX_BYTES`, where a backend runs `_APP_JOBS_MAX_BYTES`, `_CREDENTIAL_KEYS_DIR`, `_TOPOLOGY`, `_REST_ENABLED`, `_UI_ENABLED`, `_MCP_ENABLED`, `_MCP_READ_ONLY`; `_RELOAD_INTERVAL`; `_MAIN_DOMAIN` from `backend.env.COREDATA_MAIN_DOMAIN`; `_SEED_FILE` and `_ORIGIN_CREDENTIAL_SECRETS_DIR` when used |
| Edge | `EDGE_NATS_URL`, `EDGE_NATS_USER=edge`, `EDGE_NATS_PASSWORD` (the `edge` key only), `EDGE_CONTROLLER_URL` |
| Backend | `IE_BACKEND_NATS_URL`, `IE_BACKEND_NATS_USER=backend`, `IE_BACKEND_NATS_PASSWORD` (the `backend` key only), `IE_BACKEND_CONTROLLER_URL`, `IE_BACKEND_CREDENTIAL_KEYS_DIR` |
| Object storage cache | `OSC_NATS_URL`, `OSC_NATS_USER=osc`, `OSC_NATS_PASSWORD` (the `osc` key only) |
| App worker ([APPS.md](APPS.md)) | `IE_APPWORKER_NATS_URL`, `IE_APPWORKER_NATS_USER=appworker`, `IE_APPWORKER_NATS_PASSWORD` (the `appworker` key only), `IE_APPWORKER_METRICS_ADDR`; the app worker reads the app lists from NATS only, never from the Controller |
| Processor | `IE_PROCESSOR_NATS_URL`, `IE_PROCESSOR_NATS_USER=processor`, `IE_PROCESSOR_NATS_PASSWORD` (the `processor` key only), for [its status](#the-status-of-the-components) |
| Origin fetcher | `IE_ORIGINFETCHER_NATS_URL`, `IE_ORIGINFETCHER_NATS_USER=fetcher`, `IE_ORIGINFETCHER_NATS_PASSWORD` (the `fetcher` key only), for its status |
| Varnish | `VARNISH_NATS_URL`, `VARNISH_NATS_USER=varnish`, `VARNISH_NATS_PASSWORD` (the `varnish` key only), for its status |

Every address is this release's own: `nats://<fullname>-nats:4222` and
`http://<fullname>-controller:8081`.

## Seed file and air-gapped installs

[examples/values-seed-file.yaml](../examples/values-seed-file.yaml) is a
complete example. In short:

```yaml
controller:
  seed:
    configMap: ie-controller-seed   # an export document, read at first start
    key: seed.json
  originCredentialSecrets:    # optional: Secrets origin credentials may reference
    - origin-credentials-example
  appCredentialsSecret: imageengine-app-keys   # optional: keys of apps (docs/APPS.md)
```

- **Air-gapped.** The deployment needs no connection out of the cluster for its
  configuration. The [license](#offline-licensing) needs no connection either.
- **Seed file.** `controller.seed.configMap` names an existing ConfigMap that
  holds a Controller export document. The Controller reads it when its store
  is empty, which is at the first install. Later changes to the ConfigMap are
  not read. [Getting started](GETTING_STARTED.md#or-install-with-a-seed-file)
  has a small example, and every export is a seed file. To load a seed file
  from S3 instead, set
  `IE_CONTROLLER_SEED_FILE: s3://bucket/key` under `controller.env`.
- **Export and import.** The REST API and the web UI export the whole
  configuration as one document and import such a document. Export regularly:
  the NATS volume holds the only copy of your configuration.
- **Origin credentials** (access keys an origin needs) can be stored in the
  Controller, which encrypts them with the credential key. They can also
  reference a Kubernetes Secret listed in `controller.originCredentialSecrets`.
  Such a Secret is mounted into the Controller only, at
  `/etc/imageengine/origin-credential-secrets/<name>`, so a seed file or an
  export need not contain the credentials themselves.
- Images: mirror the chart's images to your registry, as listed in
  [SECURITY.md](SECURITY.md), and point each `*.image.repository` at it. The
  model of ImageEngine Detail AI is in the processor image, so there is nothing
  else to download.

## The generated Secrets

You supply `ie-kube-image-pull` and any
[offline license Secret](#offline-licensing). The chart generates two other
Secrets:

| Secret | Keys | Mounted into |
|---|---|---|
| `<fullname>-nats-auth` | `controller`, `edge`, `backend`, `osc`, `appworker`, `processor`, `fetcher`, `varnish`: one NATS password per role | NATS (as environment variables), the Controller (whole Secret). Every other component gets only its own key, as an environment variable. |
| `<fullname>-credential-keys` | `k1` (then `k2`, ...): base64-encoded 32-byte keys. They encrypt the credentials of origins and the keys of [apps](APPS.md#apps-with-an-account) | The Controller, the backend and the app worker only. |

A pre-install and pre-upgrade hook Job, `<fullname>-controller-bootstrap`,
creates them. It runs the Controller image's `ie-controller bootstrap`
command with a ServiceAccount and Role that are deleted when it succeeds.

- It creates a Secret that does not exist, and adds keys that are missing, for
  example for a component that a new chart version connects to NATS. It never
  changes a key that exists, so upgrades keep the passwords and keys. It runs
  before NATS restarts, because NATS does not start without a password that its
  configuration names.
- The Secrets are **not part of the Helm release**. `helm uninstall` leaves
  them. A reinstall then uses the same passwords and can still read a kept
  NATS volume's origin credentials. Delete them yourself after an uninstall if
  you are removing the deployment for good, together with the NATS volumes.
- They carry the labels `app.kubernetes.io/instance=<release>` and
  `app.kubernetes.io/managed-by=ie-controller-bootstrap`.
- Passwords are 32 random letters and digits, the first always a letter. A
  password you set yourself must also start with a letter, and is safest
  alphanumeric: NATS reads a value that starts with a digit or `-` as a
  number or a date, and does not start.

**To manage them yourself**, create both with the keys above and name them. A
frontend-only release needs no `appworker`, `processor` and `fetcher` key, and a
backend-only release no `varnish` key.

```yaml
controller:
  existingSecrets:
    natsAuth: my-nats-auth
    credentialKeys: my-credential-keys
```

The Job then skips any Secret named here, and is not rendered when both are.

`helm install` and `helm upgrade` refuse a NATS auth Secret of yours that lacks a
key this release's NATS needs, and name the key. (`helm template` can't read the
Secret, so it doesn't check.) Before you upgrade to this version, add the keys
that it lacks, for example:

```bash
pw() { echo "p$(openssl rand -hex 16)"; }   # starts with a letter
kubectl -n imageengine patch secret my-nats-auth --type merge -p "{\"stringData\": {
  \"processor\": \"$(pw)\", \"fetcher\": \"$(pw)\", \"varnish\": \"$(pw)\"}}"
```

### Backing up the credential key

The credential key encrypts the origin credentials and the keys of apps stored in
NATS. A NATS volume restored without it has lost them; they must then be entered again. Back up
`<fullname>-credential-keys` together with the NATS volume, for example:

```bash
kubectl -n imageengine get secret <fullname>-credential-keys -o yaml > credential-keys.yaml
```

Keep that file as safe as the credentials themselves.

### Rotating

- **The credential key.** In this order, and without restarting anything:
  1. **Add the new key** (`k2`) to `<fullname>-credential-keys`, and keep the
     old one. The highest number is the current key.
  2. **Wait 30 minutes.** The old key has to stay, because the calls of apps
     that are still running depend on it. If you raised
     `IE_PROCESSOR_JOB_TIMEOUT` above its 900 seconds, wait as much longer.
  3. **Look at the Controller's log.** The last line with `entries re-encrypted
     under the current key` must name the new key and report 0 as `failed`.
     Without any stored credential there is no such line.
  4. **Remove the old key.** It counts as removed within a minute or two, and
     what is still encrypted with it can't be read from then on.

  What happens meanwhile: the kubelet updates the mounted Secret within about a
  minute. The Controller, the backend and the app worker read the folder again
  every minute, and at once when they meet a key that they don't know. The
  Controller re-encrypts every stored credential on its next
  `controller.reloadInterval` (default 5 minutes). It may be faster than the kubelet of another pod. That pod keeps
  the origin credentials it has, and an app can fail to get its key there, until
  the new key has arrived. So don't restart the Controller to hurry the rotation.
- **A NATS password.** Change the key's value in `<fullname>-nats-auth`, then
  restart NATS, the Controller and the component that uses that role. With
  `nats.replicas: 3` the `controller` password also authenticates the NATS
  nodes to each other: restart all three nodes together when you change it.

## NATS

| Value | Default | |
|---|---|---|
| `nats.replicas` | `1` | `1` or `3`. Three nodes form a cluster that keeps working when one node is lost. They get a PodDisruptionBudget and, by default, soft anti-affinity across Kubernetes nodes. Set `controller.replicaCount: 2` with it. |
| `nats.persistence.enabled` | `true` | A PersistentVolumeClaim per node. Without it, NATS keeps its data in an `emptyDir`, and a restarted pod starts empty. Only for tests. |
| `nats.persistence.size` | empty: `2Gi`, with `provider: gke` `4Gi` | JetStream may use 80% of it, the purge stream half of it (see [Purges](#purges)), and where a backend runs the app job stream 64 MiB ([APPS.md](APPS.md)). The chart refuses a volume, or limits under `controller.env`, where the two streams together take more than 70% of it; with the defaults that is anything under 320Mi. |
| `nats.persistence.storageClass` | `""` | The provider preset's class, as for the object storage cache. |
| `nats.metrics.exporter.enabled` | `false` | A Prometheus exporter sidecar (see [MONITORING.md](MONITORING.md)). |

- **One node or three, decided at install.** Moving between 1 and 3 nodes in
  place is not supported: the volumes, the bucket replicas and the cluster
  name change. Export the configuration, reinstall with the new value, and
  import it.
- NATS runs as a non-root user with a read-only root filesystem. Its
  configuration (`<fullname>-nats-config`) holds no secret. Passwords come
  from environment variables.
- Each role may do only what it needs: the edge reads `ie_params`, `ie_waf`,
  `ie_origin` and `ie_width_policy` (each engine's natural-width policy, which
  the Controller derives from the engine's apps) and the delivery purges; the
  backend reads `ie_origin`, `ie_origin_secrets`, `ie_apps`, `ie_sideapps` and
  `ie_app_credentials` (the accounts of apps, with their keys encrypted), publishes apps' storage events and the jobs of re-analysis and out-of-band
  steps, and reserves analysis in `ie_app_budget`; the object storage cache
  reads the object purges; the app worker reads `ie_apps`, `ie_sideapps` and
  `ie_app_credentials`, works the three consumers of the app job stream (`events`, `jobs`,
  `transforms`), which it can neither create nor change, keeps its leases on
  out-of-band jobs in `ie_app_leases` and shares the analysis budget,
  `ie_app_budget`, with the backend. Those two are the only buckets a
  component may write, and neither holds configuration: only the Controller
  writes configuration. The processor, the origin fetcher and Varnish may only
  send [their status](#the-status-of-the-components) and read nothing. Each of the
  other roles can read only its own replies, so the
  edge, the object storage cache and the app worker can never read origin
  credentials.
- **Offline licensing.** Only the Controller writes `ie_license`: the unchanged
  signed token in `current` and the clock floor in `time_floor`. Only the
  edge, backend and app worker have read-only access, and only where they
  run. When NATS is down at startup the edge and backend
  use `GET /internal/v1/snapshot/ie_license` on the same internal listener
  (8081) and with the same role password as for other snapshots. No extra
  Service or ingress is needed. Protect NATS storage and snapshots: they
  contain the signed token.
- NATS is reached only inside the cluster, through the `<fullname>-nats`
  ClusterIP Service. Traffic between the components and NATS is not
  encrypted. Where your policy requires encryption inside the cluster, use
  your service mesh.

### The status of the components

Every component sends its status to the Controller through NATS: every 30
seconds, after each connection, and when it stops. A report says whether the pod is
ready, which version it is and since when it runs, its CPU and memory, and a few
numbers such as requests, errors and response times. The Controller's web UI shows
them, for [the last hour](MONITORING.md#the-controllers-own-view).

- **Nothing depends on it.** A processor, an origin fetcher or a Varnish without
  NATS starts and works as always. Only its status is missing.
- **It isn't stored.** A report is a message of a few kilobytes at most, and takes no
  room on the NATS volume.
- **These three may only send.** See [SECURITY.md](SECURITY.md#6-what-each-component-may-do-in-nats).
- **To turn it off** for one of them, set its address to an empty value, for
  example `IE_PROCESSOR_NATS_URL: ""` under `processor.env`.

### Purges

Purge in the Controller's web UI, its REST API, MCP or the CLI:

```bash
kubectl -n imageengine exec deploy/<release>-imageengine-kube-controller -- \
  ie-controller purge images.example.com '/products/**/*.jpg' --settled
```

- **By pattern or exact path.** `*` matches anything but `/`, and `**` matches
  anything. `?` makes the character before it optional, `{a,b}` is either, and
  `[0-9]` is one of a set. Regular expressions are refused. `--test <path>` shows
  whether a pattern matches a path, and purges nothing.
- **Upper and lower case count** in the path and query: `/Photos/*` doesn't purge
  `/photos/a.jpg`. "Ignore upper and lower case" (`--case-insensitive`) purges
  both. `http` or `https`, the case of the host name, and the port make no
  difference.
- **Processed images only** (`--object-scope processed`) keeps the originals. The
  images are made again without a request to your origin. Use it after you
  change settings. When an original has changed, purge everything.
- **Wait for `settled`.** It comes about 28 seconds after the purge, and from then
  on visitors get no old image. The Controller purges Varnish twice for that,
  because an old image can be on its way into the cache during the first purge.
  `ie-controller purge --settled` waits for it, and the UI shows it.

How purges are stored:

- The Controller keeps every purge in the `IE_PURGE` stream for **90 days**.
  A component that was away replays the purges it missed from there.
- The stream may use **half of the NATS volume** (`nats.persistence.size`:
  1 GiB of the default 2Gi, about 2.6 million purges). Beyond that the oldest
  purges are discarded, however young, so a flood of purges cannot fill NATS
  and stop configuration changes. Every running component has long applied a
  purge that old. To keep more, raise `nats.persistence.size`.
- A purge is stored only for the caches the release runs: a frontend-only
  release stores no object purges, a backend-only release no delivery purges.
- The object storage cache keeps its ban rules, and the stream position it
  has applied, in `osc_ban_rules.json` in its storage path, on its persistent
  volume (`objectStorageCache.persistence`). That is what lets a restarted
  shard replay exactly the purges it missed. A shard without that file (a new
  shard, the first start after upgrading from chart 1.12, or a shard without
  persistence) replays the purges stored since it started, minus 20 minutes
  (`OSC_PURGE_REPLAY_MARGIN`): the Processor's 900 s job deadline plus room
  for the restart and clock skew. If you raise `IE_PROCESSOR_JOB_TIMEOUT`,
  raise `objectStorageCache.env.OSC_PURGE_REPLAY_MARGIN` with it (at least
  `10m`, or the object storage cache does not start).
- Raising `OSC_MAX_TTL` above 90 days (its default is `2160h`, 90 days) keeps
  objects longer, but does not extend purge replay: a shard that is away for
  longer than 90 days misses the purges older than that.

## Network policies

All are off by default.

| Value | Effect |
|---|---|
| `nats.networkPolicy.enabled` | NATS accepts clients only from this release's own components and its Controller; the cluster port only from its own nodes; metrics only from `nats.networkPolicy.metricsFrom`. |
| `controller.networkPolicy.enabled` | The Controller's internal port only from this release's edge and backend; metrics only from `controller.networkPolicy.metricsFrom`. |
| `controller.networkPolicy.egress.enabled` | The Controller may reach DNS, this release's NATS and, with tracing on, the OTLP port. Where you set `egress.to`, it may also reach those destinations on `egress.ports` (default 443). Where a backend runs, it may reach the backend's direct API (port 9190, for Try directives) and your apps, for their manifests and logos and for tests: `egress.apps.to` on `egress.apps.ports` (default: any pod in the cluster, on any port; see [APPS.md](APPS.md#network-policies)). Add other destinations under `egress.extra`. |

**With egress policies of your own,** let every component reach NATS on port 4222:
the pods with the label `tier: nats`. The processor, the origin fetcher and Varnish
need it for their status only.

Kubelet probes and `kubectl port-forward` keep working under these policies.
The [OpenTelemetry egress policy](CUSTOMIZATIONS.md#restricting-otlp-egress-with-a-networkpolicy)
does not select NATS, which sends no traces.

## Applying without Helm hooks

**A NATS auth Secret of your own isn't checked here.** Argo CD and `helm template`
render the chart without looking into the cluster, so the chart can't see that a key
is missing. NATS then waits in `CreateContainerConfigError`, and
`kubectl describe pod` names the key. The Secret needs:

| Release | Keys |
|---|---|
| Every one | `controller`, `edge`, `backend`, `osc` |
| With the backend stack, also | `appworker`, `processor`, `fetcher` |
| With the frontend, also | `varnish` |

[The generated Secrets](#the-generated-secrets) says how to add them.

**Argo CD** runs the bootstrap Job and its RBAC in the
[PreSync phase](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/#helm-hooks),
before it applies the rest, on every sync. So the generated Secrets are complete when
the pods start, as with Helm. When the Job fails, the sync stops and nothing else is
changed. A [selective sync](https://argo-cd.readthedocs.io/en/stable/user-guide/selective_sync/)
runs no hooks: for an install or an upgrade, sync the whole application.

**`helm template | kubectl apply`** applies the Job and its RBAC with everything
else. The pods that use the generated Secrets wait in `ContainerCreating` or
`CreateContainerConfigError` until the Job has created them, then start. Notes:

- The processor, the origin fetcher and Varnish don't wait. A pod of theirs that
  starts before the Job has added its password sends no status until it is
  restarted. It works normally otherwise.
- The Job's ServiceAccount, Role and RoleBinding are hook resources, and nothing
  deletes them after the Job. Delete them yourself, or let the next apply replace
  them.
- A finished Job is removed 10 minutes after it completes
  (`ttlSecondsAfterFinished`), so the next apply can create it again. A Job is
  immutable: applying a changed Job while the old one still exists fails until
  it is gone.

## Moving from an earlier chart version

Since chart 1.13.0 the edge, the backend and the object storage cache no
longer talk to the emitter, the ImageEngine API or CoreAPI, and no longer read
configuration files. They take everything from the Controller, where you
configure your engines. The chart refuses to
render if your values still set one of the removed settings to something other
than its old default, and lists each one.

**Your engines are not carried over.** Enter or import them in the Controller
before you send traffic to the new version. In an upgrade in place, the new
pods become ready without engines, so prepare a seed file first
(`controller.seed.configMap`): add your engines in the Controller of a test
install and export them. Or install the new version as a second release in its
own namespace, add your engines there, test it, and then move your DNS or CDN to
it.

| Removed | Now |
|---|---|
| API keys: `EDGE_API_KEY`, `IE_BACKEND_IMAGEENGINE_API_KEY`, `IE_KUBE_API_KEY_RAW` | Gone; remove them. |
| API and emitter addresses, channels and keys: `EDGE_API_URL`, `IE_BACKEND_IMAGEENGINE_API_URL`, `EDGE_EMITTER_*`, `ORIGINCONF_EMITTER_*`, `OSC_EMITTER_*` | Gone; remove them. |
| `imageengine.emitterServer` and `imageengine.imageEngineApiUrl` | Gone, and ignored; remove them. |
| `EDGE_UAS_SOURCE`, `EDGE_UAS_FILE_1/2`, `edge.uas.source`, `edge.uas.fileConfigMap`, `EDGE_ORIGIN_CONF_SOURCE`, `EDGE_ORIGIN_CONF_FILE_1/2`, `IE_BACKEND_ORIGINCONFFILE_USE_API`, `IE_BACKEND_ORIGINCONFFILE_1/2` | Configure the engines in the Controller, or load them with a seed file. |
| `EDGE_UAS_REFRESH_INTERVAL`, `edge.uas.refreshInterval`, `EDGE_ORIGIN_CONF_REFRESH_INTERVAL`, `COREDATA_REFRESH_INTERVAL` | Gone; remove them. A change reaches every component within moments. |
| `EDGE_COREAPI_CLIENT_ID`, `EDGE_COREAPI_CLIENT_SECRET`, `EDGE_COREAPI_HOST`, `IE_BACKEND_COREAPI_CLIENT_ID`, `IE_BACKEND_COREAPI_CLIENT_SECRET`, `CORE_API_HOST` | Gone; remove them. |
| `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` of the edge, `IE_BACKEND_AWS_ACCESS_KEY_ID`, `IE_BACKEND_AWS_SECRET_ACCESS_KEY` | They read configuration files from S3. Remove them. The credentials of an S3 origin belong to the engine, in the Controller. |
| `EDGE_API_TIMEOUT`, `EDGE_API_MAX_RETRIES`, `EDGE_COREAPI_SCOPE`, `IE_BACKEND_IMAGEENGINE_API_TIMEOUT`, `COREDATA_CACHESIZE`, and `HOST` of the object storage cache | Gone; remove them. |
| The edge's old names for all of the above: `IEE_UAS_*`, `IEE_ORIGINCONF*`, `IE_ORIGIN_CONF_*`, `IE_API_*`, `IEE_EMITTER_*` | Gone; remove them. |

`COREDATA_MAIN_DOMAIN` stays on the backend; the Controller also reads it
(`IE_CONTROLLER_MAIN_DOMAIN`).

What else changes on upgrade:

- **New pods and a new volume.** The Controller Deployment and the NATS
  StatefulSet are added, with a 2 GiB volume per NATS node. Check that your
  storage class can provision it, also on a frontend-only install, which had
  no volume before.
- **Every component connects to NATS,** also the processor, the origin fetcher and
  Varnish, which send [their status](#the-status-of-the-components). If you have
  NetworkPolicies of your own, allow it.
- **Outbound traffic.** Nothing connects to `emitter.eleven45.net` and
  `control-api.imageengine.io` any more. You can remove both from your egress
  rules.
- **The Secret `ie-kube-api-key`** is not used any more. Delete it once you no
  longer need to roll back.
- **A license.** Without a valid one, no images are delivered. Create its Secret
  before the upgrade; see [Offline licensing](#offline-licensing).
- **Originals and metadata.** Visitors can no longer get the original file with
  `/pass_true` in a URL, or the camera data and GPS position with `/meta_true`. To
  allow it, turn on "Let visitors request originals" or "Let visitors request
  metadata" for the engine or for a path. See
  [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-let-visitors-get-originals-or-metadata).
- **Origins in the URL.** In an engine that lets a URL name another origin, a
  host in the list of allowed hosts stands for the usual port only. Add the port if
  it's another one, such as `images.example.com:8443`. An origin with a private
  address has to be in that list, also with
  `IE_ORIGINFETCHER_ALLOWED_PRIVATE_NETWORKS`.
- **Component images.** This chart version needs edge 5.6.0, Varnish 9.1.1-3,
  backend 3.6.0, origin fetcher 1.37.0, processor 3.39.0, object storage cache
  5.2.0 and Controller 1.7.0 or later. It pins them, and they belong together.
  An earlier Controller can't hand out the license, so the chart refuses it. With an
  earlier version of another component, its status is missing in the Controller,
  and depending on the version it gets no configuration and no purges. The edge,
  the backend and the object storage cache exit at start without their NATS
  address and password, which the chart always sets.
- **More CPU for the processor at first.** The caches start mostly empty, and
  Detail AI, new in this version, has no results for any original yet. Let the
  processor autoscale for the first hours, or add replicas; see
  [SIZING.md](SIZING.md#imageengine-detail-ai).
- **Liveness probes.** The edge and the backend gain liveness probes on
  endpoints that never depend on NATS (`/livez` on the edge's port 9464,
  `/api/v1/live` on the backend's port 8000). Their readiness probes stay on
  `/health` and `/api/v1/health`, which answer 503 until the configuration
  has arrived; nothing restarts a pod that is waiting for it.
- **Apps.** Where the backend runs, an app worker Deployment is added (one
  replica, from the backend image), and the backend gains its direct API on
  port 9190 with a ClusterIP Service, `<release>-backend-direct`. Its
  administrative routes (log level, origin return) move from its image port
  (8000) to its metrics port (9464). Nothing calls an app until you register
  one; see [APPS.md](APPS.md).

### What you see during the upgrade

The upgrade from 1.12 is one `helm upgrade`. Create the
[license Secret](#offline-licensing) first.

**Plan it for a quiet time. For about a minute, images that Varnish does not
have are answered with 503.** The old backend and the new origin fetcher do not
understand each other's requests. The new fetchers start at once, but the new
backends first wait for their configuration (step 3), so for a while only old
backends answer, with only new fetchers behind them. In a test with two backend
pods this took 43 seconds. It takes longer with more backend pods, because they
are replaced one at a time, and when the NATS volume is slow to provision.
Varnish serves the images it has, but its pods restart too, one at a time, and
start empty.

To upgrade without this gap, install the new chart as a second release in its
own namespace, test it, and then move your DNS or CDN to it.

What happens during the upgrade:

1. The bootstrap Job creates the two Secrets.
2. NATS and the Controller start. The Controller creates the buckets, reads
   the license and loads your seed file, if you gave it one.
3. Meanwhile the edge and the backend roll out **surge-only**
   (`maxUnavailable: 0`): Kubernetes starts one new pod and removes an old
   one only when the new one is ready. The new pods stay `Running` but
   `0/1` ready until NATS has the configuration, which takes as long as
   steps 1 and 2 (typically a minute or two; longer if the NATS volume is
   slow to provision). The old edges keep serving with their old
   configuration meanwhile, except for the gap described above. Then the roll
   goes on, one pod at a time.
4. The object storage cache (a StatefulSet) restarts one shard at a time,
   as on any upgrade. It serves without NATS, so it does not wait for the
   Controller; it catches up on purges once NATS is reachable.
5. Varnish is not affected by the Controller and rolls as on any upgrade.

The Controller must be upgraded before the edge, and the chart does that for
you: an edge of this chart is not ready until the Controller has created the
bucket of width policies (`ie_width_policy`), so the old edges serve until it
has. If you upgrade the components separately (your own image overrides, or
a frontend-only release whose Controller you upgrade on its own), upgrade the
Controller first. With `edge.naturalWidthCache.enabled: false` the edge does
not wait for that bucket.

The same goes for the backend and the app worker. They are not ready until the
Controller has created the bucket for the accounts of apps
(`ie_app_credentials`), also when no app uses one. In a `helm upgrade` their
rollout waits for that moment, and the old pods keep working. With images that
you upgrade separately, a new backend beside an old Controller never becomes
ready.

With a [global Controller](../../imageengine-controller-global/README.md),
upgrade it before its clusters. Otherwise the clusters lose the accounts of the
apps that it manages, and you have to add them again.

The first roll to this chart's edge starts with a **cold natural-width
cache**: its key format changed, so a new edge neither keeps nor copies the
widths the old edges learned, with or without Edge Warm Start. Expect more
requests for uncapped variants, so more cache misses and more processing,
until the edges have relearned the widths from traffic. Under Edge Warm Start
the first new edge has no compatible peer
(`imageengine_edge_kvcache_bootstrap_total{result="incompatible"}` or
`"error"`); the edges after it copy from it. Enable an app that changes an
image's size only once every edge runs this chart's edge image: an older edge
caps at the origin's width.

Things that are normal during those minutes: the new edge and backend pods
not ready; their logs saying they are waiting for configuration or cannot
reach NATS yet; `helm upgrade --wait` taking longer than before (raise
`--timeout` from its 5-minute default if NATS volumes are slow in your
cluster); Argo CD showing the edge and backend Deployments as Progressing.
A new pod that stays not ready for more than about 10 minutes has a problem:
see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#edge-backend-or-osc-not-ready-no-configuration).
The Deployment's progress deadline (10 minutes) then marks it as failed, but
the old pods keep serving.

Surge-only means each roll needs room for one extra edge pod and one extra
backend pod in any ResourceQuota on the namespace (see
[TROUBLESHOOTING.md](TROUBLESHOOTING.md#an-edge-roll-stalls-with-one-new-pod-missing)).
