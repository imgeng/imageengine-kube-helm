# Air-gapped install

ImageEngine Kube runs in a cluster without any internet access. You bring the
chart, the images and the license into your network once, and again for each new
version. Nothing in the cluster connects to ImageEngine: you configure your engines
in the [Controller](CONTROLLER.md), the license is checked inside the cluster, and
the model of ImageEngine Detail AI is in the processor's image.

## What you need

- **A machine with internet access,** with `helm`, [`crane`](https://github.com/google/go-containerregistry/blob/main/cmd/crane/README.md)
  and [`cosign`](https://github.com/sigstore/cosign) 3. The download takes about 1 GB of disk.
- **A machine inside your network,** with `kubectl`, `helm`, `crane`, and `cosign` if you
  want to check the signatures there, too. It can be the same machine, if it can reach both sides.
- **A container registry** that your cluster can pull from, with a certificate that
  your nodes trust.
- A cluster as in [REQUIREMENTS.md](REQUIREMENTS.md). Its only egress is to your registry
  and to your origins.

## 1. Download

On the machine with internet access. Use a new folder for each version.

**The chart,** which also contains these docs and the examples:

```bash
mkdir imageengine && cd imageengine
helm repo add imageengine https://kube.imageengine.io
helm repo update
helm pull imageengine/imageengine-kube
```

To check its signature, see
[Verifying the chart signature](../README.md#verifying-the-chart-signature-optional).

**The list of images.** The chart names each image with its digest, so the list is
exactly what this version runs:

```bash
helm template imageengine-kube ./imageengine-kube-*.tgz --kube-version 1.35 \
  --set nats.metrics.exporter.enabled=true |
  grep -oE 'docker\.scientiamobile\.com/[^" ]+' | sort -u > images.txt
cat images.txt      # 9 images
```

**The images and their signatures.** The user is your email address, and the
password is your ImageEngine API key:

```bash
crane auth login docker.scientiamobile.com -u <your-email> -p <your-api-key>

mkdir images
while read -r image; do
  repository=${image%:*@*}; name=${repository##*/}; digest=${image#*@sha256:}
  crane pull --format=oci "$image" "images/$name" &&
    crane pull --format=oci "$repository:sha256-$digest" "images/$name.sig" ||
    echo "FAILED: $name"
done < images.txt
```

This gets each image for arm64 and x86-64, with the digest that the chart expects. Don't
use `docker pull` and `docker push` for it: they change the digest, and the cluster then
doesn't find the image. `cosign copy` keeps the digest, but the copy has no signature that can be verified.

**The key for the signatures:**

```bash
curl -fsSLO https://kube.imageengine.io/cosign.pub
```

**The license:** download `imageengine.jws` from the
[Control Panel](https://control.imageengine.io/), under **License details**. See
[The license](LICENSING.md#install-the-license).

Take the whole folder into your network.

## 2. Copy the images to your registry

Set your registry, with the path that the images should get:

```bash
cd imageengine
REGISTRY=registry.example.com/imageengine
crane auth login registry.example.com -u <your-user> -p <your-password>

while read -r image; do
  name_and_tag=${image##*/}; name_and_tag=${name_and_tag%@*}
  name=${name_and_tag%:*}; digest=${image#*@sha256:}
  crane push "images/$name" "$REGISTRY/$name_and_tag" &&
    crane push "images/$name.sig" "$REGISTRY/$name:sha256-$digest" ||
    echo "FAILED: $name"
done < images.txt
```

**Check the signatures** of your copies. This works without internet access:

```bash
while read -r image; do
  name_and_tag=${image##*/}; name=${name_and_tag%:*@*}
  cosign verify --key cosign.pub --insecure-ignore-tlog "$REGISTRY/$name@${image#*@}" > /dev/null ||
    echo "NOT VERIFIED: $name"
done < images.txt
```

It prints a warning for each image, and `NOT VERIFIED` if something is wrong.
`--insecure-ignore-tlog` skips the lookup in a public log on the internet. The signature
is still checked against our key.

If you use [apps](APPS.md), bring their images into your registry, too.

## 3. Point the chart at your registry

The chart has an example, `images.yaml`, with the repository of every image. Take it from the
chart and put your registry into it:

```bash
tar -xzf imageengine-kube-*.tgz imageengine-kube/examples/images.yaml
sed "s|registry.example.com/imageengine|$REGISTRY|" \
  imageengine-kube/examples/images.yaml > images.yaml
```

Check that no image comes from somewhere else. This prints nothing:

```bash
helm template imageengine-kube ./imageengine-kube-*.tgz --kube-version 1.35 \
  --set nats.metrics.exporter.enabled=true -f images.yaml | grep 'image:' | grep -v "$REGISTRY"
```

`images.yaml` has no versions in it, so you can use it for later versions of the chart.

## 4. Create the Secrets

```bash
kubectl create namespace imageengine

# Your registry, not ours
kubectl create secret docker-registry ie-kube-image-pull -n imageengine \
  --docker-server=registry.example.com \
  --docker-username=<your-user> \
  --docker-password=<your-password>

# The license
kubectl -n imageengine create secret generic ie-license \
  --from-file=license=./imageengine.jws --dry-run=client -o yaml |
  kubectl -n imageengine apply --server-side --field-manager=imageengine-license -f -
```

If your nodes can pull without a password, leave out the first Secret and set
`secrets.imagePullSecretName: ""` in your values.

## 5. Write your values

`imageengine-values.yaml`:

```yaml
provider: custom

controller:
  licenseSecret: ie-license
  # seed:                            # optional, see below
  #   configMap: ie-controller-seed

# The storage class of your cluster, for both volumes
objectStorageCache:
  persistence:
    storageClass: <your-storage-class>
nats:
  persistence:
    storageClass: <your-storage-class>

# The addresses of your origins. Without this, origins with a private address are refused
fetcher:
  env:
    IE_ORIGINFETCHER_ALLOWED_PRIVATE_NETWORKS: "10.20.0.15/32"
```

- **Origins:** see [A private origin](CUSTOMIZATIONS.md#a-private-origin).
- **The address of the edge:** the default is a Service of the type `LoadBalancer`. See
  [A private site](CUSTOMIZATIONS.md#a-private-site), and for clusters without a cloud
  provider [providers/CUSTOM.md](providers/CUSTOM.md).
- **Your engines:** add them in the Controller after the install. Or install with your engines
  already in place, with a
  [seed file](GETTING_STARTED.md#or-install-with-a-seed-file).

## 6. Install

```bash
helm install imageengine-kube ./imageengine-kube-*.tgz -n imageengine \
  -f images.yaml -f imageengine-values.yaml

kubectl get pods -n imageengine -w
```

Then go on with [step 6 of Getting started](GETTING_STARTED.md#step-6--add-your-first-engine):
add an engine, and request an image.

A pod in `ImagePullBackOff` can't get its image: `kubectl describe pod` says which address it
tried and why. Look for a wrong repository in `images.yaml`, a wrong
password, or a certificate that the node doesn't trust.

## Later

**A new license.** Download it, bring the file into your network, and
[update the Secret](LICENSING.md#update-the-license). You don't need an upgrade or a restart
for it. Plan the transfer before the license ends: the **License** page of the Controller shows
the dates.

**A new version.** Repeat steps 1 and 2 in a new folder, [back up](BACKUP.md#back-up), and
upgrade with the same files:

```bash
helm upgrade imageengine-kube ./imageengine-kube-*.tgz -n imageengine \
  -f images.yaml -f imageengine-values.yaml
```

Keep the images of the version before in your registry, so that you can
[roll back](BACKUP.md#roll-back-an-upgrade).
