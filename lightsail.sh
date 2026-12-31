#!/bin/bash
# Install on a fresh Ubuntu 24.04 Lightsail VM or refresh this client's routes.
set -euo pipefail
umask 077
if [[ $EUID != 0 || $# != 2 ]]; then
	echo 'Usage: sudo bash lightsail.sh PUBLIC_IPV4 CLIENT' >&2
	exit 1
fi
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
# shellcheck source=openvpn-install.sh
source ./openvpn-install.sh
valid_ipv4 "$1" || die 'Expected a static IPv4 address'
valid_client "$2" || die 'Invalid client name'
command -v python3 >/dev/null || die 'Python 3 is required'
[[ -f cn_direct.py ]] || die 'Missing cn_direct.py'
base="/root/openvpn-clients/$2"
if [[ ! -e /etc/openvpn/server/server.conf ]]; then
	bash ./openvpn-install.sh --lightsail "$1" "$2"
fi
# Reruns never reinitialize a PKI or issue another certificate.
[[ -s $base.ovpn && -s $base.pass ]] || die 'No existing protected client. Check the installation before retrying.'
grep -Fqx "remote $1 1194 udp" "$base.ovpn" || die 'Unexpected UDP endpoint'
grep -Fqx "remote $1 443 tcp" "$base.ovpn" || die 'Unexpected TCP endpoint'
grep -Fxq -- '-----BEGIN ENCRYPTED PRIVATE KEY-----' "$base.ovpn" || die 'Unencrypted client key'
for service in openvpn-iptables openvpn-server@server openvpn-server@server-tcp; do
	systemctl is-active --quiet "$service.service" || die "$service is not active"
done
[[ -n $(ss -Hlun 'sport = :1194') && -n $(ss -Hltn 'sport = :443') ]] || die 'Missing listener'
openssl verify -CAfile /etc/openvpn/server/ca.crt -CRLfile /etc/openvpn/server/crl.pem \
	-crl_check -purpose sslclient "/etc/openvpn/server/easy-rsa/pki/issued/$2.crt"
python3 -I ./cn_direct.py --apps-only "$base.ovpn" "$base.apps.ovpn"
python3 -I ./cn_direct.py --apps "$base.ovpn" "$base.cn.ovpn"
echo 'Both local listeners and the client certificate passed checks. Test the public path from a separate device.'
echo "Read the key passphrase privately on the server with sudo cat $base.pass"
