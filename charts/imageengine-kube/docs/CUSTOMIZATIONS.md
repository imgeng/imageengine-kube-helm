# Customizations

A guided tour of the overrides, organized by the question you're trying to answer. Snippets are chart values you'd put in your `imageengine-values.yaml` and pass with `helm install -f imageengine-values.yaml`.

This doc covers the **most common** knobs. The full set of options — including every tunable env var per component — lives in the comments of `values.yaml`. To see the version you'll install, run `helm show values imageengine/imageengine-kube`, or browse the chart source on GitHub at [`imgeng/imageengine-kube-helm`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml). When in doubt, look there.

## How do I scale a component?

Set `replicaCount` on the component:

```yaml
edge:
  replicaCount: 3

backend:
  replicaCount: 4

processor:
  replicaCount: 4
```

`replicaCount` applies to `edge`, `varnish`, `backend`, `fetcher`, `processor`, and `objectStorageCache`. The compact defaults (1 edge, 3 Varnish shards, 2 backend/fetcher/processor pods each, 4 OSC shards) are intended for evaluation; production sizing is governed by working-set size, traffic distribution, latency and available node/storage resources ([SIZING.md](SIZING.md)).

If a component has autoscaling enabled (see below), `replicaCount` is **ignored** in favor of `autoscaling.minReplicas`.

A few components have important constraints:

