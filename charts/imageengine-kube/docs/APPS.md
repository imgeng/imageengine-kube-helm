# Apps

An **app** is a container you run in your cluster that ImageEngine calls at fixed
points of image processing: before or after its own transformation, in place of it, or
once an origin image has been stored. A watermark, a background remover or a content
classifier is an app; ImageEngine sends it the image, and uses what it answers.

Apps support is part of every installation that runs the backend (the `full` and
`backend` topologies) and needs no setting. With no app registered, nothing changes:
no request calls an app, and the app worker waits idle.

- [What the chart runs for apps](#what-the-chart-runs-for-apps)
- [Deploying an app](#deploying-an-app)
- [Registering it and enabling it for an engine](#registering-it-and-enabling-it-for-an-engine)
- [Apps with an account](#apps-with-an-account)
- [Using it in a URL](#using-it-in-a-url)
- [Out-of-band steps](#out-of-band-steps)
- [Uploads](#uploads)
- [Time limits](#time-limits)
- [Network policies](#network-policies)
- [Monitoring](#monitoring)
- [Settings](#settings)
- [Upgrading and the NATS auth Secret](#upgrading-and-the-nats-auth-secret)

## What the chart runs for apps

| Component | Its part |
|---|---|
| Backend | Reads which apps each engine has, plans which ones a request runs, serves uploads on its direct API, and hands an app the key of its [account](#apps-with-an-account) there |
| Processor | Calls the apps that work on a request's image, within their time limits and failure policy |
| App worker (`<release>-app-worker`) | Calls the apps that asked to see each stored origin image (an `origin_stored` hook), and the apps of [out-of-band steps](#out-of-band-steps); retries them, and stores their answers beside the image in the object storage cache |
| Controller | Validates and stores app registrations, their [accounts](#apps-with-an-account) and each engine's list of apps; runs an operator's test of an app; creates the app job stream in NATS, its three consumers (`events`, `jobs`, `transforms`), the app worker's lease bucket (`ie_app_leases`) and the analysis budget (`ie_app_budget`, shared by the app worker and the backend); publishes each engine's natural-width policy for the edge (`ie_width_policy`) |

The app worker is a second program of the backend image, so it adds no image to the
chart's release. It runs one replica (`appWorker.replicaCount`) wherever the backend
runs. Its metrics port (9464) serves `/metrics`, `/api/v1/health` and `/api/v1/live`;
no Service points at it.

The chart does **not** deploy apps. You deploy each app with your own tooling (your own
chart, Kustomize, Argo CD), because a real app needs things a generic template cannot
foresee: GPUs, volumes, secrets, its own registry credentials.

## Deploying an app

An app needs three objects: a Deployment, a Service and a NetworkPolicy. An app serves
`GET /api/v1/health`, `GET /api/v1/manifest` and `POST /api/v1/invoke` on one HTTP
port, and with a logo or a test a few more on the same port. The example below is a watermark app, `acme.watermark`, in its own namespace,
`imageengine-apps`, beside an ImageEngine release named `imageengine-kube` in the
namespace `imageengine`.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: acme-watermark
  namespace: imageengine-apps
spec:
  replicas: 2
  selector:
    matchLabels:
      app.kubernetes.io/name: acme-watermark
  template:
    metadata:
      labels:
        app.kubernetes.io/name: acme-watermark
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        # Kubernetes refuses the pod when the image names its user (USER nonroot)
        # instead of numbering it. Give the number your image runs as.
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: registry.example.com/acme/watermark:1.0.0
          ports:
            - name: http
              containerPort: 8080
          readinessProbe:
            httpGet:
              path: /api/v1/health
              port: http
          livenessProbe:
            httpGet:
              path: /api/v1/health
              port: http
          resources:
            requests:
              cpu: 250m
              memory: 256Mi
            limits:
              memory: 512Mi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: [ALL]
---
apiVersion: v1
kind: Service
metadata:
  name: acme-watermark
  namespace: imageengine-apps
spec:
  type: ClusterIP
  selector:
    app.kubernetes.io/name: acme-watermark
  ports:
    - name: http
      port: 8080
      targetPort: http
---
# Only ImageEngine's Processor and app worker may call the app, and its
# Controller fetch the manifest and run a test. The app reaches nothing: add
# egress rules if it needs something (a model server, a licence service, or an
# account: see "Apps with an account").
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: acme-watermark
  namespace: imageengine-apps
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: acme-watermark
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: imageengine
          podSelector:
            matchLabels:
              app: imageengine-kube
              tier: processor
              app.kubernetes.io/instance: imageengine-kube
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: imageengine
          podSelector:
            matchLabels:
              app: imageengine-kube
              tier: app-worker
              app.kubernetes.io/instance: imageengine-kube
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: imageengine
          podSelector:
            matchLabels:
              app: imageengine-kube
              tier: controller
              app.kubernetes.io/instance: imageengine-kube
      ports:
        - port: 8080
          protocol: TCP
  egress: []
```

The three pod labels are stable: the chart keeps `app`, `tier` and
`app.kubernetes.io/instance` (the Helm release name) on the Processor, app worker and
Controller pods. With another release name, or `nameOverride`, change the values to
match: `app` is the chart name (`imageengine-kube` unless overridden) and
`app.kubernetes.io/instance` the release. The kubelet's probes are allowed whatever
the policy says.

An app that only works on stored images (an `origin_stored` hook, such as a classifier)
is called by the app worker alone; one that works on requests (`pre_transform`,
`transform`, `post_transform`) by the Processor alone. Allowing both is simpler and
costs nothing.

## Registering it and enabling it for an engine

Apps are registered with the ImageEngine Controller. Its REST API, web UI and MCP
endpoint listen inside its pod only; reach them with a port-forward, as the install
notes show:

```bash
kubectl -n imageengine port-forward deploy/imageengine-kube-controller 8080:8080
```

The web UI (`http://localhost:8080/`) has an Apps page that does what the calls below
do, and shows each app's logo. With the REST API:

**1. Register the app.** Without a `manifest` in the body, the Controller fetches it
from the app's `GET /api/v1/manifest` (within 10 seconds), validates it against the app
contract and stores it. A manifest it does not accept is refused whole, with every
problem and the field it is in.

```bash
curl -sS -X POST http://localhost:8080/api/v1/apps \
  -H 'Content-Type: application/json' \
  -d '{"app_id": "acme.watermark",
       "service_host": "acme-watermark.imageengine-apps.svc",
       "service_port": 8080}'
```

The answer lists the app's directives with `url_forms`, how each is written in an
image URL (see below). To send the manifest yourself instead, add it as `"manifest"`:
the Controller then does not call the app at all.

**2. Enable it for an engine.** An app does nothing until an engine lists it. Read the
engine's list to get its revision (the `ETag`; `"0"` while the engine has no list),
then write the list with the app in it:

```bash
curl -sS -i http://localhost:8080/api/v1/engines/<engine>/apps

curl -sS -X PUT http://localhost:8080/api/v1/engines/<engine>/apps \
  -H 'Content-Type: application/json' -H 'If-Match: "0"' \
  -d '{"apps": [{"app_id": "acme.watermark", "enabled": true,
                 "settings": {"op": "40"}}]}'
```

`<engine>` is the engine's delivery address or its token. `settings` are the engine's
own values for the settings the app declares; they sit between the manifest's defaults
and what a URL says. The list's order is the order in which apps that work at the same
stage run.

| Operation | REST |
|---|---|
| List the registered apps | `GET /api/v1/apps` |
| Read, update (validated again) or remove one | `GET`, `PUT`, `DELETE /api/v1/apps/{app_id}` |
| An engine's apps | `GET /api/v1/engines/{engine}/apps` |
| Replace an engine's list | `PUT /api/v1/engines/{engine}/apps` (with `If-Match`) |

Removing an app also takes it out of every engine's list. Images already in the cache
keep what the app did until they expire or are purged.

**Outputs an engine's settings turn off.** A manifest may map a metadata key it writes
to one of its `bool` settings (`outputs_enabled_by`), for example a classifier whose
`moderation` setting turns its moderation result on or off. An engine that sets it to
`false` gets the app without that key, and an answer that writes it anyway is refused
whole. When an enabled app reads a key that no enabled app of the engine writes with
the engine's settings, `PUT /api/v1/engines/{engine}/apps` still succeeds and answers
a warning naming the key. Turning a key off deletes nothing already stored.

**The operator client.** The Controller image also holds a command-line client of the
same REST API, `ie-controller`. Run it in the Controller's pod, where it reaches the
API on the pod's loopback address with no port-forward:

```bash
kubectl -n imageengine exec deploy/imageengine-kube-controller -- ie-controller apps list
kubectl -n imageengine exec deploy/imageengine-kube-controller -- \
  ie-controller apps register http://acme-watermark.imageengine-apps.svc:8080 --engine <engine>
```

Its flags take two dashes (`--engine`, `--engine=<engine>`); the single-dash form
(`-engine`) is refused. `ie-controller apps verify <url>` checks a running app against
the app contract without registering it. An app that writes the standard moderation
result needs `--moderation-policy` with the categories its settings select
(`--moderation-policy explicit,violence`), and `--set key=value` gives the engine's
settings for the app.

**With a [global Controller](../../imageengine-controller-global/README.md),** the apps
that you register on a cluster are *side-loaded*: they belong to that cluster, and the
global Controller's own apps are shown read-only. When both claim the same app id or
directive, the global Controller's wins and the side-loaded app is disabled until the
clash ends.

## Apps with an account

Some apps call an outside service that wants to know who is calling: an image generator
with an API key, for example. Such an app says in its manifest which accounts it needs,
and can't be turned on for an engine until you have chosen one.

**You add the account in the Controller, not in the app's deployment.** So every engine
can have an account of its own, and a key can be replaced without a restart.

1. Register the app, and open it on the **Apps** page.
2. **Add an account** with its key. It is stored encrypted, and nobody can read it back:
   not in the web UI, the API, an export or a log.
3. Choose the account that all engines use by default, or another one in an engine's
   list of apps. An engine can also be blocked.
4. **Test** it, when the app offers a test. A test never makes an image.
5. Turn the app on for the engine.

What the web UI calls an account is a *connection* in the API.

| You want to | Do this | Stored images |
|---|---|---|
| Replace a key, for the same account | Replace the key of the account. It counts from the next call of the app on | Stay |
| Use another account | Choose it as the default, and approve it for the engines that use the default | Stay until they expire or are purged. New images use the new account |
| Move the app to another address | Update its registration, then approve its accounts again for each engine | Stay. Until you approve, new images follow the app's `on_failure` |
| Stop an app's access at once | Delete the account, or block it for an engine | Stay. New images follow the app's `on_failure`: 503 with `fail`, delivered without the app's work with `skip` |

**Another account doesn't change images that are already stored.** To make them again with the
new account, purge the engine: in the web UI, or with `ie-controller purge <engine>`. The same
goes for what an app has found out about a stored original, such as the labels of a classifier.

**An approval is for an account and for the app's address.** When a registration gets another
host or port, however that happens, the key isn't used there for images, a status or an action
before you have approved it for the engine. A **test** is the one exception: it may run before
the approval, and it sends the key to the address that the page shows. So look at the address
before you start one.

**A stored image still has to pass the engine's checks.** When an app decides whether an image
may be shown, or has to protect it, that counts for stored images too, also while the app's
account is missing or blocked. A stored image that doesn't pass isn't shown.

**Some apps need no key.** An app on AWS can use the role of its pod. The Controller then
shows **Managed by the workload**: give the app's ServiceAccount the role, and choose that
method once.

### How the key gets to the app

A call to the app carries a **ticket** instead of the key: a sealed note that names one app,
one engine and the account. It is valid for as long as the work it belongs to may take, at
least a minute: with the [default time limits](#time-limits) at most about 16 minutes, or 30
for an out-of-band step. The app trades it for the key at the backend's direct API,
`POST /api/v1/app-credentials` on port 9190. The Processor never sees a key.

**An app does this for every call and keeps no key.** So another account or a replaced key
counts at once. If you write an app, don't keep keys in it: after a change it would go on
with the old account, and the images would be stored as made with the new one.

The app therefore has to reach the backend and its own service. Add this to the
NetworkPolicy above, in place of `egress: []`:

```yaml
  egress:
    # DNS.
    - ports:
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
    # ImageEngine's backend, for the key of a call.
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: imageengine
          podSelector:
            matchLabels:
              app: imageengine-kube
              tier: backend
              app.kubernetes.io/instance: imageengine-kube
      ports:
        - port: 9190
          protocol: TCP
    # The app's outside service. Narrow it where your cluster can.
    - ports:
        - port: 443
          protocol: TCP
```

> **Port 9190 also takes [uploads](#uploads), for any engine and without authentication.** An
> app that may fetch its key there may therefore also send images there, and so run the apps of
> other engines on their accounts. It doesn't get their keys. A NetworkPolicy can't tell the
> two apart. Allow the port only to apps that need a key and that you trust with this.

### Keys from a Secret

If your keys come from a secret manager, put them into a Secret instead of the
Controller, one entry per key. Its name is what you choose in the Controller, so keep it
to lowercase letters, digits and `-`, starting with a letter:

```bash
kubectl -n imageengine create secret generic imageengine-app-keys \
  --from-file=catalog-images=./catalog-images.key
```

```yaml
controller:
  appCredentialsSecret: imageengine-app-keys
```

The chart mounts the Secret into the Controller, the backend and the app worker. In the
Controller, add an account and choose the entry instead of entering a key. A changed
entry counts as soon as the kubelet has updated the mounted file, usually within a
minute.

A Secret or an entry that is missing keeps no pod from starting. An account that uses it is
shown as unavailable, and its app isn't called until the entry is there. So check the name
when an account that worked is suddenly unavailable.

### What to back up

The accounts are in NATS only, and an export never has their keys. Keep
`<fullname>-credential-keys` with a backup of the NATS volume
([CONTROLLER.md](CONTROLLER.md#backing-up-the-credential-key)), or use keys from a Secret,
which you keep yourself.

## Using it in a URL

An app's directive is written like any ImageEngine directive, `name_value`, and is
combined with the others:

| URL | Runs |
|---|---|
| `https://<delivery address>/photo.jpg?imgeng=/wm_true` | The app with its defaults (and the engine's settings) |
| `https://<delivery address>/photo.jpg?imgeng=/wm_pos_se_op_40` | The app with `pos=se` and `op=40` |
| `https://<delivery address>/photo.jpg?imgeng=/wm_pos_c/w_600` | The app centred, on a 600-pixel-wide image |

- `true` runs the app with its defaults. Otherwise the value is pairs of setting and
  value joined by underscores; a setting left out takes its default.
- A bare token (`/wm`) is **not** a directive: ImageEngine ignores it and names it in
  the `imgeng-warning` response header, for example
  `imgeng-warning: ignored "wm": a directive is written name_value`.
- An unknown setting, a value outside the setting's type or range, an odd number of
  parts, and `false` are refused with 412.
- `pass_true` (passthrough), where the engine
  [allows it](CUSTOMIZATIONS.md#how-do-i-let-visitors-get-originals-or-metadata), skips apps triggered by a directive. An app that the engine
  runs on every image (a `mime` or `always` trigger) runs whatever the URL says.

**When an app fails.** Each app's manifest says what happens when it cannot answer in
time or answers an error (`on_failure`):

- `skip`: the image is delivered without the app's work, with the short cache lifetime
  ImageEngine gives a response it could not process, so the app's work is applied once
  the app is back. It is not stored in the cache.
- `fail`: the request is answered 503 (504 on a timeout) with `Cache-Control:
  no-store`. ImageEngine never delivers the original image instead, since that is what
  such an app (a required watermark, a privacy filter) is there to prevent.

## Out-of-band steps

An app that changes the image before ImageEngine transforms it (a `pre_transform` hook
that changes the bytes and whose result may be cached) may say in its manifest that it
can run **out-of-band**: slow work, such as generating an image, that should not hold a
visitor's request. The engine chooses it per app
(`hook_overrides.pre_transform.execution: out-of-band` in its list of apps, or the
manifest's default). Then:

1. The first request for the image is not held: the backend serves it **without the
   step**, with the short cache lifetime, `imgeng-img-status: provisional` and
   `imgeng-provisional: ?1;reason=pending;retry=<seconds>`, and queues a job. An app
   with `on_failure: fail` is answered 503 with `Retry-After` instead.
2. The app worker runs the job (`IE_APPWORKER_TRANSFORM_CONCURRENCY` at once per pod,
   beside the analysis jobs) and stores the app's result in the object storage cache.
   Each job takes a lease in the NATS bucket `ie_app_leases`, so two workers never run
   the same one.
3. Requests after that use the stored result, as for any cached step.

An app that refuses a job, answers what the contract does not allow, or fails on every
retry leaves a failure marker for `IE_APPWORKER_FAILURE_TTL` (1 h), so requests stop
queueing it; the step's `on_failure` applies meanwhile. Uploads, and origins that are
not stored, always run the step in the request. Nothing changes for an engine until it
enables such an app.

## Uploads

The backend's **direct API** takes an image in the request instead of fetching it from
an origin, runs the engine's apps and directives on it, and answers with the result.
Nothing is cached and the origin is never contacted.

The Controller's UI uses it for **Try directives** (Operate › Try directives): upload an
image, pick directives and the engine's apps, compare the original and the result, and
copy the directives for your URLs. The chart points the Controller at
`<release>-backend-direct` (`IE_CONTROLLER_BACKEND_DIRECT_URL`); a NetworkPolicy that
restricts the direct API must let the Controller's pods in.

```bash
curl -sS -o result.jpg -D - \
  -F object=@photo.jpg \
  -F directives=/w_300/wm_true \
  'http://imageengine-kube-backend-direct.imageengine.svc:9190/api/v1/upload?engine=<engine>'
```

| Part | |
|---|---|
| `object` | The image (required). Its type is detected from the bytes |
| `directives` | Directives, as in a URL (optional) |

The format of the answer is, in this order: an `f_` directive (`/f_webp`); otherwise
the best of the image types your `Accept` header names; otherwise (no `Accept`, or
`*/*`, as `curl` sends) the format of the image you uploaded.

Directives are checked strictly here: one without a value (`/wm` alone) is refused with
412, where a request through the edge would ignore it and name it in the
`imgeng-warning` header.

**What the apps found.** Add `inspect=true` to see what the engine's apps did with the
image:

```bash
curl -sS -o answer.multipart -D - \
  -F object=@photo.jpg \
  'http://imageengine-kube-backend-direct.imageengine.svc:9190/api/v1/upload?engine=<engine>&inspect=true'
```

A 200 is then `multipart/form-data` with two parts: `inspection` (JSON: the uploaded
image's type, size and dimensions, the metadata the apps wrote, the directives they
asked for, each step's outcome, and the delivered image's type, size and dimensions)
and `object` (the image). When a gate refuses the image, the 403 is JSON with the same
document and the gate that refused. The Controller's Try directives page uses it to
draw what the apps found over the image. `inspect` is `true` or `false`; any other value
is refused with 400.

| Status | When |
|---|---|
| 200 | The result, with its `Content-Type` and `Cache-Control: no-store` |
| 400 | A malformed request, or no `engine` |
| 403 | An app's gate denied the image |
| 404 | No such engine |
| 412 | An unknown directive, or a value that is not valid |
| 413 | The body is larger than `IE_BACKEND_UPLOAD_MAX_BYTES` (200 MiB) |
| 415 | The type of the bytes is not recognized, or nothing can process it |
| 503, 504 | An app with `on_failure: fail` failed or timed out. An upload never gets the original back. Also 503, with `Retry-After`, when `IE_BACKEND_UPLOAD_MAX_CONCURRENT` uploads are already running |

The direct API listens on port 9190 of the backend pods and is published only by the
ClusterIP Service `<release>-backend-direct`, port 9190.

> **Uploads have no authentication in this release.** Anyone who can reach port
> 9190 can process any image as any engine. (The keys of apps are on the same port, but only
> for a valid ticket.) The chart never puts it behind the edge, an
> Ingress, an HTTPRoute, a gateway or a load balancer, and neither should you: call it
> from your own services inside the cluster. To limit which pods may call it, use a
> NetworkPolicy (below). Exposing it any further is your decision, and its protection
> is then yours too.

## Time limits

| Limit | Default | Setting |
|---|---|---|
| One call of an app | The app's `timeout_seconds` (its manifest), at most the cap below | |
| The cap on any one call | 600 s | `processor.env.IE_PROCESSOR_HOOK_TIMEOUT_MAX` |
| A whole job with apps, from when the Processor accepts it | 900 s | `processor.env.IE_PROCESSOR_JOB_TIMEOUT` |
| The backend's wait for the Processor on an image request | 60 s | `backend.env.IE_PROCESSOR_TIMEOUT` |
| The edge's wait for an image | 75 s | `edge.env.EDGE_VARNISH_RESPONSE_TIMEOUT` |
| An upload's wait | Up to the job's 900 s | |
| The Processor's HTTP write timeout | 16 min | `processor.env.IE_PROCESSOR_HTTP_WRITE_TIMEOUT` |
| One call of an [out-of-band step](#out-of-band-steps) in the app worker | The app's `timeout_seconds`, at most 1800 s | `appWorker.env.IE_APPWORKER_TRANSFORM_TIMEOUT_MAX` |

- An image request whose apps take longer than the backend's 60 s is answered 504
  with `Cache-Control: no-store`. The job carries on in the Processor and stores its
  result, so a later request finds it in the cache. Keep slow apps (seconds rather than
  minutes) for the app worker, or for uploads.
- The Processor's write timeout counts from the start of a request, so it must not be
  shorter than the job timeout; the chart refuses one that is. If you raise
  `IE_PROCESSOR_JOB_TIMEOUT`, raise the write timeout with it.
- An upload waits for the result up to the job's deadline, so a client that calls the
  direct API, and any proxy between, must wait that long too.
- The app worker gives each call the app's `timeout_seconds` (or the cap). A call that
  fails with a 5xx, a timeout or no answer is retried after 15 s, 1 min, 5 min, 15 min,
  30 min, 1 h, 2 h and 2 h: nine calls over about six hours. After the last, the job is
  **dropped** and the image's key is logged. An app's 4xx, or an answer that breaks the
  contract, is not retried.

## Network policies

The chart adds no default-deny policy. If your cluster runs one, allow:

| From | To | Port |
|---|---|---|
| Processor | Your apps' Services, in whatever namespaces they run | The apps' ports |
| App worker | This release's NATS (`<release>-nats`) | 4222 |
| App worker | The object storage cache pods | 8000 |
| App worker | The Processor pods | 8000 |
| App worker | Your apps' Services | The apps' ports |
| Controller | Your apps' Services, for a manifest, a logo or a test | The apps' ports |
| Your apps [with an account](#apps-with-an-account) | The backend's direct API | 9190 |
| Your services | The backend's direct API | 9190 |

The chart's own optional policies already account for the app worker and the apps:

- `nats.networkPolicy.enabled` lets the app worker reach NATS. The worker reads the app
  lists only from NATS, never from the Controller, so `controller.networkPolicy.enabled`
  does not admit it.
- `controller.networkPolicy.egress.enabled` lets the Controller reach
  `controller.networkPolicy.egress.apps.to` on `.ports`: by default any pod in the
  cluster on any port, and nothing outside it. Narrow it to your apps:

  ```yaml
  controller:
    networkPolicy:
      egress:
        enabled: true
        apps:
          to:
            - namespaceSelector:
                matchLabels:
                  kubernetes.io/metadata.name: imageengine-apps
          ports: [8080]
  ```

  Or set `apps.to: []` and always register apps with their manifest in the body. The
  Controller can't test an app then, and shows no logo that the app serves itself.

**Limiting who may upload.** A NetworkPolicy that selects the backend pods denies every
connection it does not allow, so it must also allow the image port (8000) from
Varnish, or from your remote frontends on a backend-only install, and the metrics port
(9464) from your Prometheus. Port 9464 also serves the backend's administrative routes
(log level, origin return), so keeping it to your Prometheus is worth doing anyway.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: imageengine-kube-backend
  namespace: imageengine
spec:
  podSelector:
    matchLabels:
      app: imageengine-kube
      tier: backend
      app.kubernetes.io/instance: imageengine-kube
  policyTypes: [Ingress]
  ingress:
    # Images: from Varnish in this namespace (add your remote frontends'
    # addresses on a backend-only install).
    - from:
        - podSelector:
            matchLabels:
              app: imageengine-kube
              tier: varnish
      ports:
        - port: 8000
    # Uploads: only from your uploading service.
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: my-uploads
          podSelector:
            matchLabels:
              app.kubernetes.io/name: my-uploader
      ports:
        - port: 9190
    # The keys of apps with an account, and the Controller's Try directives.
    # These apps can then also upload, for any engine. Name only the apps that
    # need a key, with a podSelector, rather than their whole namespace.
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: imageengine-apps
        - podSelector:
            matchLabels:
              app: imageengine-kube
              tier: controller
              app.kubernetes.io/instance: imageengine-kube
      ports:
        - port: 9190
    # Metrics and the administrative routes: only from Prometheus.
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
      ports:
        - port: 9464
```

## Monitoring

The app worker is scraped like every other pod (`tier="app-worker"`; see
[MONITORING.md](MONITORING.md)).

| Metric | Labels | |
|---|---|---|
| `imageengine_appworker_jobs_total` | `engine`, `app_id`, `stage`, `outcome` | Deliveries of jobs by outcome: `done`, `stale`, `refused`, `invalid_response`, `retried`, `dropped`, `cancelled`, `not_applicable`, `waiting` (another worker holds the job's lease) |
| `imageengine_appworker_job_duration_seconds` | `app_id` | Time of one delivery of a job |
| `imageengine_appworker_job_age_seconds` | `app_id`, `stage` | From when a job was queued to its end |
| `imageengine_appworker_leases_held` | | Out-of-band jobs a pod is running |
| `imageengine_appworker_events_total` | `result` | Storage events read: `published`, `retried`, `dropped`, `invalid` |
| `imageengine_processor_hook_calls_total` | `app_id`, `stage`, `outcome` | The Processor's calls of apps: `ok`, `cached`, `not_applicable`, `skipped`, `refused` (the app can't handle the file), `pending` (an out-of-band step not made yet) |
| `imageengine_processor_hook_duration_seconds` | `app_id`, `stage` | |
| `imageengine_backend_app_events_total` | `engine`, `result` | Stored images announced to the app worker: `published`, `refused`, `error` |
| `imageengine_backend_app_transform_jobs_total` | `engine`, `app_id`, `result` | Out-of-band jobs queued: `published`, `refused`, `error`, `suppressed` |
| `imageengine_backend_app_unusable_hooks_total` | `app_id`, `outcome`, `reason` | Apps that a request needed and that could not be called. `reason="credentials"`: the [account](#apps-with-an-account) is missing, blocked or not approved. `outcome`: `failed` or `skipped` |
| `imageengine_backend_app_credential_exchanges_total` | `result` | Tickets that apps traded for keys: `ok`, `invalid` (expired or not ours), `refused` (the account was deleted or blocked since), `unavailable` (the key could not be read) |
| `imageengine_backend_app_stand_ins_total` | `reason` | Images served without a step that is not made yet |

**Alert on dropped jobs**: an app that gave up on an image after every retry. The
image's key is in the app worker's log.

```promql
sum by (app_id) (increase(imageengine_appworker_jobs_total{outcome="dropped"}[1h])) > 0
```

Also worth a panel: skipped calls in the Processor
(`imageengine_processor_hook_calls_total{outcome="skipped"}`), which are images
delivered without an app's work, and `result="refused"` events in the backend, which
mean the app job stream is full (an app has been down for a long time).

## Settings

The chart sets what the components need; the rest keep good defaults and can be
changed in each component's `env` map.

| Component | Setting | Default | |
|---|---|---|---|
| Backend | `IE_BACKEND_DIRECT_BIND_HOSTPORT` | `0.0.0.0:9190` | Set by the chart |
| Backend, app worker, Controller | `IE_BACKEND_APP_CREDENTIALS_URL` (also for the app worker), `IE_CONTROLLER_APP_CREDENTIALS_URL` | `http://<release>-backend-direct.<namespace>.svc:9190/api/v1/app-credentials` | Where an app gets its key. Set by the chart |
| Backend, app worker, Controller | `IE_BACKEND_APP_CREDENTIALS_DIR` (also for the app worker), `IE_CONTROLLER_APP_CREDENTIALS_DIR` | `/etc/imageengine/app-credentials` | [Keys from a Secret](#keys-from-a-secret). Set by the chart with `controller.appCredentialsSecret` |
| Backend | `IE_BACKEND_UPLOAD_MAX_BYTES` | `209715200` (200 MiB) | The largest upload |
| Backend | `IE_BACKEND_UPLOAD_MAX_CONCURRENT` | `16` | Uploads running at once, as long as there is memory for them; each is held in memory. Over it an upload is answered 503 with `Retry-After` |
| Backend | `IE_PROCESSOR_JOB_TIMEOUT` | `900s` | How long an upload waits for its job. The chart copies `processor.env`'s value unless `backend.env` sets its own |
| Backend | `IE_BACKEND_APP_JOB_SUPPRESS` | `5m` | How long a backend pod holds back queueing the same out-of-band job again |
| Processor | `IE_PROCESSOR_JOB_TIMEOUT` | `900s` | See [Time limits](#time-limits) |
| Processor | `IE_PROCESSOR_HOOK_TIMEOUT_MAX` | `600s` | |
| Processor | `IE_PROCESSOR_HTTP_WRITE_TIMEOUT` | `16m` (chart) | Not shorter than the job timeout |
| Processor | `IE_PROCESSOR_HOOK_JXL_DISTANCE` | `0` (lossless) | The JPEG XL sent to an app that reads it: `0` is lossless; a value above 0 gives the lossy form, with a smaller file (higher loses more) |
| Processor | `IE_PROCESSOR_HOOK_MAX_RESPONSE_SIZE_IN_MB` | `200` | The largest answer an app may give |
| Processor | `IE_PROCESSOR_HOOK_MAX_PIXELS` | `50000000` | The largest image, in pixels, that is converted for an app or accepted back from one. A larger origin is not sent to apps that need a conversion; a larger answer counts as a failed call |
| Processor | `IE_PROCESSOR_HOOK_MAX_JOBS` | `64` | Jobs with apps in flight per Processor pod. They wait on apps without holding a CPU worker; over the bound a request is answered 503 |
| Processor | `IE_PROCESSOR_HOOK_MAX_CALLS_PER_APP` | `16` | Calls in flight to one app per Processor pod, so that one slow app cannot use every job slot. A call that cannot start within its own time limit fails as a timeout |
| Object storage cache | `OSC_APPMETA_MAX_VALUE_BYTES` | `65536` | The largest value an app may store beside an image |
| Object storage cache | `OSC_APPMETA_MAX_BYTES` | `262144` | All apps' values for one image |
| Object storage cache | `OSC_STEPSNAPSHOT_MAX_BYTES` | `1048576` (1 MiB) | The largest input snapshot (metadata and directives) of an [out-of-band step](#out-of-band-steps) |
| Controller | `IE_CONTROLLER_APP_JOBS_MAX_BYTES` | `67108864` (64 MiB, chart) | The app job stream in NATS |
| App worker | `IE_APPWORKER_NATS_URL`, `IE_APPWORKER_NATS_USER`, `IE_APPWORKER_NATS_PASSWORD` | This release's NATS, user `appworker` | Set by the chart (the password is the `appworker` key of the NATS auth Secret) |
| App worker | `IE_BACKEND_CREDENTIAL_KEYS_DIR` | `/etc/imageengine/credential-keys` | Set by the chart: the credential-key Secret, which opens the keys of apps. The pod waits until the Secret exists |
| App worker | `IE_APPWORKER_METRICS_ADDR` | `0.0.0.0:9464` | Set by the chart. `/metrics`, `/api/v1/health` (readiness: 503 until the app lists have loaded from NATS) and `/api/v1/live` (liveness) |
| App worker | `IE_APPWORKER_LOGLEVEL` | `info` | |
| App worker | `IE_APPWORKER_CONCURRENCY` | `8` | Analysis jobs one pod runs at once |
| App worker | `IE_APPWORKER_TRANSFORM_CONCURRENCY` | `2` | Out-of-band jobs one pod runs at once, beside the analysis jobs. Each holds its input and the app's answer in memory: raise `appWorker.resources.limits.memory` with it |
| App worker | `IE_APPWORKER_TRANSFORM_TIMEOUT_MAX` | `1800s` | The longest one call of an out-of-band step may take |
| App worker | `IE_APPWORKER_TRANSFORM_RESPONSE_MAX_BYTES` | `209715200` (200 MiB) | The largest answer of an out-of-band step |
| App worker | `IE_APPWORKER_MAX_PIXELS` | `50000000` | The most pixels of an image an out-of-band step returns. The chart copies `processor.env`'s `IE_PROCESSOR_HOOK_MAX_PIXELS` unless `appWorker.env` sets its own |
| App worker | `IE_APPWORKER_FAILURE_TTL` | `1h` | How long a failed out-of-band job keeps requests from queueing it again |
| App worker | `IE_APPWORKER_MAX_CALLS_PER_APP` | `8` | Calls in flight to one app per pod, across both kinds of job |
| App worker | `IE_APPWORKER_HOOK_TIMEOUT_MAX` | `600s` | The longest an app's call may take, whatever its manifest asks |
| App worker | `IE_APPWORKER_RESPONSE_MAX_BYTES` | `1048576` (1 MiB) | The largest answer an app may give |
| App worker | `IE_APPWORKER_METADATA_VALUE_MAX_BYTES` | `65536` | The largest value an app may store beside an image |
| App worker | `IE_APPWORKER_METADATA_PATCH_MAX_BYTES` | `262144` | All of one answer's values |
| App worker | `IE_APPWORKER_SHUTDOWN_TIMEOUT` | `25s` | How long running jobs get to finish on shutdown; the chart sets the pod's `terminationGracePeriodSeconds` to this plus 15 s |
| App worker | `IE_APPWORKER_SENTRY_DSN`, `IE_APPWORKER_SENTRY_ENV` | `none` (off), `development` | From `sentry.BACKEND_DSN` and `imageengine.environment` when set |
| App worker | `OSCCLIENT_SRV_NAME`, `OSCCLIENT_HASH` | This release's object storage cache | Set by the chart, as for the backend |
| App worker | `IE_OSC_URL`, `IE_OSC_TIMEOUT`, `IE_OSC_MAX_CONN`, `OSCCLIENT_SRV_PORTNAME`, `OSCCLIENT_MAINDOMAIN`, `OSCCLIENT_ENVCONFIG` | The backend's defaults | Copied from `backend.env` when set there, unless `appWorker.env` sets them |
| App worker | `IE_PROCESSOR_URL` | This release's Processor | Set by the chart |
| App worker | `IE_PROCESSOR_TIMEOUT`, `IE_PROCESSOR_MAX_CONN` | `60s` | The timeout is also the limit of one conversion for an app; set them under `appWorker.env` |
| App worker | `ENVIRONMENT`, `HOST_ID`, `REGION` | | Set by the chart, as for the backend |

The app job stream holds work waiting for an app: when it is full, new work is
refused and nothing queued is lost. It shares the NATS volume with the configuration
and the purge stream (half of `nats.persistence.size`), and the chart refuses limits
that together take more than 70% of the volume. At the default 2Gi there is ample room.

## Upgrading and the NATS auth Secret

The app worker connects to NATS as its own role, `appworker`, with the key
`appworker` of the NATS auth Secret. It can read the app lists and the accounts of apps
(`ie_app_credentials`), work the app job stream's three consumers, keep its leases in `ie_app_leases` and use the analysis
budget in `ie_app_budget`, and nothing else: no origin configuration or credentials.

- **The generated Secret** (the default): the bootstrap Job adds the `appworker` key
  before the install or upgrade, and changes no key that is there. Nothing to do.
- **Your own Secret** (`controller.existingSecrets.natsAuth`): add an `appworker` key
  with a random password (letters and digits, starting with a letter) before you
  upgrade. Without the key NATS does not start, so `helm install` and `helm upgrade`
  check the Secret and refuse to go on without it (`helm template` cannot read it, and
  does not check). A frontend-only release needs no
  `appworker` key. Other components have new keys, too:
  [CONTROLLER.md](CONTROLLER.md#the-generated-secrets) lists all of them.
