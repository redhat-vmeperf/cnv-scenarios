#!/usr/bin/env python3
"""IPv4 CIDR overlap checks for the requested-ip-udn scenario.

Uses the stdlib ipaddress module. jq cannot do CIDR containment.
"""

import argparse
import ipaddress
import json
import re
import sys

CIDR_RE = re.compile(
    r"(?:(?:\d{1,3}\.){3}\d{1,3})/(?:[0-9]|[12][0-9]|3[0-2])\b"
)


def load_json(path):
    if not path:
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError):
        return None


def as_network(value):
    if not isinstance(value, str):
        return None
    text = value.strip().strip('"').strip("'")
    if not text:
        return None
    try:
        net = ipaddress.ip_network(text, strict=False)
    except ValueError:
        return None
    if net.version != 4:
        return None
    return net


def add_cidr(found, seen, cidr, source):
    net = as_network(cidr)
    if net is None:
        return
    key = (str(net), source)
    if key in seen:
        return
    seen.add(key)
    found.append({"cidr": str(net), "source": source})


def add_matches(found, seen, text, source):
    if not isinstance(text, str):
        return
    for match in CIDR_RE.findall(text):
        add_cidr(found, seen, match, source)


def walk_strings(found, seen, value, source):
    if isinstance(value, str):
        add_matches(found, seen, value, source)
        return
    if isinstance(value, dict):
        for key, item in value.items():
            walk_strings(found, seen, item, f"{source}.{key}")
        return
    if isinstance(value, list):
        for item in value:
            walk_strings(found, seen, item, source)


def collect_network(doc, found, seen):
    spec = (doc or {}).get("spec") or {}
    for entry in spec.get("clusterNetwork") or []:
        if isinstance(entry, dict):
            add_cidr(found, seen, entry.get("cidr"), "network.clusterNetwork")
    for cidr in spec.get("serviceNetwork") or []:
        add_cidr(found, seen, cidr, "network.serviceNetwork")


# Cluster-side node annotations (OVN pod/join topology).
_NODE_CLUSTER_ANNOTATIONS = ("k8s.ovn.org/node-subnets",)
# Host NIC addresses: physical-overlap policy (allowSubnetOverlap can bypass).
_NODE_PHYSICAL_ANNOTATIONS = (
    "k8s.ovn.org/node-primary-ifaddr",
    "k8s.ovn.org/host-cidrs",
)


def _collect_annotation(found, seen, name, key, raw):
    source = f"node.annotation/{name}/{key}"
    if not isinstance(raw, str):
        return
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        add_matches(found, seen, raw, source)
        return
    walk_strings(found, seen, parsed, source)


def collect_nodes(doc, cluster, seen_cluster, physical, seen_physical):
    for node in (doc or {}).get("items") or []:
        meta = node.get("metadata") or {}
        name = meta.get("name") or "node"
        spec = node.get("spec") or {}
        for cidr in spec.get("podCIDRs") or []:
            add_cidr(cluster, seen_cluster, cidr, f"node.podCIDR/{name}")
        pod_cidr = spec.get("podCIDR")
        if isinstance(pod_cidr, str):
            add_cidr(cluster, seen_cluster, pod_cidr, f"node.podCIDR/{name}")
        annotations = meta.get("annotations") or {}
        for key in _NODE_CLUSTER_ANNOTATIONS:
            _collect_annotation(cluster, seen_cluster, name, key, annotations.get(key))
        for key in _NODE_PHYSICAL_ANNOTATIONS:
            _collect_annotation(
                physical, seen_physical, name, key, annotations.get(key)
            )


def _layer_subnets(block):
    cidrs = []
    for entry in (block or {}).get("subnets") or []:
        if isinstance(entry, str):
            cidrs.append(entry)
        elif isinstance(entry, dict):
            cidrs.append(entry.get("cidr"))
    return cidrs


