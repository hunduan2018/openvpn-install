#!/bin/bash
#
# https://github.com/Nyr/openvpn-install
#
# Copyright (c) 2013 Nyr. Released under the MIT License.


# Detect Debian users running the script with "sh" instead of bash
if [ -z "${BASH_VERSION:-}" ]; then
	echo 'This installer needs to be run with "bash", not "sh".'
	exit 1
fi

die() {
	echo "Error: $*" >&2
	exit 1
}

valid_ipv4() {
	local octet
	[[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
	local IFS=.
	for octet in $1; do
		((octet < 256)) || return 1
	done
}

valid_host() {
	[[ $1 =~ ^[0-9.]+$ ]] && { valid_ipv4 "$1"; return; }
	[[ ${#1} -le 253 && $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]
}

valid_client() {
	[[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$ && $1 != server && $1 != ca ]]
}

# Only extract an archive whose digest matches the pinned upstream release.
install_easyrsa() (
	local url='https://github.com/OpenVPN/easy-rsa/releases/download/v3.2.7/EasyRSA-3.2.7.tgz'
	local sha='308743bc9fe871b902d47dbe98d749daff3a05b27531684f02625ce7208d4598'
	local archive
	archive=$(mktemp) || exit 1
	trap 'rm -f -- "$archive"' EXIT
	if command -v curl >/dev/null; then
		curl --proto '=https' --proto-redir '=https' --connect-timeout 15 -m 180 -fsSL "$url" -o "$archive"
	else
		wget --https-only -T 30 -t 2 -O "$archive" "$url"
	fi
	printf '%s  %s\n' "$sha" "$archive" | sha256sum -c - || die 'Easy-RSA checksum mismatch'
	mkdir -m 700 "$1"
	tar -xzf "$archive" -C "$1" --strip-components 1 --no-same-owner
	[[ -x "$1/easyrsa" ]] || die 'Missing Easy-RSA executable'
)

# Publish by rename. Never follow an existing profile symlink or expose a partial file.
export_client() (
	local name=$1 dest=$2 base=$3 tmp part
	valid_client "$name" || die 'Unsafe client name'
	umask 077
	install -d -m 700 "$dest"
	tmp=$(mktemp "$dest/.profile.XXXXXXXX")
	trap 'rm -f -- "$tmp"' EXIT
	grep -vh '^#' "$base/client-common.txt" "$base/easy-rsa/pki/inline/private/$name.inline" > "$tmp"
	for part in ca cert key tls-crypt; do
		if ! grep -Fxq "<$part>" "$tmp" || ! grep -Fxq "</$part>" "$tmp"; then
			die "Missing $part in profile"
		fi
	done
	mv -fT "$tmp" "$dest/$name.ovpn"
)

# Run from the PKI directory. Lightsail exports require a separate passphrase.
issue_client() {
	local passfile="$profile_dir/$client.pass"
	if grep -qx 'dev tun8' /etc/openvpn/server/server.conf; then
		install -d -m 700 "$profile_dir"
		(umask 077; set -C; openssl rand -hex 16 > "$passfile")
		./easyrsa --batch --days=365 --passout="file:$passfile" build-client-full "$client"
		grep -Fxq -- '-----BEGIN ENCRYPTED PRIVATE KEY-----' "pki/inline/private/$client.inline" || die 'Client key encryption failed'
		echo "Keep the client key passphrase separate. Read it locally on the server from $passfile"
	else
		./easyrsa --batch --days=365 build-client-full "$client" nopass
	fi
	export_client "$client" "$profile_dir" /etc/openvpn/server
}

publish_crl() (
	local tmp
	openssl crl -in pki/crl.pem -noout -verify -CAfile pki/ca.crt
	tmp=$(mktemp "$1/.crl.XXXXXXXX")
	trap 'rm -f -- "$tmp"' EXIT
	# OpenVPN re-reads this after dropping privileges. Only root can replace it.
	install -m 644 pki/crl.pem "$tmp"
	mv -fT "$tmp" "$1/crl.pem"
)

lightsail_settings() {
	[[ $os == ubuntu && $os_version == 2404 ]] || die 'Lightsail mode requires Ubuntu 24.04'
	public_ip=$1
	client=$2
	valid_ipv4 "$public_ip" || die 'Invalid public IPv4 address'
	valid_client "$client" || die 'Invalid client name'
	[[ ! -e /etc/openvpn/server/server.conf && ! -e /etc/openvpn/server/server-tcp.conf &&
	   ! -e /etc/systemd/system/openvpn-iptables.service ]] || die 'Refusing to overwrite an existing installation'
	if systemctl is-active --quiet firewalld.service; then
		die 'Lightsail mode requires iptables without firewalld'
	fi
	protocol=udp
	port=1194
	tcp_port=443
	dns=3
	ip6=''
	local route sockets dev subnet routes
	route=$(ip -4 route get 1.1.1.1)
	ip=$(awk 'NR==1 {for(i=1;i<NF;i++) if($i=="src") print $(i+1)}' <<< "$route")
	wan=$(awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' <<< "$route")
	valid_ipv4 "$ip" && [[ $wan =~ ^[[:alnum:]_.-]+$ ]] || die 'Cannot identify the default IPv4 interface'
	sockets=$(ss -Hlun "sport = :$port")
	sockets+=$(ss -Hltn "sport = :$tcp_port")
	[[ -z $sockets ]] || die 'UDP 1194 or TCP 443 already in use'
	for dev in tun8 tun9; do
		if ip link show "$dev" >/dev/null 2>&1; then die "$dev already in use"; fi
	done
	for subnet in 10.8.0.0/24 10.9.0.0/24; do
		routes=$(ip -4 route show match "$subnet")
		routes+=$'\n'"$(ip -4 route show root "$subnet")"
		if grep -qvE '^(default |$)' <<< "$routes"; then die "Existing route overlaps $subnet"; fi
	done
}

# -I inserts at the front, so install the catch-all drops before exceptions.
lightsail_firewall() {
	local v4=$1 v6=$2 action op dev subnet proto listen dest
	echo '[Unit]
Description=Isolate OpenVPN clients from the host, cloud metadata and private networks
Wants=network-online.target
After=network-online.target
Before=openvpn-server@server.service openvpn-server@server-tcp.service
[Service]
Type=oneshot
RemainAfterExit=yes'
	for action in ExecStart ExecStopPost; do
		if [[ $action == ExecStart ]]; then
			op=-I
		else
			op=-D
			# Continue cleaning up if startup failed partway through.
			v4="-$1"
			v6="-$2"
		fi
		for dev in tun8 tun9; do
			if [[ $dev == tun8 ]]; then
				subnet=10.8.0.0/24; proto=udp; listen=$port
			else
				subnet=10.9.0.0/24; proto=tcp; listen=$tcp_port
			fi
			cat <<RULES
$action=$v4 -w 5 $op INPUT -i $wan -d $ip -p $proto --dport $listen -j ACCEPT
$action=$v4 -w 5 $op INPUT -i $dev -j DROP
$action=$v6 -w 5 $op INPUT -i $dev -j DROP
$action=$v6 -w 5 $op FORWARD -i $dev -j DROP
$action=$v4 -w 5 $op FORWARD -i $dev -j DROP
$action=$v4 -w 5 $op FORWARD -o $dev -j DROP
$action=$v4 -w 5 $op FORWARD -i $wan -o $dev -d $subnet -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
$action=$v4 -w 5 $op FORWARD -i $dev -o $wan -s $subnet -j ACCEPT
$action=$v4 -w 5 -t nat $op POSTROUTING -o $wan -s $subnet -j SNAT --to-source $ip
RULES
			for dest in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/3 "$public_ip"; do
				echo "$action=$v4 -w 5 $op FORWARD -i $dev -d $dest -j DROP"
			done
		done
	done
	echo '[Install]
WantedBy=multi-user.target'
}

interactive_settings() {
	clear || true
	echo 'Welcome to this OpenVPN road warrior installer!'
	# If system has a single IPv4, it is selected automatically. Else, ask the user
	if [[ $(ip -4 addr | grep inet | grep -vEc '127(\.[0-9]{1,3}){3}') -eq 1 ]]; then
		ip=$(ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' | cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}')
	else
		number_of_ip=$(ip -4 addr | grep inet | grep -vEc '127(\.[0-9]{1,3}){3}')
		echo
		echo "Which IPv4 address should be used?"
		ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' | cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | nl -s ') '
		read -r -p "IPv4 address [1]: " ip_number
		until [[ -z "$ip_number" || "$ip_number" =~ ^[1-9][0-9]*$ && "$ip_number" -le "$number_of_ip" ]]; do
			echo "$ip_number: invalid selection."
			read -r -p "IPv4 address [1]: " ip_number
		done
		[[ -z "$ip_number" ]] && ip_number="1"
		ip=$(ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' | cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | sed -n "$ip_number"p)
	fi
	# If $ip is a private or CGNAT (100.64.0.0/10) IP address, the server must be behind NAT
	if grep -qE '^(10\.|172\.1[6789]\.|172\.2[0-9]\.|172\.3[01]\.|192\.168|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)' <<< "$ip"; then
		echo
		echo "This server is behind NAT. What is the public IPv4 address or hostname?"
		read -r -p 'Public IPv4 address / hostname: ' public_ip
		until valid_host "$public_ip"; do
			read -r -p 'Invalid IPv4 address / hostname, try again: ' public_ip
		done
	fi
	# If system has a single IPv6, it is selected automatically
	if [[ $(ip -6 addr | grep -c 'inet6 [23]') -eq 1 ]]; then
		ip6=$(ip -6 addr | grep 'inet6 [23]' | cut -d '/' -f 1 | grep -oE '([0-9a-fA-F]{0,4}:){1,7}[0-9a-fA-F]{0,4}')
	fi
	# If system has multiple IPv6, ask the user to select one
	if [[ $(ip -6 addr | grep -c 'inet6 [23]') -gt 1 ]]; then
		number_of_ip6=$(ip -6 addr | grep -c 'inet6 [23]')
		echo
		echo "Which IPv6 address should be used?"
		ip -6 addr | grep 'inet6 [23]' | cut -d '/' -f 1 | grep -oE '([0-9a-fA-F]{0,4}:){1,7}[0-9a-fA-F]{0,4}' | nl -s ') '
		read -r -p "IPv6 address [1]: " ip6_number
		until [[ -z "$ip6_number" || "$ip6_number" =~ ^[1-9][0-9]*$ && "$ip6_number" -le "$number_of_ip6" ]]; do
			echo "$ip6_number: invalid selection."
			read -r -p "IPv6 address [1]: " ip6_number
		done
		[[ -z "$ip6_number" ]] && ip6_number="1"
		ip6=$(ip -6 addr | grep 'inet6 [23]' | cut -d '/' -f 1 | grep -oE '([0-9a-fA-F]{0,4}:){1,7}[0-9a-fA-F]{0,4}' | sed -n "$ip6_number"p)
	fi
	echo
	echo "Which protocol should OpenVPN use?"
	echo "   1) UDP (recommended)"
	echo "   2) TCP"
	read -r -p "Protocol [1]: " protocol
	until [[ -z "$protocol" || "$protocol" =~ ^[12]$ ]]; do
		echo "$protocol: invalid selection."
		read -r -p "Protocol [1]: " protocol
	done
	case "$protocol" in
		1|"") 
		protocol=udp
		;;
		2) 
		protocol=tcp
		;;
	esac
	echo
	echo "What port should OpenVPN listen on?"
	read -r -p "Port [1194]: " port
	until [[ -z "$port" || "$port" =~ ^[1-9][0-9]*$ && "$port" -le 65535 ]]; do
		echo "$port: invalid port."
		read -r -p "Port [1194]: " port
	done
	[[ -z "$port" ]] && port="1194"
	# UDP is often throttled or blocked on restrictive networks. A second OpenVPN
	# instance listening on TCP lets clients fall back to it automatically
	if [[ "$protocol" = "udp" ]]; then
		echo
		echo "Enable a TCP fallback for networks where UDP is throttled or blocked?"
		echo "Clients will switch to it automatically when UDP fails."
		read -r -p "TCP fallback [Y/n]: " tcp_fallback
		until [[ "$tcp_fallback" =~ ^[yYnN]?$ ]]; do
			echo "$tcp_fallback: invalid selection."
			read -r -p "TCP fallback [Y/n]: " tcp_fallback
		done
		if [[ ! "$tcp_fallback" =~ ^[nN]$ ]]; then
			echo
			echo "What TCP port should the fallback listen on?"
			read -r -p "Port [443]: " tcp_port
			[[ -z "$tcp_port" ]] && tcp_port="443"
			until [[ "$tcp_port" =~ ^[1-9][0-9]*$ && "$tcp_port" -le 65535 ]] && [[ -z $(ss -Hltn "sport = :$tcp_port") ]]; do
				if [[ "$tcp_port" =~ ^[1-9][0-9]*$ && "$tcp_port" -le 65535 ]]; then
					echo "TCP port $tcp_port is already in use."
				else
					echo "$tcp_port: invalid port."
				fi
				read -r -p "Port [443]: " tcp_port
				[[ -z "$tcp_port" ]] && tcp_port="443"
			done
		fi
	fi
	echo
	# Obtain the system resolvers. Loopback addresses (systemd-resolved, dnsmasq,
	# unbound...) are skipped because they are unreachable from the clients
	system_dns=$(grep -s '^nameserver' /etc/resolv.conf | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | grep -v '^127\.' || true)
	# Needed for systems running systemd-resolved
	if [[ -z "$system_dns" && -e /run/systemd/resolve/resolv.conf ]]; then
		system_dns=$(grep '^nameserver' /run/systemd/resolve/resolv.conf | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | grep -v '^127\.' || true)
	fi
	echo "Select a DNS server for the clients:"
	echo "   1) Default system resolvers"
	echo "   2) Google"
	echo "   3) 1.1.1.1"
	echo "   4) OpenDNS"
	echo "   5) Quad9"
	echo "   6) Gcore"
	echo "   7) AdGuard"
	echo "   8) Specify custom resolvers"
	read -r -p "DNS server [1]: " dns
	until [[ ( -z "$dns" || "$dns" =~ ^[1-8]$ ) && ( -n "$system_dns" || "$dns" =~ ^[2-8]$ ) ]]; do
		if [[ -z "$dns" || "$dns" = "1" ]]; then
			echo "No usable system resolvers were found. Select another option."
		else
			echo "$dns: invalid selection."
		fi
		read -r -p "DNS server [1]: " dns
	done
	# If the user selected custom resolvers, we deal with that here
	if [[ "$dns" = "8" ]]; then
		echo
		until [[ -n "$custom_dns" ]]; do
			echo "Enter DNS servers (one or more IPv4 addresses, separated by commas or spaces):"
			read -r -p "DNS servers: " dns_input
			# Convert comma delimited to space delimited
			dns_input=$(echo "$dns_input" | tr ',' ' ')
			# Validate and build custom DNS IP list
			for dns_ip in $dns_input; do
				if valid_ipv4 "$dns_ip"; then
					if [[ -z "$custom_dns" ]]; then
						custom_dns="$dns_ip"
					else
						custom_dns="$custom_dns $dns_ip"
					fi
				fi
			done
			if [ -z "$custom_dns" ]; then
				echo "Invalid input."
			fi
		done
	fi
	echo
	echo "Enter a name for the first client:"
	read -r -p "Name [client]: " client
	client=${client:-client}
	until valid_client "$client"; do
		read -r -p "Invalid client name, try again: " client
	done
}

# Sourcing defines helpers for tests and never changes the host.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
set -eo pipefail
umask 077
unset ip6 public_ip tcp_port custom_dns
firewall=()
lightsail=false
profile_dir=/root/openvpn-clients

# Detect OS
# $os_version variables aren't always in use, but are kept here for convenience
if grep -qs "ubuntu" /etc/os-release; then
	os="ubuntu"
	os_version=$(grep 'VERSION_ID' /etc/os-release | cut -d '"' -f 2 | tr -d '.')
	group_name="nogroup"
elif [[ -e /etc/debian_version ]]; then
	os="debian"
	os_version=$(grep -oE '[0-9]+' /etc/debian_version | head -1)
	group_name="nogroup"
elif [[ -e /etc/almalinux-release || -e /etc/rocky-release || -e /etc/centos-release ]]; then
	os="centos"
	os_version=$(awk -F'[ .]' '/release/ {for (i=1;i<=NF;i++) if ($i=="release") {print $(i+1); exit}}' /etc/redhat-release)
	group_name="nobody"
elif [[ -e /etc/fedora-release ]]; then
	os="fedora"
	os_version=$(grep -oE '[0-9]+' /etc/fedora-release | head -1)
	group_name="nobody"
else
	echo "This installer seems to be running on an unsupported distribution.
Supported distros are Ubuntu, Debian, AlmaLinux, Rocky Linux, CentOS and Fedora."
	exit 1
fi

if [[ "$os" == "ubuntu" && "$os_version" -lt 2204 ]]; then
	echo "Ubuntu 22.04 or higher is required to use this installer.
This version of Ubuntu is too old and unsupported."
	exit 1
fi

if [[ "$os" == "debian" ]]; then
	if grep -q '/sid' /etc/debian_version; then
		echo "Debian Testing and Debian Unstable are unsupported by this installer."
		exit 1
	fi
	if [[ "$os_version" -lt 11 ]]; then
		echo "Debian 11 or higher is required to use this installer.
This version of Debian is too old and unsupported."
		exit 1
	fi
fi

if [[ "$os" == "centos" && "$os_version" -lt 9 ]]; then
	os_name=$(sed 's/ release.*//' /etc/redhat-release)
	echo "$os_name 9 or higher is required to use this installer.
This version of $os_name is too old and unsupported."
	exit 1
fi

# Detect environments where $PATH does not include the sbin directories
if ! grep -q sbin <<< "$PATH"; then
	echo 'PATH does not include sbin. Try using "su -" instead of "su".'
	exit 1
fi

if [[ "$EUID" -ne 0 ]]; then
	echo "This installer needs to be run with superuser privileges."
	exit 1
fi

if [[ ! -e /dev/net/tun ]] || ! ( exec 7<>/dev/net/tun ) 2>/dev/null; then
	echo "The system does not have the TUN device available.
TUN needs to be enabled before running this installer."
	exit 1
fi

exec 9>/run/openvpn-install.lock
flock -n 9 || die 'Another installation or PKI operation is in progress'
if (( $# )); then
	[[ $# == 3 && $1 == --lightsail ]] || die 'Usage: openvpn-install.sh [--lightsail PUBLIC_IPV4 CLIENT]'
	lightsail=true
	lightsail_settings "$2" "$3"
fi

if [[ ! -e /etc/openvpn/server/server.conf ]]; then
	[[ ! -e /etc/openvpn/server/easy-rsa && ! -e /etc/openvpn/server/ca.crt ]] || die 'Existing PKI detected. Inspect before reinstalling.'
	# Detect some Debian minimal setups where neither wget nor curl are installed
	downloader=()
	if ! hash wget 2>/dev/null && ! hash curl 2>/dev/null; then downloader=(curl); fi
	if ! "$lightsail"; then
		interactive_settings
	fi
	echo
	echo "OpenVPN installation is ready to begin."
	# Install a firewall if firewalld or iptables are not already available
	if ! systemctl is-active --quiet firewalld.service && ! hash iptables 2>/dev/null; then
		if [[ "$os" == "centos" || "$os" == "fedora" ]]; then
			firewall=(firewalld)
			# We don't want to silently enable firewalld, so we give a subtle warning
			# If the user continues, firewalld will be installed and enabled during setup
			echo "firewalld, which is required to manage routing tables, will also be installed."
		elif [[ "$os" == "debian" || "$os" == "ubuntu" ]]; then
			# iptables is way less invasive than firewalld so no warning is given
			firewall=(iptables)
		fi
	fi
	if ! "$lightsail"; then read -n1 -r -p "Press any key to continue..."; fi
	# If running inside a container, disable LimitNPROC to prevent conflicts
	if systemd-detect-virt -cq; then
		mkdir -p /etc/systemd/system/openvpn-server@server.service.d/ 2>/dev/null
		echo "[Service]
LimitNPROC=infinity" > /etc/systemd/system/openvpn-server@server.service.d/disable-limitnproc.conf
		if [[ -n "$tcp_port" ]]; then
			mkdir -p /etc/systemd/system/openvpn-server@server-tcp.service.d/ 2>/dev/null
			cp /etc/systemd/system/openvpn-server@server.service.d/disable-limitnproc.conf /etc/systemd/system/openvpn-server@server-tcp.service.d/
		fi
	fi
	if [[ "$os" = "debian" || "$os" = "ubuntu" ]]; then
		if "$lightsail"; then export DEBIAN_FRONTEND=noninteractive; fi
		apt-get update
		apt-get install -y --no-install-recommends openvpn openssl ca-certificates tar "${firewall[@]}" "${downloader[@]}"
	elif [[ "$os" = "centos" ]]; then
		dnf install -y epel-release
		dnf install -y openvpn openssl ca-certificates tar "${firewall[@]}" "${downloader[@]}"
	else
		# Else, OS must be Fedora
		dnf install -y openvpn openssl ca-certificates tar "${firewall[@]}" "${downloader[@]}"
	fi
	# If firewalld was just installed, enable it
	if [[ ${firewall[0]} == firewalld ]]; then
		systemctl enable --now firewalld.service
	fi
	# The parent must also be traversable when the package was installed with umask 077.
	chmod o+x /etc/openvpn
	install -d -m 711 /etc/openvpn/server
	install_easyrsa /etc/openvpn/server/easy-rsa
	cd /etc/openvpn/server/easy-rsa/ || exit 1
	# Create the PKI, set up the CA and create TLS key
	EASYRSA_ALGO=ec ./easyrsa --batch init-pki
	./easyrsa --batch build-ca nopass
	./easyrsa gen-tls-crypt-key
	./easyrsa --batch --days=1825 build-server-full server nopass
	./easyrsa --batch --days=3650 gen-crl
	install -m 600 pki/ca.crt pki/issued/server.crt pki/private/server.key /etc/openvpn/server/
	install -m 600 pki/private/easyrsa-tls.key /etc/openvpn/server/tc.key
	publish_crl /etc/openvpn/server
	# Generate server.conf
	echo "local $ip
port $port
proto $protocol
dev tun
ca ca.crt
cert server.crt
key server.key
dh none
tls-version-min 1.2
remote-cert-tls client
data-ciphers AES-256-GCM:AES-128-GCM
allow-compression no
auth SHA512
tls-crypt tc.key
topology subnet
server 10.8.0.0 255.255.255.0" > /etc/openvpn/server/server.conf
	# IPv6
	if "$lightsail"; then
		# Keep IPv6 inside the tunnel and answer it as unreachable on this IPv4 exit.
		sed -i 's/^dev tun$/dev tun8/' /etc/openvpn/server/server.conf
		echo 'server-ipv6 fddd:1194:1194:1194::/64
block-ipv6
push "redirect-gateway def1 ipv6 bypass-dhcp"' >> /etc/openvpn/server/server.conf
	elif [[ -z "$ip6" ]]; then
		echo 'push "redirect-gateway def1 bypass-dhcp"' >> /etc/openvpn/server/server.conf
	else
		echo 'server-ipv6 fddd:1194:1194:1194::/64' >> /etc/openvpn/server/server.conf
		echo 'push "redirect-gateway def1 ipv6 bypass-dhcp"' >> /etc/openvpn/server/server.conf
	fi
	echo 'ifconfig-pool-persist ipp.txt' >> /etc/openvpn/server/server.conf
	# DNS
	case "$dns" in
		1|"")
			for dns_ip in $system_dns; do
				echo "push \"dhcp-option DNS $dns_ip\"" >> /etc/openvpn/server/server.conf
			done
		;;
		2)
			echo 'push "dhcp-option DNS 8.8.8.8"' >> /etc/openvpn/server/server.conf
			echo 'push "dhcp-option DNS 8.8.4.4"' >> /etc/openvpn/server/server.conf
		;;
		3)
			echo 'push "dhcp-option DNS 1.1.1.1"' >> /etc/openvpn/server/server.conf
			echo 'push "dhcp-option DNS 1.0.0.1"' >> /etc/openvpn/server/server.conf
		;;
		4)
			echo 'push "dhcp-option DNS 208.67.222.222"' >> /etc/openvpn/server/server.conf
			echo 'push "dhcp-option DNS 208.67.220.220"' >> /etc/openvpn/server/server.conf
		;;
		5)
			echo 'push "dhcp-option DNS 9.9.9.9"' >> /etc/openvpn/server/server.conf
			echo 'push "dhcp-option DNS 149.112.112.112"' >> /etc/openvpn/server/server.conf
		;;
		6)
			echo 'push "dhcp-option DNS 95.85.95.85"' >> /etc/openvpn/server/server.conf
			echo 'push "dhcp-option DNS 2.56.220.2"' >> /etc/openvpn/server/server.conf
		;;
		7)
			echo 'push "dhcp-option DNS 94.140.14.14"' >> /etc/openvpn/server/server.conf
			echo 'push "dhcp-option DNS 94.140.15.15"' >> /etc/openvpn/server/server.conf
		;;
		8)
		for dns_ip in $custom_dns; do
			echo "push \"dhcp-option DNS $dns_ip\"" >> /etc/openvpn/server/server.conf
		done
		;;
	esac
	echo 'push "block-outside-dns"' >> /etc/openvpn/server/server.conf
	# Clients detect a dead link (and fall back to TCP, if enabled) after 60 seconds
	# mssfix avoids stalls on paths with a reduced MTU (PPPoE, mobile networks...)
	echo "keepalive 10 60
