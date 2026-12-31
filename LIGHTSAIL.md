# Lightsail 部署与国内直连

适用于新装 Ubuntu 24.04 LTS、已绑定固定公网 IPv4、使用 systemd 和 iptables 的专用实例。此分支的 Lightsail 模式使用 UDP 1194，UDP 失败时转到 TCP 443。服务器出口只使用 IPv4。客户端隧道内的 IPv6 会收到不可达响应，避免非预期绕行。仅支持 IPv6 的服务可能无法使用。

## 在实例上安装

1. 在 Lightsail 确认实例名、区域和固定 IP。在 Networking 的 IPv4 防火墙添加 **UDP 1194** 和 **TCP 443**。有稳定来源地址时限定到客户端地址段。保留原有的浏览器 SSH 限制。无需开放公网 SSH、HTTP 或 IPv6 入站。TCP 443 必须空闲，不能和网站共用。
2. 通过浏览器 SSH 登录，进入解压后的脚本目录，确保文件来自可信来源。将下方示例 IP 换为该实例的静态 IPv4，设备名应唯一。需要 Python 3、TUN 设备和可访问的 Ubuntu 软件源、GitHub 与 APNIC。
3. 运行安装命令。全新安装会修改转发、NAT、systemd 和防火墙。固定使用 10.8.0.0/24、10.9.0.0/24 与 tun8、tun9。安装器会检查子网、端口、已有密钥和 firewalld 冲突。安装前保留现有配置的备份。

```bash
sudo bash lightsail.sh 192.0.2.10 phone01
```

重复运行会核实端点和服务、检查证书和刷新该设备的分流文件。首次安装中断时，先查出错步骤和服务日志。不要删除已有 PKI 或重新初始化 CA。此脚本不调用 AWS API，不修改 Lightsail 控制台的入站规则。

## 选择一份配置

文件位于 `/root/openvpn-clients/`。三份配置共用一个设备证书，同一时间只使用一份。私钥口令保存在单独的 `phone01.pass` 文件，用浏览器 SSH 在服务器上私下查看并存入密码管理器。配置含设备私钥及 tls-crypt 密钥，应通过私密渠道传输。不要公开配置或同时分发口令。

| 文件 | 适用方式 | 直连范围 |
| --- | --- | --- |
| `phone01.cn.ovpn` | 支持大量路由和域名路由的 OpenVPN 2.x 桌面客户端 | APNIC 标为 CN 的 IPv4 网段和 10 个常用域名 |
| `phone01.apps.ovpn` | 路由加载慢时的轻量版，要求支持域名路由 | 仅指定域名在建连时解析到的 IPv4 |
| `phone01.ovpn` | Android 按应用排除，或需要全隧道时 | 默认全隧道。须另行设置应用排除 |

- **Android** 可用 OpenVPN for Android 导入基础版，在配置的“允许的应用”中选排除模式，勾选微信、小红书、智谱清言等。检查系统的“阻止未使用 VPN 的连接”选项是否拦截被排除应用。此方式能覆盖应用内更换的域名及 CDN。
- **电脑** 建议先用 OpenVPN 社区版 2.6 测试完整分流版。每次连接要安装数千条路由，切换到 TCP 时可能重建。轻量版覆盖的域名列在 `cn_direct.py` 的 `APP_HOSTS`，包括微信、小红书、智谱清言和开放平台的常用入口。
- **iOS / iPadOS 和 OpenVPN Connect** 不保证接受这么多条路由、域名路由或 `net_gateway`。个人设备上普通 .ovpn 无法强制按应用排除。基础版未设置应用排除时仍会走 VPN。
- **边界** APNIC 是分配记录，无法保证物理位置。DNS 变化、未列出的子域名、应用内独立解析和海外 CDN 都可能影响结果，共享 IP 上的其他网站也可能直连。服务器向支持的客户端推送 1.1.1.1 和 1.0.0.1，未实现按域名分流 DNS。客户端前置解析会查询所列域名。企业或敏感网络应先审查直连范围。IP 例外在本地生效，服务器不会下发数千条路由。

单独生成仅含大陆网段的版本，可运行下面的命令。这里输入原始配置，输出另存。可选 `--registry` 指定本地 APNIC 快照。规则更新后需重新导入客户端。

```bash
sudo python3 -I cn_direct.py /root/openvpn-clients/phone01.ovpn /root/openvpn-clients/phone01.cn.ovpn
```

## 验证和维护

```bash
sudo systemctl status --no-pager openvpn-iptables openvpn-server@server openvpn-server@server-tcp
sudo journalctl -u openvpn-server@server -u openvpn-server@server-tcp -n 40 --no-pager
sudo ss -lun 'sport = :1194'
sudo ss -ltn 'sport = :443'
```

服务端监听成功后，仍需从外部设备连接。Linux 客户端可用 `ip route get 223.5.5.5` 检查本地网关，`ip route get 1.1.1.1` 检查 VPN 网关。再核对应用实际连接地址。Windows 可用 `Find-NetRoute -RemoteIPAddress 223.5.5.5`。在客户端临时屏蔽 UDP 1194 可测试 TCP 备用。不要断开唯一的管理通道。

- 每台设备单独签发证书。运行 `sudo bash openvpn-install.sh` 选择添加或吊销，再用相同的公网 IP 和新设备名运行 `lightsail.sh`。新客户端证书 365 天，服务端证书 1825 天，提前更换。私钥和 CA 仅限 root 管理。
- 吊销会阻止新连接，已有会话可能持续至重新认证。如需立即断开所有客户端，可重启两个实例，其他设备也会断线。已分发文件需自行清理。
- 暂停时先从 Lightsail 移除新增的两条 VPN 规则，再执行 `sudo systemctl disable --now openvpn-server@server openvpn-server@server-tcp openvpn-iptables`。此操作保留证书与软件包。彻底卸载的菜单项会移除整个 OpenVPN 服务目录，仅适合专用实例。关闭服务器不一定停止 Lightsail 计费。
- 交互模式保留其他发行版的安装流程，旧安装不会自动套用 Lightsail 隔离策略或自动重发加密私钥。已有配置请单独评估迁移。

## 本地检查

```bash
bash -n openvpn-install.sh
bash -n lightsail.sh
shellcheck -x openvpn-install.sh lightsail.sh tests/test_installer.sh
bash tests/test_installer.sh
python3 -m unittest discover -s tests -v
```

数据源为 [APNIC delegated-apnic-latest](https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest)。只解析 CN 的已分配和已指派 IPv4 地址，合并相邻网段，校验记录总数和规模。下载或检查失败时保留旧版。OpenVPN 客户端的路由行为见 [OpenVPN 2.6 手册](https://openvpn.net/community-docs/community-articles/openvpn-2-6-manual.html)。
