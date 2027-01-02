#!/usr/bin/env python3
"""Check the security and wiring invariants of a rendered chart.

Used by scripts/test-charts.sh on every value set:

    check-render.py --chart imageengine-kube --set full render.yaml

The release is "t" in namespace "ie", as test-charts.sh renders it. Prints
each broken invariant and exits 1 if there is any.
"""

import argparse
import os
import re
import sys

import yaml

RELEASE = "t"

# The operator interfaces of the Controller listen on 127.0.0.1:8080. No
# Service, Ingress or route may lead to that port.
OPERATOR_PORT = 8080
# The Controller ports a Service may publish.
CONTROLLER_PUBLISHABLE = {"internal", "link", 8081, 8443}

# The only buckets a component role may write (imageengine-lib
# ielib/configfeed/PERMISSIONS.md); neither holds configuration.
KV_WRITERS = {
    "backend": ("$KV.ie_app_budget.>",),
    "appworker": ("$KV.ie_app_leases.>", "$KV.ie_app_budget.>"),
}

# JetStream get and watch only. A KV write would be a publish to $KV.ie_license.
LICENSE_READ = {
    "$JS.API.STREAM.INFO.KV_ie_license",
    "$JS.API.CONSUMER.CREATE.KV_ie_license.>",
    "$JS.API.CONSUMER.DELETE.KV_ie_license.*",
    "$JS.API.DIRECT.GET.KV_ie_license.>",
    "$JS.FC.KV_ie_license.>",
}

# The component pods of the imageengine-kube chart, by tier label, and the
# NATS role each connects as.
COMPONENT_ROLES = {
    "edge": "edge", "backend": "backend", "object-storage": "osc", "app-worker": "appworker",
    "processor": "processor", "fetcher": "fetcher", "varnish": "varnish",
}

# The components that only send their status, by tier, with the prefix of their
# NATS settings. NATS lets them publish ie.status.<role>.* and nothing else, and
# they start without NATS and without a password.
STATUS_ONLY = {"processor": "IE_PROCESSOR", "fetcher": "IE_ORIGINFETCHER", "varnish": "VARNISH"}

# The first Controller whose bootstrap command makes a NATS password for each of
# these roles. The chart refuses an earlier one (imageengine.minimumController).
# A tag that is not a plain version is not checked.
BOOTSTRAP_ROLES = (({"processor", "fetcher", "varnish"}, (1, 5, 0)),)

# Required startup settings and the Controller addresses for cold-start snapshots.
REQUIRED_ENV = {
    "edge": ["EDGE_NATS_URL", "EDGE_NATS_PASSWORD", "EDGE_CONTROLLER_URL"],
    "backend": ["IE_BACKEND_NATS_URL", "IE_BACKEND_NATS_PASSWORD", "IE_BACKEND_CREDENTIAL_KEYS_DIR", "IE_BACKEND_CONTROLLER_URL"],
    "object-storage": ["OSC_NATS_URL", "OSC_NATS_PASSWORD"],
    "app-worker": ["IE_APPWORKER_NATS_URL", "IE_APPWORKER_NATS_PASSWORD", "IE_PROCESSOR_URL", "OSCCLIENT_SRV_NAME"],
}
# The pods that work with the accounts of apps (docs/APPS.md), by the prefix of
# these settings (the app worker reads them under the backend's names): each opens and seals with the credential keys, tells an app
# where to get its key, and mounts the keys the operator supplies.
APP_CREDENTIAL_PREFIXES = {"controller": "IE_CONTROLLER", "backend": "IE_BACKEND", "app-worker": "IE_BACKEND"}
# The values key of each component tier, as imageengine.removedEnv names it.
VALUES_KEY = {"edge": "edge", "backend": "backend", "object-storage": "objectStorageCache", "app-worker": "appWorker"}
# The component tiers each topology runs (by test value set; any other set
# runs the full topology).
TOPOLOGY_TIERS = {
    "frontend-only": {"edge"},
    "backend-only": {"backend", "object-storage", "app-worker"},
}
# Pull Secret cases in tests/accepted/: names for every pod, then edge-only
# names in the order they must follow the shared one.
PULL_SECRETS = {
    "no-pull-secret": ([], []),
    "custom-pull-secret": (["mirror-pull"], ["sidecar-pull"]),
    "edge-pull-secrets-only": ([], ["first-pull", "second-pull"]),
}
# Readiness answers 503 until the configuration has arrived; liveness never
# depends on NATS. (path, port) of each.
READINESS = {"edge": ("/health", 9464), "backend": ("/api/v1/health", 8000), "app-worker": ("/api/v1/health", "metrics")}
LIVENESS = {"edge": ("/livez", 9464), "backend": ("/api/v1/live", 8000), "app-worker": ("/api/v1/live", "metrics")}

# The pods an app's NetworkPolicy selects (docs/APPS.md): each carries app,
# tier and app.kubernetes.io/instance.
APP_PEER_TIERS = {"processor", "app-worker", "controller"}
# The app worker's own settings (the binary's full list): any other
# IE_APPWORKER_* is one it does not read. It has no tracing and no Controller
# address: it reads the app lists from NATS only.
APPWORKER_SETTINGS = {
    "IE_APPWORKER_NATS_URL", "IE_APPWORKER_NATS_USER", "IE_APPWORKER_NATS_PASSWORD",
    "IE_APPWORKER_METRICS_ADDR", "IE_APPWORKER_LOGLEVEL", "IE_APPWORKER_CONCURRENCY",
    "IE_APPWORKER_HOOK_TIMEOUT_MAX", "IE_APPWORKER_RESPONSE_MAX_BYTES",
    "IE_APPWORKER_METADATA_VALUE_MAX_BYTES", "IE_APPWORKER_METADATA_PATCH_MAX_BYTES",
    "IE_APPWORKER_SHUTDOWN_TIMEOUT", "IE_APPWORKER_SENTRY_DSN", "IE_APPWORKER_SENTRY_ENV",
    "IE_APPWORKER_TRANSFORM_CONCURRENCY", "IE_APPWORKER_TRANSFORM_TIMEOUT_MAX",
    "IE_APPWORKER_TRANSFORM_RESPONSE_MAX_BYTES", "IE_APPWORKER_MAX_PIXELS",
    "IE_APPWORKER_FAILURE_TTL", "IE_APPWORKER_MAX_CALLS_PER_APP",
}
# The object storage cache client's settings, which the app worker takes from
# the backend.
OSC_CLIENT_ENV = (
    "OSCCLIENT_SRV_NAME", "OSCCLIENT_HASH", "IE_OSC_URL", "IE_OSC_TIMEOUT", "IE_OSC_MAX_CONN",
    "OSCCLIENT_SRV_PORTNAME", "OSCCLIENT_MAINDOMAIN", "OSCCLIENT_ENVCONFIG",
)
APPWORKER_SHUTDOWN_DEFAULT = 25.0
# The backend's direct API (uploads): no authentication, so only its own
# ClusterIP Service may publish it, and no Ingress or route may lead to it.
DIRECT_PORTS = {"direct", 9190}
# The backend's metrics port also serves its administrative routes.
BACKEND_ADMIN_PORTS = {"metrics", 9464}