user nobody
group $group_name
persist-key
persist-tun
verb 3
crl-verify /etc/openvpn/server/crl.pem" >> /etc/openvpn/server/server.conf
	if [[ "$protocol" = "udp" ]]; then
		echo "mssfix 1360
explicit-exit-notify" >> /etc/openvpn/server/server.conf
	fi
	# The TCP fallback instance shares the PKI and settings with the main one, but
	# needs its own port, subnets and pool file
	if [[ -n "$tcp_port" ]]; then
		sed -e "s/^port .*/port $tcp_port/" \
			-e 's/^proto .*/proto tcp/' \
			-e 's/^server 10\.8\.0\.0 /server 10.9.0.0 /' \
			-e 's/^server-ipv6 fddd:1194:1194:1194::/server-ipv6 fddd:1194:1194:1195::/' \
			-e 's/^ifconfig-pool-persist .*/ifconfig-pool-persist ipp-tcp.txt/' \
			-e 's/^dev tun8$/dev tun9/' -e '/^mssfix /d' -e '/^explicit-exit-notify/d' \
			/etc/openvpn/server/server.conf > /etc/openvpn/server/server-tcp.conf
	fi
	# Enable net.ipv4.ip_forward for the system
	echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-openvpn-forward.conf
	# Enable without waiting for a reboot or service restart
	echo 1 > /proc/sys/net/ipv4/ip_forward
	if [[ -n "$ip6" ]]; then
		# Enable net.ipv6.conf.all.forwarding for the system
		echo "net.ipv6.conf.all.forwarding=1" >> /etc/sysctl.d/99-openvpn-forward.conf
		# Enable without waiting for a reboot or service restart
		echo 1 > /proc/sys/net/ipv6/conf/all/forwarding
	fi
	if "$lightsail"; then
		iptables_path=$(command -v iptables)
		ip6tables_path=$(command -v ip6tables)
		lightsail_firewall "$iptables_path" "$ip6tables_path" > /etc/systemd/system/openvpn-iptables.service
		for instance in server server-tcp; do
			dropin=/etc/systemd/system/openvpn-server@$instance.service.d
			mkdir -p "$dropin"
			echo '[Unit]
