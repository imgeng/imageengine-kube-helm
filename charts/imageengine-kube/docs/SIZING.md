# Sizing

Three rough deployment tiers and starting-point footprints. **These are starting points to benchmark from, not throughput contracts or platform ceilings.** Chart defaults are a compact evaluation footprint; high-traffic deployments intentionally override them. This guide is synchronized with the chart 1.13.0 `values.yaml`; verify the defaults for the version you install. Real throughput depends heavily on:

- Image sizes and formats coming from your origins.
- The mix of transformations being requested.
- Cache hit rates at the Varnish and OSC layers.
- Origin RTT and origin throughput.
- Whether you're serving small thumbnails or large images.

Re-measure after deploying.

## The components

Before picking a tier, it helps to know what each piece of the pipeline does and what it's sensitive to. That's what should drive how you allocate resources.

The chart deploys six components on the request path, in roughly this order (the Controller, NATS and the app worker sit beside it):

```
LoadBalancer -> edge -> varnish -> backend -> fetcher  -> origin
                                           -> processor
                                           -> osc
```

Each component emits its own structured JSON logs to stdout/stderr (ADR 0009) — collect them
with your cluster's own node agent (Fluent Bit, Vector, Grafana Alloy, Datadog, or an
OpenTelemetry Collector); the chart no longer bundles a syslog aggregator.

Each section below covers what the component does, how it behaves under load, and the defaults it ships with.

**Chart-wide note on CPU limits:** every component in this chart sets CPU **requests** but not CPU **limits**, by design. For the Go-based components (edge, backend, fetcher, processor, OSC) this avoids the Go GOMAXPROCS / CFS-throttling pitfall — the Go runtime reads the cgroup CFS quota and caps `GOMAXPROCS` to it, artificially limiting concurrency regardless of node capacity. Varnish (C-based) skips CPU limits for the simpler reason that bursty workloads are better served by scheduler fair-share than by hard kernel throttling. **Don't add a CPU limit to any component** unless you have a specific reason and have thought through both effects. See the "Component Resources" comment block at the top of the components section in [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml).

### Edge

**What it does:** Go entry proxy with WURFL device detection, request policy, admission control and **deterministic routing to Varnish shards**. Edges also maintain an in-memory natural-width cache. With opt-in Edge Warm Start, replicas share newly learned width metadata and a replacement can bootstrap from a peer; **this synchronizes metadata, not image bytes**.

**How it scales:** Edge replicas can scale independently of the number of Varnish shards. There is **no 1:1 edge/Varnish requirement**: the chart's default is one edge and three HRW-sharded Varnish pods. Size edges for request volume, connections, device lookup, memory and availability. Edge HPA is **not shipped**; set `edge.replicaCount` deliberately.

**Defaults:** 1 replica; 768 MiB memory / 250m CPU requests, 1 GiB memory limit, a 1,000,000-entry natural-width store. Warm Start is **off** by default and is useful across rollouts/evictions with two or more edges. No CPU limit (chart-wide policy).

#### Edge WAF CPU

The edge WAF ([CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-control-the-edge-waf)) checks every request before the edge does anything else, cache hits included, so its cost scales with total request rate.

- **Built-in rules (always on):** about 2 µs of CPU per request on a current x86 core, and usually under 10 µs at p99. The edge holds them to a 20 µs per-request budget and counts any evaluation over it in `imageengine_edge_waf_eval_over_budget_total`. This is negligible for sizing: 1,000 req/s costs about 0.2% of one core.
- **OWASP Core Rule Set pack (optional, per engine):** far more expensive. Expect roughly 0.35–0.5 ms of CPU per request on a current core and 1–1.5 ms on older or virtualized server cores, plus 150–200 KB of short-lived allocations per request. Budget about 0.5 core per 1,000 req/s for an engine that enables it on current hardware, and up to about 1.5 vCPU on older hardware. Only that engine's requests pay this. Requests the built-in rules block skip it.
- **Pack ceiling:** the pack inspects at most the first 4 KiB of the URI, 8 KiB of headers and 64 query arguments, so one crafted request costs at most about 10 ms. At most half the edge's cores run the pack at once (`EDGE_WAF_CRS_MAX_CONCURRENCY`, default `GOMAXPROCS/2`); when that many are busy, further requests skip the pack and still get the built-in rules (counted in `imageengine_edge_waf_crs_skipped_total`). Size edges so normal pack traffic stays under that ceiling.
- **Memory:** the first engine that enables the pack adds about 20 MiB to each edge pod. Under heavy pack traffic the allocation rate raises garbage-collection work, so leave headroom between edge memory use and its limit, and scale edges on measured CPU.
- **Watch:** `imageengine_edge_waf_eval_duration_seconds` (built-in rules) and `imageengine_edge_waf_crs_eval_duration_seconds` (the pack).

#### Edge memory and the natural-width store