# The object storage cache's cleaner (OSC 5): its container, command,
# liveness endpoint (path, port) and the binary's own I/O budget, which the
# chart gives a provider without a preset.
EXPIRER_CONTAINER = "osc-expirer"
EXPIRER_COMMAND = ["/u/apps/site/bin/osc-expirer"]
EXPIRER_LIVENESS = ("/healthz", "expirer-metrics")
EXPIRER_BUDGET = {"maxIOPS": ("OSC_EXPIRER_MAX_IOPS", 100), "maxMiBps": ("OSC_EXPIRER_MAX_MIBPS", 4)}
# The OSC_* settings each OSC 5 binary reads (cmd/osc, cmd/osc-expirer: the
# full lists). A container may render no other OSC_* variable.
OSC_SERVER_SETTINGS = {
    "OSC_BIND_HOSTPORT", "OSC_METRICS_ADDR", "OSC_LOGLEVEL", "OSC_MAX_TTL", "OSC_APP_METADATA_RETENTION", "OSC_MAXTHREADS",
    "OSC_MEMLIMIT_RATIO", "OSC_FS_STORAGE_PATH", "OSC_FS_STORAGE_SHARD_PATH_DEPTH",
    "OSC_APPMETA_MAX_VALUE_BYTES", "OSC_APPMETA_MAX_BYTES", "OSC_STEPSNAPSHOT_MAX_BYTES",
    "OSC_SENTRY_DSN", "OSC_SENTRY_ENV", "OSC_NATS_URL", "OSC_NATS_USER", "OSC_NATS_PASSWORD",
    "OSC_PURGE_REPLAY_MARGIN", "OSC_BAN_SAVE_WINDOW", "OSC_BAN_FLOOR_POLL",
    "OSC_MAX_OBJECT_BYTES", "OSC_MAX_INFLIGHT", "OSC_ADMISSION_WAIT", "OSC_JOURNAL_SYNC_INTERVAL",
    "OSC_STATSD_ENABLE", "OSC_STATSD_SYSLOG_ADDRESS", "OSC_STATSD_SYSLOG_FACILITY",
    "OSC_STATSD_SYSLOG_PRIORITY", "OSC_STATSD_SAMPLE_RATE", "OSC_STATSD_MIDDLEWARE_DATA_INTERVAL",
    "OSC_OTEL_ENABLED",
}
EXPIRER_SETTINGS = {
    "OSC_LOGLEVEL", "OSC_MAX_TTL", "OSC_APP_METADATA_RETENTION", "OSC_MEMLIMIT_RATIO",
    "OSC_EXPIRER_GRACE", "OSC_EXPIRER_SECOND_CHANCE", "OSC_EXPIRER_SAFETY_WALK_INTERVAL",
    "OSC_EXPIRER_MAX_IOPS", "OSC_EXPIRER_MAX_MIBPS", "OSC_EXPIRER_METRICS_ADDR",
    "OSC_FS_STORAGE_PATH", "OSC_FS_DISK_FREE_LIMIT_PERC", "OSC_FS_DISK_FREE_TARGET_PERC",
    "OSC_FS_INODE_FREE_LIMIT_PERC", "OSC_FS_INODE_FREE_TARGET_PERC",
    "OSC_SENTRY_DSN", "OSC_SENTRY_ENV",
}
# Read by both: the same value in both containers, unless the test set's
# objectStorageCache.expirer.env sets it (it can't set the ones in
# EXPIRER_MUST_AGREE; the chart refuses them there).
EXPIRER_SHARED = OSC_SERVER_SETTINGS & EXPIRER_SETTINGS
EXPIRER_MUST_AGREE = ("OSC_MAX_TTL", "OSC_APP_METADATA_RETENTION", "OSC_FS_STORAGE_PATH")
# The server's limits from values (objectStorageCache.<key>), unless its env
# sets the variable.
OSC_TUNING = {
    "maxInflight": "OSC_MAX_INFLIGHT", "admissionWait": "OSC_ADMISSION_WAIT",
    "maxObjectBytes": "OSC_MAX_OBJECT_BYTES", "journalSyncInterval": "OSC_JOURNAL_SYNC_INTERVAL",
}
# On SIGTERM the server waits this long (--api-shutdown-timeout) for the
# requests in flight before it closes the expiry journal.
OSC_SHUTDOWN_TIMEOUT = 60
OSC_PROBE = ("/api/v1/health", 8000)

# Release addresses that belong to the frontend or to the backend stack.
FRONTEND_ADDRESSES = ["-edge", "-varnish"]
BACKEND_ADDRESSES = ["-backend", "-osc", "-fetcher", "-processor"]


def load(path):
    with open(path) as f:
        return [d for d in yaml.safe_load_all(f) if d]


def pod_spec(doc):
    kind = doc.get("kind")
    if kind in ("Deployment", "StatefulSet", "Job", "DaemonSet"):
        return doc["spec"]["template"]["spec"], doc["spec"]["template"]["metadata"].get("labels", {})
    return None, None


def containers(spec):
    return (spec.get("initContainers") or []) + (spec.get("containers") or [])


def env_of(container):
    return container.get("env") or []


def secret_refs(spec):
    """(env var name, secret name, key) for every secretKeyRef in the pod."""
    out = []
    for c in containers(spec):
        for e in env_of(c):
            ref = (e.get("valueFrom") or {}).get("secretKeyRef")
            if ref:
                out.append((e["name"], ref.get("name"), ref.get("key")))
    return out


def secret_volumes(spec):
    return {v["secret"]["secretName"] for v in spec.get("volumes") or [] if "secret" in v}


def all_strings(obj):
    if isinstance(obj, str):
        yield obj
    elif isinstance(obj, dict):
        for k, v in obj.items():
            yield from all_strings(k)
            yield from all_strings(v)
    elif isinstance(obj, list):
        for v in obj:
            yield from all_strings(v)


