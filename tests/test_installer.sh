#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source ./openvpn-install.sh
d=$(mktemp -d)
trap 'rm -rf -- "$d"' EXIT
valid_ipv4 203.0.113.5
valid_host vpn.example.org
valid_client user-01
for name in '../ca' 'server' 'ca' '-help' 'bad name' ''; do
	if valid_client "$name"; then exit 1; fi
done
for host in '256.1.2.3' 'bad_host' '127.1' 'invalid;command' 'a..b' 'host port'; do
	if valid_host "$host"; then exit 1; fi
done
wan=eth0
ip=192.0.2.1
public_ip=203.0.113.1
port=1194
tcp_port=443
lightsail_firewall /usr/sbin/iptables /usr/sbin/ip6tables >"$d/fw"
for dev in tun8 tun9; do
	grep -q "^ExecStart=.*FORWARD -i $dev -d 169.254.0.0/16 -j DROP" "$d/fw"
	grep -q "^ExecStart=.*INPUT -i $dev -j DROP" "$d/fw"
done
diff -u <(sed -n 's/^ExecStart=//p' "$d/fw") \
        <(sed -n '/^ExecStopPost=-/{s/^ExecStopPost=-//;s/ -D / -I /p;}' "$d/fw")
mkdir -p "$d/easy-rsa/pki/inline/private"
echo client > "$d/client-common.txt"
inline="$d/easy-rsa/pki/inline/private/test.inline"
for part in ca key cert tls-crypt; do
	printf '<%s>\nplaceholder\n</%s>\n' "$part" "$part"
done > "$inline"
export_client test "$d/out" "$d"
[[ $(stat -c %a "$d/out/test.ovpn") == 600 ]]
cp "$d/out/test.ovpn" "$d/before"
echo broken > "$inline"
if export_client test "$d/out" "$d" 2>/dev/null; then exit 1; fi
cmp "$d/before" "$d/out/test.ovpn"
# A corrupt download must not reach tar or create a PKI directory.
curl() { echo invalid > "${!#}"; }
if install_easyrsa "$d/bad" >/dev/null 2>&1; then exit 1; fi
[[ ! -e $d/bad ]]
echo "Installer tests OK"