BindsTo=openvpn-iptables.service
After=openvpn-iptables.service' > "$dropin/10-vpn-firewall.conf"
		done
		systemctl daemon-reload
		systemctl enable --now openvpn-iptables.service
	elif systemctl is-active --quiet firewalld.service; then
		# Using both permanent and not permanent rules to avoid a firewalld
		# reload.
		# We don't use --add-service=openvpn because that would only work with
		# the default port and protocol.
		firewall-cmd --add-port="$port"/"$protocol"
		firewall-cmd --zone=trusted --add-source=10.8.0.0/24
		firewall-cmd --permanent --add-port="$port"/"$protocol"
		firewall-cmd --permanent --zone=trusted --add-source=10.8.0.0/24
		# Set NAT for the VPN subnet
		firewall-cmd --direct --add-rule ipv4 nat POSTROUTING 0 -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j SNAT --to "$ip"
		firewall-cmd --permanent --direct --add-rule ipv4 nat POSTROUTING 0 -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j SNAT --to "$ip"
		if [[ -n "$ip6" ]]; then
			firewall-cmd --zone=trusted --add-source=fddd:1194:1194:1194::/64
			firewall-cmd --permanent --zone=trusted --add-source=fddd:1194:1194:1194::/64
			firewall-cmd --direct --add-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1194::/64 ! -d fddd:1194:1194:1194::/64 -j SNAT --to "$ip6"
			firewall-cmd --permanent --direct --add-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1194::/64 ! -d fddd:1194:1194:1194::/64 -j SNAT --to "$ip6"
		fi
		if [[ -n "$tcp_port" ]]; then
			firewall-cmd --add-port="$tcp_port"/tcp
			firewall-cmd --zone=trusted --add-source=10.9.0.0/24
			firewall-cmd --permanent --add-port="$tcp_port"/tcp
			firewall-cmd --permanent --zone=trusted --add-source=10.9.0.0/24
			firewall-cmd --direct --add-rule ipv4 nat POSTROUTING 0 -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to "$ip"
			firewall-cmd --permanent --direct --add-rule ipv4 nat POSTROUTING 0 -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to "$ip"
			if [[ -n "$ip6" ]]; then
				firewall-cmd --zone=trusted --add-source=fddd:1194:1194:1195::/64
				firewall-cmd --permanent --zone=trusted --add-source=fddd:1194:1194:1195::/64
				firewall-cmd --direct --add-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to "$ip6"
				firewall-cmd --permanent --direct --add-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to "$ip6"
			fi
		fi
	else
		# Create a service to set up persistent iptables rules
		iptables_path=$(command -v iptables)
		ip6tables_path=$(command -v ip6tables)
		# nf_tables is not available as standard in OVZ kernels. So use iptables-legacy
		# if we are in OVZ, with a nf_tables backend and iptables-legacy is available.
		if [[ $(systemd-detect-virt) == "openvz" ]] && [[ $(readlink -f "$(command -v iptables)") == *nft* ]] && hash iptables-legacy 2>/dev/null; then
			iptables_path=$(command -v iptables-legacy)
			ip6tables_path=$(command -v ip6tables-legacy)
		fi
		echo "[Unit]
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$iptables_path -w 5 -t nat -A POSTROUTING -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j SNAT --to $ip
ExecStart=$iptables_path -w 5 -I INPUT -p $protocol --dport $port -j ACCEPT
ExecStart=$iptables_path -w 5 -I FORWARD -s 10.8.0.0/24 -j ACCEPT
ExecStart=$iptables_path -w 5 -I FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT
ExecStop=$iptables_path -w 5 -t nat -D POSTROUTING -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j SNAT --to $ip
ExecStop=$iptables_path -w 5 -D INPUT -p $protocol --dport $port -j ACCEPT
ExecStop=$iptables_path -w 5 -D FORWARD -s 10.8.0.0/24 -j ACCEPT
ExecStop=$iptables_path -w 5 -D FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT" > /etc/systemd/system/openvpn-iptables.service
		if [[ -n "$ip6" ]]; then
			echo "ExecStart=$ip6tables_path -w 5 -t nat -A POSTROUTING -s fddd:1194:1194:1194::/64 ! -d fddd:1194:1194:1194::/64 -j SNAT --to $ip6
