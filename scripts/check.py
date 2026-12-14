"""Verify releases, resource placement, traffic budgets and GitOps permissions."""
import json
import sys
from collections import Counter
from pathlib import Path

import yaml

env, directory = sys.argv[1:]
work = Path(directory)


# CRDs list the literal "=" as a valid operator. PyYAML resolves it as a YAML 1.1 value tag.
class ManifestLoader(getattr(yaml, "CSafeLoader", yaml.SafeLoader)):
    pass


ManifestLoader.add_constructor("tag:yaml.org,2002:value", ManifestLoader.construct_scalar)


def objects(name):
    with (work / f"{name}.yaml").open() as stream:
        return [obj for obj in yaml.load_all(stream, Loader=ManifestLoader) if obj]


def one(name, kind):
    result, = [obj for obj in objects(name) if obj["kind"] == kind]
    return result


def strict(schema):
    # Preserve maps and the explicitly opaque portions of each CRD.
    if "properties" in schema and not schema.get("x-kubernetes-preserve-unknown-fields"):
        schema.setdefault("additionalProperties", False)
        for child in schema["properties"].values():
            strict(child)
    if "items" in schema:
        strict(schema["items"])


if env == "schemas":
    for name in ("base", "monitoring", "application", "appproject"):
        for crd in objects(name):
            if crd["kind"] != "CustomResourceDefinition":
                continue
            spec = crd["spec"]
            kind = spec["names"]["kind"].lower()
            for version in spec["versions"]:
                if not version["served"]:
                    continue
                schema = version["schema"]["openAPIV3Schema"]
                # Istio omits the standard Kubernetes envelope from its CRDs.
                fields = schema["properties"]
                fields.setdefault("metadata", {"type": "object"})
                fields["apiVersion"] = {"enum": [spec["group"] + "/" + version["name"]]}
                fields["kind"] = {"enum": [spec["names"]["kind"]]}
                schema["required"] = sorted(set(schema.get("required", [])) |
                                            {"apiVersion", "kind", "metadata", "spec"})
                strict(schema)
                (work / f"{kind}_{version['name']}.json").write_text(json.dumps(schema))
    for path in Path("monitoring/rules").glob("*.yaml"):
        rule = yaml.safe_load(path.read_text())
        assert rule["kind"] == "PrometheusRule"
        (work / path.name).write_text(yaml.safe_dump(rule["spec"]))
    sys.exit(0)

def check_delivery(site, docs, remote):
    projects = Path("deploy/argocd/projects.yaml")
    allowed = {p["metadata"]["name"]: p["spec"] for p in yaml.safe_load_all(projects.read_text())}
    for release in (["monitor"] if remote else ["monitor", "telemetry"]):
        path = projects.with_name(f"{release}-{env}-{site}.yaml")
        app = yaml.safe_load(path.read_text())["spec"]
        policy = allowed[app["project"]]
        assert app["destination"] in policy["destinations"]
        assert not policy["clusterResourceWhitelist"]
        resources = []
        for source in app["sources"]:
            assert source["repoURL"] in policy["sourceRepos"]
            if source["path"] == "deploy":
                assert source["helm"]["valueFiles"] == [f"values-{env}.yaml"]
                assert source["helm"]["parameters"] == [{"name": "global.site", "value": site}]
                resources.extend(docs)
            else:
                pattern = source.get("directory", {}).get("include", "*.yaml")
                for manifest in Path(source["path"]).glob(pattern):
                    resources.extend(yaml.safe_load_all(manifest.read_text()))
        for obj in resources:
            group = obj["apiVersion"].rpartition("/")[0]
            assert {"group": group, "kind": obj["kind"]} in policy["namespaceResourceWhitelist"], path
            ns = app["destination"]["namespace"]
            assert obj["metadata"].get("namespace", ns) == ns
        if release == "monitor":
            kinds = [obj["kind"] for obj in resources]
            assert kinds.count("PodMonitor") == (1 if remote else 2)
            assert kinds.count("PrometheusRule") == (0 if remote else 1)
            if prod and not remote:
                assert "RespectIgnoreDifferences=true" in app["syncPolicy"]["syncOptions"]
                assert app["ignoreDifferences"][0]["jsonPointers"] == ["/spec/replicas"]


def check_mesh(docs, remote):
    policies = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "PeerAuthentication"}
    assert policies["default"]["mtls"]["mode"] == "STRICT"
    assert policies["app-metrics"]["portLevelMtls"] == {"9090": {"mode": "DISABLE"}}
    if remote:
        return
    services = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "VirtualService"}
    assert len(services) == (8 if prod else 3)
    budgets = {
        "public-api": dict(settings="1500ms", states="1000ms", history="2000ms", unsupported="750ms"),
        "monitor-api": dict(settings="1200ms", states="750ms", history="1600ms", unsupported="750ms"),
    }
    for name, spec in services.items():
        expected = budgets.get(name, dict(run="6800ms", health="1000ms"))
        assert {r["name"]: r["timeout"] for r in spec["http"]} == expected
        assert all(r["retries"] == {"attempts": 0} for r in spec["http"])


