# Backup, restore, rollback and uninstall

The Controller keeps the configuration of your engines in NATS, on a small
volume in your cluster. **That volume holds the only copy.** Your Helm values
don't contain your engines, and neither does the Control Panel. So export the
configuration regularly, and before every upgrade.

The commands here are for a release named `imageengine-kube` in the namespace
`imageengine`. With another release name, the names of the objects start with
`<release>-imageengine-kube`. The calls to `localhost:8080` need the
[port-forward](CONTROLLER.md#reaching-the-operator-interfaces) to the Controller.

- [What to back up](#what-to-back-up)
- [Back up](#back-up)
- [Restore](#restore)
- [Roll back an upgrade](#roll-back-an-upgrade)
- [Uninstall](#uninstall)

## What to back up

| | Where it is | Back it up with |
|---|---|---|
| Engines, their settings, origins, WAF rules and apps | NATS volume | [An export](#1-export-the-configuration) |
| Credentials of `http` and `https` origins | NATS volume, encrypted | The [encrypted bundle](#1-export-the-configuration) |
| The key that encrypts them | Secret `imageengine-kube-credential-keys` | [A copy of the Secret](#2-copy-the-credential-key) |
| [Accounts of apps](APPS.md#apps-with-an-account) and their keys | NATS volume, encrypted | No export has them, so add them again after a restore. Keep the keys yourself, for example in [a Secret](APPS.md#keys-from-a-secret) |
| Your values file, a seed file, and the Secrets that you created: `ie-kube-image-pull`, `ie-license`, `ie-kube-fetcher`, TLS | With you | Your own means, such as Git for the values and a password manager or vault for the Secrets |

These need no backup: the volumes of the object storage cache and the cache of
Varnish, which fill again from your origins, and the license file, which you can
[download again](LICENSING.md#install-the-license).

## Back up

### 1. Export the configuration

In the Controller's web UI, choose **Export and import**:

- **Download export** saves the configuration as JSON, without any credentials.
  You can keep it in Git, and use it as a
  [seed file](GETTING_STARTED.md#or-install-with-a-seed-file).
- **Download encrypted bundle** also has the credentials of your origins. It is
  encrypted with a passphrase of at least 16 characters. Without the passphrase,
  nobody can read it, and we can't either.

The same from a script, with the passphrase in a file:

```bash
curl -fsS -o export.json http://localhost:8080/api/v1/export

jq -Rs '{passphrase: rtrimstr("\n")}' passphrase.txt |
  curl -fsS -o export.bundle -X POST http://localhost:8080/api/v1/export/bundle \
    -H 'Content-Type: application/json' -d @-
```

### 2. Copy the credential key

You need it when you keep or restore the **NATS volume**. An import doesn't need it.

```bash
kubectl -n imageengine get secret imageengine-kube-credential-keys -o yaml > credential-keys.yaml
```

Who has this file and the volume can read the credentials, so keep it as safe as
them. Copy it again after you [rotate the key](CONTROLLER.md#rotating).

### Snapshots of the volume

A snapshot of the volume claim `nats-data-imageengine-kube-nats-0`, with the tool of
your storage, also keeps the accounts of apps. It's worth nothing for the
credentials without the copy of the key. It holds your license, too, so protect it. With
`nats.replicas: 3`, use the export: snapshots of three volumes aren't from the
same moment.

## Restore

### Into a new or empty installation

1. Create the [Secrets](REQUIREMENTS.md#pre-existing-secrets), and install the chart
   with your values file.
2. Import your backup. In the web UI, choose **Export and import**, select the
   file, enter the passphrase of a bundle, and choose **Show what would change**
   and then **Import**. Or from a script:

   ```bash
   # An export
   curl -fsS -X POST 'http://localhost:8080/api/v1/import?dry_run=true' \
     -H 'Content-Type: application/json' -d @export.json

   # An encrypted bundle
   curl -fsS -X POST 'http://localhost:8080/api/v1/import?dry_run=true' \
     -H 'Content-Type: application/octet-stream' \
     -H "X-Bundle-Passphrase: $(cat passphrase.txt)" --data-binary @export.bundle
   ```

   With `dry_run=true` nothing is changed. The answer shows what the import would
   do, and lists the engines whose credentials are missing under
   `credentials_missing`. Leave it out to import.
3. Enter what the backup doesn't have: the credentials of origins after an import
   without a bundle, and the accounts of apps.

**An import replaces the whole configuration.** Engines that aren't in the file
are removed. So it also takes a running installation back to an earlier state.

Instead of importing, you can give a new installation the export as its
[seed file](GETTING_STARTED.md#or-install-with-a-seed-file). That doesn't work
with a bundle.

### With the NATS volume

Use this when the volume still exists, for example after an uninstall, or when
you restored a snapshot as the claim `nats-data-imageengine-kube-nats-0`.

1. **Before the install,** make sure that the Secret
   `imageengine-kube-credential-keys` is there. If not, create it from your copy:

   ```bash
   kubectl apply -n imageengine -f credential-keys.yaml
   ```

   Without it, the install creates a new key, and the stored credentials can't be
   read any more. Then you have to enter them again.
2. Install the chart with the same release name, in the same namespace. Your
   engines are there when the Controller is ready.

## Roll back an upgrade

```bash
helm history imageengine-kube -n imageengine
helm rollback imageengine-kube <revision> -n imageengine --wait
```

A rollback brings back the chart, its images and its values. It doesn't touch:

- **Your engines.** What you changed in the Controller stays. To undo that as well,
  [import](#into-a-new-or-empty-installation) the export from before the upgrade.
- **The generated Secrets, the license and the volumes.**

**To a version before 1.13.0:** the license, the Controller and NATS don't exist there.
The components get their engines from your ImageEngine account again.

- The Secret `ie-kube-api-key` must still be there. Delete it only when you are
  sure that you won't go back.
- Changes that you made in the Controller don't apply there.
- Give the object storage cache new volumes. The earlier version can't read what
  version 5 stored, and it would find its own images from before the upgrade,
  without the purges since then:

  ```bash
  kubectl -n imageengine delete statefulset imageengine-kube-osc
  kubectl -n imageengine get pvc                       # osc-storage-imageengine-kube-osc-<N>
  kubectl -n imageengine delete pvc osc-storage-imageengine-kube-osc-0 # and the others
  helm rollback imageengine-kube <revision> -n imageengine
  ```

  The cache starts empty, so expect more requests to your origins and more work
  for the processor.

- The volume of NATS and the two generated Secrets stay. A later upgrade to
  1.13.0 or newer finds your engines there again.

To be able to go back without a gap, install the new version as a second release in
a namespace of its own, and move your traffic to it. See
[What you see during the upgrade](CONTROLLER.md#what-you-see-during-the-upgrade).

## Uninstall

[Export the configuration](#1-export-the-configuration) first, if you may need it
again. Move the DNS of your hostnames away from the edge, then:

```bash
helm uninstall imageengine-kube -n imageengine --wait
```

This leaves what you would need to come back, in case you want to reinstall:

| Left behind | |
|---|---|
| Volume claim `nats-data-imageengine-kube-nats-0` (one for each NATS node) | Your configuration |
| Volume claims `osc-storage-imageengine-kube-osc-<N>` (one for each shard) | The cache |
| Secret `imageengine-kube-credential-keys` | The key of the stored credentials |
| Secret `imageengine-kube-nats-auth` | The passwords of NATS |
| What you created: `ie-kube-image-pull`, `ie-license`, `ie-kube-fetcher`, the seed file's ConfigMap, the namespace | |

If you install the chart again with the same release name in the same namespace, it
uses all of that, and your engines are there.

**To remove everything,** delete the namespace. This also deletes the
configuration and the key, and everything else that is in this namespace:

```bash
kubectl delete namespace imageengine
```

If you share the namespace with other workloads, delete the objects by their
names instead:

```bash
kubectl -n imageengine get pvc,secret,configmap
kubectl -n imageengine delete pvc nats-data-imageengine-kube-nats-0 osc-storage-imageengine-kube-osc-0 # and the others
kubectl -n imageengine delete secret imageengine-kube-credential-keys imageengine-kube-nats-auth ie-kube-image-pull ie-license
```

**Check your cloud account for disks that are left.** Whether a disk goes away
with its claim depends on the `reclaimPolicy` of the storage class. With `Retain`, as in
`linode-block-storage-retain`, the preset for Linode, you have to delete the
volumes yourself:

```bash
kubectl get pv      # STATUS "Released": the disk still exists
```