ExecStart=$ip6tables_path -w 5 -I FORWARD -s fddd:1194:1194:1194::/64 -j ACCEPT
ExecStart=$ip6tables_path -w 5 -I FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT
ExecStop=$ip6tables_path -w 5 -t nat -D POSTROUTING -s fddd:1194:1194:1194::/64 ! -d fddd:1194:1194:1194::/64 -j SNAT --to $ip6
ExecStop=$ip6tables_path -w 5 -D FORWARD -s fddd:1194:1194:1194::/64 -j ACCEPT
ExecStop=$ip6tables_path -w 5 -D FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT" >> /etc/systemd/system/openvpn-iptables.service
		fi
		if [[ -n "$tcp_port" ]]; then
			echo "ExecStart=$iptables_path -w 5 -t nat -A POSTROUTING -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to $ip
ExecStart=$iptables_path -w 5 -I INPUT -p tcp --dport $tcp_port -j ACCEPT
ExecStart=$iptables_path -w 5 -I FORWARD -s 10.9.0.0/24 -j ACCEPT
ExecStop=$iptables_path -w 5 -t nat -D POSTROUTING -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to $ip
ExecStop=$iptables_path -w 5 -D INPUT -p tcp --dport $tcp_port -j ACCEPT
ExecStop=$iptables_path -w 5 -D FORWARD -s 10.9.0.0/24 -j ACCEPT" >> /etc/systemd/system/openvpn-iptables.service
			if [[ -n "$ip6" ]]; then
				echo "ExecStart=$ip6tables_path -w 5 -t nat -A POSTROUTING -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to $ip6