def removed_env(chart):
    """imageengine.removedEnv of the chart's _helpers.tpl, or None."""
    path = os.path.join(os.path.dirname(__file__), "..", "charts", chart, "templates", "_helpers.tpl")
    with open(path) as f:
        text = f.read()
    m = re.search(r'{{- define "imageengine.removedEnv" -}}\n(.*?){{- end -}}', text, re.S)
    return yaml.safe_load(m.group(1)) if m else None


def chart_values(chart):
    path = os.path.join(os.path.dirname(__file__), "..", "charts", chart, "values.yaml")
    with open(path) as f:
        return yaml.safe_load(f) or {}


def http_probe(probe):
    get = (probe or {}).get("httpGet") or {}
    return get.get("path"), get.get("port")


GO_DURATION_UNITS = {"ns": 1e-9, "us": 1e-6, "\u00b5s": 1e-6, "ms": 1e-3, "s": 1.0, "m": 60.0, "h": 3600.0}


def go_duration_seconds(text):
    """A Go duration ("25s", "1m30s") in seconds, or None."""
    text = str(text).strip()
    if text == "0":
        return 0.0
    parts = re.findall(r"([0-9]+(?:\.[0-9]+)?)(ns|us|\u00b5s|ms|s|m|h)", text)
    if not parts or "".join(n + u for n, u in parts) != text:
        return None
    return sum(float(n) * GO_DURATION_UNITS[u] for n, u in parts)


def selects(selector, labels):
    return bool(selector) and all(labels.get(k) == v for k, v in selector.items())


def check_license_mount(docs, workloads, secret, problem):
    if secret and any(d.get("kind") == "Secret" and d["metadata"]["name"] == secret for d in docs):
        problem("the chart must not create the license Secret")
    directory = "/etc/imageengine/license"
    volume = {"name": "license", "secret": {
        "secretName": secret, "optional": True, "defaultMode": 0o440,
        "items": [{"key": "license", "path": "license"}],
    }}
    mount = {"name": "license", "mountPath": directory, "readOnly": True}
    path = {"name": "IE_CONTROLLER_LICENSE_FILE", "value": directory + "/license"}
    for d, spec, labels in workloads:
        name = d["metadata"]["name"]
        enabled = secret and labels.get("tier") == "controller"
        if enabled and not (spec.get("securityContext") or {}).get("fsGroup"):
            problem("%s: the non-root Controller needs fsGroup to read the 0440 license" % name)
        if secret and any(ref == secret for _, ref, _ in secret_refs(spec)):
            problem("%s reads the license Secret through an environment variable" % name)
        volumes = [v for v in spec.get("volumes") or []
                   if v["name"] == "license" or (secret and (v.get("secret") or {}).get("secretName") == secret)]
        if volumes != ([volume] if enabled else []):
            problem("%s: unexpected or missing license Secret projection" % name)
        for c in containers(spec):
            expected = enabled and c["name"] == "controller"
            # The file path is the only licensing setting; no inline token or tier.
            license_env = [e for e in env_of(c) if "LICENSE" in e["name"]]
            mounts = [m for m in c.get("volumeMounts") or [] if m["name"] == "license" or m["mountPath"] == directory]
            if license_env != ([path] if expected else []) or mounts != ([mount] if expected else []):
                problem("%s/%s: unexpected license file or mount (requires a directory, no subPath)" % (name, c["name"]))