Each edge pod keeps an in-memory LRU of the natural (original) width of every origin image it has seen, so it can stop asking for a resize wider than the original. Its capacity is `edge.env.EDGE_WIDTH_CACHE_SIZE`, in entries; one entry is one distinct origin image. The store only grows: it fills with each new image the pod sees and stays full once it reaches capacity, evicting the least recently used. A pod that runs for days on a large image catalogue therefore ends up at capacity, and its memory limit has to cover a full store. A container restart empties the store; it is a cache, so nothing is lost but the pod's knowledge of widths, which it relearns from traffic. With Edge Warm Start (`edge.warmStart.enabled`, [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-turn-on-edge-warm-start)) a new or restarted edge copies its peers' store instead, so it reaches their size within seconds of starting: size the store for a full one from day one. Sync adds about 24 MB per edge for its log of recent widths.

Plan edge memory as:

```
edge memory ≈ 340 MiB + 2 × (60 MiB + EDGE_WIDTH_CACHE_SIZE × 106 bytes)
```

- **340 MiB outside the Go heap:** the WURFL device-detection engine and its user-agent cache (about 265 MiB of C heap), the binary and libraries (about 31 MiB) and the Go runtime. Busier pods use somewhat more for connections and buffers.
- **106 bytes per entry, plus about 60 MiB:** the store's live data (key, value, LRU list node and hash-map slot, measured on a full 2.5M-entry store), and the edge's other live Go data, including Edge Warm Start's log of recent widths.
- **× 2:** Go's garbage collector needs room for about twice the live heap. With less, it doesn't fail: it collects almost continuously, and a busy edge can spend several CPU cores on it while its memory looks fine.
- **The edge's garbage collector follows its memory limit.** The edge sets its Go memory limit to 90% of the container's limit, less the memory it measures outside Go, and recomputes it every minute, so it also follows an in-place resize. Near that limit the collector runs more often instead of letting the heap grow, which keeps a busy edge out of `OOMKilled`. It doesn't cap memory: a store too big for the limit still runs out, after a stretch of high GC CPU. An explicit `GOMEMLIMIT` in `edge.env` overrides it. From edge 4.13.0 the edge also turns transparent huge pages off for its own process (`EDGE_TRANSPARENT_HUGEPAGES=off`, the default), so memory the collector releases really leaves the container; `system` keeps the node's setting.
- Keep the result within **90% of `limits.memory`**. The chart checks this: `helm install` and `helm upgrade` fail with the limit to set (or the largest store that fits) when `edge.resources.limits.memory` is below `(340 MiB + 2 × (60 MiB + EDGE_WIDTH_CACHE_SIZE × 106 bytes)) / 0.9`. An unset `EDGE_WIDTH_CACHE_SIZE` counts as the edge's own default, 5,000,000. The check is skipped when the limit isn't in `edge.resources` (for example, set by a LimitRange), when the size comes from a Secret or ConfigMap, and when the natural-width cache is off (`edge.naturalWidthCache.enabled: false`, [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-turn-off-the-natural-width-cache)): the edge then keeps no store.
- **Set the memory request near the full-store total**, so the scheduler places the edge where that memory is free.

| `EDGE_WIDTH_CACHE_SIZE` | Store (live) | Edge total, full (approx.) | Memory request / limit |
| ----------------------- | ------------ | -------------------------- | ---------------------- |
| 500,000                 | ~50 MiB      | ~560 MiB                   | 640 MiB / 768 MiB      |
| **1,000,000 (default)** | ~100 MiB     | ~660 MiB                   | **768 MiB / 1 GiB**    |
| 2,500,000               | ~255 MiB     | ~965 MiB                   | 1 GiB / 1.5 GiB        |
| 5,000,000               | ~505 MiB     | ~1.45 GiB                  | 1.5 GiB / 2 GiB        |
| 10,000,000              | ~1 GiB       | ~2.4 GiB                   | 2.5 GiB / 3 GiB        |

**How big a store?** One entry is one distinct origin image the edge has seen. An edge that doesn't know an image's width asks for an uncapped variant, a different cache key that misses Varnish and the processed-image cache, so every store miss is an expensive request. If your edges serve a few hundred thousand distinct images, the default holds them all. With millions, a bigger store keeps paying off: on edges whose traffic has a long tail of rarely requested images, raising the store from 1M to 2.5M entries nearly halved its miss rate (44% to 24%), while on edges dominated by popular images it saved only a few points (10% to 7%). Compare `imageengine_edge_kvcache_entries` with `imageengine_edge_kvcache_capacity`: an edge that stays below capacity doesn't need more.

Change the size and the limit together:

```yaml
edge:
  env:
    EDGE_WIDTH_CACHE_SIZE: "2500000"
  resources:
    requests:
      memory: "1Gi"
    limits:
      memory: "1536Mi"
```