ExecStart=$ip6tables_path -w 5 -I FORWARD -s fddd:1194:1194:1195::/64 -j ACCEPT
ExecStop=$ip6tables_path -w 5 -t nat -D POSTROUTING -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to $ip6
ExecStop=$ip6tables_path -w 5 -D FORWARD -s fddd:1194:1194:1195::/64 -j ACCEPT" >> /etc/systemd/system/openvpn-iptables.service
			fi
		fi
		echo "RemainAfterExit=yes
[Install]
WantedBy=multi-user.target" >> /etc/systemd/system/openvpn-iptables.service
		systemctl enable --now openvpn-iptables.service
	fi
	# If SELinux is enabled and a custom port was selected, we need this
	if grep -q "Current mode.*enforcing" < <(sestatus 2>/dev/null) && [[ "$port" != 1194 || -n "$tcp_port" && "$tcp_port" != 1194 ]]; then
		# Install semanage if not already present
		if ! hash semanage 2>/dev/null; then
				dnf install -y policycoreutils-python-utils
		fi
		# Ports already defined in the policy (e.g. 443 as http_port_t) need -m instead of -a
		if [[ "$port" != 1194 ]]; then
			semanage port -a -t openvpn_port_t -p "$protocol" "$port" 2>/dev/null || semanage port -m -t openvpn_port_t -p "$protocol" "$port"
		fi
		if [[ -n "$tcp_port" && "$tcp_port" != 1194 ]]; then
			semanage port -a -t openvpn_port_t -p tcp "$tcp_port" 2>/dev/null || semanage port -m -t openvpn_port_t -p tcp "$tcp_port"
		fi
	fi
	# If the server is behind NAT, use the correct IP address
	[[ -n "$public_ip" ]] && ip="$public_ip"
	# client-common.txt is created so we have a template to add further users later
	# Remotes are tried in order: if the UDP server does not answer within
	# server-poll-timeout, or the link dies (ping-restart), the client moves on to TCP
	echo "client
