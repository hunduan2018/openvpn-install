**New: [wireguard-install](https://github.com/Nyr/wireguard-install) is also available.**

## openvpn-install
OpenVPN [road warrior](http://en.wikipedia.org/wiki/Road_warrior_%28computing%29) installer for Ubuntu, Debian, AlmaLinux, Rocky Linux, CentOS and Fedora.

### Lightsail and mainland China split tunneling

See [Lightsail 部署与国内直连](LIGHTSAIL.md) for the Ubuntu 24.04 installer, client profiles, firewall settings and verification. Use the files from this branch together. The upstream short URL downloads a different version.

### Interactive installation

From a trusted checkout of this branch, run `sudo bash openvpn-install.sh`. Run it again to manage clients, TCP fallback or removal. New exports are written under `/root/openvpn-clients/`. Only Lightsail mode automatically creates protected keys with separate passphrases and applies the cloud-specific firewall.

### I want to run my own VPN but don't have a server for that
You can get a VPS from just [2 EUR](https://alphavps.com/clients/aff.php?aff=474&pid=457&currency=1) or [2 USD](https://alphavps.com/clients/aff.php?aff=474&pid=457&currency=6) per month at [AlphaVPS](https://alphavps.com/clients/aff.php?aff=474&pid=457&currency=1).

### Donations
If you want to show your appreciation, you can donate via [PayPal](https://www.paypal.com/cgi-bin/webscr?cmd=_s-xclick&hosted_button_id=VBAYDL34Z7J6L) or [cryptocurrency](https://pastebin.com/raw/M2JJpQpC). Thanks!