def udn_subnets(spec):
    """Collect UDN/CUDN subnets from layer2/layer3 (top-level or under spec.network)."""
    cidrs = []
    specs_to_scan = [spec or {}]
    nested = (spec or {}).get("network")
    if isinstance(nested, dict):
        specs_to_scan.append(nested)
    for scan in specs_to_scan:
        for layer in ("layer2", "layer3"):
            cidrs.extend(_layer_subnets(scan.get(layer)))
    return cidrs


def collect_udns(doc, found, seen, udn_name, namespace, candidate):
    for item in (doc or {}).get("items") or []:
        meta = item.get("metadata") or {}
        name = meta.get("name") or ""
        item_ns = meta.get("namespace") or ""
        for cidr in udn_subnets(item.get("spec") or {}):
            net = as_network(cidr)
            if net is None:
                continue
            same_object = name == udn_name and (not namespace or item_ns == namespace)
            if same_object and net == candidate:
                continue
            add_cidr(found, seen, cidr, f"udn/{item_ns}/{name}")


def collect_nads(doc, found, seen):
    for item in (doc or {}).get("items") or []:
        meta = item.get("metadata") or {}
        name = meta.get("name") or "nad"
        item_ns = meta.get("namespace") or ""
        config = (item.get("spec") or {}).get("config")
        source = f"nad/{item_ns}/{name}"
        if isinstance(config, str):
            try:
                parsed = json.loads(config)
            except json.JSONDecodeError:
                add_matches(found, seen, config, source)
                continue
            ipam = parsed.get("ipam") if isinstance(parsed, dict) else None
            if isinstance(ipam, dict):
                for key in ("range", "subnet", "network"):
                    add_cidr(found, seen, ipam.get(key), source)
                # host-local nested form: "ranges": [[{"subnet": "10.x.0.0/24"}, ...]]
                if "ranges" in ipam:
                    walk_strings(found, seen, ipam.get("ranges"), source)
            else:
                walk_strings(found, seen, parsed, source)
        elif isinstance(config, dict):
            walk_strings(found, seen, config, source)

def collect_kubevirt(doc, found, seen):
    for item in (doc or {}).get("items") or []:
        meta = item.get("metadata") or {}
        name = meta.get("name") or "kubevirt"
        config = (item.get("spec") or {}).get("configuration") or {}
        walk_strings(found, seen, config, f"kubevirt/{name}")


def collect_ovn_conf(text, found, seen):
    add_matches(found, seen, text or "", "ovnkube-config")


def collect_nmstate(doc, found, seen):
    for item in (doc or {}).get("items") or []:
        node = (item.get("metadata") or {}).get("name") or "node"
        ifaces = (
            (item.get("status") or {}).get("currentState") or {}
        ).get("interfaces") or []
        for iface in ifaces:
            if not isinstance(iface, dict):
                continue
            iface_name = iface.get("name") or "nic"
            for family in ("ipv4", "ipv6"):
                addresses = (iface.get(family) or {}).get("address") or []
                for addr in addresses:
                    if not isinstance(addr, dict):
                        continue
                    ip_addr = addr.get("ip")
                    prefix = addr.get("prefix-length")
                    if not ip_addr:
                        continue
                    if prefix is None:
                        cidr = f"{ip_addr}/32"
                    else:
                        cidr = f"{ip_addr}/{prefix}"
                    add_cidr(found, seen, cidr, f"nmstate/{node}/{iface_name}")


def overlaps_with(candidate, entries):
    hits = []
    for entry in entries:
        other = as_network(entry["cidr"])
        if other is not None and candidate.overlaps(other):
            hits.append(entry)
    return hits


def validate_candidate(text):
    try:
        net = ipaddress.ip_network(text, strict=True)
    except ValueError as exc:
        return None, f"udnSubnet must be a canonical IPv4 /16 ({exc})"
    if net.version != 4 or net.prefixlen != 16:
        return None, "udnSubnet must be an IPv4 /16 (requested-IP math is /16-only)"
    return net, ""