dev tun
remote $ip $port $protocol" > /etc/openvpn/server/client-common.txt
	if [[ -n "$tcp_port" ]]; then
		echo "remote $ip $tcp_port tcp" >> /etc/openvpn/server/client-common.txt
	fi
	echo "server-poll-timeout 10
connect-retry 2 30
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
verify-x509-name server name
auth-nocache
tls-version-min 1.2
mssfix 1360
auth SHA512
ignore-unknown-option block-outside-dns
verb 3" >> /etc/openvpn/server/client-common.txt
	# Enable and start the OpenVPN service
	systemctl enable --now openvpn-server@server.service
	if [[ -n "$tcp_port" ]]; then
		systemctl enable --now openvpn-server@server-tcp.service
	fi
	systemctl is-active --quiet openvpn-server@server.service
	if [[ -n $tcp_port ]]; then systemctl is-active --quiet openvpn-server@server-tcp.service; fi
	issue_client
	echo
	echo "Finished!"
	echo
	echo "The client configuration is available in:" "$profile_dir"/"$client.ovpn"
	echo "New clients can be added by running this script again."
else
	clear || true
	echo "OpenVPN is already installed."
	echo
	echo "Select an option:"
	echo "   1) Add a new client"
	echo "   2) Revoke an existing client"
	echo "   3) Remove OpenVPN"
	echo "   4) Enable TCP fallback"
	echo "   5) Exit"
	read -r -p "Option: " option
	until [[ "$option" =~ ^[1-5]$ ]]; do
		echo "$option: invalid selection."
		read -r -p "Option: " option
	done
	case "$option" in
		1)
			echo
			echo "Provide a name for the client:"
			read -r -p "Name: " client
			while ! valid_client "$client" || [[ -e /etc/openvpn/server/easy-rsa/pki/issued/"$client".crt ]]; do
				read -r -p "Invalid or existing name, try again: " client
			done
			cd /etc/openvpn/server/easy-rsa/ || exit 1
			issue_client
			echo
			echo "$client added. Configuration available in:" "$profile_dir"/"$client.ovpn"
			exit
		;;
		2)
			# This option could be documented a bit better and maybe even be simplified
			# ...but what can I say, I want some sleep too
			number_of_clients=$(awk 'NR>1 && /^V/{n++} END{print n+0}' /etc/openvpn/server/easy-rsa/pki/index.txt)
			if [[ "$number_of_clients" = 0 ]]; then
				echo
				echo "There are no existing clients!"
				exit
			fi
			echo
			echo "Select the client to revoke:"
			tail -n +2 /etc/openvpn/server/easy-rsa/pki/index.txt | grep "^V" | cut -d '=' -f 2 | nl -s ') '
			read -r -p "Client: " client_number
			until [[ "$client_number" =~ ^[1-9][0-9]*$ && "$client_number" -le "$number_of_clients" ]]; do
				echo "$client_number: invalid selection."
				read -r -p "Client: " client_number
			done
			client=$(tail -n +2 /etc/openvpn/server/easy-rsa/pki/index.txt | grep "^V" | cut -d '=' -f 2 | sed -n "$client_number"p)
			echo
			read -r -p "Confirm $client revocation? [y/N]: " revoke
			until [[ "$revoke" =~ ^[yYnN]*$ ]]; do
				echo "$revoke: invalid selection."
				read -r -p "Confirm $client revocation? [y/N]: " revoke
			done
			if [[ "$revoke" =~ ^[yY]$ ]]; then
				[[ $client =~ ^[a-zA-Z0-9_-]+$ && $client != server && $client != ca ]] || die 'Invalid certificate name'
				cd /etc/openvpn/server/easy-rsa/ || exit 1
				./easyrsa --batch revoke "$client"
				./easyrsa --batch --days=3650 gen-crl
				publish_crl /etc/openvpn/server
				rm -f /etc/openvpn/server/easy-rsa/pki/reqs/"$client".req
				rm -f /etc/openvpn/server/easy-rsa/pki/private/"$client".key
				# These also contain the private key of the revoked client
				rm -f /etc/openvpn/server/easy-rsa/pki/inline/private/"$client".inline
				rm -f "$profile_dir"/"$client".ovpn
				rm -f "$profile_dir/$client.pass" "$profile_dir/$client.cn.ovpn" "$profile_dir/$client.apps.ovpn"
				echo
				echo "$client revoked!"
			else
				echo
				echo "$client revocation aborted!"
			fi
			exit
		;;
		3)
			echo
			read -r -p "Confirm OpenVPN removal? [y/N]: " remove
			until [[ "$remove" =~ ^[yYnN]*$ ]]; do
				echo "$remove: invalid selection."
				read -r -p "Confirm OpenVPN removal? [y/N]: " remove
			done
			if [[ "$remove" =~ ^[yY]$ ]]; then
				port=$(grep '^port ' /etc/openvpn/server/server.conf | cut -d " " -f 2)
				protocol=$(grep '^proto ' /etc/openvpn/server/server.conf | cut -d " " -f 2)
				# Port of the TCP fallback, if it was enabled
				tcp_port=$(grep -s '^port ' /etc/openvpn/server/server-tcp.conf | cut -d " " -f 2 || true)
				if systemctl is-active --quiet firewalld.service; then
					ip=$(firewall-cmd --direct --get-rules ipv4 nat POSTROUTING | grep '\-s 10.8.0.0/24 '"'"'!'"'"' -d 10.8.0.0/24' | grep -oE '[^ ]+$')
					# Using both permanent and not permanent rules to avoid a firewalld reload.
					firewall-cmd --remove-port="$port"/"$protocol"
					firewall-cmd --zone=trusted --remove-source=10.8.0.0/24
					firewall-cmd --permanent --remove-port="$port"/"$protocol"
					firewall-cmd --permanent --zone=trusted --remove-source=10.8.0.0/24
					firewall-cmd --direct --remove-rule ipv4 nat POSTROUTING 0 -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j SNAT --to "$ip"
					firewall-cmd --permanent --direct --remove-rule ipv4 nat POSTROUTING 0 -s 10.8.0.0/24 ! -d 10.8.0.0/24 -j SNAT --to "$ip"
					if grep -qs "server-ipv6" /etc/openvpn/server/server.conf; then
						ip6=$(firewall-cmd --direct --get-rules ipv6 nat POSTROUTING | grep '\-s fddd:1194:1194:1194::/64 '"'"'!'"'"' -d fddd:1194:1194:1194::/64' | grep -oE '[^ ]+$')
						firewall-cmd --zone=trusted --remove-source=fddd:1194:1194:1194::/64
						firewall-cmd --permanent --zone=trusted --remove-source=fddd:1194:1194:1194::/64
						firewall-cmd --direct --remove-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1194::/64 ! -d fddd:1194:1194:1194::/64 -j SNAT --to "$ip6"
						firewall-cmd --permanent --direct --remove-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1194::/64 ! -d fddd:1194:1194:1194::/64 -j SNAT --to "$ip6"
					fi
					if [[ -n "$tcp_port" ]]; then
						firewall-cmd --remove-port="$tcp_port"/tcp
						firewall-cmd --zone=trusted --remove-source=10.9.0.0/24
						firewall-cmd --permanent --remove-port="$tcp_port"/tcp
						firewall-cmd --permanent --zone=trusted --remove-source=10.9.0.0/24
						firewall-cmd --direct --remove-rule ipv4 nat POSTROUTING 0 -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to "$ip"
						firewall-cmd --permanent --direct --remove-rule ipv4 nat POSTROUTING 0 -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to "$ip"
						if grep -qs "server-ipv6" /etc/openvpn/server/server-tcp.conf; then
							firewall-cmd --zone=trusted --remove-source=fddd:1194:1194:1195::/64
							firewall-cmd --permanent --zone=trusted --remove-source=fddd:1194:1194:1195::/64
							firewall-cmd --direct --remove-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to "$ip6"
							firewall-cmd --permanent --direct --remove-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to "$ip6"
						fi
					fi
				else
					systemctl disable --now openvpn-iptables.service
					rm -f /etc/systemd/system/openvpn-iptables.service
				fi
				if grep -q "Current mode.*enforcing" < <(sestatus 2>/dev/null); then
					if [[ "$port" != 1194 ]]; then
						semanage port -d -t openvpn_port_t -p "$protocol" "$port"
					fi
					if [[ -n "$tcp_port" && "$tcp_port" != 1194 ]]; then
						semanage port -d -t openvpn_port_t -p tcp "$tcp_port"
					fi
				fi
				systemctl disable --now openvpn-server@server.service
				rm -f /etc/systemd/system/openvpn-server@server.service.d/disable-limitnproc.conf
				if [[ -n "$tcp_port" ]]; then
					systemctl disable --now openvpn-server@server-tcp.service
					rm -f /etc/systemd/system/openvpn-server@server-tcp.service.d/disable-limitnproc.conf
				fi
				rm -f /etc/systemd/system/openvpn-server@{server,server-tcp}.service.d/10-vpn-firewall.conf
				systemctl daemon-reload
				rm -f /etc/sysctl.d/99-openvpn-forward.conf
				if [[ "$os" = "debian" || "$os" = "ubuntu" ]]; then
					rm -rf /etc/openvpn/server
					apt-get remove --purge -y openvpn
				else
					# Else, OS must be CentOS or Fedora
					dnf remove -y openvpn
					rm -rf /etc/openvpn/server
				fi
				echo
				echo "OpenVPN removed!"
			else
				echo
				echo "OpenVPN removal aborted!"
			fi
			exit
		;;
		4)
			if [[ -e /etc/openvpn/server/server-tcp.conf ]]; then
				echo
				echo "The TCP fallback is already enabled."
				exit
			fi
			if ! grep -q '^proto udp' /etc/openvpn/server/server.conf; then
				echo
				echo "The TCP fallback is only available when OpenVPN uses UDP."
				exit
			fi
			echo
			echo "What TCP port should the fallback listen on?"
			read -r -p "Port [443]: " tcp_port
			[[ -z "$tcp_port" ]] && tcp_port="443"
			until [[ "$tcp_port" =~ ^[1-9][0-9]*$ && "$tcp_port" -le 65535 ]] && [[ -z $(ss -Hltn "sport = :$tcp_port") ]]; do
				if [[ "$tcp_port" =~ ^[1-9][0-9]*$ && "$tcp_port" -le 65535 ]]; then
					echo "TCP port $tcp_port is already in use."
				else
					echo "$tcp_port: invalid port."
				fi
				read -r -p "Port [443]: " tcp_port
				[[ -z "$tcp_port" ]] && tcp_port="443"
			done
			ip=$(grep '^local ' /etc/openvpn/server/server.conf | cut -d " " -f 2)
			# The TCP fallback instance shares the PKI and settings with the main one, but
			# needs its own port, subnets and pool file
			sed -e "s/^port .*/port $tcp_port/" \
				-e 's/^proto .*/proto tcp/' \
				-e 's/^server 10\.8\.0\.0 /server 10.9.0.0 /' \
				-e 's/^server-ipv6 fddd:1194:1194:1194::/server-ipv6 fddd:1194:1194:1195::/' \
				-e 's/^ifconfig-pool-persist .*/ifconfig-pool-persist ipp-tcp.txt/' \
				-e 's/^dev tun8$/dev tun9/' -e '/^mssfix /d' -e '/^explicit-exit-notify/d' \
				/etc/openvpn/server/server.conf > /etc/openvpn/server/server-tcp.conf
			# If running inside a container, disable LimitNPROC to prevent conflicts
			if systemd-detect-virt -cq; then
				mkdir -p /etc/systemd/system/openvpn-server@server-tcp.service.d/ 2>/dev/null
				echo "[Service]