- **Varnish** is a **sharded StatefulSet** (default **3 shards**). The edge discovers its shards by Kubernetes SRV records and consistently routes each image's variants by rendezvous (HRW) hashing, so added shards contribute cache capacity without random round-robin duplication. A restart still empties that shard's *ephemeral* hot cache; most subsequent misses can refill from persistent OSC. Changing shard count remaps a portion of keys and causes temporary cold misses, so size it deliberately instead of autoscaling. Edge replicas **do not** need to equal Varnish shards. A Varnish PDB is enabled by default (`maxUnavailable: 1`); see [`How do I protect the cache tiers from disruption?`](#how-do-i-protect-the-cache-tiers-from-disruption).
- **Object Storage Cache** runs as a **sharded StatefulSet** (`objectStorageCache.replicaCount` = number of shards, default 4). Each shard is an independent OSC node with its own PersistentVolume, and clients consistent-hash the origin key across shards, so each shard owns a disjoint slice of the keyspace. Scaling shards is safe and online — see [`How do I size and scale the OSC shards?`](#how-do-i-size-and-scale-the-osc-shards).

## How do I autoscale on CPU?

The `backend`, `fetcher`, and `processor` components support a built-in HorizontalPodAutoscaler:

```yaml
processor:
  autoscaling:
    enabled: true
    minReplicas: 3
    maxReplicas: 16
    targetCPUUtilizationPercentage: 80
```

Same shape for `backend.autoscaling` and `fetcher.autoscaling`.

The HPA only scales on CPU utilization. For why those three components are the right ones to autoscale, see [SIZING.md](SIZING.md).

**Don't autoscale Varnish.** Adding pods (or letting an HPA scale them out and back in) means new pods start with an empty cache, and pods that get scaled down take their warm cache with them. Either way you end up with a colder fleet right when you wanted more capacity. Set `varnish.replicaCount` to a steady value sized for your peak traffic instead.

**Don't autoscale the Object Storage Cache.** Shard count is a deliberate capacity decision (each shard owns a fixed slice of the keyspace and its own volume), not something to flex automatically on CPU. Set `objectStorageCache.replicaCount` explicitly — see [`How do I size and scale the OSC shards?`](#how-do-i-size-and-scale-the-osc-shards).

## How do I change resource requests / limits?

Every component has the standard Kubernetes shape:

```yaml
processor:
  resources:
    requests:
      memory: "2Gi"
      cpu: "1"
    limits:
      memory: "8Gi"

backend:
  resources:
    requests:
      memory: "2Gi"
      cpu: "500m"
    limits:
      memory: "8Gi"
```

Note: **none of the chart's components set a CPU limit** by default — only CPU requests. This is a chart-wide policy. The Go-based components (edge, backend, fetcher, processor, OSC) would otherwise hit the Go GOMAXPROCS / CFS-throttling pitfall (Go caps concurrency from the cgroup CFS quota); Varnish (C-based) skips CPU limits because bursty workloads are better served by scheduler fair-share than by hard kernel throttling. Don't add a CPU limit to any component unless you have a specific reason — see the "Component Resources" comment block at the top of the components section in [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml) for the full rationale.

## How do I tune ImageEngine Detail AI, or turn it off?

Detail AI is on by default and needs no setup. `processor.env.IE_PROCESSOR_DETAIL_AI: "off"` turns it off; every image then gets the default quality for its width. [SIZING.md](SIZING.md#imageengine-detail-ai) explains what it does, what it costs and how to give it more CPU and memory.

## How do I make the OSC bigger or use a specific storage class?

`persistence.size` is the size of **each shard's** volume. Total cache capacity is roughly `size * replicaCount`.

```yaml
objectStorageCache:
  replicaCount: 4               # number of shards
  persistence:
    size: "256Gi"              # per shard -> ~1Ti total across 4 shards
    storageClass: "gp3"
```

If `provider:` is set, the right storage class is picked automatically — `storageClass: ""` keeps the preset. Setting it explicitly always wins. See [SIZING.md](SIZING.md) for OSC sizing guidance (TL;DR: bigger and faster than you think).

Each shard's PVC is `ReadWriteOnce`, so a shard is pinned to whichever node/AZ owns its volume; on reschedule it reattaches the same volume in that AZ.

## How do I size and scale the OSC shards?

OSC runs as a StatefulSet of `objectStorageCache.replicaCount` shards (default **4**). Each shard (`<release>-osc-0`, `-osc-1`, ...) is an independent OSC node with its own volume, and the backend/fetcher/processor use the OSC sharding client to consistent-hash the **origin key** (HRW/rendezvous hashing by default; `objectStorageCache.client.hash: jump` is a legacy option) across them. Benefits of sharding by default:

- **Bounded blast radius:** losing one shard only affects ~`1 / replicaCount` of *cache-miss* traffic (those keys recompute from origin), not the whole cache. With the default 4, that's ~25%.
- **No write races:** each shard owns a disjoint slice of the keyspace on its own volume, so there is never more than one writer per object.
- **Cheap, online scaling.** To change shard count, set `replicaCount` and `helm upgrade`:

```yaml
objectStorageCache:
  replicaCount: 6              # was 4
```

Scaling **up** adds higher ordinals (`osc-4`, `osc-5`) with fresh volumes; existing shards keep their data. Consistent hashing means only ~`added / total` of keys remap to the new shards (the rest stay warm); remapped keys take a one-time miss and refill, and orphaned copies on the old shards age out via the cache cleaner. The client picks up the new topology when the backend/fetcher/processor pods roll during the upgrade. A reschedule or restart of a single shard needs no client restart — the stable headless DNS name plus the client's reconnect/retry handle it.

For tiny or dev installs you can drop to `replicaCount: 1` (single node, equivalent to the legacy layout) or `2`. See [SIZING.md](SIZING.md) for per-tier guidance.

## How do I trade OSC disk usage against hit ratio?

The main lever is `OSC_MAX_TTL` — how long an item is allowed to live in OSC before the cache cleaner deletes it.

```yaml
objectStorageCache:
  env:
    # Default is 2160h (90 days). Lower it to reduce disk usage; raise it for a
    # higher hit ratio (at the cost of more disk).
    OSC_MAX_TTL: 720h           # 30 days
```

The disk-pressure cleaner (which forcibly evicts when free space gets tight) is also tunable:

```yaml
objectStorageCache:
  env:
    # The cleaner triggers when free disk falls to or below LIMIT,
    # and runs until free disk reaches TARGET. TARGET must be > LIMIT.
    # Chart defaults are 15 / 20 (app defaults are 4 / 6).
    OSC_FS_DISK_FREE_LIMIT_PERC: 15
    OSC_FS_DISK_FREE_TARGET_PERC: 25
```

`TARGET` must be **greater** than `LIMIT` — both are free-space percentages, and the cleaner raises free space from below `LIMIT` up to `TARGET`. If you set `TARGET <= LIMIT`, the application silently bumps `TARGET` to `LIMIT + 2` and logs a warning at startup.

If the disk-pressure cleaner runs continuously in your metrics, you're undersized — give the PVC more room rather than relying on the cleaner as a steady-state mechanism. See the OSC section in [SIZING.md](SIZING.md) for the full eviction story.

## How do I tune the OSC cache cleaner?

Each OSC pod runs its cache cleaner, `osc-expirer`, as a second container: it deletes expired objects and evicts under disk pressure, reading the expiry journal the server writes ([SIZING.md](SIZING.md#object-storage-cache-osc) explains how). Its settings are under `objectStorageCache.expirer`:

```yaml
objectStorageCache:
  expirer:
    # I/O budget: disk operations per second and MiB/s of reads. Empty takes
    # the provider preset's (aws 300 / 6, gke 300 / 7, azure 300 / 6,
    # linode 600 / 15, digitalocean 500 / 10, custom 100 / 4).
    maxIOPS: 1000               # e.g. a gp3 volume provisioned with 10,000 IOPS
    maxMiBps: 25
    resources:
      requests:
        memory: "64Mi"
        cpu: "50m"
      limits:
        memory: "128Mi"
    env:
      OSC_EXPIRER_GRACE: 1h                  # how long after its expiry hour an object is deleted
      OSC_EXPIRER_SECOND_CHANCE: 72h         # eviction skips objects read within this time
      OSC_EXPIRER_SAFETY_WALK_INTERVAL: 168h # how often it walks the store for files the journal doesn't list
```

- **Keep the budget near a tenth of the disk's baseline.** It is what keeps the cleaner from competing with cache reads for the disk; an unthrottled cleaner can take a cloud disk's whole IOPS allowance and stall every cache read on its shard. Raise it when you provision a faster disk, and on a `custom` cluster set it from your disk's numbers. The preset's budget is per pod, so it holds however many shards you run.
- **The thresholds stay in `objectStorageCache.env`.** Each container gets only the settings its binary reads. The cleaner takes its own from `objectStorageCache.env` (the disk and inode thresholds `OSC_FS_DISK_FREE_*` / `OSC_FS_INODE_FREE_*`, and any `OSC_EXPIRER_*`), which the server then doesn't get, and the ones both read (`OSC_LOGLEVEL`, `OSC_MAX_TTL`, `OSC_APP_METADATA_RETENTION`, `OSC_MEMLIMIT_RATIO`, `OSC_SENTRY_*`) with the server's value. It gets no NATS, statsd (it sends none) or shard depth setting (it reads the depth from the store). A key under `expirer.env` wins, except `OSC_MAX_TTL` and `OSC_FS_STORAGE_PATH`, which the chart refuses there: the cleaner's safety walk and its hold on old purge rules follow the server's TTL, and it must clean the store the server writes. Set them in `objectStorageCache.env` and `objectStorageCache.storagePath`.
- **Analysis results outlive the image.** What apps and [Detail AI](SIZING.md#imageengine-detail-ai) find out about an original is kept for seven days after its last use, also when the image has expired or was evicted. When the same image comes back, it isn't analyzed again. A purge removes the results. Change the time with `OSC_APP_METADATA_RETENTION` in `objectStorageCache.env` (for example `720h`); `0` removes the results with the image. Both containers of the pod get the same value.
- **Don't mount the cache volume with `noatime`.** The second chance reads access times; `lazytime` on the StorageClass cuts their writes instead ([SIZING.md](SIZING.md#object-storage-cache-osc)).
- `OSC_WALKERDELAY`, `OSC_DISK_FREE_CHECK_COUNT`, `OSC_EXPIRER_LOOP_DELAY` and `OSC_CLEANUP_MAX_TTL`, the settings of the cleaner before OSC 5, are gone. The chart refuses them at any value but the old chart default (`OSC_WALKERDELAY: 1ms`).

## How do I tune the OSC server's limits?

OSC 5 caps the object requests each shard serves at once and the size of an object, and syncs its expiry journal on an interval. The defaults are the binary's:

```yaml
objectStorageCache:
  # Object requests (GET, POST and DELETE of objects, extensions, metadata
  # patches) one shard serves at once; health and admin routes are exempt.
  maxInflight: 256              # OSC_MAX_INFLIGHT; negative: no limit
  # One more waits this long for a slot, then gets 503 overloaded with
  # Retry-After: 1.
  admissionWait: "1s"           # OSC_ADMISSION_WAIT
  # The largest object content a put may store; a bigger put gets 413.
  maxObjectBytes: 536870912     # OSC_MAX_OBJECT_BYTES (512 MiB)
  # How often the expiry journal is synced to disk. A put doesn't wait for it.
  journalSyncInterval: "1s"     # OSC_JOURNAL_SYNC_INTERVAL
  # How long Kubernetes waits after SIGTERM: keep it above 60 (see below).
  terminationGracePeriodSeconds: 75
```

- **`503 overloaded` from the cache** in the backend's or processor's logs means a shard had `maxInflight` requests in flight for longer than `admissionWait`. Check the shard's disk first (`imageengine_osc_admission_wait_seconds` and `imageengine_osc_admission_rejected_total`, [MONITORING.md](MONITORING.md)): a slow volume holds requests longer, and raising the cap then only queues more of them.
- **`journalSyncInterval`** bounds what a kernel crash or power loss can lose of the journal (the records written since the last sync, not the objects). The cleaner then holds purge rules longer, and its weekly safety walk removes the objects whose records were lost once they are older than `OSC_MAX_TTL`. A crash of the server process alone loses nothing.
- **Shutdown.** On SIGTERM the server stops taking connections, waits up to 60 s for the requests in flight, then syncs and closes the journal. The chart gives the pod 75 s. A pod killed before it closes the journal and then started on another node can't tell that from a crash, and keeps purge rules for an extra `OSC_MAX_TTL`. Both binaries run as their container's process, not under a shell, so each receives the SIGTERM.
- **Purge rule snapshots and the ban floor** have their own settings under `objectStorageCache.env`, documented in `values.yaml`: `OSC_BAN_SAVE_WINDOW` (`50ms`, how long purges wait to share one write of the rule snapshot) and `OSC_BAN_FLOOR_POLL` (`10m`, how often old rules are dropped). The defaults suit every install we know of.
- A key of the same name in `objectStorageCache.env` wins over these values.

## How do I tune Varnish storage?

Varnish is a major performance lever. The default is tiered storage with 70% of pod RAM in tier 1 and file-backed tiers 2 and 3.

Heads-up: changing **any** Varnish setting (resources, env vars, replica count, storage strategy) restarts the Varnish pods, **and the in-memory cache is lost on restart**. Plan changes around that — make them outside peak hours and expect a brief period of higher backend load while Varnish refills. Don't autoscale Varnish (see the [autoscaling section](#how-do-i-autoscale-on-cpu) above).

To give Varnish more memory:

```yaml
varnish:
  resources:
    requests:
      memory: "8Gi"
      cpu: "2"
    limits:
      memory: "16Gi"
```

To switch storage strategy entirely:

```yaml
varnish:
  env:
    # All in memory (simplest, but bounded by pod RAM)
    VARNISH_STORAGE: "malloc,12G"

    # Or all on disk
    # VARNISH_STORAGE: "file,/u/cache/varnish.bin,500G"

    # Or keep tiered but resize the file-backed tiers
    # VARNISH_STORAGE: "tiered"
    # VARNISH_STORAGE_1: "malloc,80%"
    # VARNISH_STORAGE_2: "file,/u/cache/varnish-tier2.bin,200G,8K"
    # VARNISH_STORAGE_3: "file,/u/cache/varnish-tier3.bin,100G,128K"
```

Varnish creates the files at their full size when it starts. Set the pod's ephemeral-storage request to the sum of the file sizes plus a few GiB, so that Kubernetes places the pod on a node that has the space. Keep the limit (500 GiB by default) above it, because Kubernetes evicts a pod that uses more than its limit:

```yaml
varnish:
  resources:
    requests:
      ephemeral-storage: "310Gi"   # for 200G + 100G
```

A size can also be a percentage, such as `50%`. That is a share of the disk space that is free on the node when the pod starts, whatever the pod requests. Use it only when each Varnish pod has a node's disk to itself: several such pods on one node fill its disk, and Kubernetes then evicts pods from that node, also pods of other applications.

### Which tier holds which images

With `VARNISH_STORAGE: tiered`, Varnish stores each response in one tier, chosen by its `Content-Length`:

| Tier | Storage | Holds objects | Set by |
|---|---|---|---|
| 1 | memory (`malloc`) | up to `VARNISH_TIER1_MAX_OBJECT_SIZE` (default `16K`) | `VARNISH_STORAGE_1` |
| 2 | file on the pod's local disk | up to `VARNISH_TIER2_MAX_OBJECT_SIZE` (default `1536K`) | `VARNISH_STORAGE_2` |
| 3 | file on the pod's local disk | anything larger | `VARNISH_STORAGE_3` |

Tier 3 exists so that large objects do not fragment tier 2. A response without `Content-Length` is routed as 32 KB. Sizes are bytes or a number with `K`, `M` or `G` (powers of 1024), and tier 2's limit must be above tier 1's, or Varnish does not start.

Every cached object, in any tier, also costs Varnish about 1.2-2 KB of heap, and the pod's memory limit counts it. Varnish has no limit on the number of objects of its own, so a pod whose file tiers hold more objects than its memory can index is OOM-killed rather than slowed down. Size the file tiers to the memory left after tier 1: roughly `(memory limit - tier 1 - 1.5 GiB) / 2 KB` objects, divided into the tier sizes by your average object size.

For a cache of a very large number of rarely requested images, keep small images on disk instead of in memory, so the memory goes to that per-object heap:

```yaml
varnish:
  env:
    VARNISH_TIER1_MAX_OBJECT_SIZE: "4K"    # only the smallest objects in memory
    VARNISH_STORAGE_1: "malloc,1G"
    VARNISH_STORAGE_2: "file,/u/cache/varnish-tier2.bin,150G,8K"
```

Reads from tier 2 come from the page cache or local disk, which on local NVMe adds well under a millisecond per object. Favor fast local or equivalently low-latency storage for the file tiers: Varnish may incur substantial page-read latency with network-attached volumes. Benchmark your actual storage class.

Full list of varnishd parameters and storage options lives in the comments of [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml), in the `varnish:` block.

## How do I protect the cache tiers from disruption?

The cache tiers (OSC and Varnish) support three provider-agnostic controls. These guard against *voluntary* disruptions (node drains, autoscaler scale-down, rolling node upgrades) and speed up rescheduling; they do not — and cannot — prevent hard node failures.

**PodDisruptionBudgets** are honored by `kubectl drain`, cluster-autoscaler, and Karpenter alike:

```yaml
objectStorageCache:
  pdb:
    enabled: true          # default; with >=2 shards, cycles one shard at a time
    maxUnavailable: 1

varnish:
  pdb:
    enabled: true          # default with 3 Varnish shards
    maxUnavailable: 1
```

With multiple Varnish shards (default 3), `maxUnavailable: 1` protects the remaining shards during voluntary disruptions. With a single Varnish shard, use care when selecting PDB settings: requiring `minAvailable: 1` would block normal drains. OSC's `maxUnavailable: 1` becomes useful with 2+ shards. These budgets do not protect against hard node failures.

**Shutdown.** A Varnish pod that is stopping is stopped at once by its preStop hook (Varnish images 9.1.0-1 and later). The edge then sees refused connections and moves that shard's requests to the next shard; requests that were waiting on that shard are retried there. Draining it slowly does not help: on SIGTERM Varnish keeps accepting connections it no longer answers, and the edge keeps routing to the shard until its pod is gone. With older images the hook sleeps `drainSeconds` instead:

```yaml
varnish:
  terminationGracePeriodSeconds: 30
  drainSeconds: 5          # preStop sleep, only for Varnish images before 9.1.0-1 (newer images stop Varnish at once)
```

**PriorityClasses** make the cache tiers preempted-last and rescheduled-first. They're cluster-scoped, so creation is opt-in:

```yaml
priorityClass:
  create: true             # creates the two classes below
  oscValue: 1000000
  varnishValue: 900000

objectStorageCache:
  priorityClassName: "imageengine-osc-critical"
varnish:
  priorityClassName: "imageengine-varnish-high"
```

If your org already manages PriorityClasses, leave `priorityClass.create: false` and just set each component's `priorityClassName` to an existing class.

Because ImageEngine can refetch and recompute on an OSC miss and OSC write-back can be asynchronous, losing a shard does not lose customer origin content, **but can increase response latency, origin requests and processing load** until its cache is available or repopulated — so you generally don't need to make OSC drain-blocking. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#an-osc-shard-restarted--rescheduled).

## How do I tune the edge cache?

Edge ships a per-image natural-width LRU and clamps backend TTLs:

```yaml
edge:
  env:
    EDGE_MAX_TTL: 604800            # 7 days, in seconds
    EDGE_WIDTH_CACHE_SIZE: "1000000"  # entries; sized for the 1 GiB edge memory limit
```

Both have sensible defaults; only touch them if you have a specific reason. The width cache lives in the edge's memory, about 106 bytes per entry of live data and twice that with the garbage collector's headroom, so raising `EDGE_WIDTH_CACHE_SIZE` means raising `edge.resources.limits.memory` too. [SIZING.md](SIZING.md#edge-memory-and-the-natural-width-store) has the formula and a table of sizes and limits.

## How do I turn off the natural-width cache?

Each edge learns the natural (original) width of the images it serves and stops asking for a resize wider than that. With [ImageEngine Apps](APPS.md) that change an image's size before it is transformed (an upscale, for example), the width an image is served at depends on the app and its settings. This release's Controller works that out from the engine's apps and gives the edge a width policy per engine (the NATS bucket `ie_width_policy`), so the edge learns the right width for each one.

That only works when the edge's Controller knows the apps the backend runs. When it can't, for example a frontend-only release in front of another installation's backend whose apps it doesn't mirror, an edge would learn an origin's width and cap a request for the enlarged image at it. Turn the cache off on that frontend:

```yaml
edge:
  naturalWidthCache:
    enabled: false
```

- The chart sets the edge's `EDGE_WIDTH_CACHE_ENABLED` from this value, always; it refuses `EDGE_WIDTH_CACHE_ENABLED` under `edge.env`.
- Off, every request is sized as for an image whose width the edge doesn't know. Images stay correct, and Varnish and the object storage cache still serve hits, but requests wider than an image can make separate cache entries for the same output and lower the hit rate. Turning it off leaves cached images in place.
- The edge then keeps no width store: `EDGE_WIDTH_CACHE_SIZE` is ignored and the chart skips its memory check (the edge's memory limit no longer has to hold a full store). It doesn't share or load a store under [Edge Warm Start](#how-do-i-turn-on-edge-warm-start) either, whatever `edge.warmStart` says; the chart still renders Warm Start's Service, PodDisruptionBudget and NetworkPolicy when it is enabled. And the edge neither reads nor waits for the width policies in `ie_width_policy`.
- Turn it off on every edge serving the engine before the two installations' apps differ. Before turning it back on, check that their apps and app settings match again.

To stop learning for one engine only, keep the cache on and turn learning off for that engine in this release's Controller, which publishes it for the edge; other engines go on sharing the store:

```bash
kubectl -n imageengine exec deploy/<release>-imageengine-kube-controller -- ie-controller engines width off <engine>
```

`ie-controller engines width show <engine>` shows the engine's policy, including its geometry generation; compare the generation on both installations to see whether they match. Neither an engine setting nor an app can turn a disabled cache back on.

## How do I turn on Edge Warm Start?

**Edge Warm Start** improves cache hit rates when you deploy new edge pods: each new edge starts with what the running edges already know about your images, instead of relearning it from cache misses. Running edges also share what they learn, so adding edges doesn't add cache misses. It is opt-in in this release (`edge.warmStart.enabled`), and planned to be on by default in a future one.

How it works: each edge learns the natural (original) width of every image it serves and uses it to avoid requesting a resize wider than the original. An edge that doesn't know an image yet requests an uncapped variant, which is a different cache key, so it misses Varnish and the backend's caches. Without Warm Start, a new or restarted edge starts knowing nothing, and every edge relearns what the others already know. With it, the edges of a release share what they learn:

```yaml
edge:
  replicaCount: 2
  warmStart:
    enabled: true
```

- **At start**, an edge loads its own snapshot from a pod-local `emptyDir` (so a restarted container comes back warm), then copies the cache of another edge of the release. `/health` answers `503` meanwhile, for at most 15 s, so the pod isn't Ready until its cache is warm.
- **While running**, every edge reads the new widths the others learned, once a second.
- **Nothing on the request path.** If no other edge is reachable, an edge starts and serves as it does without Warm Start.

What the chart adds when it's enabled:

- A headless Service, `<release>-edge-peers`, on the admin port (9464), through which the edges find each other.
- An edge PodDisruptionBudget (`maxUnavailable: 1`), so a node drain never takes every edge at once. This only protects a release with two or more edges: with `edge.replicaCount: 1` (the default), a drain still evicts the only edge, its snapshot goes with the pod, and the replacement starts cold. With one replica, only rolls and container restarts come back warm.
- The edge always rolls out surge-only (`maxUnavailable: 0`, with or without Warm Start), so a roll always leaves a warm edge for the new one to copy from.
- An `emptyDir` at `/var/cache/ie-edge` for the edge's own snapshot (`edge.warmStart.localSnapshotSizeLimit`, default 256Mi; the file is about 12 bytes per entry). The edge container's root filesystem is read-only, so this is the only place it writes.

Before you enable it:

- **Run at least two edges** (`edge.replicaCount: 2`), or there is no peer to copy from when a node drain or a pod eviction replaces the only one.
- **Size the cache to fit memory** ([SIZING.md](SIZING.md#edge-memory-and-the-natural-width-store)). A new edge fills to its peers' size within seconds instead of over days, so an `EDGE_WIDTH_CACHE_SIZE` that doesn't fit `edge.resources.limits.memory` gets the pod `OOMKilled` right after it starts.
- **The first roll that enables it starts cold**, because the edges it replaces don't share their caches yet. The benefit starts with the next roll or restart.
- **It needs the natural-width cache**, which is on unless you [turned it off](#how-do-i-turn-off-the-natural-width-cache): with the cache off there is nothing to share.

To restrict the admin port to the release's own edges and your metrics scraper, also enable the NetworkPolicy. Customer traffic on port 8080 stays open:

```yaml
edge:
  warmStart:
    enabled: true
    networkPolicy:
      enabled: true
      metricsFrom:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
```

The edge reports how it went in `imageengine_edge_kvcache_bootstrap_total{result}` (`ok`, `partial`, `local_only`, `no_peer`, `incompatible`, `timeout`, `error`), `imageengine_edge_kvcache_bootstrap_entries` and `imageengine_edge_kvcache_sync_lag_seconds`.

## How long does the edge wait for a slow image?

On a cache miss the edge waits for your origin and for processing. The default is 75 seconds, after which it answers `504`:

```yaml
edge:
  env:
    EDGE_VARNISH_RESPONSE_TIMEOUT: "75"   # seconds to wait for Varnish's response headers
    # EDGE_REQUEST_TIMEOUT: "0"           # optional cap on the whole request, body included; 0 = off
```

The work is not cancelled when the edge gives up, so the image is usually cached for the next request. Whatever sits in front of the edge (load balancer, ingress, Gateway) must allow at least as long, or it cuts requests off first. The chart sets 75s on the `aws` preset's ALB Ingress and on its HTTPRoute; for anything else, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#504-gateway-timeout--very-slow-first-request).

## How do I control the edge access logs?

The edge proxy emits a structured JSON **access log** (one line per request). The sink is a single DSN, `EDGE_ACCESS_LOG_TARGET` (ADR 0008) — it governs the access log **only**; diagnostics always go to the pod's stderr regardless:

```yaml
edge:
  env:
    EDGE_ACCESS_LOG_TARGET: stdout   # stdout | stderr | none | tcp://host:port?format=ndjson|syslog
```

| Value    | Where access logs go                                                            |
| -------- | ------------------------------------------------------------------------------- |
| `stdout` | The pod's stdout — what you see in `kubectl logs deploy/...-edge`. **Default.** |
| `stderr` | The pod's stderr.                                                               |
| `none`   | Access logging is disabled entirely.                                             |
| `tcp://host:port?format=ndjson` | Streams newline-delimited JSON to a TCP collector (Vector / Logstash `json_lines` / Fluentd). |
| `tcp://host:port?format=syslog` | RFC-framed JSON to a syslog-speaking TCP listener, e.g. your own rsyslog/syslog-ng Service. |

The hostless values (`stdout`/`stderr`/`none`) may be written bare or with a trailing colon (`stdout` ≡ `stdout:`). This is why you see JSON lines on the edge pod's stdout out of the box: `EDGE_ACCESS_LOG_TARGET` defaults to `stdout`.

**Field schema — `EDGE_ACCESS_LOG_SCHEMA`.** Independent of the target above, this selects the record's *field set*:

| Value    | Fields                                                                          |
| -------- | ------------------------------------------------------------------------------- |
| `ecs`    | ECS-style record (`@timestamp`, `event.*`, `url.*`, `http.*`, plus an `imageengine.*` namespace) — recognized by Loki/Elastic/Datadog/OTel with no ImageEngine-specific config. **Default.** |
| `legacy` | The historical ie-varnish-logger field set. |

Leave the default `ecs` for new deployments; set `legacy` only if you already have pipelines built on the old field names. The two axes compose — e.g. `EDGE_ACCESS_LOG_SCHEMA: ecs` with `EDGE_ACCESS_LOG_TARGET: "tcp://collector:5140?format=ndjson"`.

**Which responses get a record.** With `ecs`, every response on the customer port gets one, including those the edge answers itself without asking the backend: `405` for a method other than GET, HEAD or OPTIONS, `403` for `/`, `401` for an IP address as the host, `429` for an engine over its quota, `412`, referrer `403`s, CORS preflights and edge WAF blocks. `legacy` keeps ie-varnish-logger's rule and logs only `200` responses the backend served.

**What an `ecs` record contains** (edge 4.14.0 and later; ECS 9.6.0). One record, pretty-printed:

```json
{
  "@timestamp": "2026-12-08T16:00:00.123Z",
  "ecs": { "version": "9.6.0" },
  "log": { "level": "info" },
  "event": { "kind": "event", "dataset": "imageengine.access", "category": ["web"], "type": ["access"],
             "action": "access", "outcome": "success", "duration": 155000000 },
  "service": { "name": "ie-edge", "version": "4.14.0", "environment": "production" },
  "host": { "name": "imageengine-edge-7c9f" },
  "url": { "domain": "images.example.com", "path": "/w_400/cat.jpg", "query": "x=1",
           "original": "/w_400/cat.jpg?x=1", "scheme": "https" },
  "client": { "ip": "203.0.113.7" },
  "user_agent": { "original": "Mozilla/5.0 ..." },
  "http": { "version": "1.1",
            "request": { "id": "6f1c2e0a-...", "method": "GET", "referrer": "https://www.example.com/", "bytes": 512 },
            "response": { "status_code": 200, "bytes": 18342, "body": { "bytes": 17911 } } },
  "trace": { "id": "4bf92f3577b34da6a3ce929d0e0e4736" },
  "span": { "id": "00f067aa0ba902b7" },
  "imageengine": {
    "cname": "images.example.com",
    "image_source": "processed-cached",
    "cache": { "frontend_hit": false },
    "osc": { "cache_result": "MISS" },
    "image": { "format": "avif", "resolution": "400x300", "bytes": 17911 },
    "origin": { "host": "origin.example.com", "format": "jpeg", "resolution": "1600x1200", "bytes": 90211,
                "status_code": 200, "reason": "OK" },
    "timing": { "fetch_ns": 110000000, "init_ns": 3000000, "process_ns": 42000000 },
    "wurfl": { "device_id": "apple_iphone_ver16" },
    "device": { "form_factor": "smartphone" },
    "response": { "cache_control": "max-age=86400", "content_encoding": "zstd" },
    "ttl": { "frontend_remaining_s": 82000, "initial_s": 86400 },
    "uas": { "matched": "naf=png;cpr=70" },
    "request_headers": { "Accept": "image/avif,image/webp,*/*" }
  }
}
```

| Field | Meaning |
| ----- | ------- |
| `@timestamp` | When the request reached the edge (UTC, milliseconds). |
| `event.duration` | Nanoseconds from then until the last byte of the response was written. |
| `event.outcome` | `failure` for a 4xx or 5xx response, else `success`, as in Elastic's nginx and Apache modules. |
| `service.*` | `ie-edge`, the edge version and the `ENVIRONMENT` setting; `service.name` matches the edge's traces and diagnostics. |
| `host.*`, `cloud.*` | The edge pod and, when known, its cloud provider and region. |
| `url.*` | The request as the client sent it. |
| `client.ip` | The client address the edge resolved; see [How do I preserve the client IP?](#how-do-i-preserve-the-client-ip). |
| `http.version` | The HTTP version of the connection that reached the edge. Behind a load balancer or Gateway that is their hop, not the browser's. |
| `http.request.id` | The `X-Request-Id` header when something in front of the edge sets one (Envoy Gateway and ingress-nginx do), to join their logs to this one. |
| `http.request.bytes` | The request as received: request line, headers and body. |
| `http.response.status_code` | The status the client received. |
| `http.response.bytes`, `.body.bytes` | The whole response and its body as sent (after compression). Header bytes are counted as HTTP/1.1 writes them, without chunk framing. |
| `trace.id`, `span.id` | The edge's server span, when tracing is on, to open the request's trace. |
| `imageengine.cname` | The engine the request was for. |
| `imageengine.cache.frontend_hit` | Whether Varnish served the response from its cache. |
| `imageengine.osc.cache_result` | `HIT` or `MISS` in the origin cache, on a Varnish miss only. |
| `imageengine.image_source` | `processed-cached`, `origin-cached` or `external`. |
| `imageengine.image.*`, `imageengine.origin.*` | Format, resolution and size of the image served and of the origin image. `origin.status_code` and `origin.reason` are the origin's answer to the fetch behind this image; a code below 100 is a fetch problem, such as a timeout, rather than an HTTP status. |
| `imageengine.timing.*` | Backend fetch, init and processing time, in nanoseconds. |
| `imageengine.wurfl.device_id`, `imageengine.device.form_factor` | The WURFL device detected. |
| `imageengine.response.*` | `Cache-Control` and `Content-Encoding` sent to the client. |
| `imageengine.ttl.*` | Seconds left on the Varnish object, and its TTL when stored (on a miss). |
| `imageengine.uas.matched` | The engine settings applied to the request. |
| `imageengine.cdn.*` | The CDN in front of ImageEngine (`input`), and `discovered: "true"` when the edge detected it from the request rather than from an `Imgeng-Inputcdn` header. |
| `imageengine.waf` | The edge WAF's decision, when a rule matched. |
| `imageengine.waf.profile.*` | The profile of forced directives that applied, for example to change the image for a robot: `id`, `mode` and `applied` (`false` in detect mode). |
| `imageengine.robot_family` | The kind of robot, such as `AI Trainer`, `AI Assistant` or `Spider`. Empty for a person and for a robot without a family. It is what the client says about itself: a robot that pretends to be a browser isn't found. |
| `imageengine.backend_status` | An error name from the backend, when it reports one. |
| `imageengine.request_headers` | The other request headers, without `Cookie`, `Authorization`, `Host`, `Cache-Control`, `Pragma`, conditional and forwarding headers. |
| `error.type`, `error.code`, `error.message` | Why a response of 400 or more failed (see below). |
| `imageengine.failed_stage` | Which tier failed or refused the request (see below). |

**Failures.** Every response of 400 or more names its cause, so you can count failures by reason and by tier without reading headers. For example, an origin that timed out:

```json
"error": { "type": "origin_timeout", "code": "3", "message": "context deadline exceeded" },
"imageengine": { "failed_stage": "origin", ... }
```

| `imageengine.failed_stage` | `error.type` | Meaning |
| -------------------------- | ------------ | ------- |
| `origin` | `origin_http_error` | Your origin answered with an error; `error.code` is its status and `error.message` its reason. |
| `origin` | `origin_timeout`, `origin_dns_error`, `client_error`, `origin_ip_not_valid`, `generic_error` | The fetch from your origin failed: timed out, its name did not resolve, the connection failed, it resolved to an address ImageEngine may not fetch from, or another fetch error. |
| `edge` | `method_not_allowed`, `root_url`, `invalid_host`, `loop_detected`, `invalid_request`, `referrer_denied`, `over_quota`, `waf` | The edge refused the request: a method other than GET, HEAD or OPTIONS; `/`; an IP address as the host; a request from ImageEngine itself; a request it could not parse; hotlink protection; quota; a WAF rule (`error.code` is the rule). |
| `edge` | `other_engine` | The URL names another engine than its own host. |
| `edge` | `license_missing`, `license_invalid`, `license_expired`, `license_feature_disabled` | There is no valid [license](LICENSING.md), or the engine uses a feature that it doesn't include. |
| `edge` | `fair_share`, `global_overload` | Admission control shed the request (one client's share, or the edge as a whole). |
| `varnish` | `upstream_timeout`, `upstream_unavailable`, `no_shards`, `backend_fetch_failed` | The edge did not get an answer from Varnish in time, could not reach it, had no Varnish shard up, or Varnish could not reach the backend. |
| `backend`, `fetch`, `process` | `backend_http_error`, `backend_timeout`, `no_origin_status`, `origin_queue_full`, `processor_error`, … | ImageEngine's backend tier failed; `error.code` is the status or fetcher code. |
| `client` | `client_closed` | The client went away before the response (status `499`, never sent). |

`origin` failures are your origin's; the other stages are ImageEngine's or a refusal by policy.

A record has only the fields it has data for. `@timestamp`, `event.*`, `url.*`, `http.*` and `imageengine.cname` are always there; a response the edge answers itself has none of the backend fields (`imageengine.image`, `.origin`, `.timing` and so on).

**Set `EDGE_ACCESS_LOG_TARGET: none` for high-traffic load tests and production** unless you are actually ingesting these logs somewhere. Access logs are one line per request, so at scale they add real I/O, CPU, and log-storage cost for no benefit if nothing is reading them. Logs are written asynchronously off a buffered channel — if the sink can't keep up (or a `tcp` collector is slow/unreachable), the `edge_access_log_dropped_total` Prometheus metric climbs, which is another signal to switch to `none`.

Notes: a malformed target fails edge startup, and a reachable-but-down `tcp` collector disables access logging with a warning (there is **no** stdout fallback, so a collector outage never floods the pod logs). This chart no longer bundles a syslog aggregator (ADR 0009) — a `tcp://…?format=syslog` target must point at your own syslog-speaking receiver. `otlp` is reserved for a future native OpenTelemetry Logs exporter.

**The origin fetcher has the same DSN + schema pair** for its per-fetch structured log:
`IE_ORIGINFETCHER_FETCH_LOG_TARGET` (same grammar as `EDGE_ACCESS_LOG_TARGET`, default `stdout`)
and `IE_ORIGINFETCHER_FETCH_LOG_SCHEMA` (`ecs` | `legacy`, default `ecs`).

## How does the edge load engine settings?

From the deployment's Controller. The Controller holds every engine's settings
(directives defaults, CORS, WAF settings and so on) and origin configuration
in the deployment's NATS. The edge loads them all at start and applies each
change as it happens, with no polling. You set them in the Controller's web UI, through its REST API
or MCP endpoint, or with a seed file. See
[CONTROLLER.md](CONTROLLER.md#configuring-your-engines).

## How do I control the edge WAF?

The edge checks every request against built-in rules before anything else
handles it: path traversal, null bytes, known exploit strings, oversized
requests, sensitive-file and admin-panel probes, scanner User-Agents, and SQL
injection, XSS and command-injection patterns. A blocked request gets `403`
(`414` or `431` for an oversized URI or headers) with an `imgeng-waf` header
naming the rule, and never reaches Varnish or your origin.

Two settings control it, both `enforce` by default:

```yaml
edge:
  env:
    EDGE_WAF_MAX_MODE: enforce      # off | detect | enforce; caps every rule
    EDGE_WAF_DEFAULT_MODE: enforce  # mode for engines without their own WAF settings
```

`detect` records what would have been blocked (in the edge metrics and access
log) without blocking, which is useful to check a new deployment's traffic.
`off` disables the WAF. Lowering `EDGE_WAF_MAX_MODE` is the only way to relax
the always-on rules, so keep it at `enforce` in production.

Engines can also carry URL rewrites and redirects in their WAF settings, and
URL compatibility: serving the image URLs of another image CDN. Each rewritten
or converted URL is checked again against the always-on rules and must stay on
the same engine, so neither can be used to get around the WAF. A third setting
caps both, separately from the rules:

```yaml
edge:
  env:
    EDGE_WAF_REWRITE_MAX_MODE: enforce  # off | detect | enforce
```

`detect` reports what each rewrite or conversion would have done and changes
nothing; `off` turns them all off. It also caps the profiles that change the
image for some robots
([below](#how-do-i-decide-what-robots-and-ai-may-do-with-my-images)). They run even when `EDGE_WAF_MAX_MODE` is
`off`.

**Long URLs.** URLs with more than 8,192 bytes, path and query together, are
refused with `414` (rule `uri-too-long`). Each engine can have its own limit, from
1,024 to 32,768 bytes: set "Longest URL" on the
engine's WAF tab, or run

```bash
kubectl -n imageengine exec deploy/<release>-imageengine-kube-controller -- \
  ie-controller engines waf rule images.example.com uri-too-long --set max_uri_length=16384
```

The built-in rules cost about 2 µs of CPU per request. The optional OWASP Core
Rule Set pack, enabled per engine, costs far more; see
[SIZING.md](SIZING.md#edge-waf-cpu) before enabling it on a busy engine.

## How do I keep the image URLs of another image CDN?

An engine can serve the URLs of Cloudflare, Cloudinary, Adobe Scene7, ImageKit, Akamai, Fastly or imgix, so a site can move to ImageEngine without changing its pages. The edge converts each URL into an ImageEngine one. One provider per engine can be on.

In the Controller's web UI, open the engine and select the provider on the **Rewrites** tab. The tab shows how the URLs are converted, lists the parameters that have no ImageEngine equivalent (they are ignored), and tests your own URLs before you save.

With the REST API, set `compat` in the engine's WAF section. A `PUT` replaces the whole section, so read it first and keep what is in it:

```bash
kubectl -n imageengine port-forward deploy/<release>-imageengine-kube-controller 8080:8080 &
ENGINE=http://localhost:8080/api/v1/engines/<delivery-address>

curl -s $ENGINE/waf
curl -s -X PUT $ENGINE/waf -H 'Content-Type: application/json' -H 'If-Match: *' \
  -d '{"compat": {"cloudinary": {"cloud_name": "<your-cloud-name>"}}}'
```

`EDGE_WAF_REWRITE_MAX_MODE` (above) caps it together with the URL rewrites.

## How do I decide what robots and AI may do with my images?

In the Controller's web UI, open the engine and its tab **Rights & Provenance**. Without these settings nothing changes.

| Part | What it does | Stops a robot? |
|---|---|---|
| AI policy | Says whether AI systems may use your images, in the response headers, in `robots.txt` and in the image files | No, it asks them |
| Copyright | Writes your notice, the creator and a link to your license into the images | No |
| robots.txt | The file for your image host, with your AI policy and your own lines | No, it asks them |
| Robots | For each kind of robot, such as AI trainers: allow, watch, change the image, or block | **Yes** |

- Robots are found by what they say about themselves. One that pretends to be a browser isn't found.
- A change of the AI policy or the copyright makes new images by itself. You don't need a purge, but the processor has more work until they are made.
- With REST, the settings are `usage_policy` and `image_rights` of the engine. `GET /api/v1/engines/{engine}/rights` shows everything that robots are told.

## How do I let visitors get originals or metadata?

Anybody can write `/pass_true` into an image URL to ask for the original file, or `/meta_true` for the image with its metadata. ImageEngine ignores both unless you allow them, because an original can have the full size, no watermark, and the place where a photo was taken.

In the Controller's web UI, each has a setting for the engine or for a path:

- **Let visitors request originals** (`allow_pass`). The original has all of its metadata.
- **Let visitors request metadata** (`allow_meta`).

If you only want ImageEngine to deliver originals or keep the metadata for everybody, you need neither. Use **Deliver originals** (`pass`) or the setting for camera data and GPS positions (`meta`), with a path if it isn't for all images.

When `/pass_true` or `/meta_true` is ignored, the visitor gets the normal image, and the response header `imgeng-warning` says so.

## How do I add a sidecar to the edge pod?

`edge.extraContainers` appends containers to every edge pod. A typical use is a metrics adapter that scrapes the edge's admin listener on `http://localhost:9464/metrics` and forwards the series to a system that does not scrape Prometheus. The list is rendered with `tpl`, so strings can reference chart values:

```yaml
edge:
  extraContainers:
    - name: metrics-adapter
      image: registry.example.com/metrics-adapter:1.0.0
      env:
        - name: SCRAPE_URL
          value: "http://localhost:9464/metrics"
        - name: REGION
          value: "{{ .Values.identity.region }}"
        - name: POD_NAME
          valueFrom:
            fieldRef: { fieldPath: metadata.name }
      resources:
        requests: { cpu: 10m, memory: 32Mi }
        limits: { memory: 64Mi }
  # Only needed when the sidecar image is outside secrets.imagePullSecretName's registry.
  extraImagePullSecrets:
    - my-registry-pull
```

A sidecar shares the edge pod's lifecycle, so it scales with `edge.replicaCount` and each copy sees exactly one edge. If the namespace has a ResourceQuota, give the sidecar requests and limits and grow the quota to match.

## How do I use an existing ServiceAccount for the Controller?

Set `controller.serviceAccount.name` to a ServiceAccount in the release namespace. Leave it empty to use the namespace default. Only the Controller Deployment uses this setting; the bootstrap Job keeps its own ServiceAccount. The chart grants no permissions to the supplied account, and the Controller still disables Kubernetes API token automounting.

## How do I give the fetcher a cloud identity?

By default the fetcher pods run as the namespace's `default` ServiceAccount. To bind a cloud workload identity (EKS IRSA or Pod Identity, AKS Workload Identity, GKE Workload Identity) to the fetcher alone, give it its own ServiceAccount:

```yaml
fetcher:
  serviceAccount:
    create: true      # default false
    name: ""          # default "<release fullname>-fetcher"; with create: false, an existing ServiceAccount to use
    annotations: {}   # for example eks.amazonaws.com/role-arn
    automountServiceAccountToken: false   # the fetcher doesn't call the Kubernetes API
  podLabels: {}       # for example azure.workload.identity/use: "true"
  extraVolumes: []    # extra pod volumes, for example a projected token or a CA bundle
  extraVolumeMounts: []
```

`podLabels` are added to the chart's own `app`, `tier` and `app.kubernetes.io/instance` labels; setting one of these there fails the install, because the Deployment selector and the NATS NetworkPolicy depend on them. `extraVolumes` and `extraVolumeMounts` are standard Kubernetes `volumes` and `volumeMounts` entries.

The origin fetcher of this chart version, 1.37.0, doesn't read origins with such an identity yet. Private buckets need keys: see the next question.

## How do I fetch images from a private bucket?

Enter the bucket as the origin of an engine, `s3://<bucket>/<path>` or `wasabi://<bucket>/<path>`. Its keys go into a Secret with the name `ie-kube-fetcher`, in the namespace of the release, not into the Controller:

```bash
kubectl -n imageengine create secret generic ie-kube-fetcher \
  --from-literal=AWS_KEY=<access-key-id> \
  --from-literal=AWS_SECRET=<secret-access-key>
```

For Wasabi, the names are `WASABI_KEY` and `WASABI_SECRET`. The Secret can have all four.

- The origin fetcher uses the Secret when it exists. There is nothing to set in your values.
- It reads the keys when it starts. After you create or change the Secret, restart it: `kubectl -n imageengine rollout restart deploy/<release>-imageengine-kube-fetcher`.
- **There is one pair of keys for all `s3://` origins, and one for all `wasabi://` origins,** whatever the engine. Give it read access (`s3:GetObject`) to your origin buckets and nothing else.
- The fetcher reads Azure Blob Storage and Google Cloud Storage only through their web addresses (`https://`).

## How do I serve private sites and private origins?

ImageEngine Kube runs in your network, so neither the site nor its images have to be on the public internet. The two are independent of each other:

- **A private site:** only your own network can reach the edge.
- **A private origin:** the fetcher gets the original images from a server with a private address.

### A private site

Give the edge an address inside your network, and point the site's image hostname to it in your internal DNS. With `service.type: LoadBalancer`, ask your provider for an internal load balancer:

```yaml
service:
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-scheme: internal      # AWS
    # service.beta.kubernetes.io/azure-load-balancer-internal: "true"  # Azure
    # networking.gke.io/load-balancer-type: "Internal"                 # GKE
```

Or set `service.type: ClusterIP` and use an ingress controller or a Gateway that is internal. Nothing has to connect to the cluster from the internet. For a cluster without any internet access, see [Air-gapped install](AIR_GAPPED.md).

### A private origin

By default the fetcher refuses origins with a private or reserved address, such as `10.0.0.0/8`, `172.16.0.0/12` and `192.168.0.0/16`. Otherwise a redirect or a DNS record could lead it to services inside your network. Allow the addresses of your origins:

```yaml
fetcher:
  env:
    IE_ORIGINFETCHER_ALLOWED_PRIVATE_NETWORKS: "10.20.0.15/32,10.30.8.0/24"
```

- The value is a list of IP addresses and CIDR ranges, IPv4 or IPv6, separated by commas. For a single address, `10.20.0.15/32` and `10.20.0.15` mean the same. For IPv6 it is `/128`. Hostnames aren't accepted, and the fetcher doesn't start with an invalid entry.
- **Allow as little as possible.** The list applies to every engine of the installation. Prefer single addresses to a whole network.
- **An origin that the image URL names needs more.** When an engine lets a URL name another origin (`https://<engine>/https://media.internal/photo.jpg`), a private one must also be in the engine's list of allowed hosts, in the Controller under **Other origins**. A host there stands for the usual port: 80 for `http`, 443 for `https`. Add any other port, such as `media.internal:8443`. An empty list allows public origins only.
- After you remove a host from that list, [purge](CONTROLLER.md#purges) its images. Those that are in a cache are delivered until they expire.
- When the origin's hostname has several addresses, allow all of them. The fetcher refuses the origin if one is not allowed.
- **For an origin in the same cluster, allow the ClusterIP of its Service,** not the addresses of its pods. The hostname resolves to the ClusterIP. For a headless Service, it resolves to the pods, so allow their range.
- Public origins work as before, whatever the list says.
- Some addresses are never an origin, also when the list has them: loopback and link-local addresses, and those of the cloud providers' metadata services, such as `169.254.169.254`.
- The Services of this release are never an origin either. The chart gives the fetcher their names. To add others, such as your own apps, list them in `fetcher.env.IE_ORIGINFETCHER_INTERNAL_SERVICES`: `host`, `host:port`, an IP address or a CIDR range, separated by commas. Your list is added to the chart's.
- Leave `IE_ORIGINFETCHER_IP_VALIDATION_ENABLED` on. Without it, the fetcher can reach nearly everything that its pod can reach.

A refused origin is answered with `502` and `x-origin-status: 5`, and `x-origin-reason` names the address. For an origin that the URL names and the list of allowed hosts doesn't, the status is `6`, as for a hostname that doesn't exist. The fetcher's log has a line `origin refused` with the reason.

### Restricting the fetcher with a NetworkPolicy

The list is a check in the fetcher itself. A NetworkPolicy makes the cluster enforce the same limit, and also limits the ports. The fetcher is the only component that connects to origins, so one egress policy on its pods is enough. The chart doesn't create it, because only you know your origins. This example is for a release named `imageengine-kube` in the namespace `imageengine`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: imageengine-kube-fetcher-egress
  namespace: imageengine
spec:
  podSelector:
    matchLabels:
      app: imageengine-kube
      tier: fetcher
      app.kubernetes.io/instance: imageengine-kube
  policyTypes: [Egress]
  egress:
    # DNS.
    - ports:
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
    # This release's object storage cache and NATS. The fetcher needs both.
    - to:
        - podSelector:
            matchLabels:
              app: imageengine-kube
              tier: object-storage
              app.kubernetes.io/instance: imageengine-kube
      ports:
        - port: 8000
    - to:
        - podSelector:
            matchLabels:
              app: imageengine-kube
              tier: nats
              app.kubernetes.io/instance: imageengine-kube
      ports:
        - port: 4222
    # Your private origins outside the cluster.
    - to:
        - ipBlock:
            cidr: 10.20.0.15/32
      ports:
        - port: 443
    # A private origin in this cluster: its pods, and the port of the pods.
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: my-media-library
          podSelector:
            matchLabels:
              app.kubernetes.io/name: my-media-library
      ports:
        - port: 8080
    # Public origins. Leave this out if all of yours are private.
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16]
      ports:
        - port: 80
        - port: 443
```

- **An origin needs both:** an entry in `IE_ORIGINFETCHER_ALLOWED_PRIVATE_NETWORKS` and a rule in the policy. An origin that only the policy blocks times out, and is answered with `502` and `x-origin-status: 1`.
- **For an origin in the same cluster, the two differ:** the list has the ClusterIP of its Service, but the policy selects its pods.
- **Restart the fetcher after you change the policy:** `kubectl -n imageengine rollout restart deploy/imageengine-kube-fetcher`. A connection that is already open can otherwise stay in use.
- Add a rule for each other address that you have configured, such as an OpenTelemetry collector or an HTTP proxy. Add an `ipBlock` for `::/0`, with your private ranges under `except`, if the fetcher gets to origins over IPv6.
- The cluster's network plugin has to support NetworkPolicies. Some ignore them without a warning, so test with an origin that must not be reachable.

## How do I split the frontend and backend across clusters?

By default the chart deploys the whole pipeline (edge → varnish → backend →
{fetcher | processor | OSC}) as one release — this is the normal deployment and
what most installs want. You can instead split it into two independently
deployable tiers and run them as separate releases, e.g. regional frontend
points-of-presence in front of one central backend stack:

```yaml
# Frontend-only release (edge + Varnish); points Varnish at a remote backend LB
frontend:
  enabled: true
backendStack:
  enabled: false
varnish:
  ieBackends: "ie-backend.us-east.internal.example.com"   # required here
```

```yaml
# Backend-only release (backend + fetcher + processor + OSC + app worker); publishes the backend
frontend:
  enabled: false
backendStack:
  enabled: true
backend:
  service:
    type: LoadBalancer        # keep it PRIVATE — see the security note in TOPOLOGIES.md
    loadBalancerSourceRanges:
      - 10.0.0.0/8
```

At least one tier must be enabled. A backend `LoadBalancer` serves every
engine's images without the edge's WAF and admission control, over plain HTTP,
so it **must** be private or source-range restricted. The full story — the multi-region diagram, how
`ieBackends` is resolved, health-check and failure behavior, the same-cluster
two-release pattern, and ready-to-use example values files — is in
[TOPOLOGIES.md](TOPOLOGIES.md).

## How do I configure the edge Service?

The chart exposes its edge pods via a single Service whose type you control. The default is `LoadBalancer`, which works out of the box on every supported managed-Kubernetes provider:

```yaml
service:
  type: LoadBalancer       # or ClusterIP, or NodePort
  port: 80
  annotations: {}
  loadBalancerSourceRanges: []
  externalTrafficPolicy: ""
```

Pick one of three exposure modes:

- **`type: LoadBalancer`** (default): the cloud LB controller provisions a public IP and traffic flows directly into the chart. Use `service.annotations` for cloud-LB-specific tuning (LB name, NLB type, ACL annotations, etc. — see your provider doc ([AWS](providers/AWS.md), [Azure](providers/AZURE.md), [DigitalOcean](providers/DIGITALOCEAN.md), [GKE](providers/GKE.md), [Linode](providers/LINODE.md), or [self-managed](providers/CUSTOM.md)) for the right keys).
- **`type: ClusterIP`**: the Service is reachable only inside the cluster. Pair this with `ingress.enabled: true` or `httpRoute.enabled: true` (below) so an ingress controller or Gateway you've installed handles external traffic. Common for bare metal / on-prem and for installs that want hostname-based routing or TLS at the ingress layer.
- **`type: NodePort`**: opens a port on every node. Useful for environments without a LB controller and without an ingress installed; rarely the right answer in production.

`loadBalancerSourceRanges` is a CIDR allowlist (only respected when `type: LoadBalancer`). Empty = open to the world.

`externalTrafficPolicy: Local` preserves the client source IP at the cost of uneven distribution across nodes. The default (`""` / `Cluster`) gives smoother load distribution but rewrites source IPs. On `gke` and `azure`, leaving it empty with a LoadBalancer sets `Local` (see the next section).

## How do I preserve the client IP?

The edge's fair-share admission control keys on the client IP (together with device form factor and browser family), so one heavy client is throttled before it can crowd out everyone else. The access log records it too. If the IP is lost, every visitor looks like your load balancer or node: they all share one fair-share bucket, and `imageengine_edge_clients_tracked` stays near the number of nodes.

How the edge learns the IP depends on what sits in front of it. `clientIP.mode: auto` (the default) picks from your `provider`, `service.type` and `ingress.enabled`:

| How traffic reaches the edge | `auto` resolves to | What the chart configures |
|---|---|---|
| `ingress.enabled: true` or `httpRoute.enabled: true` | `forwardedFor` | The edge trusts only the `X-Forwarded-For` entries your ingress controller or Gateway (and any L7 load balancer in front of it) appended: 1 hop, or 2 for GCE ingress. |
| LoadBalancer on `aws`, `digitalocean`, `linode` | `proxyProtocol` | The provider's PROXY protocol annotation on the edge Service, and the edge reads the header. |
| LoadBalancer on `gke`, `azure` | `direct` | `externalTrafficPolicy: Local`, and the edge uses the connection's source address. Their standard load balancers do not send PROXY headers. |
| Anything else (`custom`, NodePort, ClusterIP) | `direct` | The edge uses the connection's source address. |

`auto` needs edge 4.10.0 or later; with an older `images.edge` it stays `legacy`. Set the mode yourself when your setup differs from the table:

```yaml
clientIP:
  mode: forwardedFor     # auto | proxyProtocol | forwardedFor | direct | legacy
  forwardedHops: 2       # e.g. a CDN or L7 load balancer in front of your ingress controller
```

- **`proxyProtocol`**: the load balancer prepends the client's address to each TCP connection, and the edge reads it. `clientIP.proxyProtocol.policy: optional` (default) also serves connections without a header, which some load balancers' health checks are; `required` refuses them. On providers without a preset annotation, add your load balancer's own annotation to `service.annotations`.
- **`forwardedFor`**: the client is the entry `forwardedHops` from the right of `X-Forwarded-For`, so anything a client put in the header itself is skipped. Count one hop per proxy that appends to the header between the client and the edge: Traefik, Envoy Gateway and the AWS ALB append one each; GCE ingress and the GKE Gateway controller two. If you front the ingress with an L7 load balancer or CDN, add one for it. If the proxies' addresses are known and stable, `clientIP.trustedProxies` (CIDRs) replaces the hop count: the header is then used only from those peers, and the client is its rightmost entry outside them. The ingress controller or Gateway must itself see the client's address, or it appends a node IP: give its own Service `externalTrafficPolicy: Local`, or enable PROXY protocol between its load balancer and it (for Traefik, the provider's annotation on its Service plus `proxyProtocol.trustedIPs` on its entry points; for Envoy Gateway, the annotation in the `EnvoyProxy`'s `envoyService.annotations` plus `proxyProtocol` in a `ClientTrafficPolicy`).
- **`direct`**: the edge ignores forwarded headers and uses the connection's source address. That is the client only when nothing in between rewrites it, which in Kubernetes usually means `externalTrafficPolicy: Local`.
- **`legacy`**: the edge's behaviour before 4.10.0: the leftmost `X-Forwarded-For` entry, which is whatever the client sent unless a proxy overwrites the header. Only for setups that rely on it.

> **Moving an existing install to `proxyProtocol`.** The load balancer starts sending PROXY headers as soon as the Service annotation changes, but edge pods are replaced one at a time, and an edge that does not expect a header answers 400. Upgrade in two steps: first with `clientIP.proxyProtocol.annotateService: false` (every edge pod then accepts headers, and still serves plain connections), and once the rollout finishes, again with it back at `true`. A fresh install needs neither step.

Two things keep a forged client address out:

- **With `ingress.enabled` or `httpRoute.enabled`, set `service.type: ClusterIP`.** If the edge Service is also a LoadBalancer, clients can reach the edge without passing through the ingress controller or Gateway and send whatever `X-Forwarded-For` they like.
- **With `proxyProtocol`, block the Service's NodePorts on your nodes.** A LoadBalancer Service also opens a NodePort on every node. Where nodes have public IPs, a client connecting to a NodePort directly can send its own PROXY header, and after kube-proxy rewrites the source the edge cannot tell it from the load balancer. Allow the NodePort range (30000-32767 by default) only from the load balancer, with your provider's firewall or security group.

To check what the edge is doing, read `imageengine_edge_client_ip_resolutions_total{result}` from the edge metrics port (9464). `remote_addr` and `forwarded` are normal. A steady rate of `short_forwarded`, `untrusted_peer` or `invalid_forwarded` means `forwardedHops` or `trustedProxies` does not match the path your traffic takes. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#every-client-shares-one-fair-share-bucket).

## How do I name or annotate the cloud LoadBalancer?

Put the provider's annotations directly under `service.annotations`. Each provider doc lists the keys for that provider; for example on AWS:

```yaml
service:
  type: LoadBalancer
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-name: my-imageengine-lb
    service.beta.kubernetes.io/aws-load-balancer-type: external
    service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
```

…or on DigitalOcean:

```yaml
service:
  type: LoadBalancer
  annotations:
    service.beta.kubernetes.io/do-loadbalancer-name: my-imageengine-lb
    service.beta.kubernetes.io/do-loadbalancer-size-unit: "2"
```

## How do I add an Ingress in front of the Service?

Set `ingress.enabled: true` and provide hostnames. This works alongside any `service.type` — typically you'd pair it with `service.type: ClusterIP` (so external traffic only enters via the ingress controller), but you can also stack an Ingress on top of a LoadBalancer Service if you want both paths.

```yaml
service:
  type: ClusterIP

ingress:
  enabled: true
  className: traefik                # leave empty for the provider preset or the cluster's default IngressClass
  hosts:
    - images.example.com
    - images-staging.example.com
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt-prod
  tls:
    - secretName: images-example-com-tls
      hosts:
        - images.example.com
        - images-staging.example.com
```

The Ingress is rendered by [templates/ingress.yaml](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/templates/ingress.yaml) and routes all hosts to the edge Service. Provider-specific TLS guidance is in your provider doc.

Which controller serves the Ingress:

- `ingress.className`, when you set it.
- Otherwise the provider preset, on platforms that ship their own controller: `alb` on `aws`, `gce` on `gke`.
- Otherwise the chart sets no class, and the cluster's default IngressClass serves the Ingress. `kubectl get ingressclass` shows which one that is, if any (the one annotated `ingressclass.kubernetes.io/is-default-class: "true"`). With no default and no `className`, no controller picks the Ingress up.

The chart doesn't install a controller. ingress-nginx was retired upstream in March 2026, so for a new cluster pick a maintained one, such as [Traefik](https://doc.traefik.io/traefik/), or route through a Gateway (next section).

## How do I route through a Gateway (Gateway API)?

If your cluster runs a Gateway API implementation (Envoy Gateway, Cilium, Istio, Traefik, or the GKE or DOKS Gateway controllers), the chart can attach an `HTTPRoute` to your Gateway instead of creating an Ingress. The chart creates only the route. The Gateway, its listeners and their TLS certificates stay yours.

```yaml
service:
  type: ClusterIP             # the Gateway is the only way in

httpRoute:
  enabled: true
  parentRefs:
    - name: my-gateway
      namespace: gateway
      sectionName: https      # optional: attach to one listener only
  hostnames:
    - images.example.com      # empty: every hostname the listener accepts
```

- The listener must allow routes from the release's namespace (`allowedRoutes.namespaces` on the Gateway).
- `clientIP.mode: auto` resolves to `forwardedFor` with one hop, which matches Gateways that append the client's address to `X-Forwarded-For`, such as Envoy Gateway. The GKE Gateway controller's load balancer appends two entries, like GCE ingress, so set `clientIP.forwardedHops: 2` there.
- The Gateway must see the client's address itself. Behind a cloud load balancer that usually means PROXY protocol between them (see [How do I preserve the client IP?](#how-do-i-preserve-the-client-ip)).
- The cluster needs the Gateway API CRDs (`gateway.networking.k8s.io/v1`), which every implementation installs or documents.
- The route's rule sets `timeouts.request: 75s` (`httpRoute.timeouts.request`), to match how long the edge waits for a cache miss; some Gateways default far lower (Envoy Gateway: 15s). Set it to `""` to use your Gateway's default. Route timeouts need Gateway API v1.2 or later.

To check the route, run `kubectl get httproute <release>-httproute -o yaml`: `status.parents` should show `Accepted: True` and `ResolvedRefs: True` for your Gateway.

## How do I serve HTTP/3?

HTTP/3 is a protocol between your clients and your TLS terminator, and nowhere else. The terminator is whatever you put in front of the edge: a CDN, a cloud L7 load balancer, or an ingress controller or gateway in your cluster. Behind it, from the terminator to the edge and between ImageEngine Kube's own components, the chart sets the protocols, and there is nothing to configure. The edge Service takes plain HTTP on port 80.

HTTP/3 runs over QUIC on UDP port 443. Every hop between the client and the terminator therefore has to carry UDP, and the terminator still has to learn each client's real IP address. That is easy when the terminator sits in front of the cluster, and hard when it sits inside the cluster behind a cloud load balancer.

### Why it is hard behind a cloud load balancer

- **Fair-share admission loses the client IP.** This is the main problem. The edge's fair-share admission keys on the client IP (see [How do I preserve the client IP?](#how-do-i-preserve-the-client-ip)). Over TCP, the cloud load balancer sends a PROXY header with the client's address. Over UDP most load balancers can't, and QUIC terminators don't read PROXY headers anyway. Unless the load balancer passes the client's source address through unchanged and the terminator's Service uses `externalTrafficPolicy: Local`, the terminator sees the load balancer's or a node's address and appends that to `X-Forwarded-For`. Every HTTP/3 visitor then shares one fair-share bucket, so throttling meant for one heavy client hits all of them, and the access log loses their addresses. Browsers switch to HTTP/3 once it is advertised, so this can quickly become most of your traffic.
- **TCP and UDP on the same port.** Clients find HTTP/3 through an `Alt-Svc` response header that, in practice, points at the same host and port they used for TCP. The terminator's Service needs both `443/TCP` and `443/UDP` on one IP address, which not every cloud controller can provision.
- **It is advertised before it works.** Terminators send `Alt-Svc: h3=":443"; ma=86400` on TCP responses as soon as HTTP/3 is enabled, whether or not UDP reaches them. Browsers fall back to TCP, but they remember the advertisement for a day and keep retrying it. The same happens if you move a hostname to a load balancer without UDP. Enable HTTP/3 only after UDP works end to end (for example `curl --http3-only` against the load balancer's address).
- **Connection migration needs a QUIC-aware load balancer.** QUIC connections can survive a change of client address, such as moving from Wi-Fi to mobile data. A load balancer that hashes on address and port sends the moved connection to a different pod, which drops it, and the client reconnects. This does no harm, but it removes one of HTTP/3's benefits.

### Recommended: terminate HTTP/3 at a CDN or L7 load balancer

A CDN or cloud L7 load balancer that supports HTTP/3 talks HTTP/3 to clients and adds the client's address to `X-Forwarded-For` before forwarding over TCP. On the cluster side, use `clientIP.mode: forwardedFor` and count one more hop for the CDN, or list its egress ranges in `clientIP.trustedProxies` (see [How do I preserve the client IP?](#how-do-i-preserve-the-client-ip)).

### Terminating HTTP/3 at an ingress controller or gateway in your cluster

You need all of these:

- An ingress controller or Gateway that terminates QUIC, such as Envoy Gateway (`http3` in a `ClientTrafficPolicy`). Check your controller's documentation; many don't offer HTTP/3.
- A cloud load balancer that carries UDP 443 next to TCP 443 on the same address and keeps the client's source address on UDP. The terminator's Service needs `externalTrafficPolicy: Local`.
- The terminator seeing the real client address on both TCP and UDP, so the edge can use `clientIP.mode: forwardedFor` for both.

Check the result before you rely on it. With HTTP/3 traffic flowing, `imageengine_edge_clients_tracked` should be far above your node count (see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#every-client-shares-one-fair-share-bucket)).

### Provider support

We test each provider's load balancer against the requirements above. Providers not listed have not been tested yet. A CDN or L7 load balancer in front of the cluster works on every provider.

| Provider | HTTP/3 at an ingress controller or gateway in the cluster | Why |
|---|---|---|
| `linode` | Not supported | NodeBalancers carry UDP only on Premium NodeBalancers, as a beta feature Akamai enables per account, and can't send PROXY headers over UDP. One Service can't carry TCP and UDP on the same port. See [providers/LINODE.md](providers/LINODE.md#http3). |

## How do I use my own image-pull secret name?

If your org's convention has you naming it something other than `ie-kube-image-pull`:

```yaml
secrets:
  imagePullSecretName: "my-organization-pull"
```

You're still responsible for creating the secret with `kubectl create secret docker-registry`. The chart only references it by name.

If the cluster can pull every image without the shared Secret, including the
bootstrap Job's image, set `secrets.imagePullSecretName` to `""`. The chart
then omits `imagePullSecrets` from the pod specs. If you set
`edge.extraImagePullSecrets`, the edge pod still lists those Secrets in order.
Leaving `secrets.imagePullSecretName` out keeps the `ie-kube-image-pull` default.

## How do I tag traffic with my deployment identity?

Set your deployment identity under `identity:`. These labels flow into stats, logs, traces, and Sentry (as ECS `service.*` / `cloud.*` / `host.*`) so you can slice telemetry by deployment:

```yaml
identity:
  environment: production   # single source of truth: also drives Sentry env + OTel deployment.environment
  deploy: blue
  region: us-east-1
  availabilityZone: us-east-1a
  # product / hostId default to imageengine / k8s-pod
  # provider — follows the top-level `provider` unless set here
  # hostname / hostType / hostImage — optional host.* labels
```

The keys are friendly camelCase names; the chart maps each to the env var the binaries read (`environment` → `ENVIRONMENT`, `availabilityZone` → `AZ`, `hostId` → `HOST_ID`, …). `environment` is the single source of truth for the deployment environment (logs `service.environment`, every component's Sentry env, and OTel `deployment.environment`). `provider` lives at the top level because it also selects infra presets; the provider label follows it unless you override `identity.provider`. For an arbitrary env var on one component, use `<component>.env`.

## How do I send errors to my own Sentry?

```yaml
sentry:
  FRONTEND_DSN: "https://...@sentry.example.com/1"
  BACKEND_DSN: "https://...@sentry.example.com/2"
  FETCHER_DSN: "https://...@sentry.example.com/3"
  PROCESSOR_DSN: "https://...@sentry.example.com/4"
  OSC_DSN: "https://...@sentry.example.com/5"
  CONTROLLER_DSN: "https://...@sentry.example.com/6"
```

Empty values disable Sentry reporting for that component.

## How do I enable distributed tracing (OpenTelemetry)?

Tracing is **opt-in and disabled by default** (ADR 0007). When off, every component runs a no-op tracer with zero overhead and no egress. ImageEngine is trace-store-agnostic: it emits standard OTLP and does **not** bundle or require a collector or backend — you point it at your own.

```yaml
otel:
  enabled: true
  # OTLP/gRPC endpoint. Leave empty to rely on the OpenTelemetry Operator's
  # cluster-wide injection (or the SDK default, localhost:4317).
  endpoint: "http://otel-collector.observability:4317"
  env:
    # ~1-5% is typical in production; non-prod can stay at 100% (the default).
    OTEL_TRACES_SAMPLER: parentbased_traceidratio
    OTEL_TRACES_SAMPLER_ARG: "0.05"
```

This flips on the `*_OTEL_ENABLED` flag for the six Go components (edge, backend, fetcher, processor, OSC and the Controller), so one client request stitches `edge → backend → {OSC, fetcher, processor}` into a single trace. Varnish is a pure cache and is not instrumented — it passes trace context through on a miss.

`deployment.environment` is set for you from `identity.environment`, so traces are tagged with your environment out of the box. Everything under `otel.env` is passed through verbatim as SDK-native `OTEL_*` vars (sampler, resource attributes, etc.); set your own `OTEL_RESOURCE_ATTRIBUTES` there to override the default. `otel.env` follows the same scalar-or-map convention as a component's `env` (see [Sourcing an env var from a Secret or ConfigMap](#sourcing-an-env-var-from-a-secret-or-configmap)), so a hosted collector's credential can come from a Secret rather than being inlined:

```yaml
otel:
  enabled: true
  endpoint: "https://otlp.example.com:4317"
  env:
    OTEL_EXPORTER_OTLP_HEADERS:
      secretKeyRef:
        name: otel-collector-auth
        key: headers
```

### Restricting OTLP egress with a NetworkPolicy

If your cluster runs a **default-deny egress** posture, enable the bundled NetworkPolicy so the pods can reach your collector:

```yaml
otel:
  enabled: true
  networkPolicy:
    enabled: true
    otlpPort: 4317   # OTLP/gRPC default
```

**Only enable this in a cluster that already has default-deny egress** with separate policies for the pods' other traffic (origins, OSC and NATS). The policy does not select NATS, which sends no traces. Kubernetes egress policies are additive, but a pod flips to "deny everything else" the moment *any* egress policy selects it — so if this were the only egress policy on these pods it would break them. In a cluster with no NetworkPolicies at all, leave it disabled (the default).

## How do I pin pods to specific nodes?

Every component supports the standard Kubernetes scheduling primitives:

```yaml
processor:
  nodeSelector:
    node-pool: cpu-optimized
  tolerations:
    - key: workload
      operator: Equal
      value: imageengine
      effect: NoSchedule
  affinity:
    podAntiAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100
          podAffinityTerm:
            topologyKey: kubernetes.io/hostname
            labelSelector:
              matchLabels:
                app: imageengine-kube
                tier: processor
```

`nodeSelector`, `tolerations`, and `affinity` are available on `edge`, `varnish`, `backend`, `fetcher`, `processor`, and `objectStorageCache`.

In a mixed-architecture cluster you don't need to pin anything, because every image is multi-arch. To keep a component on your arm64 pool anyway (for example, so the processor always gets the better price/performance nodes), select on the standard architecture label:

```yaml
processor:
  nodeSelector:
    kubernetes.io/arch: arm64
```

The chart already adds a soft `topologySpreadConstraint` per component so replicas spread across nodes when possible.

## How do I enable Green Web Foundation carbon.txt?

If you've registered your infrastructure with the [Green Web Foundation](https://www.thegreenwebfoundation.org/) and have a verification hash:

```yaml
edge:
  carbontxt:
    enabled: true
    hash: "GWF-..."
    content: |
      [upstream]
      providers = [
          { domain='your-cloud-provider.com', service = 'vps' },
      ]
      [org]
      credentials = [
          { domain = 'your-domain.com', doctype = 'webpage', url = "https://your-domain.com/sustainability/" },
      ]
```

If `content:` is empty, the edge falls back to its built-in carbon.txt. **Use your own hash** — using another organization's hash falsely attributes your traffic to their infrastructure.

## Component env vars

The bottom of every component block in [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml) is an `env:` map. Anything you put there is injected as an env var on every container of that component:

```yaml
processor:
  env:
    IE_PROCESSOR_PROCESSINGTHREADS_PER_CORE: "1.5"
    IE_PROCESSOR_VIPS_DISC_THRESHOLD: "5g"

fetcher:
  env:
    IE_ORIGINFETCHER_FETCHER_THREADS_FOR_DOMAIN: "400"

backend:
  env:
    IE_BACKEND_LOGLEVEL: "INFO"
```

The inline comments of [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml) describe the env vars that you are most likely to need.

### Sourcing an env var from a Secret or ConfigMap

An `env` entry can be either a **scalar** (rendered as the variable's `value:`) or a
**map** (rendered verbatim as the variable's `valueFrom:`). That lets you pull any
custom env var from a Kubernetes Secret, ConfigMap, or the pod's own metadata
instead of inlining it in `values.yaml` — never commit a secret in plaintext:

```yaml
edge:
  env:
    # Scalar -> value:
    EDGE_LOGLEVEL: "info"
    # Map -> valueFrom.secretKeyRef (pull a secret you created out-of-band)
    EDGE_SENTRY_DSN:
      secretKeyRef:
        name: ie-kube-sentry
        key: DSN
    # Map -> valueFrom.configMapKeyRef
    EDGE_WAF_DEFAULT_MODE:
      configMapKeyRef:
        name: edge-tuning
        key: wafDefaultMode
    # Map -> valueFrom.fieldRef (Downward API)
    EDGE_POD_IP:
      fieldRef:
        fieldPath: status.podIP
```

This is the mechanism behind the `<<SECRET: <secret-name>.<key>>` placeholders
you'll see in the commented-out examples in [`values.yaml`](https://github.com/imgeng/imageengine-kube-helm/blob/main/charts/imageengine-kube/values.yaml)
(e.g. `IE_ORIGINFETCHER_AWS_ACCESS_KEY_ID: "<<SECRET: ie-kube-fetcher.AWS_KEY>>"`). To use one,
replace the placeholder with a `secretKeyRef` map as shown above — `<<SECRET: ie-kube-fetcher.AWS_KEY>>`
means "the `AWS_KEY` key of the `ie-kube-fetcher` Secret." The chart references these
Secrets by name; you are responsible for creating them in the install namespace
(see [REQUIREMENTS.md](REQUIREMENTS.md)).

The whole map value is passed straight through to the container's `valueFrom:`, so
any field Kubernetes accepts there works — including `optional: true` on a
`secretKeyRef`/`configMapKeyRef` if the source may not exist.

### Overriding a variable the chart already sets

Defining a variable in `env` that the chart also emits would produce a duplicate
name, which breaks `helm upgrade`. Two classes of built-in therefore step aside
when you define them yourself, so you can redefine them freely:

- Anything the chart reads out of one of **its own Secrets** — each component's NATS password, and the fetcher's
  `ie-kube-fetcher` cloud-storage credentials. Override these to keep the value
  in a Secret you name yourself.
- Anything the chart **derives from a single values key** — `*_SENTRY_DSN`,
  `*_SENTRY_ENV`, `*_NATS_URL`, `*_NATS_USER`, `*_CONTROLLER_URL`, `APP_ENV`,
  `OSC_FS_STORAGE_PATH`, the OSC server's `OSC_MAX_INFLIGHT`,
  `OSC_ADMISSION_WAIT`, `OSC_MAX_OBJECT_BYTES` and `OSC_JOURNAL_SYNC_INTERVAL`
  (under `objectStorageCache.env`), and the OSC cache cleaner's
  `OSC_EXPIRER_MAX_IOPS` and `OSC_EXPIRER_MAX_MIBPS` (under
  `objectStorageCache.expirer.env`). The cleaner can't redefine `OSC_MAX_TTL`
  or `OSC_FS_STORAGE_PATH`: it takes the server's.

Everything else the chart computes **structurally** must not be redefined: in-cluster
service URLs, bind addresses, the `OSC{N}_HOST` shard list, `COMPONENT`, the
deployment identity vars (`ENVIRONMENT`, `PROVIDER`, `REGION`, `AZ`, `DEPLOY`,
`PRODUCT`, `HOST_*`), and the OTel enable flags.

## Next

- [SIZING.md](SIZING.md) — how to choose the right values for your traffic volume.
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — when an override produces an unexpected result.
- Your provider doc for cloud-specific overrides (LB type, ingress controller, TLS): [AWS](providers/AWS.md), [Azure](providers/AZURE.md), [DigitalOcean](providers/DIGITALOCEAN.md), [GKE](providers/GKE.md), [Linode](providers/LINODE.md), [self-managed](providers/CUSTOM.md).