**Is the store big enough?** The edge exports `imageengine_edge_kvcache_entries` and `imageengine_edge_kvcache_capacity` (fill level) and `imageengine_edge_kvcache_evictions_total`. A store that never reaches capacity is big enough, and lowering the size changes nothing but the worst case. Steady evictions with a falling `imageengine_edge_kvcache_lookups_total{result="hit"}` share mean the catalogue outgrows the store; raise both values per the table. Watch `container_memory_working_set_bytes` for the edge container against its limit as the store fills, and the edge's garbage collection: `go_gc_gomemlimit_bytes` close to `go_memstats_heap_alloc_bytes` means the limit is too small for the store (see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#edge-cpu-high-while-its-memory-looks-fine)).

**Access logs at scale:** the edge writes a structured JSON access log — one line per request — and `EDGE_ACCESS_LOG_TARGET` defaults to `stdout`. At high request volume this is a real cost (stdout I/O, CPU, and downstream log storage) for no benefit if nothing is ingesting it. **For high-traffic load tests and production, set `edge.env.EDGE_ACCESS_LOG_TARGET: none`** unless you are actively collecting these logs (`stdout`, `stderr`, or a `tcp://…` collector). See [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md) for the full breakdown.

### Varnish

**What it does:** A horizontally sharded hot-object HTTP cache. The edge discovers the Varnish StatefulSet shards and uses **rendezvous (HRW) hashing on image identity** to route an image's variants to a preferred shard. Unlike round-robin replica caching, the normal path does not replicate the whole working set on every pod. A failed shard can cause misses on its failover target; there is no replicated copy of that shard's cache.

**How it scales:** Plan *aggregate cache capacity, hot-set memory, disk I/O and per-shard concurrency*. Add shards for capacity, throughput or a smaller per-shard blast radius, not merely to track edge replicas. Changes to shard count remap a fraction of keys and temporarily increase misses. Do **not** attach an HPA: cold shards appear exactly when traffic is high and deleting warm shards destroys their local cache. A restarted shard's volatile cache is cold, but most refill traffic should be served by the persistent OSC tier.

**Storage:** With `VARNISH_STORAGE: tiered`, small objects use a malloc tier and larger objects use file-backed tiers. The `VARNISH_STORAGE_1: malloc,70%` setting operates on RAM left after the Varnish reserve, not a promise of 70% of total container memory. Every cached object also consumes heap metadata. Larger memory allocations are particularly valuable for a hot working set.

**Defaults since 1.13.0:** **3 shards**; each requests 1 GiB memory, 500m CPU, and 30 GiB ephemeral storage, with a 4 GiB memory limit and 500 GiB ephemeral-storage limit. The file tiers have fixed sizes, 20 GiB and 4 GiB. For production, raise them and the ephemeral-storage request together. `varnish.pdb.enabled: true` and `maxUnavailable: 1`. These are small, evaluation-oriented shards; tune memory/disk for production.

**Cache warm-up:** The commonly cited 30–50% hit ratio in the first hour and 80–90% within 24–48 hours are **workload-dependent rules of thumb, not a benchmark**. Avoid promising a universal warm-up curve. Varnish miss traffic often refills from persistent OSC instead of origin or processor.

**What to watch:** Each Varnish shard exposes Prometheus metrics on port 9464:
- **Hits:** `imageengine_varnish_main_cache_hit_total` versus `imageengine_varnish_main_cache_miss_total`.
- **Evictions:** `imageengine_varnish_main_n_lru_nuked_total` and `imageengine_varnish_storage_c_fail_total{tier="tier2"}`.
- **Worker saturation:** `imageengine_varnish_main_threads_limited_total`, `imageengine_varnish_main_sess_dropped_total`, `imageengine_varnish_main_thread_queue_len`.
- **Memory:** `imageengine_varnish_cgroup_memory_anon_bytes` and file cache versus the container/node budget.

See [MONITORING.md](MONITORING.md) for how to scrape these and the rest of the metrics.

See [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-scale-a-component) and `varnish.replicaCount` in `values.yaml` for the live sharding model.

### Backend

**What it does:** Request orchestrator. For each request the edge can't satisfy from Varnish, the backend decides what's needed: serve a processed variant from OSC, transform an existing origin image via the processor, fetch a fresh origin image via the fetcher, etc. It then dispatches to those components and **buffers the in-flight image bytes in memory** as they move between layers.

**How it scales:** **RAM-heavy** because it holds full image bodies in memory while orchestrating. Under-provisioning backend memory shows up as OOM-kills exactly when traffic spikes — the worst possible time. The default limit of 2 GiB suits an evaluation; raise it for production traffic and large originals, and trim it only if you've measured.

The backend supports HPA on CPU, but in practice memory pressure shows up before CPU pressure on this component.

**Defaults:** 2 replicas; **500 MiB memory / 250m CPU** requests, **2 GiB memory limit** per pod. CPU HPA is available but off by default (maxReplicas 4 until overridden). Increase backend memory for large concurrent images rather than assuming the compact chart setting is a high-traffic recommendation.

### Fetcher

**What it does:** Pulls original images from origin servers — generic HTTP origins, S3, Wasabi, etc. — and streams them onward to the processor and the OSC. Only runs on cache-miss paths.

