# The license

ImageEngine delivers images only with a valid license. The license is a signed
file, `imageengine.jws`, which you download from the
[Control Panel](https://control.imageengine.io/). It isn't the API key that your
cluster pulls the images with. You need both.

The license is checked inside your cluster. Nothing connects to ImageEngine for
it, so it works the same way in an [air-gapped](AIR_GAPPED.md) cluster.

The commands here are for a release named `imageengine-kube` in the namespace
`imageengine`.

## Trial, Developer and paid

| | Trial | Developer | Paid |
|---|---|---|---|
| For | Trying ImageEngine, with production traffic if you like | Development, QA and staging, not production | Production |
| Runs for | 30 days | 30 days at first, then a year at a time, free of charge | The term of your contract |
| To go on | Choose a plan. The installation stays as it is, and you update the license | Request a one-year license on the **Overview** page of the Control Panel. You can do that in the last 30 days, so for the first one at once | Renew your contract. You get a new license |
| After its last day | Delivery stops | Delivery stops | A grace period, normally 60 days, then delivery stops |
| Features | All | All | Those of your plan |

With a Developer license, every engine is a
[non-production engine](#production-engines). More than 600 requests in a full
minute show a note in the Controller. It never slows down or refuses a request.

## Install the license

Install it **before** you install the chart, or before you upgrade from a
version before 1.13.0.

1. **Download the file.** Sign in to the
   [Control Panel](https://control.imageengine.io/), open your ImageEngine Kube
   subscription, and choose **License details → Download license**.
2. **Create a Secret from it,** in the namespace of the release. Don't change
   the file, and keep it out of Git and of your Helm values.

   ```bash
   kubectl -n imageengine create secret generic ie-license \
     --from-file=license=./imageengine.jws --dry-run=client -o yaml |
     kubectl -n imageengine apply --server-side --field-manager=imageengine-license -f -
   ```

3. **Set the name of the Secret** in your values file, and install or upgrade
   the chart:

   ```yaml
   controller:
     licenseSecret: ie-license
   ```

4. **[Check the license](#check-the-license),** and then request an image.
   Ready pods don't prove that images are delivered: the health checks don't
   depend on the license, so `helm upgrade --wait` also succeeds without one.

For an upgrade with a seed file, mark the engines that are
[not for production](#production-engines) in it, so that the others fit the
license.

### Without a Secret

With `controller.licenseSecret: ""`, which is the default, you upload the file
in the Controller: choose **License**, select the file, and choose **Install
license**. Or send it to the REST API:

```bash
jq -Rs '{token: rtrimstr("\n")}' imageengine.jws |
  curl -fsS -X PUT http://localhost:8080/api/v1/license \
    -H 'Content-Type: application/json' -d @-
```

With two Controller replicas, connect to the one that the License page names. No
images are delivered until you have uploaded the file, so use a Secret for an
upgrade in place. Once `controller.licenseSecret` is set, or a global Controller manages
the cluster, the Controller refuses uploads (`409`), also when the Secret is
missing.

## Check the license

Open the **License** page of the
[Controller's web UI](CONTROLLER.md#reaching-the-operator-interfaces). Or ask the
REST API, whose answer doesn't contain the license itself:

```bash
curl -s http://localhost:8080/api/v1/license
```

| License page | `state` | Images |
|---|---|---|
| Active | `active` | Delivered |
| Expiring soon | `expiring_soon` | Delivered |
| In grace | `grace` | Delivered |
| Expired | `expired` | Refused |
| Invalid or missing | `invalid` | Refused. `problem` says why |

The page also shows the license ID, the dates, and what the license includes. The
Control Panel shows the license that was issued to you, not the one that is
installed. To be told in time, set up the
[alerts on the license](MONITORING.md#the-license).

## Update the license

A new license comes with a renewal, another plan, or the next year of a
Developer license. Until there is one, a download gives you the same file again,
with the same end date.

1. Check that your engines and apps fit the new license, if it allows less than
   the one before.
2. [Download the file](#install-the-license), and run the same `kubectl` command
   as for the first one. It replaces the file in the Secret.
3. Wait two minutes, and check the new dates on the **License** page. You don't
   have to restart or upgrade anything.

**If the Controller refuses the new file,** because it is damaged or your
engines don't fit it, the license before it stays in effect. The License page
says what is wrong.

**Don't delete the Secret or its key `license`.** Without them there is no
license, and delivery stops.

## When the license ends

| | What happens |
|---|---|
| Before the end | The License page says **Expiring soon**, for a paid license normally from 30 days before the end. The Controller's log repeats it every hour |
| In the grace period (paid licenses) | Images are delivered as before. The License page says **In grace**, and **Delivery stops** is the last day |
| After it | Every image request gets `403` with `Cache-Control: no-store`, also for images that are in the cache. `/robots.txt` gets `503` |

Your pods stay ready, your engines and caches stay as they are, and the
Controller keeps working. Delivery starts again when you
[update the license](#update-the-license). If images are refused and you don't
know why, see
[Every image is answered with 403](TROUBLESHOOTING.md#every-image-is-answered-with-403).

## Production engines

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

The edge sends `Imgeng-License: non-production` with every response of a
non-production engine, and the web UI shows a notice on it. Nothing is slowed
down or refused.

A license can also limit the number of different apps that are enabled at the
same time, and some features, such as custom WAF rules. The License page shows
both. An engine that uses a feature that the license doesn't include gets no
images until you turn the feature off for it.

## More than one release

- **[Frontend and backend as separate releases](TOPOLOGIES.md):** the license
  must include **Split topology**. Create the Secret with the same file in the
  namespace of each release, set `controller.licenseSecret` in both, and update
  both. Each release checks its own.
- **[Global Controller](../../imageengine-controller-global/README.md#license):**
  install and update the license only there. It must include **Global
  Controller**, and **Split topology** for split releases. Leave
  `controller.licenseSecret` empty in the clusters: they get the license from the
  global Controller. Upgrade the global Controller first, then its clusters.

Check the license on the Controller of every release before you send traffic to
it.