LimitNPROC=infinity" > /etc/systemd/system/openvpn-server@server-tcp.service.d/disable-limitnproc.conf
			fi
			if systemctl is-active --quiet firewalld.service; then
				# Using both permanent and not permanent rules to avoid a firewalld reload.
				firewall-cmd --add-port="$tcp_port"/tcp
				firewall-cmd --zone=trusted --add-source=10.9.0.0/24
				firewall-cmd --permanent --add-port="$tcp_port"/tcp
				firewall-cmd --permanent --zone=trusted --add-source=10.9.0.0/24
				firewall-cmd --direct --add-rule ipv4 nat POSTROUTING 0 -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to "$ip"
				firewall-cmd --permanent --direct --add-rule ipv4 nat POSTROUTING 0 -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to "$ip"
				if grep -qs "server-ipv6" /etc/openvpn/server/server.conf; then
					ip6=$(firewall-cmd --direct --get-rules ipv6 nat POSTROUTING | grep '\-s fddd:1194:1194:1194::/64 '"'"'!'"'"' -d fddd:1194:1194:1194::/64' | grep -oE '[^ ]+$')
					firewall-cmd --zone=trusted --add-source=fddd:1194:1194:1195::/64
					firewall-cmd --permanent --zone=trusted --add-source=fddd:1194:1194:1195::/64
					firewall-cmd --direct --add-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to "$ip6"
					firewall-cmd --permanent --direct --add-rule ipv6 nat POSTROUTING 0 -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to "$ip6"
				fi
			else
				# Reuse the iptables binaries chosen during installation (iptables-legacy in OVZ)
				iptables_path=$(grep -m 1 'POSTROUTING -s 10.8.0.0/24 ' /etc/systemd/system/openvpn-iptables.service | cut -d '=' -f 2 | cut -d ' ' -f 1)
				# Stop the service before editing it, so that ExecStop removes exactly the
				# rules that are currently applied
				systemctl stop openvpn-iptables.service
				# Strip the end of the unit, add the new rules and restore it
				sed -i '/^RemainAfterExit=yes/,$d' /etc/systemd/system/openvpn-iptables.service
				echo "ExecStart=$iptables_path -w 5 -t nat -A POSTROUTING -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to $ip