**How it scales:** **CPU- and bandwidth-bound during miss storms.** Scaling pattern is similar to the processor — give it generous CPU requests and turn on the HPA at non-PoC traffic levels. At high traffic, network bandwidth to your origins becomes a real constraint. Tunables of note: `IE_ORIGINFETCHER_FETCHER_THREADS_FOR_DOMAIN`, `IE_ORIGINFETCHER_MAX_QUEUE_PER_ORIGIN`, `IE_ORIGINFETCHER_FETCHER_CLIENT_DIAL_TIMEOUT`.

**Defaults:** 2 replicas; **500 MiB memory / 250m CPU** requests, **2 GiB memory limit** per pod. CPU HPA is available but off by default (`maxReplicas: 4` unless overridden).

### Processor

**What it does:** Image transformation, optimization and re-encoding. Resize, crop, format conversion (JPEG, WebP, AVIF, JP2, etc.), quality adjustment. Only runs on cache-miss paths — once a variant is processed and stored in OSC, repeat requests don't touch the processor.

**How it scales:** **CPU-bound during misses, and usually the first thing that saturates** when something is wrong (cold cache, big origin push, sudden new device class hitting the edge). Cache hits cost essentially nothing, but a wave of misses pegs processor CPU before any other component shows pressure. Give it generous CPU requests, and at any non-PoC traffic level turn on the HPA with a high `maxReplicas` so it can scale into a miss storm.