def analyze(payload):
    candidate_text = str(payload.get("candidate") or "")
    candidate, error = validate_candidate(candidate_text)
    if candidate is None:
        return {
            "ok": False,
            "error": error,
            "clusterOverlaps": [],
            "physicalOverlaps": [],
            "nmstatePresent": bool(payload.get("nmstatePresent")),
        }

    cluster = []
    physical = []
    seen_cluster = set()
    seen_physical = set()
    udn_name = str(payload.get("udnName") or "")
    namespace = str(payload.get("namespace") or "")

    collect_network(payload.get("network"), cluster, seen_cluster)
    collect_nodes(
        payload.get("nodes"),
        cluster,
        seen_cluster,
        physical,
        seen_physical,
    )
    collect_udns(
        payload.get("udns"), cluster, seen_cluster, udn_name, namespace, candidate
    )
    collect_udns(
        payload.get("cudns"), cluster, seen_cluster, udn_name, namespace, candidate
    )
    collect_nads(payload.get("nads"), cluster, seen_cluster)
    collect_kubevirt(payload.get("kubevirt"), cluster, seen_cluster)
    collect_ovn_conf(payload.get("ovnConf") or "", cluster, seen_cluster)
    collect_nmstate(payload.get("nmstate"), physical, seen_physical)

    return {
        "ok": True,
        "error": "",
        "clusterOverlaps": overlaps_with(candidate, cluster),
        "physicalOverlaps": overlaps_with(candidate, physical),
        "nmstatePresent": bool(payload.get("nmstatePresent")),
    }


def build_payload(args):
    return {
        "candidate": args.candidate,
        "udnName": args.udn_name,
        "namespace": args.namespace,
        "nmstatePresent": args.nmstate_present,
        "network": load_json(args.network),
        "nodes": load_json(args.nodes),
        "udns": load_json(args.udns),
        "cudns": load_json(args.cudns),
        "nads": load_json(args.nads),
        "kubevirt": load_json(args.kubevirt),
        "ovnConf": args.ovn_conf or "",
        "nmstate": load_json(args.nmstate),
    }


def overlap_fixture():
    own = {
        "metadata": {"name": "scale-test-udn", "namespace": "demo"},
        "spec": {"layer2": {"subnets": ["172.16.0.0/16"]}},
    }
    other = {
        "metadata": {"name": "other", "namespace": "other-ns"},
        "spec": {"layer2": {"subnets": ["172.16.10.0/24"]}},
    }
    nic = {"name": "ens3", "ipv4": {"address": [{"ip": "172.16.8.10", "prefix-length": 24}]}}
    return {
        "candidate": "172.16.0.0/16",
        "udnName": "scale-test-udn",
        "namespace": "demo",
        "nmstatePresent": True,
        "network": {"spec": {"clusterNetwork": [{"cidr": "10.128.0.0/14"}], "serviceNetwork": ["172.30.0.0/16"]}},
        "nodes": {"items": []},
        "udns": {"items": [own, other]},
        "cudns": {"items": []},
        "nads": {"items": []},
        "kubevirt": {"items": []},
        "ovnConf": 'v4JoinSubnet = "100.64.0.0/16"\n',
        "nmstate": {"items": [{"metadata": {"name": "worker-a"}, "status": {"currentState": {"interfaces": [nic]}}}]},
    }