ExecStart=$iptables_path -w 5 -I INPUT -p tcp --dport $tcp_port -j ACCEPT
ExecStart=$iptables_path -w 5 -I FORWARD -s 10.9.0.0/24 -j ACCEPT
ExecStop=$iptables_path -w 5 -t nat -D POSTROUTING -s 10.9.0.0/24 ! -d 10.9.0.0/24 -j SNAT --to $ip
ExecStop=$iptables_path -w 5 -D INPUT -p tcp --dport $tcp_port -j ACCEPT
ExecStop=$iptables_path -w 5 -D FORWARD -s 10.9.0.0/24 -j ACCEPT" >> /etc/systemd/system/openvpn-iptables.service
				if grep -qs "server-ipv6" /etc/openvpn/server/server.conf; then
					ip6tables_path=$(grep -m 1 'POSTROUTING -s fddd:1194:1194:1194::/64 ' /etc/systemd/system/openvpn-iptables.service | cut -d '=' -f 2 | cut -d ' ' -f 1)
					ip6=$(grep -m 1 'POSTROUTING -s fddd:1194:1194:1194::/64 ' /etc/systemd/system/openvpn-iptables.service | grep -oE '[^ ]+$')
					echo "ExecStart=$ip6tables_path -w 5 -t nat -A POSTROUTING -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to $ip6
ExecStart=$ip6tables_path -w 5 -I FORWARD -s fddd:1194:1194:1195::/64 -j ACCEPT
ExecStop=$ip6tables_path -w 5 -t nat -D POSTROUTING -s fddd:1194:1194:1195::/64 ! -d fddd:1194:1194:1195::/64 -j SNAT --to $ip6
ExecStop=$ip6tables_path -w 5 -D FORWARD -s fddd:1194:1194:1195::/64 -j ACCEPT" >> /etc/systemd/system/openvpn-iptables.service
				fi
				echo "RemainAfterExit=yes
[Install]
WantedBy=multi-user.target" >> /etc/systemd/system/openvpn-iptables.service
				systemctl daemon-reload
				systemctl start openvpn-iptables.service
			fi
			# If SELinux is enabled and a custom port was selected, we need this
			if grep -q "Current mode.*enforcing" < <(sestatus 2>/dev/null) && [[ "$tcp_port" != 1194 ]]; then
				# Install semanage if not already present
				if ! hash semanage 2>/dev/null; then
					dnf install -y policycoreutils-python-utils
				fi
				# Ports already defined in the policy (e.g. 443 as http_port_t) need -m instead of -a
				semanage port -a -t openvpn_port_t -p tcp "$tcp_port" 2>/dev/null || semanage port -m -t openvpn_port_t -p tcp "$tcp_port"
			fi
			# Add the TCP remote after the UDP one, using the same public address
			remote_host=$(grep -m 1 '^remote ' /etc/openvpn/server/client-common.txt | cut -d " " -f 2)
			echo "remote $remote_host $tcp_port tcp" >> /etc/openvpn/server/client-common.txt
			# Templates from older installs lack these. Without server-poll-timeout, clients
			# wait 120 seconds for the UDP server before moving on to TCP
			grep -q '^server-poll-timeout ' /etc/openvpn/server/client-common.txt || echo "server-poll-timeout 10" >> /etc/openvpn/server/client-common.txt
			grep -q '^connect-retry ' /etc/openvpn/server/client-common.txt || echo "connect-retry 2 30" >> /etc/openvpn/server/client-common.txt
			systemctl enable --now openvpn-server@server-tcp.service
			echo
			echo "TCP fallback enabled on port $tcp_port."
			echo
			# Existing .ovpn files keep working over UDP, but need to be rebuilt to use the fallback
			echo "Rebuilding the configuration of existing clients:"
			for client in $(tail -n +2 /etc/openvpn/server/easy-rsa/pki/index.txt | grep "^V" | cut -d '=' -f 2); do
				if [[ -e /etc/openvpn/server/easy-rsa/pki/inline/private/"$client".inline ]]; then
					export_client "$client" "$profile_dir" /etc/openvpn/server
					echo "   $profile_dir/$client.ovpn"
				else
					echo "   $client: inline file not found, add \"remote $remote_host $tcp_port tcp\" to its .ovpn manually"
				fi
			done
			echo "Distribute the updated files to the clients."
			exit
		;;
		5)
			exit
		;;
	esac
fi