def license_subject(subject):
    if "license" in subject or "ie_meta" in subject:
        return True
    # A broader grant such as ie.> or $JS.API.DIRECT.GET.*.> also counts.
    prefix = re.split(r"[*>]", subject, maxsplit=1)[0]
    return any(s.startswith(prefix) for s in LICENSE_READ | {"ie.license.", "$KV.ie_license."})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--chart", required=True)
    ap.add_argument("--set", required=True)
    ap.add_argument("render")
    args = ap.parse_args()

    docs = load(args.render)
    problems = []

    def problem(msg):
        problems.append(msg)

    fullname = "%s-%s" % (RELEASE, args.chart)
    controller_pods = []
    workloads = []
    for d in docs:
        spec, labels = pod_spec(d)
        if spec is None:
            continue
        workloads.append((d, spec, labels))
        if labels.get("tier") == "controller":
            controller_pods.append((d, spec, labels))

    if not controller_pods:
        problem("no Controller workload rendered")

    values_path = os.path.join(os.path.dirname(__file__), "..", "tests", "values", args.chart, args.set + ".yaml")
    test_values = {}
    if os.path.exists(values_path):
        with open(values_path) as f:
            test_values = yaml.safe_load(f) or {}
    check_license_mount(docs, workloads, (test_values.get("controller") or {}).get("licenseSecret"), problem)

    # The Controller alone manages ie_license. A fleet link never gives
    # components access to the global Controller's NATS.
    nats_configs = [d["data"]["nats.conf"] for d in docs
                    if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-nats-config")]
    if len(nats_configs) != 1:
        problem("expected one NATS configuration")
    workload_tiers = {labels.get("tier") for _, _, labels in workloads}
    expected_users = {"controller"}
    if args.chart == "imageengine-kube":
        expected_users.update({"edge", "backend", "osc"})  # Present even in split releases.
        expected_users.update(COMPONENT_ROLES[t] for t in workload_tiers & COMPONENT_ROLES.keys())
    for conf in nats_configs:
        users = re.findall(r'\{user: ([^,]+),', conf)
        if sorted(users) != sorted(expected_users):
            problem("NATS users %s, want %s" % (sorted(users), sorted(expected_users)))
        if not re.search(r'user: controller, password: \$NATS_PASSWORD_CONTROLLER, permissions: \{\s*publish: ">"\s*subscribe: ">"\s*\}\}', conf):
            problem("NATS Controller cannot manage ie_license")

    # The Controller: operator listener on loopback, never a container port.
    for d, spec, labels in controller_pods:
        for c in containers(spec):
            for p in c.get("ports") or []:
                if p.get("containerPort") == OPERATOR_PORT:
                    problem("%s declares container port %d" % (d["metadata"]["name"], OPERATOR_PORT))
            for e in env_of(c):
                if e["name"] == "IE_CONTROLLER_OPERATOR_ADDR" and not str(e.get("value", "")).startswith("127.0.0.1:"):
                    problem("%s: IE_CONTROLLER_OPERATOR_ADDR is %r, not loopback" % (d["metadata"]["name"], e.get("value")))
            names = [e["name"] for e in env_of(c)]
            if c["name"] == "controller" and "IE_CONTROLLER_OPERATOR_ADDR" not in names:
                problem("%s: IE_CONTROLLER_OPERATOR_ADDR is not set" % d["metadata"]["name"])
            for e in env_of(c):
                if "value" in e and e["value"] == "" and e["name"].startswith("IE_CONTROLLER_"):
                    problem("%s: %s is set but empty (it would replace the binary's default)" % (d["metadata"]["name"], e["name"]))

    # No Service leads to the operator port; a Service selecting the
    # Controller publishes only its internal or link port.
    services = {}
    for d in docs:
        if d.get("kind") != "Service":
            continue
        name = d["metadata"]["name"]
        services[name] = d
        sel = d["spec"].get("selector") or {}
        for p in d["spec"].get("ports") or []:
            if p.get("port") == OPERATOR_PORT or p.get("targetPort") == OPERATOR_PORT:
                if any(selects(sel, labels) for _, _, labels in controller_pods):
                    problem("Service %s publishes port %d of the Controller" % (name, OPERATOR_PORT))
            if any(selects(sel, labels) for _, _, labels in controller_pods):
                if p.get("targetPort") not in CONTROLLER_PUBLISHABLE:
                    problem("Service %s publishes Controller port %r" % (name, p.get("targetPort")))

    # Ingresses and routes: any backend that is a Controller Service must be
    # the link.
    controller_services = {
        n for n, s in services.items()
        if any(selects(s["spec"].get("selector") or {}, labels) for _, _, labels in controller_pods)
    }
    for d in docs:
        if d.get("kind") == "Ingress":
            for rule in d["spec"].get("rules") or []:
                for path in (rule.get("http") or {}).get("paths") or []:
                    svc = path["backend"]["service"]
                    if svc["name"] in controller_services and svc["port"].get("name") != "link":
                        problem("Ingress %s leads to Controller Service %s port %s" % (d["metadata"]["name"], svc["name"], svc["port"]))
        if d.get("kind") == "HTTPRoute":
            for rule in d["spec"].get("rules") or []:
                for ref in rule.get("backendRefs") or []:
                    if ref.get("name") in controller_services:
                        problem("HTTPRoute %s leads to Controller Service %s" % (d["metadata"]["name"], ref["name"]))

    if args.set in ("no-pull-secret", "custom-pull-secret"):
        # Exercise the hook and the pods with optional sidecars as well.
        expected = {"bootstrap", "controller", "nats", "metrics-exporter"}
        if args.chart == "imageengine-kube":
            expected |= {"app-worker", "backend", "edge", "sidecar", "fetcher", "object-storage-cache",
                         "osc-expirer", "processor", "varnish"}
        missing = expected - {c["name"] for _, spec, _ in workloads for c in containers(spec)}
        if missing:
            problem("missing containers in pull Secret test: %s" % sorted(missing))

    for d, spec, labels in workloads:
        name = d["metadata"]["name"]
        tier = labels.get("tier")
        is_controller = tier == "controller"
        is_bootstrap = labels.get("app.kubernetes.io/component") == "controller-bootstrap"

        if args.set in PULL_SECRETS:
            shared, extra = PULL_SECRETS[args.set]
            want = [{"name": n} for n in shared + (extra if tier == "edge" else [])]
            if want and spec.get("imagePullSecrets") != want:
                problem("%s: imagePullSecrets is %r, want %r" % (name, spec.get("imagePullSecrets"), want))
            if not want and "imagePullSecrets" in spec:
                problem("%s: imagePullSecrets must be omitted" % name)

        # Configuration comes from the Controller's own store: no pod gets the
        # API key, the emitter or the API URL.
        for env_name, secret, key in secret_refs(spec):
            if secret == "ie-kube-api-key":
                problem("%s gets the API key (%s)" % (name, env_name))
        for c in containers(spec):
            for e in env_of(c):
                n = e["name"]
                if "EMITTER" in n or n.endswith("_API_KEY") or n.endswith("_API_URL") or "COREAPI" in n:
                    problem("%s has %s" % (name, n))
        if "ie-kube-api-key" in secret_volumes(spec):
            problem("%s mounts the API key" % name)

        # The credential-key Secret, and the mounted keys of apps: the
        # Controller, the backend and the app worker only.
        vols = secret_volumes(spec)
        for v in vols:
            if v.endswith("-credential-keys") or v in ("my-credential-keys", "my-app-keys"):
                if tier not in ("controller", "backend", "app-worker"):
                    problem("%s mounts the credential Secret %s" % (name, v))
        # The whole NATS auth Secret: the Controller only.
        for v in vols:
            if v.endswith("-nats-auth") or v == "my-nats-auth":
                if not is_controller:
                    problem("%s mounts the whole NATS auth Secret %s" % (name, v))

        # Accounts of apps: the credential keys, the address of the exchange
        # (with the namespace, because an app may run in another one), and the
        # operator's own keys in all three pods or in none.
        if args.chart == "imageengine-kube" and tier in APP_CREDENTIAL_PREFIXES and args.set != "frontend-only":
            prefix = APP_CREDENTIAL_PREFIXES[tier]
            own_env = {e["name"]: e.get("value") for c in containers(spec) for e in env_of(c)}
            mounts = {m.get("mountPath"): m.get("name") for c in containers(spec) for m in c.get("volumeMounts") or []}
            names = {v["name"]: v["secret"]["secretName"] for v in spec.get("volumes") or [] if "secret" in v}
            keys_dir = own_env.get(prefix + "_CREDENTIAL_KEYS_DIR")
            if not (names.get(mounts.get(keys_dir)) or "").endswith("credential-keys"):
                problem("%s: no credential-key Secret mounted at %s_CREDENTIAL_KEYS_DIR %r" % (name, prefix, keys_dir))
            want = "http://%s-backend-direct.ie.svc:9190/api/v1/app-credentials" % fullname
            if own_env.get(prefix + "_APP_CREDENTIALS_URL") != want:
                problem("%s: %s_APP_CREDENTIALS_URL is %r, want %r" % (name, prefix, own_env.get(prefix + "_APP_CREDENTIALS_URL"), want))
            app_keys = names.get(mounts.get(own_env.get(prefix + "_APP_CREDENTIALS_DIR")))
            if app_keys != ("my-app-keys" if args.set == "seed-file" else None):
                problem("%s: mounts the keys of apps from %r" % (name, app_keys))
            for v in spec.get("volumes") or []:
                if v["name"] == "app-credentials" and v["secret"].get("optional") is not True:
                    problem("%s: a missing Secret with the keys of apps would keep it from starting" % name)

        # Each component gets only its own NATS password.
        if tier in COMPONENT_ROLES:
            role = COMPONENT_ROLES[tier]
            own = False
            for env_name, secret, key in secret_refs(spec):
                if secret and (secret.endswith("-nats-auth") or secret == "my-nats-auth"):
                    if key != role:
                        problem("%s gets the NATS password of role %s" % (name, key))
                    else:
                        own = True
            if not own:
                problem("%s gets no NATS password" % name)
            # Its NATS and Controller addresses are this release's.
            for c in containers(spec):
                for e in env_of(c):
                    if e["name"].endswith("_NATS_URL") and e.get("value") != "nats://%s-nats:4222" % fullname:
                        problem("%s: %s is %r, not this release's NATS" % (name, e["name"], e.get("value")))
                    if e["name"].endswith("_CONTROLLER_URL") and e.get("value") != "http://%s-controller:8081" % fullname:
                        problem("%s: %s is %r, not this release's Controller" % (name, e["name"], e.get("value")))
                    if e["name"].endswith("_NATS_USER") and e.get("value") != role:
                        problem("%s: %s is %r, not %r" % (name, e["name"], e.get("value"), role))
        if tier in STATUS_ONLY:
            nats_env = {e["name"]: e for c in containers(spec) for e in env_of(c) if "NATS" in e["name"]}
            want = {STATUS_ONLY[tier] + "_NATS_" + s for s in ("URL", "USER", "PASSWORD")}
            if set(nats_env) != want:
                problem("%s: NATS settings %s, want %s" % (name, sorted(nats_env), sorted(want)))
            ref = ((nats_env.get(STATUS_ONLY[tier] + "_NATS_PASSWORD") or {}).get("valueFrom") or {}).get("secretKeyRef") or {}
            if ref.get("optional") is not True:
                problem("%s: a missing password for its status would keep it from starting" % name)

        # NATS: passwords as Secret references only.
        if tier == "nats":
            for c in containers(spec):
                for e in env_of(c):
                    if e["name"].startswith("NATS_PASSWORD_") and "value" in e:
                        problem("%s: %s is inline" % (name, e["name"]))

        if is_bootstrap and spec.get("automountServiceAccountToken") is not True:
            problem("%s: the bootstrap Job needs its service account token" % name)

    # No ConfigMap carries a password.
    for d in docs:
        if d.get("kind") == "ConfigMap":
            for s in all_strings(d.get("data") or {}):
                for line in s.splitlines():
                    if "password" in line.lower() and "$NATS_PASSWORD_" not in line and not line.strip().startswith("#"):
                        problem("ConfigMap %s has a password line: %s" % (d["metadata"]["name"], line.strip()))

    # The edge, the backend and the object storage cache: the settings they
    # need, none they no longer read, probes that never restart a pod waiting
    # for its configuration, and surge-only rollouts.
    if args.chart == "imageengine-kube":
        removed = removed_env(args.chart)
        if not removed:
            problem("imageengine.removedEnv not found in _helpers.tpl")
            removed = {"keys": {}, "prefixes": {}}
        tiers = workload_tiers & set(REQUIRED_ENV)
        want = TOPOLOGY_TIERS.get(args.set, set(REQUIRED_ENV))
        if tiers != want:
            problem("component tiers %s, want %s" % (sorted(tiers), sorted(want)))
        topology = {"frontend-only": "frontend", "backend-only": "backend"}.get(args.set, "full")
        for d, spec, labels in controller_pods:
            actual = [e.get("value") for c in containers(spec) for e in env_of(c) if e["name"] == "IE_CONTROLLER_TOPOLOGY"]
            if actual != [topology]:
                problem("%s: Controller topology %s, want %s" % (d["metadata"]["name"], actual, topology))
        for d, spec, labels in workloads:
            name = d["metadata"]["name"]
            tier = labels.get("tier")
            if tier not in REQUIRED_ENV:
                continue
            main = [c for c in spec.get("containers") or [] if (c.get("env") or [])]
            env = {e["name"]: e for c in main for e in env_of(c)}
            for n in REQUIRED_ENV[tier]:
                e = env.get(n)
                if not e or (not e.get("value") and not e.get("valueFrom")):
                    problem("%s: required %s is missing or empty" % (name, n))
            vkey = VALUES_KEY[tier]
            gone = set((removed["keys"].get(vkey) or {}).keys())
            prefixes = removed["prefixes"].get(vkey) or []
            for n in env:
                if n in gone or any(n.startswith(p) for p in prefixes):
                    problem("%s: renders %s, a setting it no longer reads" % (name, n))
            if tier in READINESS:
                for c in main:
                    if http_probe(c.get("readinessProbe")) != READINESS[tier]:
                        problem("%s: readiness probe is %r, want %r" % (name, http_probe(c.get("readinessProbe")), READINESS[tier]))
                    for kind in ("livenessProbe", "startupProbe"):
                        if c.get(kind) and http_probe(c[kind]) == READINESS[tier]:
                            problem("%s: %s on the readiness endpoint %r" % (name, kind, READINESS[tier]))
                    if http_probe(c.get("livenessProbe")) != LIVENESS[tier]:
                        problem("%s: liveness probe is %r, want %r" % (name, http_probe(c.get("livenessProbe")), LIVENESS[tier]))
                if d.get("kind") == "Deployment":
                    ru = ((d["spec"].get("strategy") or {}).get("rollingUpdate") or {})
                    if ru.get("maxUnavailable") != 0:
                        problem("%s: maxUnavailable is %r, want 0 (a new pod waits for its configuration)" % (name, ru.get("maxUnavailable")))

    if args.chart == "imageengine-kube":
        # Stable labels on the pods an app lets in.
        for d, spec, labels in workloads:
            tier = labels.get("tier")
            if tier in APP_PEER_TIERS:
                for k, v in (("app", "imageengine-kube"), ("tier", tier), ("app.kubernetes.io/instance", RELEASE)):
                    if labels.get(k) != v:
                        problem("%s: pod label %s is %r, want %r" % (d["metadata"]["name"], k, labels.get(k), v))

        # The app worker: only settings the binary reads, the backend's cache
        # client, a grace period longer than its shutdown bound, and no way to
        # the Controller's internal listener (it has no use for it).
        backend_env = {}
        processor_env = {}
        for d, spec, labels in workloads:
            if labels.get("tier") == "backend":
                backend_env = {e["name"]: e for c in containers(spec) for e in env_of(c)}
            if labels.get("tier") == "processor":
                processor_env = {e["name"]: e for c in containers(spec) for e in env_of(c)}
        for d, spec, labels in workloads:
            if labels.get("tier") != "app-worker":
                continue
            name = d["metadata"]["name"]
            env = {e["name"]: e for c in containers(spec) for e in env_of(c)}
            for n in env:
                if n.startswith("IE_APPWORKER_") and n not in APPWORKER_SETTINGS:
                    problem("%s: renders %s, which the app worker does not read" % (name, n))
                if "OTEL" in n or n.endswith("_CONTROLLER_URL"):
                    problem("%s: renders %s; the app worker has no tracing and no Controller address" % (name, n))
            for n in OSC_CLIENT_ENV:
                if n in backend_env and n not in env:
                    problem("%s: no %s, which the backend has" % (name, n))
            for n in ("OSCCLIENT_SRV_NAME", "OSCCLIENT_HASH"):
                if n in backend_env and env.get(n) != backend_env[n]:
                    problem("%s: %s is %r, the backend's is %r" % (name, n, env.get(n), backend_env[n]))
            # A transform job's returned image is held to the Processor's
            # pixel limit.
            pmax = (processor_env.get("IE_PROCESSOR_HOOK_MAX_PIXELS") or {}).get("value")
            wmax = (env.get("IE_APPWORKER_MAX_PIXELS") or {}).get("value")
            if pmax is not None and wmax != pmax:
                problem("%s: IE_APPWORKER_MAX_PIXELS is %r, the Processor's IE_PROCESSOR_HOOK_MAX_PIXELS is %r" % (name, wmax, pmax))
            raw = (env.get("IE_APPWORKER_SHUTDOWN_TIMEOUT") or {}).get("value")
            bound = go_duration_seconds(raw) if raw else APPWORKER_SHUTDOWN_DEFAULT
            grace = spec.get("terminationGracePeriodSeconds")
            if bound is None:
                problem("%s: IE_APPWORKER_SHUTDOWN_TIMEOUT %r does not parse" % (name, raw))
            elif not isinstance(grace, int) or grace <= bound:
                problem("%s: terminationGracePeriodSeconds is %r, not longer than the %gs shutdown bound" % (name, grace, bound))
            for c in spec.get("containers") or []:
                if http_probe(c.get("startupProbe")) != LIVENESS["app-worker"]:
                    problem("%s: startup probe is %r, want %r" % (name, http_probe(c.get("startupProbe")), LIVENESS["app-worker"]))

        # The license snapshot uses the existing internal Service, only from
        # this release's edge and backend. The app worker has NATS read access only.
        snapshot_tiers = tiers & {"edge", "backend"}
        controller = "%s-controller" % fullname
        service = (services.get(controller) or {}).get("spec") or {}
        if controller not in controller_services or service.get("type") != "ClusterIP" or not any(
            p.get("port") == 8081 and p.get("targetPort") == "internal" for p in service.get("ports") or []
        ):
            problem("no internal Controller snapshot Service at %s:8081" % controller)
        for d in docs:
            if d.get("kind") != "NetworkPolicy" or d["metadata"]["name"] != controller:
                continue
            peers = []
            for rule in d["spec"].get("ingress") or []:
                for peer in rule.get("from") or []:
                    if ((peer.get("podSelector") or {}).get("matchLabels") or {}).get("tier") == "app-worker":
                        problem("%s admits the app worker to the Controller" % controller)
                if not rule.get("ports") or any(p.get("port") == 8081 for p in rule["ports"]):
                    peers.extend(rule.get("from") or [{}])
            expected = [{"podSelector": {"matchLabels": {
                "app": args.chart, "app.kubernetes.io/instance": RELEASE, "tier": tier,
            }}} for tier in snapshot_tiers]
            if len(peers) != len(expected) or any(p not in peers for p in expected):
                problem("%s: snapshot peers must be only %s" % (controller, sorted(snapshot_tiers)))

        # An upload waits for its job as long as the Processor gives it: the
        # backend renders the Processor's IE_PROCESSOR_JOB_TIMEOUT, unless the
        # test set gives the backend its own.
        backend_own = "IE_PROCESSOR_JOB_TIMEOUT" in (((test_values.get("backend") or {}).get("env")) or {})
        job = {}
        for d, spec, labels in workloads:
            if labels.get("tier") in ("backend", "processor"):
                for c in spec.get("containers") or []:
                    for e in env_of(c):
                        if e["name"] == "IE_PROCESSOR_JOB_TIMEOUT":
                            job[labels["tier"]] = e.get("value", e.get("valueFrom"))
        if "processor" in job and backend_env and not backend_own and job.get("backend") != job["processor"]:
            problem("backend: IE_PROCESSOR_JOB_TIMEOUT is %r, the Processor's is %r" % (job.get("backend"), job["processor"]))

        # The edge's natural-width cache switch is always explicit, and is the
        # test set's edge.naturalWidthCache.enabled (true when not set).
        cache_on = (test_values.get("edge") or {}).get("naturalWidthCache", {}).get("enabled", True) is not False
        for d, spec, labels in workloads:
            if labels.get("tier") != "edge":
                continue
            got = [e.get("value") for c in spec.get("containers") or [] for e in env_of(c) if e["name"] == "EDGE_WIDTH_CACHE_ENABLED"]
            if got != ["true" if cache_on else "false"]:
                problem("%s: EDGE_WIDTH_CACHE_ENABLED is %r, want %r" % (d["metadata"]["name"], got, "true" if cache_on else "false"))

        # The cache cleaner: a container of each OSC pod, of the server's
        # image, on the server's volume, with an I/O budget (the test set's
        # objectStorageCache.expirer, else its provider's preset), a memory
        # limit, a liveness probe and no readiness probe (it never takes the
        # shard out of its Service), and none of the server's NATS access.
        defaults = chart_values(args.chart)
        provider = test_values.get("provider", defaults.get("provider"))
        presets = dict(defaults.get("providerPresets") or {})
        presets.update(test_values.get("providerPresets") or {})
        osc_values = test_values.get("objectStorageCache") or {}
        osc_defaults = defaults.get("objectStorageCache") or {}
        own = osc_values.get("expirer") or {}
        own_env = own.get("env") or {}
        server_env_values = osc_values.get("env") or {}
        for d, spec, labels in workloads:
            if labels.get("tier") != "object-storage":
                continue
            name = d["metadata"]["name"]
            cs = {c["name"]: c for c in spec.get("containers") or []}
            exp = cs.get(EXPIRER_CONTAINER)
            server = cs.get("object-storage-cache")
            if not exp or not server:
                problem("%s: containers %s, want object-storage-cache and %s" % (name, sorted(cs), EXPIRER_CONTAINER))
                continue
            if exp.get("image") != server.get("image"):
                problem("%s: %s image %r, the server's is %r" % (name, EXPIRER_CONTAINER, exp.get("image"), server.get("image")))
            if exp.get("command") != EXPIRER_COMMAND:
                problem("%s: %s command %r, want %r" % (name, EXPIRER_CONTAINER, exp.get("command"), EXPIRER_COMMAND))
            mounts = lambda c: {(m["name"], m["mountPath"]) for m in c.get("volumeMounts") or []}
            if not mounts(server) or not mounts(server) <= mounts(exp):
                problem("%s: %s mounts %s, the server %s" % (name, EXPIRER_CONTAINER, sorted(mounts(exp)), sorted(mounts(server))))
            if http_probe(exp.get("livenessProbe")) != EXPIRER_LIVENESS:
                problem("%s: %s liveness probe is %r, want %r" % (name, EXPIRER_CONTAINER, http_probe(exp.get("livenessProbe")), EXPIRER_LIVENESS))
            if exp.get("readinessProbe"):
                problem("%s: %s has a readiness probe; it would take the shard out of its Service" % (name, EXPIRER_CONTAINER))
            if not ((exp.get("resources") or {}).get("limits") or {}).get("memory"):
                problem("%s: %s has no memory limit" % (name, EXPIRER_CONTAINER))
            eenv = {e["name"]: e for e in env_of(exp)}
            senv = {e["name"]: e for e in env_of(server)}
            for n in eenv:
                if "_NATS_" in n:
                    problem("%s: %s has %s" % (name, EXPIRER_CONTAINER, n))
            for field, (var, fallback) in EXPIRER_BUDGET.items():
                want = own.get(field)
                if want in (None, ""):
                    want = ((presets.get(provider) or {}).get("oscExpirer") or {}).get(field)
                if want in (None, ""):
                    want = fallback
                got = (eenv.get(var) or {}).get("value")
                if got != str(want):
                    problem("%s: %s is %r, want %r (provider %s)" % (name, var, got, str(want), provider))
            # Each container renders only the OSC_* settings its binary reads.
            for c, n_env, reads in ((server["name"], senv, OSC_SERVER_SETTINGS), (EXPIRER_CONTAINER, eenv, EXPIRER_SETTINGS)):
                for n in n_env:
                    if n.startswith("OSC_") and n not in reads:
                        problem("%s: %s renders %s, which it does not read" % (name, c, n))
            for n in EXPIRER_SHARED:
                if n in own_env and n not in EXPIRER_MUST_AGREE:
                    continue
                if eenv.get(n) != senv.get(n):
                    problem("%s: %s is %r in the server, %r in %s" % (name, n, senv.get(n), eenv.get(n), EXPIRER_CONTAINER))
            for n in EXPIRER_MUST_AGREE:
                if n not in senv:
                    problem("%s: the server has no %s; it must be explicit in both containers" % (name, n))
            # The server's limits: the test set's value, else the chart's.
            for key, var in OSC_TUNING.items():
                if var in server_env_values:
                    want = server_env_values[var]
                else:
                    want = osc_values.get(key, osc_defaults.get(key))
                if isinstance(want, float) and want.is_integer():
                    want = int(want)
                got = (senv.get(var) or {}).get("value")
                if got != str(want):
                    problem("%s: %s is %r, want %r (objectStorageCache.%s)" % (name, var, got, str(want), key))
            # Shutdown: the grace period outlasts the server's own drain, and
            # neither binary runs under a shell (it would not pass SIGTERM on).
            grace = spec.get("terminationGracePeriodSeconds")
            if not isinstance(grace, int) or grace <= OSC_SHUTDOWN_TIMEOUT:
                problem("%s: terminationGracePeriodSeconds is %r, not longer than the server's %ds shutdown timeout" % (name, grace, OSC_SHUTDOWN_TIMEOUT))
            for c in (server, exp):
                argv = (c.get("command") or []) + (c.get("args") or [])
                if argv and os.path.basename(str(argv[0])) in ("sh", "bash", "ash", "dash"):
                    problem("%s: %s runs under a shell (%r); SIGTERM must reach the binary" % (name, c["name"], argv))
            if server.get("command"):
                problem("%s: the server overrides the image's entrypoint (%r)" % (name, server.get("command")))
            if http_probe(server.get("readinessProbe")) != OSC_PROBE:
                problem("%s: the server's readinessProbe is %r, want %r" % (name, http_probe(server.get("readinessProbe")), OSC_PROBE))
            # Its health check writes to the volume, and a restart doesn't fix
            # a full or read-only volume: no liveness probe.
            if server.get("livenessProbe"):
                problem("%s: the server has a livenessProbe; it should have none" % name)

        # The backend's direct API and admin port.
        backend_labels = [labels for _, _, labels in workloads if labels.get("tier") == "backend"]
        direct = "%s-backend-direct" % fullname
        if backend_labels:
            svc = services.get(direct)
            if not svc:
                problem("no Service %s for the backend's direct API" % direct)
            elif (svc["spec"].get("type") or "ClusterIP") != "ClusterIP":
                problem("Service %s is %s, not ClusterIP" % (direct, svc["spec"].get("type")))
        elif direct in services:
            problem("Service %s rendered without a backend" % direct)
        for name, svc in services.items():
            sel = svc["spec"].get("selector") or {}
            if not any(selects(sel, labels) for labels in backend_labels):
                continue
            for p in svc["spec"].get("ports") or []:
                target = p.get("targetPort", p.get("port"))
                if target in DIRECT_PORTS and name != direct:
                    problem("Service %s publishes the backend's direct API (%r)" % (name, target))
                if target in BACKEND_ADMIN_PORTS:
                    problem("Service %s publishes the backend's admin port (%r)" % (name, target))
        for d in docs:
            if d.get("kind") == "Ingress":
                for rule in d["spec"].get("rules") or []:
                    for path in (rule.get("http") or {}).get("paths") or []:
                        if path["backend"]["service"]["name"] == direct:
                            problem("Ingress %s leads to the backend's direct API" % d["metadata"]["name"])
            if d.get("kind") == "HTTPRoute":
                for rule in d["spec"].get("rules") or []:
                    for ref in rule.get("backendRefs") or []:
                        if ref.get("name") == direct:
                            problem("HTTPRoute %s leads to the backend's direct API" % d["metadata"]["name"])

        # No Service of the release is an origin: the fetcher gets the names of all.
        services = {d["metadata"]["name"] for d in docs if d.get("kind") == "Service"}
        for d, spec, labels in workloads:
            if labels.get("tier") != "fetcher":
                continue
            listed = next((e.get("value", "") for c in containers(spec) for e in env_of(c)
                           if e["name"] == "IE_ORIGINFETCHER_INTERNAL_SERVICES"), "").split(",")
            missing = sorted(services - set(listed))
            if missing:
                problem("%s: IE_ORIGINFETCHER_INTERNAL_SERVICES lacks %s" % (d["metadata"]["name"], ", ".join(missing)))

        # Every password the NATS configuration names comes from the NATS pod's
        # environment, and the pod reads no other.
        wanted = set()
        for conf in nats_configs:
            wanted |= set(re.findall(r"\$(NATS_PASSWORD_[A-Z]+)", conf))
        for d, spec, labels in workloads:
            if labels.get("tier") != "nats":
                continue
            have = {e["name"] for c in containers(spec) for e in env_of(c) if e["name"].startswith("NATS_PASSWORD_")}
            if have != wanted:
                problem("%s: NATS passwords in the environment %s, the configuration names %s" % (d["metadata"]["name"], sorted(have), sorted(wanted)))

        # The bootstrap Job makes the NATS passwords, so its Controller has to know
        # every role that the NATS configuration names.
        for d, spec, labels in workloads:
            if labels.get("app.kubernetes.io/component") != "controller-bootstrap":
                continue
            for c in containers(spec):
                if "--nats-auth-secret" not in (c.get("args") or []):
                    continue
                m = re.search(r":v?(\d+)\.(\d+)\.(\d+)(?:@sha256:[0-9a-f]+)?$", c.get("image", ""))
                version = tuple(int(n) for n in m.groups()) if m else None
                for roles, first in BOOTSTRAP_ROLES:
                    named = sorted(r for r in roles if "NATS_PASSWORD_" + r.upper() in wanted)
                    if named and version and version < first:
                        problem("%s: Controller %d.%d.%d makes no NATS password for %s; NATS would not start" % (
                            (d["metadata"]["name"],) + version + (", ".join(named),)))

        # Only the Controller writes configuration: no component role may
        # publish to $KV.> except the app worker to its leases bucket (ADR
        # 0036) and the app worker and the backend to the analysis budget
        # (imageengine-lib PERMISSIONS.md), and each subscribes to its own
        # inbox only.
        for conf in nats_configs:
            for tier, role in COMPONENT_ROLES.items():
                m = re.search(r"\{user: %s, password: \$NATS_PASSWORD_%s, permissions: \{(.*?)\n    \}\}" % (role, role.upper()), conf, re.S)
                if not m:
                    if role in expected_users:
                        problem("NATS does not know the role %s" % role)
                    continue
                if tier in STATUS_ONLY:
                    if re.sub(r"\s+", "", m.group(1)) != 'publish:{allow:["ie.status.%s.*"]}subscribe:{deny:[">"]}' % role:
                        problem("NATS role %s may do more or less than send its status: %s" % (role, m.group(1).strip()))
                    continue
                permissions = re.fullmatch(r'\s*publish: \{allow: \[(.*?)\]\}\s*subscribe: \{allow: \[(.*?)\]\}\s*', m.group(1), re.S)
                if not permissions:
                    problem("unexpected NATS permissions for %s" % role)
                    continue
                pub, sub = [re.findall(r'"([^"]+)"', group) for group in permissions.groups()]
                # No component may publish license messages. In split releases
                # the other tier's user exists but has no license access.
                expected = LICENSE_READ if tier in tiers & {"edge", "backend", "app-worker"} else set()
                actual = {s for s in pub if license_subject(s)}
                if actual != expected:
                    problem("NATS role %s license subjects %s, want %s" % (role, sorted(actual), sorted(expected)))
                for s in pub:
                    if s.startswith("$KV.") and s not in KV_WRITERS.get(role, ()):
                        problem("NATS role %s may publish %s" % (role, s))
                if sub != ["_INBOX_%s.>" % role]:
                    problem("NATS role %s subscribes to %s, not only its own inbox" % (role, sub))

        # NATS's optional NetworkPolicy lets every component of the release in.
        for d in docs:
            if d.get("kind") != "NetworkPolicy" or d["metadata"]["name"] != "%s-nats" % fullname:
                continue
            peers = [
                (p.get("podSelector") or {}).get("matchLabels") or {}
                for rule in d["spec"].get("ingress") or []
                if any(port.get("port") == 4222 for port in rule.get("ports") or [])
                for p in rule.get("from") or []
            ]
            for w, _, labels in workloads:
                if labels.get("tier") in set(COMPONENT_ROLES) | {"controller"} and not any(p and selects(p, labels) for p in peers):
                    problem("%s: does not admit %s" % (d["metadata"]["name"], w["metadata"]["name"]))

    # Each topology uses its own tier's addresses only.
    if args.chart == "imageengine-kube":
        frontend = "edge" in workload_tiers
        backend = "backend" in workload_tiers
        for d, spec, labels in workloads:
            text = "\n".join(all_strings(spec))
            if frontend and not backend:
                for suffix in BACKEND_ADDRESSES:
                    if fullname + suffix in text:
                        problem("frontend-only: %s refers to %s%s" % (d["metadata"]["name"], fullname, suffix))
            if backend and not frontend:
                for suffix in FRONTEND_ADDRESSES:
                    if fullname + suffix in text:
                        problem("backend-only: %s refers to %s%s" % (d["metadata"]["name"], fullname, suffix))

    if args.chart == "imageengine-controller-global":
        for d, spec, labels in controller_pods:
            names = {e["name"]: e.get("value") for c in containers(spec) for e in env_of(c)}
            if names.get("IE_CONTROLLER_ROLE") != "global":
                problem("%s: IE_CONTROLLER_ROLE is not global" % d["metadata"]["name"])

    for p in problems:
        print("  %s/%s: %s" % (args.chart, args.set, p), file=sys.stderr)
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