prod = env == "prod"
stack = objects("monitoring")
crds = {d["spec"]["names"]["kind"] for d in stack if d["kind"] == "CustomResourceDefinition"}
assert {"Prometheus", "ServiceMonitor", "PodMonitor", "PrometheusRule"} <= crds
operator, = [d for d in stack if d["kind"] == "Deployment"]
assert "operator" in operator["metadata"]["name"]
prom, = [d["spec"] for d in stack if d["kind"] == "Prometheus"]
disk = prom["storage"]["volumeClaimTemplate"]["spec"]["resources"]["requests"]["storage"]
assert (prom["replicas"], disk) == ((2, "100Gi") if prod else (1, "10Gi"))
assert prom["retention"] == ("35d" if prod else "2d")
assert prom["alerting"]["alertmanagers"][0]["name"] == "alertmanager"
for key in ("podMonitor", "rule"):
    assert prom[key + "Selector"]["matchLabels"] == {"release": "monitoring"}
    assert prom[key + "NamespaceSelector"] == {}
assert one("ingress", "Service")["spec"]["type"] == "LoadBalancer"
for chart in ("istiod", "ingress"):
    assert one(chart, "Deployment")["spec"]["replicas"] == (3 if prod else 1)

names = dict(G="gateway", A="monitor-api", R="round-service", M="mailer", P="probe-agent")
cost = {}
counts = {}
for site in (["eu", "dr", "us", "asia"] if prod else ["eu"]):
    docs = objects(site)
    remote = site in ("us", "asia")
    check_mesh(docs, remote)
    check_delivery(site, docs, remote)
    apps = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] in ("StatefulSet", "Deployment")}
    assert set(apps) == ({"probe-agent"} if remote else set(names.values()))
    assert sum(d["kind"] == "PodDisruptionBudget" for d in docs) == (len(apps) if prod else 0)
    assert sum(d["kind"] == "Service" and d["spec"].get("type") == "LoadBalancer" for d in docs) == (2 if remote else 0)
    hpas = [d["spec"] for d in docs if d["kind"] == "HorizontalPodAutoscaler"]
    assert len(hpas) == int(prod and not remote)
    if hpas:
        assert "replicas" not in apps["monitor-api"]
        assert (hpas[0]["minReplicas"], hpas[0]["maxReplicas"]) == (6, 9)
        assert hpas[0]["metrics"][0]["containerResource"]["target"]["averageUtilization"] == 65
    for key, name in names.items():
        if name not in apps:
            continue
        spec = apps[name]
        pod = spec["template"]["spec"]
        assert bool(pod.get("topologySpreadConstraints")) == prod
        assert pod["containers"][0]["name"] == name
        assert sum(port["name"] == "metrics" and port["containerPort"] == 9090
                   for c in pod["containers"] for port in c["ports"]) == 1
        requests = [c["resources"]["requests"] for c in pod["containers"]]
        pair = (sum(int(r["cpu"][:-1]) for r in requests) + 100,
                sum(int(r["memory"][:-2]) for r in requests) + 128)
        number = hpas[0]["maxReplicas"] if key == "A" and hpas else spec["replicas"]
        assert cost.setdefault(key, pair) == pair and counts.setdefault(key, number) == number


def placement(title, zones, required, capacity):
    nodes = [node for zone in zones for node in zone]
    assert Counter("".join(nodes)) == Counter(required)
    for key in required:
        by_zone = ["".join(zone).count(key) for zone in zones]
        assert max(by_zone) - min(by_zone) <= 1
    total = [0, 0]
    for node in nodes:
        used = [sum(cost[k][i] for k in node) for i in range(2)]
        assert all(x <= y for x, y in zip(used, capacity)), (title, node, used)
        total = [x + y for x, y in zip(total, used)]
        print(f"{node}: {used[0]}m / {used[1]}Mi")
    print(f"{title}: {total[0]}m / {total[1]}Mi")


if prod:
    cost.update(C=cost["A"], I=(650, 640), B=(50, 128), T=(1000, 4096))
    full = dict(counts, C=1, I=3, B=1, T=2)
    edge = dict(P=counts["P"], I=3, B=1, T=2)
    limit = (6500, 28 * 1024)
    placement("EU", [["PAAA", "RGMIT"], ["PAAA", "RGMIT"], ["AAAC", "RGMIB"]], full, limit)
    placement("EU -1 AZ", [["PAAGM", "AAARGMITCB"], ["PAAGM", "AARRIIT"]], full, limit)
    placement("US/Asia", [["PIT"], ["PIT"], ["IB"]], edge, limit)
    placement("US/Asia -1 AZ", [["PITB"], ["PIIT"]], edge, limit)
else:
    cost.update(I=(500, 512), T=(500, 1024))
    placement("dev", [["GARMPIT"]], dict(counts, I=1, T=1), (3000, 13 * 1024))
