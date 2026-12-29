# Supply-chain security

Every ImageEngine container image this chart deploys is **cosign-signed**, ships a
**Software Bill of Materials (SBOM)** and **SLSA build provenance**, and is built behind a
vulnerability-scan gate. You can verify — cryptographically — that the images you run are
genuinely ImageEngine's and have not been tampered with, and you can inspect exactly what is
inside them.

This is separate from, and complementary to, the **chart** signature: the Helm `.tgz` is
GPG-signed (see [Verifying the chart signature](../README.md#verifying-the-chart-signature-optional)).
Charts are signed with GPG; images are signed with cosign — two independent keys.

How the installation protects the keys you give it is in [Keys of origins and apps](#5-keys-of-origins-and-apps).

## The images

All customer-facing images are published to `docker.scientiamobile.com/iekube`:

| Component | Image |
|---|---|
| Edge | `docker.scientiamobile.com/iekube/imageengine-frontend.edge` |
| Varnish | `docker.scientiamobile.com/iekube/imageengine-frontend.varnish` |
| Backend (and the app worker, a second program in the same image) | `docker.scientiamobile.com/iekube/imageengine-backend.server` |
| Origin Fetcher | `docker.scientiamobile.com/iekube/imageengine-origin-fetcher.server` |
| Processor | `docker.scientiamobile.com/iekube/imageengine-processor.server` |
| Origin Cache (OSC) | `docker.scientiamobile.com/iekube/object-storage-cache.server` |
| Controller | `docker.scientiamobile.com/iekube/imageengine-controller.server` |
| NATS | `docker.scientiamobile.com/iekube/nats` |
| NATS metrics exporter (optional) | `docker.scientiamobile.com/iekube/prometheus-nats-exporter` |

The NATS server and its metrics exporter are the official upstream images
(`nats` and `natsio/prometheus-nats-exporter`), mirrored unchanged into
`iekube` and signed with the same key, so the gate and the policies below cover
them too. Their SBOM and build provenance are upstream's; the ImageEngine
attestations described below are for the images ImageEngine builds.

The exact images deployed are pinned in the chart's `images:` map in `values.yaml`, **by
digest**: each value is `<tag>@sha256:<digest>`, so the image is pulled by its digest and the tag
is only for reading. A chart release is refused unless every image it pins is signed (see
below), so verifying the chart's GPG signature also tells you exactly which images it deploys.

### Mirroring the images

To run the images from your own registry, copy them in a way that keeps their digests and
their signatures, then point each component's `image.repository` at your registry:

```bash
cosign copy docker.scientiamobile.com/iekube/imageengine-frontend.edge:<tag> \
  registry.example.com/imageengine/imageengine-frontend.edge:<tag>
```

`cosign copy` copies the multi-arch index as it is, so the chart's pinned digests match your
copy, and it copies the signature with it, so `cosign verify` with our key still works there.
`crane copy` and `skopeo copy --all` keep the digest but not the signature: cosign stores it
under a separate tag, `sha256-<digest>`, in the same repository, so copy that tag too (or
run `scripts/verify-images.sh` against the mirror to see what is missing). Tools that rebuild
the index, such as `docker pull` and `docker push` per platform, change its digest: then set
plain tags in `images:` instead, or your own digests.

The layers of the processor image are compressed with zstd, which makes it faster to pull. Every
container runtime of a supported Kubernetes version reads them. To copy or run the image with Docker,
use Docker 23 or newer.

## 1. Verify image signatures (cosign)

Images are signed with [cosign](https://github.com/sigstore/cosign) using a dedicated
ECDSA-P256 key, distinct from the GPG chart key. The public key is published at
**<https://kube.imageengine.io/cosign.pub>**.

```bash
# One-time: fetch our image-signing public key
curl -fsSLO https://kube.imageengine.io/cosign.pub

# Verify any image, by tag or digest
cosign verify --key cosign.pub \
  docker.scientiamobile.com/iekube/imageengine-backend.server:<tag>
```

`cosign verify` exits non-zero if the signature is missing or does not match the key. The
signature covers the multi-arch image index **and** every per-platform manifest.

**You need cosign 3.x.** The signatures are stored in the cosign 3 bundle format (an OCI
referrer under the tag `sha256-<digest>`), which cosign 2.x does not look for: it reports
`no signatures found` for an image that is signed. `cosign version` shows what you have.

For reference, the public key (`cosign.pub`):

```
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEsDbPIydo2RfXKklXnKcGUzQULgyz
T4iyWSnENnDxoyk2QjP/Li8FGrQ3eNq8HewHce8NO0YY80rJEoPPLz/V4g==
-----END PUBLIC KEY-----
```

## 2. Inspect the SBOM and provenance

Each image carries an SPDX SBOM and SLSA build provenance, attached in the registry as
attestations. No key is needed to read them:

```bash
REF=docker.scientiamobile.com/iekube/imageengine-backend.server:<tag>

# SBOM (SPDX JSON) — the full package inventory, per platform
docker buildx imagetools inspect "$REF" --format '{{ json .SBOM }}'

# SLSA provenance — how/where/when the image was built
docker buildx imagetools inspect "$REF" --format '{{ json .Provenance }}'
```

Feed the SBOM into your own tooling (Trivy, Grype, Syft) for inventory or policy checks.

### The processor's image libraries

Most of what the processor runs (libvips, FFmpeg, libheif, libjxl, OpenCV and the codecs
they use) is compiled from source, not installed as OS packages, so tools that inventory
packages cannot find it on their own. From processor 3.31.0 the image also carries a
[CycloneDX](https://cyclonedx.org/) SBOM of those libraries, with each one's version, CPE
and upstream source, at `/usr/local/share/imageengine-processor/sbom.cdx.json`. The SPDX
SBOM above lists them as well, as packages whose source is that file.

```bash
REF=docker.scientiamobile.com/iekube/imageengine-processor.server:<tag>

# Each library, its version and what the processor uses it for
docker run --rm --entrypoint cat "$REF" /usr/local/share/imageengine-processor/sbom.cdx.json \
  > processor-libs.cdx.json
jq -r '.components[] | [.name, .version, ((.properties // [])
  | map(select(.name == "sm:purpose").value) | first // "")] | @tsv' processor-libs.cdx.json

# Match them against known vulnerabilities (by CPE)
grype sbom:processor-libs.cdx.json
```

Libraries that are vendored inside another project (for example libjxl's copy of highway)
show the upstream commit as their version.

### The model of ImageEngine Detail AI

The processor image also has the model that
[ImageEngine Detail AI](SIZING.md#imageengine-detail-ai) uses, in `/app/models/picture`,
with its license (Apache License 2.0), a `NOTICE` and the checksums of its files. The image
signature covers it, the SPDX SBOM lists it, and the processor downloads nothing at runtime.
Annotations of the image name the model and its digest, which is that of `SHA256SUMS`:

```bash
REF=docker.scientiamobile.com/iekube/imageengine-processor.server:<tag>

# Name, digest and date (io.imageengine.model.*)
docker buildx imagetools inspect "$REF" --format '{{ json .Manifest.Annotations }}'

# The NOTICE, and the check of the files. Files for the other CPU architecture aren't there
docker run --rm --entrypoint sh "$REF" -c 'cd /app/models/picture && cat NOTICE &&
  sha256sum -c --ignore-missing SHA256SUMS && sha256sum SHA256SUMS'
```

## 3. Vulnerability scanning

Every image is built through a [Trivy](https://trivy.dev/) gate that **fails the build on any
fixable CRITICAL or HIGH** OS/library vulnerability; unfixable findings are tracked and
time-boxed. Nothing is required of you — it is part of how the images are produced — but you
are welcome to scan them yourself:

```bash
trivy image docker.scientiamobile.com/iekube/imageengine-backend.server:<tag>
```

Trivy does not match the processor's source-built libraries, so the processor image passes a
second gate with the same policy: its library SBOM (above) is matched against NVD with
[Grype](https://github.com/anchore/grype) and against [OSV](https://osv.dev/), and any
fixable CRITICAL or HIGH finding fails it.

## 4. (Optional) Enforce signatures in your cluster

If you run a policy engine you can require that only signed ImageEngine images are admitted.
Both examples below key on the same `cosign.pub`. **Start in audit/warn mode** and switch to
enforce once you have confirmed every running image verifies.

### Kyverno

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: verify-imageengine-images
spec:
  validationFailureAction: Audit    # flip to Enforce once green
  background: false
  rules:
    - name: verify-iekube-signatures
      match:
        any:
          - resources:
              kinds: [Pod]
      verifyImages:
        - imageReferences:
            - "docker.scientiamobile.com/iekube/*"
          attestors:
            - count: 1
              entries:
                - keys:
                    publicKeys: |-
                      -----BEGIN PUBLIC KEY-----
                      MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEsDbPIydo2RfXKklXnKcGUzQULgyz
                      T4iyWSnENnDxoyk2QjP/Li8FGrQ3eNq8HewHce8NO0YY80rJEoPPLz/V4g==
                      -----END PUBLIC KEY-----
```

### Sigstore policy-controller

```yaml
apiVersion: policy.sigstore.dev/v1beta1
kind: ClusterImagePolicy
metadata:
  name: imageengine-signed
spec:
  images:
    - glob: "docker.scientiamobile.com/iekube/**"
  authorities:
    - key:
        data: |
          -----BEGIN PUBLIC KEY-----
          MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEsDbPIydo2RfXKklXnKcGUzQULgyz
          T4iyWSnENnDxoyk2QjP/Li8FGrQ3eNq8HewHce8NO0YY80rJEoPPLz/V4g==
          -----END PUBLIC KEY-----
```

Scope the policy to `iekube/*` (exactly what we sign); do not broaden it to images we do not
publish, or admission will block them.

---

If you hit a signature or SBOM problem, or suspect an image is not what it claims to be, open
an issue on this repository.

## 5. Keys of origins and apps

Two kinds of keys may be stored in an installation: what an origin asks for, and the API
keys of [apps with an account](APPS.md#apps-with-an-account).

- **Stored encrypted.** The Controller encrypts them with AES-256-GCM before it writes them
  to NATS. Only the Controller, the backend and the app worker have the key
  (`<fullname>-credential-keys`), and the NATS permissions keep the edge and the object
  storage cache from reading even the encrypted values.
- **Never shown again.** No page, API answer, export, log, trace or metric has a key. An
  empty field to replace it is all that the web UI offers.
- **An app gets a key for a ticket.** The ticket names one app, one engine and the account. It
  is valid for as long as the work it belongs to may take: at least a minute, with the default
  time limits at most about 16 minutes, or 30 for an out-of-band step. An account that you
  delete or block gives no key any more, whatever ticket an app still has. An app asks for
  the key of every call and is meant to keep none.
- **An app that moves has to be approved again.** An approval is for the account and for the
  app's address. When a registration gets another host or port, no call for an image, a status
  or an action takes the key there before each engine has a new approval. The one exception is
  a test, which a person starts in the Controller: it may run before the approval.

What this does not protect from:

- **An app that you give a key can keep it or pass it on.** Give a key only to an app that
  you trust, and use a key with as few permissions as its service allows.
- **An app that may fetch a key may also upload.** The keys are on the same port as the
  [uploads](APPS.md#uploads) (9190), which have no authentication. So such an app can send
  images for any engine, and run the apps of other engines on their accounts. It doesn't get
  their keys. Allow the port only to apps that need a key and that you trust with this.
- **Traffic inside the cluster is not encrypted by the chart.** A pod that can read the
  traffic between ImageEngine and an app can use a ticket until it expires. Use
  NetworkPolicies ([APPS.md](APPS.md#network-policies)) and, where your policy requires
  encryption inside the cluster, your service mesh.
- **Whoever may use the Controller can send a key to an address of their choice:** they can
  change the address of an app, and then start a test or approve the new address. So give access to the
  Controller only to people who may have the keys: control it with Kubernetes RBAC on
  `pods/portforward` and `pods/exec`. An agent that uses the MCP endpoint can change an
  address, too, but it can't start a test or approve. Look at the address before you do either.

## 6. What each component may do in NATS

Each component has a NATS user and a password of its own. Its pod gets that password
and no other, and NATS allows it only what it needs
([CONTROLLER.md](CONTROLLER.md#nats) has the list).

**The processor, the origin fetcher and Varnish only send their status**, which the
Controller's web UI shows. They get no configuration and no purges from NATS, so their
roles allow nothing beyond that:

| Each of these roles may | It may not |
|---|---|
| Send the status of its own component (`ie.status.<role>.*`) | Read anything: no configuration, no credentials, no purges, no messages of others |
| | Purge, change the configuration or start work for apps |
| | Send the status of another component |
| | Use JetStream, so it stores nothing on the NATS volume |

**That is enough, because a status is only shown.** No image request and no purge depends
on what these three send, and they start and work without NATS. The Controller takes the
component from the address of a message, which NATS checks, and not from its content.

Passwords and messages cross the cluster's network unencrypted, like the other traffic
between the components. Where your policy requires encryption inside the cluster, use
your service mesh.
