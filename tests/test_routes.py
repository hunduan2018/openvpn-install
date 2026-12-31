import ipaddress
import os
from pathlib import Path
import tempfile
import unittest

from cn_direct import APP_HOSTS, make_profile, networks, load_routes


def registry(*rows):
    header = f"2|apnic|20260101|{len(rows)}|19830613|20260101|+1000"
    return "\n".join([header, "apnic|*|ipv4|*|1|summary", *rows]).encode()


CN = "apnic|CN|ipv4|223.5.5.0|256|20120101|allocated"
TEMPLATE = b"client\n<key>test</key>\n<ca>test</ca>\n<cert>test</cert>\n<tls-crypt>test</tls-crypt>\n"


class RouteTests(unittest.TestCase):
    def test_only_public_cn_v4_exact_cover(self):
        data = registry(CN, CN.replace("5.5.0", "5.4.0"),
                        "apnic|CN|ipv4|119.29.29.1|3|20120101|assigned",
                        "apnic|HK|ipv4|1.2.3.0|256|20120101|allocated",
                        "apnic|CN|ipv6|240e::|20|20120101|allocated")
        self.assertEqual(list(map(str, networks(data))),
                         ["119.29.29.1/32", "119.29.29.2/31", "223.5.4.0/23"])

    def test_reject_bad_inputs(self):
        for data in (b"<html>", registry(), registry(CN, CN).splitlines()[:-1],
                     registry(CN.replace("223.5.5.0", "169.254.169.0")),
                     registry(CN.replace("256", "4294967296")),
                     registry(CN.replace("223.5.5.0", "bad-input"))):
            with self.assertRaises(ValueError):
                networks(b"\n".join(data) if isinstance(data, list) else data)

    def test_incomplete_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "registry"
            source.write_bytes(registry(CN))
            with self.assertRaises(ValueError):
                load_routes(source)

    def test_private_profiles(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp) / "client.ovpn"
            dest = Path(tmp) / "client.cn.ovpn"
            base.write_bytes(TEMPLATE)
            other = Path(tmp) / "other"
            other.write_bytes(b"unrelated")
            dest.symlink_to(other)
            make_profile(base, dest, [ipaddress.ip_network("223.5.5.0/24")], True)
            self.assertEqual(other.read_bytes(), b"unrelated")
            self.assertEqual(os.stat(dest).st_mode & 0o777, 0o600)
            self.assertEqual(base.read_bytes(), TEMPLATE)
            content = dest.read_text()
            self.assertIn("route 223.5.5.0 255.255.255.0 net_gateway", content)
            for name in APP_HOSTS:
                self.assertIn(f"route {name} 255.255.255.255 net_gateway", content)
            with self.assertRaises(ValueError):
                make_profile(base, base, [], True)
            with self.assertRaises(ValueError):
                make_profile(dest, base, [], True)
            with self.assertRaises(ValueError):
                make_profile(other, dest, [], True)
            self.assertEqual(dest.read_text(), content)


if __name__ == "__main__":
    unittest.main()
