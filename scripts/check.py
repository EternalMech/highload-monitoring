"""Check rendered releases and the placement examples from docs/3-platform.md."""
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


if env == "schemas":
    for crd in objects("base"):
        if crd["kind"] != "CustomResourceDefinition":
            continue
        spec = crd["spec"]
        kind = spec["names"]["kind"].lower()
        if kind in {"gateway", "virtualservice"}:
            version, = [v for v in spec["versions"] if v["name"] == "v1"]
            (work / f"{kind}_v1.json").write_text(json.dumps(version["schema"]["openAPIV3Schema"]))
    sys.exit(0)

prod = env == "prod"
stack = objects("monitoring")
crds = {d["spec"]["names"]["kind"] for d in stack if d["kind"] == "CustomResourceDefinition"}
assert {"Prometheus", "ServiceMonitor", "PodMonitor", "PrometheusRule"} <= crds
operator, = [d for d in stack if d["kind"] == "Deployment"]
assert "operator" in operator["metadata"]["name"]
prom, = [d["spec"] for d in stack if d["kind"] == "Prometheus"]
disk = prom["storage"]["volumeClaimTemplate"]["spec"]["resources"]["requests"]["storage"]
assert (prom["replicas"], disk) == ((2, "100Gi") if prod else (1, "10Gi"))
assert one("ingress", "Service")["spec"]["type"] == "LoadBalancer"
for chart in ("istiod", "ingress"):
    assert one(chart, "Deployment")["spec"]["replicas"] == (3 if prod else 1)

names = dict(G="gateway", A="monitor-api", R="round-service", M="mailer", P="probe-agent")
cost = {}
counts = {}
for site in (["eu", "dr", "us", "asia"] if prod else ["eu"]):
    docs = objects(site)
    remote = site in ("us", "asia")
    apps = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] in ("StatefulSet", "Deployment")}
    assert set(apps) == ({"probe-agent"} if remote else set(names.values()))
    assert sum(d["kind"] == "PodDisruptionBudget" for d in docs) == (len(apps) if prod else 0)
    assert sum(d["kind"] == "Service" and d["spec"].get("type") == "LoadBalancer" for d in docs) == (2 if remote else 0)
    hpas = [d["spec"] for d in docs if d["kind"] == "HorizontalPodAutoscaler"]
    assert len(hpas) == int(prod and not remote)
    if hpas:
        assert (hpas[0]["minReplicas"], hpas[0]["maxReplicas"]) == (6, 9)
        assert hpas[0]["metrics"][0]["containerResource"]["target"]["averageUtilization"] == 65
    for key, name in names.items():
        if name not in apps:
            continue
        spec = apps[name]
        pod = spec["template"]["spec"]
        assert bool(pod.get("topologySpreadConstraints")) == prod
        req = pod["containers"][0]["resources"]["requests"]
        pair = int(req["cpu"][:-1]) + 100, int(req["memory"][:-2]) + 128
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
