#!/usr/bin/env python3
"""Build a private OpenVPN 2.x profile with mainland China IPv4 exceptions."""

import argparse
import ipaddress
import os
from pathlib import Path
import tempfile
import urllib.request

REGISTRY = "https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest"
LIMIT = 16 * 1024 * 1024
# OpenVPN 2.x expands each hostname to its A records at route setup.
# No wildcard domains or entire CDN provider networks.
APP_HOSTS = (
    "weixin.qq.com", "mp.weixin.qq.com", "wx.qq.com",
    "www.xiaohongshu.com", "edith.xiaohongshu.com", "sns-webpic-qc.xhscdn.com",
    "chatglm.cn", "www.zhipuai.cn", "bigmodel.cn", "open.bigmodel.cn",
)


def networks(data):
    """Parse ranges (including non-CIDR assignments) without widening them."""
    lines = iter(row.split("|") for row in data.decode("ascii").splitlines()
                 if row and not row.startswith("#"))
    header = next(lines, [])
    if len(header) != 7 or header[:2] != ["2", "apnic"]:
        raise ValueError("Missing APNIC header")
    count = 0
    ranges = []
    for fields in lines:
        if fields[:2] == ["apnic", "*"]:
            continue
        if len(fields) != 7 or fields[0] != "apnic":
            raise ValueError("Malformed APNIC record")
        count += 1
        if fields[1:3] != ["CN", "ipv4"] or fields[6] not in ("allocated", "assigned"):
            continue
        start = ipaddress.IPv4Address(fields[3])
        size = int(fields[4])
        if not 0 < size <= 2**24:
            raise ValueError("Unexpected IPv4 allocation size")
        for net in ipaddress.summarize_address_range(start, start + size - 1):
            if not net.is_global or net.is_multicast or net.is_reserved:
                raise ValueError("Non-public IPv4 allocation")
            ranges.append(net)
    if count != int(header[3]) or not ranges:
        raise ValueError("Empty or incomplete APNIC data")
    return list(ipaddress.collapse_addresses(ranges))


def load_routes(registry=None):
    if registry:
        with registry.open("rb") as stream:
            data = stream.read(LIMIT + 1)
    else:
        with urllib.request.urlopen(REGISTRY, timeout=30) as stream:
            if stream.geturl() != REGISTRY:
                raise ValueError("Unexpected registry redirect")
            data = stream.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ValueError("Registry too large")
    routes = networks(data)
    addresses = sum(net.num_addresses for net in routes)
    if not (3000 <= len(routes) <= 12000 and 250_000_000 <= addresses <= 420_000_000):
        raise ValueError("Unexpected CN routing table size")
    # Do not turn VPN DNS or well-known remote test destinations into exceptions.
    for ip in ("1.1.1.1", "1.0.0.1", "8.8.8.8"):
        if any(ipaddress.IPv4Address(ip) in net for net in routes):
            raise ValueError("Unexpected DNS bypass")
    return routes


def make_profile(source, destination, routes, apps=False):
    content = source.read_bytes()
    if source.resolve() == destination.resolve():
        raise ValueError("Keep the original profile separate")
    if b"# CN direct" in content or not all(
        b"<" + tag + b">" in content and b"</" + tag + b">" in content
        for tag in (b"key", b"cert", b"tls-crypt", b"ca")
    ):
        raise ValueError("Expected an unmodified installer-generated profile")
    rules = "".join(f"route {n.network_address} {n.netmask} net_gateway\n" for n in routes)
    if apps:
        rules += "".join(f"route {host} 255.255.255.255 net_gateway\n" for host in APP_HOSTS)
    if not rules:
        raise ValueError("No direct routes")
    tmp = tempfile.NamedTemporaryFile(dir=destination.parent, delete=False)
    try:
        with tmp:
            tmp.write(content)
            tmp.write(b"\n# CN direct (IPv4)\n")
            tmp.write(rules.encode("ascii"))
        os.replace(tmp.name, destination)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Original .ovpn")
    parser.add_argument("destination", type=Path, help="Separate CN-direct .ovpn")
    parser.add_argument("--registry", type=Path, help="Local APNIC delegated-apnic-latest")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--apps", action="store_true", help="Also route common app hostnames directly")
    mode.add_argument("--apps-only", action="store_true", help="Only route common app hostnames directly")
    args = parser.parse_args()
    routes = [] if args.apps_only else load_routes(args.registry)
    apps = args.apps or args.apps_only
    make_profile(args.source, args.destination, routes, apps)
    print(f"Created {args.destination} with {len(routes)} IPv4 networks "
          f"and {len(APP_HOSTS) if apps else 0} hostnames")


if __name__ == "__main__":
    main()
