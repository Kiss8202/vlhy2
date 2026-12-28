

## 使用方法

### 下载并运行脚本

建议先下载到本地，检查内容后再执行：
## sing-box
```bash
wget -O /root/install.sh https://raw.githubusercontent.com/kiss8202/vlhy2/main/install.sh && bash /root/install.sh
```

## xray
```bash
wget -O /root/x-install.sh https://raw.githubusercontent.com/kiss8202/vlhy2/main/x-install.sh && bash /root/x-install.sh
```
Sing-Box 多协议管理脚本

一个面向生产环境、注重安全性与可维护性的 sing-box 多协议一体化管理脚本。支持多节点共存、同端口多协议部署、端口级中转绑定、域名/IP 分流以及 IPv4/IPv6 双栈精细化控制。

核心特性


1. 多协议支持与共存

• VLESS + Reality + Vision：抗审查首选，无需域名与证书，自动生成 X25519 密钥对与 ShortID。
• VLESS + TLS：支持 ws、gRPC、HTTPUpgrade 传输层，原生适配 Cloudflare CDN 回源端口与自定义路径。
• Hysteria2：基于 QUIC 的 UDP 高速协议，支持 Salamander 混淆与 BBR 自适应带宽。
• AnyTLS：内置独立根 CA 签发机制，支持一键导出客户端证书固定（Pinning）配置及自动续期。
• SOCKS5：支持随机或自定义账号密码，专用于服务器间中转与落地。

2. 灵活的中转与分流

• 主流协议导入：支持直接粘贴 socks5://、hy2://、vless://、vmess:// 分享链接添加上游中转。
• 端口级绑定：支持按单个入站端口独立绑定中转节点，或保持直连，同端口不同协议互不干扰。
• 精细化分流：支持基于 domain_suffix、domain、domain_keyword、ip_cidr 的域名与 IP 路由规则。

3. 双栈与网络控制

• 自动探测：自动检测本地及公网 IPv4 / IPv6（兼容 NAT VPS 手动指定公网地址）。
• 链接模式切换：导入链接支持自由切换仅 IPv4、仅 IPv6 或双栈同时生成。
• 出站策略控制：支持独立设置 VPS 直连访问外网时的 IP 策略（双栈 / 仅 IPv4 / 仅 IPv6）。

4. 安全与工程可靠性

• 无管道直接执行：内核安装采用先下载后执行，支持通过 SINGBOX_INSTALL_SHA256 强制校验官方脚本哈希。
• 原子更新与内核预检：配置变更均在同目录临时文件生成，通过 sing-box check 校验后才原子替换；增量修改配置，完整保留用户的自定义规则集与实验性配置。
• 权限与证书隔离：敏感配置与私钥强制 600 权限；自签证书均包含 SAN 扩展，并按协议与端口隔离存放。
• 提权防护快捷命令：安装后自动生成 sb 快捷命令，指向 root 权限受保护副本。

环境要求


项目	要求
操作系统
	Debian / Ubuntu (systemd)、CentOS / RHEL / AlmaLinux (systemd)、Alpine Linux (OpenRC)
运行权限
	root（或具备 sudo 权限）
基础环境
	Bash >= 4.4（脚本会自动检测并协助安装 curl、openssl、jq 等依赖）
内核版本
	sing-box >= 1.12（默认自动安装官方最新稳定版）


快速开始


1. 下载并运行

推荐先下载脚本到本地再执行：
bash
curl -fsSL -o install.sh <你的仓库Raw脚本地址>
chmod +x install.sh
sudo bash install.sh
Verwende Code mit Vorsicht.

2. 日常管理

首次运行后，系统会自动安装全局快捷命令。之后在任意路径输入以下命令即可呼出管理菜单：
bash
sb
Verwende Code mit Vorsicht.

进阶用法


非交互式续期 AnyTLS 证书

适合配合 crontab 设置定时任务自动续期（证书过期前 30 天内自动触发，公钥保持不变）：
bash
sudo bash /usr/local/lib/sing-box-manager/sing-box-manager.sh renew-anytls
Verwende Code mit Vorsicht.

自定义默认参数

可在运行脚本前通过环境变量覆盖默认端口或启用强哈希校验：
bash
DEFAULT_REALITY_PORT=8443 SINGBOX_INSTALL_SHA256=<期望的SHA256> sudo -E bash install.sh
Verwende Code mit Vorsicht.

目录与文件说明


路径	说明
/usr/local/bin/sb
	全局快捷启动命令
/usr/local/lib/sing-box-manager/sing-box-manager.sh
	受保护的脚本运行副本
/usr/local/etc/sing-box/config.json
	sing-box 主配置文件
/usr/local/etc/sing-box/relays.conf
	中转节点、端口绑定与分流规则持久化文件
/usr/local/etc/sing-box/.last_singbox_script_info
	节点参数与网络偏好缓存文件
/etc/sing-box/certs/
	按协议与端口隔离的 TLS 证书及 AnyTLS 根 CA 目录


卸载

在管理菜单中选择 「9. 卸载」，可按需选择以下两种方式：
• 常规卸载：停止服务并移除二进制文件，可自主选择是否保留配置与证书目录。
• 一键完全卸载：输入 YES 确认后，彻底清理服务、内核、配置、证书、快捷命令及定时清理任务。