Useful tunables when CPU is plentiful but throughput is low: `IE_PROCESSOR_PROCESSINGTHREADS_PER_CORE` (default 1.2 — push toward 1.5 if you have headroom), and `IE_PROCESSOR_VIPS_DISC_THRESHOLD` (default 10 GiB; lower it to push large images through libvips' on-disk path instead of memory).

**Defaults:** 2 replicas; **2400 MiB memory / 800m CPU** requests, **6 GiB memory limit** per pod. CPU HPA is available but off by default (`maxReplicas: 16` unless overridden).

**New originals cost more than known ones.** The first time an original is delivered wider than 600 pixels, ImageEngine Detail AI analyzes it (next section). So the processor needs the most CPU when the caches are empty: after an installation, after a purge of everything, or when new shards start. The processor's HPA (off by default) covers that: let it scale up for these hours, and down again afterwards.

### ImageEngine Detail AI

ImageEngine Detail AI mimics human vision: it finds the details that people would notice losing, such as text and fine texture, and gives each image the quality it needs to keep them.

People notice lost detail very differently from machines. A photo of a forest can lose a lot of detail in its leaves, and hardly anyone notices. Put a sign in the same forest, and everybody sees when its text gets blurry. Skin, cloth and wood are like the sign: they soon look like plastic. A machine that only counts differences rates all of these alike.

**What it does:** `ImageEngineNetCompV4-Nano-TextV2-Nano`, a neural network with only 1.9 million parameters, analyzes the resized image in the processor: how easily compression would remove its fine texture (skin, cloth, wood, sand), and where it has text that compression would damage. The processor then gives a sensitive image more quality and a calm one less. Its results for text, and the lower quality for calm images, apply to AVIF only.

Detail AI creates no images and changes none: its answer is a few numbers, and the processor decides with them. It is part of the processor, not an [app](APPS.md), and needs no setup.

| | |
|---|---|
| Model | `ImageEngineNetCompV4-Nano-TextV2-Nano`. The exact version is in the labels `io.imageengine.model.name`, `.digest` and `.created` of the processor image, and in the processor's log at the start |
| Kind | Convolutional neural network with 1.9 million parameters |
| Input | Up to six parts of 512x512 pixels of the resized image |
| Output | A rank for fine texture, and the height, contrast and place of text |
| Analyzes | Still images delivered wider than 600 pixels in a format with a quality setting, such as AVIF, WebP, JPEG and JPEG XL. Once for each original and range of widths, three times at most |
| Runs on | The CPU, inside the processor's container, on amd64 and arm64. It needs no GPU |
| Size | 8 MB (amd64) or 4 MB (arm64), part of the processor image |
| License | Apache License 2.0. Its text and a `NOTICE` are beside the model in the image ([SECURITY.md](SECURITY.md#the-model-of-imageengine-detail-ai)) |
| Your images | Stay in your cluster. Detail AI makes no connection to the outside, works without internet access, and doesn't learn from the images that it analyzes there |

**When it runs:** The first image of an original waits for the results, for half a second at most (one second on arm64). When there is no time for them, the image gets the default quality, and the next new image of this original tries again. The results are stored with the original in the object storage cache, and later images of about the same width use them at no cost. A much larger or smaller one is analyzed again. The results stay for seven days after their last use, also when the original has left the cache, and a purge removes them (`OSC_APP_METADATA_RETENTION`, see [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-tune-the-osc-cache-cleaner)).

An image that is cropped, rotated or gets a border uses the results of its original. When there are none, it is analyzed itself, and that result isn't kept. When an app has changed the original, its images get the default quality.

**What it costs:** For each analysis about a tenth of a second of CPU time on a current amd64 server core, and up to 0.3 seconds on arm64. How many parts of images it analyzes side by side follows the CPUs and the memory limit of the container. For these the processor sets memory aside: 64 MiB, and 45 MiB for each part, at most an eighth of the limit. The chart sets no CPU limit, so the CPUs are those of the node:

| CPUs of the container | Parts side by side | Memory limit that this needs | With the default limit of 6 GiB |
|---|---|---|---|
| 4 | 4 | 2 GiB | 4 |
| 8 | 8 | 3.4 GiB | 8 |
| 16 | 8 | 3.4 GiB | 8 |
| 32 | 16 | 6.2 GiB | 15 |
| 64 | 32 | 12 GiB | 15 |

**How to tune it:**

- **Few CPUs, or many pods on a large node:** nothing to do. Detail AI takes the CPUs that image processing leaves free, and an analysis that can't be done in time isn't begun.
- **Large pods (32 CPUs and more):** raise the memory limit as in the table, so that more new originals can be analyzed side by side.
- **Many images with the default quality:** watch `imageengine_processor_detail_ai_images_total` ([MONITORING.md](MONITORING.md)). A high share of `late` and `busy` over hours, not only while the caches fill, means that the processor needs more CPU or replicas.
- **Turn it off** with `processor.env.IE_PROCESSOR_DETAIL_AI: "off"`. Every image then gets the default quality for its width, and the processor needs less CPU for new originals.
- **Run it in pods of its own:** set `IE_PROCESSOR_DETAIL_AI` to the URL of another processor in your cluster that has it as `local`. That makes sense only when the processor's own nodes are short of CPU.
- **Another model:** mount a folder with its files and name it in `IE_PROCESSOR_DETAIL_AI_MODEL_DIR`. When its version is newer, each known original is analyzed once more. An upgrade to a processor with a newer model does the same.

### App worker

**What it does:** Runs apps' work on stored origin images ([APPS.md](APPS.md)): it reads the image from the OSC, calls each app that asked for it, and writes the answer back beside the image. It is off the request path, so it never slows a response.

**How it scales:** Idle without apps. With apps, its load follows how many new origin images your engines store and how fast your apps answer; a slow app makes work wait, not requests. Add replicas (`appWorker.replicaCount`) when jobs queue behind a busy app.

**Defaults:** 1 replica; **128 MiB memory / 100m CPU** requests, **1 GiB memory limit**.

### Object Storage Cache (OSC)

**What it does:** Persistent disk cache for everything: origin images/objects and their metadata **plus** every processed variant the platform has produced recently. The only **persistent** cache tier in the chart — backed by a PVC per shard (Varnish is also a StatefulSet, but its cache is ephemeral). Cache hits here mean the backend can answer without touching fetcher or processor at all.

**How it's deployed:** A **sharded StatefulSet** of `objectStorageCache.replicaCount` shards (default **4**), each an independent OSC node with its own PVC. Clients consistent-hash the origin key across shards, so each shard owns a disjoint ~`1 / replicaCount` slice of the keyspace. Shard count is primarily a working-set, throughput and blast-radius decision. The steady-state keyspace is approximately divided by the shard count; losing one shard makes its share temporarily unavailable in OSC and its misses may need origin fetching and/or reprocessing. The cache is not replicated, so a failure can affect latency and upstream load.

**How it scales:** Wants a **big, fast disk** — sized by total working set, then divided across shards. Sizing is driven by your catalog and how many variants you serve per origin, not by raw req/sec. Variants are typically **~10× smaller than the originals** they came from (smaller dimensions and stronger optimization), so a useful rough formula is:

```
OSC total working set ≈ origin_catalog_size × (1 + variants_per_origin / 10)
per-shard PVC (persistence.size) ≈ OSC total working set / replicaCount  (plus headroom)
```

For example, 1 million origin images at ~2 MB average plus ~20 variants per origin works out to about 2 TiB of originals plus ~4 TiB of variants — call it ~6 TiB total — and the same number holds whether you serve it at 10 req/sec or 1000 req/sec. Across 4 shards that's ~1.5 TiB per shard (size up for headroom). Adjust the `/10` ratio if your real variant-to-origin size ratio is different (e.g. mostly thumbnail variants pull it closer to /20; a few large reformats pull it closer to /5).

Analysis results of apps and of Detail AI stay for seven days after their last use, also when their original has left the cache. They take one inode and usually 4 KiB for each original, about 4 GB for a million originals.

OSC IO latency is on the hot path for every cache hit, so a slow storage class hurts everywhere — slow OSC shows up as backend memory pressure (because requests buffer longer) and processor queue growth (because the cache doesn't absorb load fast enough). Use the fastest SSD-class storage class your provider offers; cheap rotational disks will starve the rest of the pipeline.

**Count one read operation for a hit** that is not in the node's memory, for images of up to about 128 KB. So a volume with 3,000 IOPS serves some 3,000 such hits a second, or fewer when its throughput limit comes first (125 MiB/s is 4,000 images of 32 KB).

**While the caches fill,** the disk has to write every new original and every processed image. If they come faster than the disk takes them, visitors still get their images, but some are not stored and are fetched or processed again later. `fetcher_osc_put_dropped_total` and `processor_osc_put_dropped_total` count them. More shards or a faster volume help.

CPU footprint is small. Memory footprint is moderate (caching metadata, in-flight reads).

**Two containers per shard.** Each OSC pod runs the cache server (`object-storage-cache`) and its cache cleaner (`osc-expirer`), from the same image and on the same volume. Plan memory for both:

| Container | Requests | Limit | What its memory holds |
|---|---|---|---|
| `object-storage-cache` | 512 MiB, 900m CPU | none, by design | in-flight objects and purge rules; the cache files it reads are charged to it as page cache, which is why it has no limit |
| `osc-expirer` | 64 MiB, 50m CPU | 128 MiB | nothing that grows with the cache: it reads the expiry journal as it goes |

Both set their Go memory limit to 90% of their container's memory limit when there is one (`OSC_MEMLIMIT_RATIO`), so the chart sets no `GOMEMLIMIT`. The server has no memory limit by default, so its Go memory limit is off until you give it one (or a `GOMEMLIMIT` in `objectStorageCache.env`); the cleaner's is 90% of its 128 MiB. Change the cleaner's with `objectStorageCache.expirer.resources`; an `OOMKilled` cleaner restarts on its own and the server keeps serving.

**Eviction:** OSC 5's cleaner reads an **expiry journal** that the server writes with every put, one file per hour of expiry, instead of walking the whole store. It has two jobs:

- **Expiry.** An hour after the end of the hour an object expires in (`OSC_EXPIRER_GRACE`, default 1h, the window in which a client can still extend an expired object whose origin hasn't changed), the cleaner deletes it. This runs continuously, regardless of disk pressure. `OSC_MAX_TTL` (default 90 days) bounds how long any object lives.
- **Disk pressure.** When free disk drops to or below `OSC_FS_DISK_FREE_LIMIT_PERC` (chart default 15%), or free inodes below `OSC_FS_INODE_FREE_LIMIT_PERC`, it evicts the objects that expire soonest — even un-expired ones — until free disk climbs back up to `OSC_FS_DISK_FREE_TARGET_PERC` (chart default 20%). It skips an object read in the last 72 hours (`OSC_EXPIRER_SECOND_CHANCE`), unless a pass that skips them frees too little. This is the safety net that keeps the volume from filling completely. Note: `TARGET` must be **higher** than `LIMIT` — they represent free-space thresholds, not used-space, so cleaning *raises* the percentage. If you misconfigure them with `TARGET <= LIMIT`, the application logs a warning and forcibly sets `TARGET = LIMIT + 2`.

Once a week (`OSC_EXPIRER_SAFETY_WALK_INTERVAL`, default 168h) it also walks the store, stat only, for files the journal doesn't list.

**The cleaner's I/O budget.** Every disk operation the cleaner makes (stat, unlink, directory and journal reads) comes out of a budget: `objectStorageCache.expirer.maxIOPS` operations per second and `maxMiBps` MiB per second of reads. A cleaner without one can take a cloud disk's whole IOPS allowance and stall every cache read on the shard. The provider presets set the budget to about a tenth of their storage class's baseline:

| `provider` | Storage class (baseline) | `maxIOPS` | `maxMiBps` |
|---|---|---|---|
| `aws` | `gp3` (3,000 IOPS, 125 MiB/s) | 300 | 6 |
| `gke` | `dynamic-rwo`, Balanced PD or Hyperdisk Balanced (3,000 IOPS, 140 MB/s) | 300 | 7 |
| `azure` | `managed-csi-premium-v2`, Premium SSD v2 (3,000 IOPS, 125 MB/s) | 300 | 6 |
| `linode` | `linode-block-storage-retain` (8,000 IOPS, 350 MB/s per volume) | 600 | 15 |
| `digitalocean` | `do-block-storage` (7,500 IOPS, 300 MB/s shared by the Droplet's volumes) | 500 | 10 |
| `custom` | unknown | 100 | 4 |

Deleting an object takes a few operations, so 300 operations per second is on the order of a hundred deletions a second, several million a day per shard. If you provision a faster disk (more gp3 IOPS, Hyperdisk, `io2`), raise both values to about a tenth of what it sustains, not more. On a `custom` cluster, set them from your disk's numbers. See [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-tune-the-osc-cache-cleaner).

**Access times.** The second chance reads each object's access time, which Linux updates with the default `relatime` mount option. **Don't mount the cache volume with `noatime`**: the cleaner would then evict recently read objects as readily as cold ones. To cut the disk writes that access times cause, add `lazytime` to the StorageClass instead; it keeps them in memory and writes them back lazily:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
# ... your class, as in your provider doc
mountOptions:
  - lazytime
```

A class's mount options are copied to each volume when it is provisioned. For a volume that already exists, add `lazytime` to its PersistentVolume's `spec.mountOptions`; it takes effect the next time the volume is mounted (the pod's next start).

`OSC_MAX_TTL` is the main lever you have:

- **Lower it** (e.g. 720h / 30 days) if your catalog is large and you want to bound disk usage at the cost of a lower hit ratio.
- **Raise it** (or leave at the default 90 days) if you have plenty of disk and want to maximize hit ratio.

If the disk-pressure cleaner is firing regularly in your metrics, you're undersized — give the PVC more room rather than relying on the cleaner as a steady-state mechanism.

**Choosing shard count:** Default **4** is a compact starting point for many evaluations — small enough to keep overhead modest, large enough that any one shard owns only ~25% of the keyspace and can be rescheduled almost anytime. Increase shard count to bound per-shard blast radius further or when a single volume would be impractically large (e.g. multi-TiB tiers). Drop to **1–2** for tiny/dev installs. `persistence.size` is **per shard**, so remember total capacity is `size × replicaCount`. Scaling shard count is online and near-minimal-disruption (see [CUSTOMIZATIONS.md → How do I size and scale the OSC shards?](CUSTOMIZATIONS.md#how-do-i-size-and-scale-the-osc-shards)).

**Defaults:** 4 shards, **512 MiB memory / 900m CPU requests per shard for the server, with no configured memory limit**, plus 64 MiB / 50m for the cleaner (128 MiB limit), 10 GiB PVC **per shard** (40 GiB total). Node memory and page-cache capacity must be planned explicitly; the chart intentionally omits an OSC memory limit. Tunables: `objectStorageCache.replicaCount` (shard count), `objectStorageCache.persistence.size` (per-shard), `objectStorageCache.persistence.storageClass`, `OSC_MAX_TTL` (default 90 days), `OSC_FS_DISK_FREE_LIMIT_PERC` / `OSC_FS_DISK_FREE_TARGET_PERC` (cleaner thresholds), `objectStorageCache.expirer.maxIOPS` / `maxMiBps` (the cleaner's I/O budget, set by the provider preset), `objectStorageCache.expirer.resources` (the cleaner's own 64 MiB request and 128 MiB memory limit), and the server's limits `objectStorageCache.maxInflight` (256 object requests at once per shard), `admissionWait` (1s), `maxObjectBytes` (512 MiB) and `journalSyncInterval` (1s) ([CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-tune-the-osc-servers-limits)). Protection knobs (`objectStorageCache.pdb`, `priorityClassName`) are covered in [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md#how-do-i-protect-the-cache-tiers-from-disruption).

### Logging

**What changed (ADR 0009):** this chart no longer bundles a syslog aggregator. The edge's access log (ADR 0008) and the origin fetcher's fetch log both default to structured JSON on **stdout**; backend, fetcher, processor, and OSC diagnostics are also structured JSON, on stderr. Collect all of it with your cluster's own node-level agent (Fluent Bit, Vector, Grafana Alloy, Datadog, or an OpenTelemetry Collector) — no ImageEngine-specific sizing to plan for here.

StatsD emission on backend, fetcher, processor, and OSC is still disabled by default (`*_STATSD_ENABLE: false`). To turn it on, set the relevant `*_STATSD_ENABLE` to `true` and point `*_STATSD_SYSLOG_ADDRESS` at your own syslog-speaking StatsD/metrics receiver — the chart no longer provides one.

## Tier 1 — Low traffic / PoC (<10 req/sec, 100/sec bursts)

The chart defaults are a **functional evaluation starting point**, not a free-tier guarantee and not an estimate of peak architecture scale. This tier does not validate production hit ratio or tail latency.

- Chart defaults: **1 edge, 3 HRW Varnish shards, 2 backends, 2 fetchers, 2 processors and 4 OSC shards** (or explicitly reduce shard counts for a smaller evaluation).
- Varnish: **1 GiB memory / 500m CPU requests, 4 GiB memory limit per shard**; tiered storage. A test may downsize shard count, but any different shard count will change cache behavior.
- OSC: default **10 GiB PVC per shard** (40 GiB total), enough for smoke testing but not representative of large catalogs.
- Backend/fetcher/processor HPA, Edge Warm Start, PodMonitor and OpenTelemetry are all **off unless enabled**.
- Baseline sum of component **CPU requests is ~8.5 vCPU**, and **memory requests ~13 GiB**, before Kubernetes/system daemons and sidecars. The OSC server has no memory limit, so there is no meaningful finite sum of all container memory limits. Allow headroom for scheduling, cache file pages, pod surges and network I/O.
- Use `kubectl describe nodes` / `kubectl top pods` and your cloud provider's scheduling constraints to verify the actual footprint; a particular number or size of nodes is **not** guaranteed by these defaults.

Do not extrapolate PoC cache hit ratios to a production traffic distribution or CDN mix.

## Tier 2 — Medium traffic (<200 req/sec, 750/sec bursts)

Real traffic justifies redundancy and tuning, but the thresholds above categorize operations rather than impose a product capacity limit.

- **Edge:** start at 2 or more replicas for availability; enable [Edge Warm Start](CUSTOMIZATIONS.md#how-do-i-turn-on-edge-warm-start) to share natural-width metadata. Size `EDGE_WIDTH_CACHE_SIZE` and memory together. **Edge count is independent of Varnish shard count.**
- **Varnish:** start from the chart's 3 HRW shards. Increase per-shard RAM substantially when a larger hot set demands it (e.g. requests 4–8 GiB, limits 12–16 GiB) or add shards after measuring per-shard cache capacity and concurrency. Do not use an HPA.
- **Backend:** consider 3–4 replicas and greater memory limits (the chart's default is 2 GiB per pod, not 6 GiB). Size against images buffered in flight.
- **Fetcher:** start at 3–4 replicas with CPU HPA enabled; measure origin concurrency and bandwidth, and raise `maxReplicas` if necessary.
- **Processor:** start at 3–4 replicas with CPU HPA enabled (target 80%, default `maxReplicas: 16`) and benchmark format- and image-size-specific throughput.
- **OSC:** size 4 or more shards with total PV space estimated from the original catalog and derivative working set (often hundreds of GiB or TiB). Favor SSD-backed storage and measure IOPS, IO queueing, and background eviction.
- **Node footprint:** distribute edge, Varnish, processing and OSC according to resource pressure. Do not infer schedulability from aggregate CPU/RAM alone; per-pod requests, node/AZ placement and storage topology also matter.

Turn on your monitoring pipeline and set alerts for shard saturation, hit ratio, OSC disk pressure, processor queues and backend memory occupancy.

## Tier 3 — High traffic (>200 req/sec, >750/sec bursts)

Size from a real trace and your own measured hit ratio, not a generic limit. An entirely cached workload and a new-variant/miss-heavy workload at identical incoming RPS put **very different** loads on the expensive downstream tiers.

- **Edge:** start with multiple replicas for availability; use Warm Start where appropriate. Scale manually after measuring edge CPU, connections, admission and natural-width-store misses. Edge HPA is not shipped.
- **Varnish:** keep an intentionally stable shard count sized for the hot working set and peak throughput; consider more HRW shards and per-shard RAM (8–32 GiB+ where justified), with dedicated nodes/local disk I/O. Adding shards is online but temporarily remaps a fraction of keys to cold shards.
- **Backend:** use CPU HPA and generous memory for concurrently buffered full images; verify actual peak memory and response latency under slow OSC/origin.
- **Fetcher:** CPU HPA with measured origin bandwidth and per-origin concurrency; raise HPA max if benchmarks require it. Protect origins against miss storms.
- **Processor:** CPU HPA with a measured max beyond 16 if warranted, dedicated compute-oriented/arm64 node pools where economical, format-specific profiling and right-sized memory.
- **OSC:** more HRW shards (often 6–8+ for large working sets) and suitably sized SSD-class PVs to spread capacity and aggregate I/O. A lost shard causes additional miss/rehydration traffic; run failure tests and ensure storage/AZ rescheduling fits your recovery objectives.
- **Regional deployments:** for geographically distributed audiences, use [TOPOLOGIES.md](TOPOLOGIES.md) for regional frontend-only releases sharing a **private** backend stack. This does not replicate OSC to each region.

Benchmark normal, cold-start, rolling-upgrade, shard-loss and origin-slowdown behavior. Report p50/p95/**p99/p99.9**, origin fetches and processor jobs per 1,000 requests, layer-specific hit ratios, and per-tier CPU/memory/storage/I/O. Do not market a maximum RPS or linear scale factor without measured results.

## Cross-cutting notes

- **Use arm64 nodes where your provider offers them.** arm64 is fully supported and gives the best price/performance at every tier, with the biggest payoff on the CPU-bound processor. The vCPU and memory figures above apply to either architecture, except that [Detail AI](#imageengine-detail-ai) needs more CPU time for a new original on arm64. See [REQUIREMENTS.md](REQUIREMENTS.md#cpu-architecture) and your provider doc for node types.
- **Look at Varnish hit ratio before scaling anything downstream.** A small hit-ratio improvement is usually worth more than doubling a downstream component.
- `**replicaCount` is ignored** for components where `autoscaling.enabled: true` — the HPA owns it. Set `autoscaling.minReplicas` instead.
- **Bench at realistic traffic** before locking in sizing. PoC traffic levels do not predict production cache behavior at all.

## Next

- [CUSTOMIZATIONS.md](CUSTOMIZATIONS.md) — exactly which values to set for replicas, resources, autoscaling, Varnish storage, etc.
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — when sizing turns out to be wrong.