def self_test():
    payload = overlap_fixture()
    result = analyze(payload)
    assert result["ok"], result
    assert any(item["source"].startswith("udn/other-ns/") for item in result["clusterOverlaps"])
    assert not any("scale-test-udn" in item["source"] for item in result["clusterOverlaps"])
    assert result["physicalOverlaps"], result

    # CUDN nests layer2 under spec.network
    cudn = analyze(
        {
            "candidate": "10.50.0.0/16",
            "udnName": "x",
            "namespace": "demo",
            "nmstatePresent": False,
            "network": payload["network"],
            "nodes": {"items": []},
            "udns": {"items": []},
            "cudns": {
                "items": [
                    {
                        "metadata": {"name": "lab-cudn"},
                        "spec": {
                            "network": {"layer2": {"subnets": ["10.50.10.0/24"]}}
                        },
                    }
                ]
            },
            "nads": {"items": []},
            "kubevirt": {"items": []},
            "ovnConf": "",
            "nmstate": None,
        }
    )
    assert cudn["ok"] and any(
        item["source"].startswith("udn//lab-cudn") for item in cudn["clusterOverlaps"]
    ), cudn

    # node-primary-ifaddr is physical, not hard cluster reject
    primary = analyze(
        {
            "candidate": "172.16.0.0/16",
            "udnName": "x",
            "namespace": "demo",
            "nmstatePresent": False,
            "network": payload["network"],
            "nodes": {
                "items": [
                    {
                        "metadata": {
                            "name": "worker-a",
                            "annotations": {
                                "k8s.ovn.org/node-primary-ifaddr": json.dumps(
                                    {"ipv4": "172.16.0.5/16"}
                                )
                            },
                        }
                    }
                ]
            },
            "udns": {"items": []},
            "cudns": {"items": []},
            "nads": {"items": []},
            "kubevirt": {"items": []},
            "ovnConf": "",
            "nmstate": None,
        }
    )
    assert primary["ok"]
    assert not primary["clusterOverlaps"], primary
    assert any(
        "node-primary-ifaddr" in item["source"] for item in primary["physicalOverlaps"]
    ), primary

    # NAD host-local nested ranges
    nad = analyze(
        {
            "candidate": "10.77.0.0/16",
            "udnName": "x",
            "namespace": "demo",
            "nmstatePresent": False,
            "network": payload["network"],
            "nodes": {"items": []},
            "udns": {"items": []},
            "cudns": {"items": []},
            "nads": {
                "items": [
                    {
                        "metadata": {"name": "hostlocal", "namespace": "ns1"},
                        "spec": {
                            "config": json.dumps(
                                {
                                    "ipam": {
                                        "type": "host-local",
                                        "ranges": [[{"subnet": "10.77.1.0/24"}]],
                                    }
                                }
                            )
                        },
                    }
                ]
            },
            "kubevirt": {"items": []},
            "ovnConf": "",
            "nmstate": None,
        }
    )
    assert nad["ok"] and any(
        item["source"].startswith("nad/ns1/hostlocal") for item in nad["clusterOverlaps"]
    ), nad

    quiet = analyze(
        {
            "candidate": "10.20.0.0/16",
            "udnName": "scale-test-udn",
            "namespace": "demo",
            "nmstatePresent": False,
            "network": payload["network"],
            "nodes": {"items": []},
            "udns": {"items": []},
            "cudns": {"items": []},
            "nads": {"items": []},
            "kubevirt": {"items": []},
            "ovnConf": "",
            "nmstate": None,
        }
    )
    assert quiet["ok"] and not quiet["clusterOverlaps"] and not quiet["physicalOverlaps"]
    bad = analyze({"candidate": "172.16.1.0/16", "nmstatePresent": False})
    assert not bad["ok"]
    not16 = analyze({"candidate": "172.16.0.0/24", "nmstatePresent": False})
    assert not not16["ok"]
    print("cidr_overlap self-test PASS")
    return 0

def parse_args(argv):
    parser = argparse.ArgumentParser(description="Compare udnSubnet with cluster and node CIDRs")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--candidate", default="")
    parser.add_argument("--udn-name", default="")
    parser.add_argument("--namespace", default="")
    parser.add_argument("--nmstate-present", action="store_true")
    parser.add_argument("--network", default="")
    parser.add_argument("--nodes", default="")
    parser.add_argument("--udns", default="")
    parser.add_argument("--cudns", default="")
    parser.add_argument("--nads", default="")
    parser.add_argument("--kubevirt", default="")
    parser.add_argument("--ovn-conf", default="")
    parser.add_argument("--nmstate", default="")
    return parser.parse_args(argv)


def main(argv):
    args = parse_args(argv)
    if args.self_test:
        return self_test()
    if not args.candidate:
        print("ERROR: --candidate is required", file=sys.stderr)
        return 2
    ovn_text = ""
    if args.ovn_conf:
        try:
            with open(args.ovn_conf, encoding="utf-8") as handle:
                ovn_text = handle.read()
        except OSError:
            ovn_text = ""
    args.ovn_conf = ovn_text
    json.dump(analyze(build_payload(args)), sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
