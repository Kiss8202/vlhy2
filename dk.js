#!/usr/bin/env bash
set -euo pipefail

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; NC='\033[0m'
log(){ echo -e "${GRN}[+] $*${NC}"; }
warn(){ echo -e "${YLW}[!] $*${NC}"; }
die(){ echo -e "${RED}[✗] $*${NC}" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "请用 root 运行"
ip -6 addr show scope global | grep -q inet6 || die "无全局 IPv6，中止"

if [[ -n "${SSH_CONNECTION:-}" ]]; then
  cip="${SSH_CONNECTION%% *}"
  [[ "$cip" == *:* ]] || warn "当前会话来自 IPv4 ($cip)，强烈建议改用 v6 再跑"
fi

# 1. bindv6only=1
log "设置 net.ipv6.bindv6only=1"
echo 'net.ipv6.bindv6only = 1' > /etc/sysctl.d/99-bindv6only.conf
sysctl -p /etc/sysctl.d/99-bindv6only.conf >/dev/null

# 2. sshd 只监听 IPv6 的 22
SSHD_CFG=/etc/ssh/sshd_config
BACKUP="/root/sshd_config.bak.$(date +%s)"
cp -a "$SSHD_CFG" "$BACKUP"
log "sshd_config 已备份 → $BACKUP"

python3 - "$SSHD_CFG" <<'PY'
import re, sys
p = sys.argv[1]
lines = open(p).read().splitlines()
out = [x for x in lines if not re.match(r'^\s*(AddressFamily|ListenAddress)\b', x, re.I)]
out.insert(0, "AddressFamily inet6")
out.insert(1, "ListenAddress ::")
open(p, "w").write("\n".join(out) + "\n")
PY

sshd -t || { cp -a "$BACKUP" "$SSHD_CFG"; die "sshd 配置错误，已回滚"; }
systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || systemctl restart ssh 2>/dev/null
log "sshd 已重载"

# 3. 验证 IPv4:22 是否真的空出来了
sleep 1
echo "--- 当前 22 端口监听 ---"
ss -tlnp | grep ':22 ' || true
echo "------------------------"

if ss -tlnp | grep ':22 ' | grep -q '0\.0\.0\.0:22'; then
  die "IPv4:22 仍被占用（可能 ssh.socket 激活或别的进程），请先排查"
fi
log "IPv4:22 已空闲，可交给 sing-box"

# 4. 防火墙放行
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 22/tcp >/dev/null || true
  ufw allow 22/udp >/dev/null || true
  ufw reload >/dev/null || true
  log "ufw 已放行 22/tcp+udp"
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q running; then
  firewall-cmd --permanent --add-port=22/tcp >/dev/null
  firewall-cmd --permanent --add-port=22/udp >/dev/null
  firewall-cmd --reload >/dev/null
  log "firewalld 已放行 22/tcp+udp"
else
  warn "未检测到活跃防火墙，请手动确保 22 放行"
fi

cat <<EOF

============================================================
✅ 完成。拓扑现在变成：

  外部 v6:22     → sshd        （IPv6:22）
  外部 v4:端口  → 内部 IPv4:22 → sing-box

sing-box inbound 配置：
  "listen": "0.0.0.0",
  "listen_port": 22

注意：
  • 商家若只转发 TCP，sing-box 只收 TCP；若也转发 UDP，sing-box 需监听 UDP 22。
  • bindv6only=1 生效后，其他监听 [::] 且期待同时服务 IPv4 的服务（部分 nginx/docker）
    可能只服务 IPv6，需要时给它单独加 0.0.0.0 监听。

验证：
  ssh -6 -p 22 root@<v6地址>          # 应正常
  (启动 sing-box 后) 用 v4:端口 测试节点

验证端口:
  sysctl net.ipv6.bindv6only
  ss -tlnp | grep ':22 '
  看到 sshd 在 [::]:22、sing-box 在 0.0.0.0:22 就对了。

回滚：
  cp -a $BACKUP /etc/ssh/sshd_config
  rm /etc/sysctl.d/99-bindv6only.conf
  sysctl -w net.ipv6.bindv6only=0
  systemctl reload sshd
============================================================
EOF
