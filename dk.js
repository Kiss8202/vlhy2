#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# NAT VPS 一键初始化：sshd 换端口 + v6 端口重定向到 sing-box
#
# 用法：
#   bash init.sh                      # 默认 MAP_PORT=20052, SSH_PORT=2222
#   MAP_PORT=20057 bash init.sh       # 指定外部映射端口
#   SSH_PORT=2200 bash init.sh        # 指定 sshd 端口
#   KEEP_FW=1 bash init.sh            # 保留防火墙（不卸载 ufw/firewalld）
#   FORCE=1 bash init.sh              # 强制在 v4 会话中运行（不推荐）
# ============================================================

MAP_PORT="${MAP_PORT:-20052}"   # 商家映射的外部 v4 端口，v6 也复用这个端口
SSH_PORT="${SSH_PORT:-2222}"    # sshd 新端口（内部）
NODE_PORT="${NODE_PORT:-22}"    # sing-box 内部监听端口（须与商家 NAT 目标一致）

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; NC='\033[0m'
log(){  echo -e "${GRN}[+] $*${NC}"; }
warn(){ echo -e "${YLW}[!] $*${NC}"; }
die(){  echo -e "${RED}[✗] $*${NC}" >&2; exit 1; }

# ---------- 前置检查 ----------
[[ $EUID -eq 0 ]] || die "请用 root 运行"
[[ "$SSH_PORT" != "$NODE_PORT" ]] || die "SSH_PORT 不能等于 NODE_PORT ($NODE_PORT)"
[[ "$MAP_PORT" =~ ^[0-9]+$ ]] || die "MAP_PORT 必须是数字"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] || die "SSH_PORT 必须是数字"

ip -6 addr show scope global | grep -q inet6 || die "无全局 IPv6，中止"

if [[ -n "${SSH_CONNECTION:-}" ]]; then
  cip="${SSH_CONNECTION%% *}"
  if [[ "$cip" != *:* ]]; then
    warn "当前 SSH 会话来自 IPv4 ($cip)，改 sshd 端口后会断线！"
    [[ "${FORCE:-0}" == "1" ]] || die "请改用 ssh -6 -p 22 root@<v6地址> 登录后再跑，或 FORCE=1 强制"
  fi
fi

# ---------- 1. sshd 改端口 ----------
log "1/6 改 sshd 端口到 ${SSH_PORT}"
BACKUP="/root/sshd_config.bak.$(date +%s)"
cp -a /etc/ssh/sshd_config "$BACKUP"
log "  sshd_config 备份到 $BACKUP"

# 清理之前可能残留的 00-ipv6-only.conf
[[ -f /etc/ssh/sshd_config.d/00-ipv6-only.conf ]] && rm -f /etc/ssh/sshd_config.d/00-ipv6-only.conf

# 清理 sshd_config.d 里的 Port 行（避免多 Port 共存）
if grep -qrnE '^\s*#?\s*Port\b' /etc/ssh/sshd_config.d/ 2>/dev/null; then
  warn "  清理 sshd_config.d 里的 Port 行"
  sed -i -E '/^\s*#?\s*Port\b/d' /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true
fi

# 主配置：删所有 Port 行和 AddressFamily 行，只留新 Port
sed -i -E '/^\s*#?\s*Port\b/d; /^\s*AddressFamily\s+/Id' /etc/ssh/sshd_config
echo "Port ${SSH_PORT}" >> /etc/ssh/sshd_config

if ! sshd -t; then
  cp -a "$BACKUP" /etc/ssh/sshd_config
  die "sshd 配置错误，已回滚"
fi

systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || \
  systemctl restart sshd 2>/dev/null || systemctl restart ssh 2>/dev/null

# 确认只剩一行 Port
PCOUNT=$(sshd -T 2>/dev/null | grep -ci '^port ' || true)
if [[ "$PCOUNT" -ne 1 ]]; then
  warn "  sshd -T 显示 $PCOUNT 行 Port，请手动检查："
  sshd -T | grep -i '^port ' || true
fi

# ---------- 2. 安装 iptables-persistent ----------
log "2/6 安装 iptables-persistent"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y iptables-persistent netfilter-persistent

# ---------- 3. 切 legacy 后端 ----------
log "3/6 切 legacy 后端（解决 nft 下 IPv6 REDIRECT 失效）"
[[ -x /usr/sbin/ip6tables-legacy ]] || die "找不到 ip6tables-legacy，系统不支持"
update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy >/dev/null
update-alternatives --set iptables  /usr/sbin/iptables-legacy  >/dev/null
log "  $(ip6tables -V)"

# Docker 警告
if systemctl is-active --quiet docker 2>/dev/null; then
  warn "  Docker 正在运行，切 legacy 后容器网络可能异常，必要时 systemctl restart docker"
fi

# ---------- 4. REDIRECT 规则 ----------
if [[ "$MAP_PORT" != "$NODE_PORT" ]]; then
  log "4/6 写入 v6 REDIRECT: ${MAP_PORT} → ${NODE_PORT}"
  ip6tables -t nat -C PREROUTING -p tcp --dport "${MAP_PORT}" -j REDIRECT --to-port "${NODE_PORT}" 2>/dev/null || \
    ip6tables -t nat -A PREROUTING -p tcp --dport "${MAP_PORT}" -j REDIRECT --to-port "${NODE_PORT}"
  ip6tables -t nat -C PREROUTING -p udp --dport "${MAP_PORT}" -j REDIRECT --to-port "${NODE_PORT}" 2>/dev/null || \
    ip6tables -t nat -A PREROUTING -p udp --dport "${MAP_PORT}" -j REDIRECT --to-port "${NODE_PORT}"
else
  log "4/6 MAP_PORT == NODE_PORT，跳过 REDIRECT"
fi

# ---------- 5. 保存规则并持久化 ----------
log "5/6 保存规则并启用 netfilter-persistent"
mkdir -p /etc/iptables
ip6tables-save > /etc/iptables/rules.v6
iptables-save  > /etc/iptables/rules.v4 2>/dev/null || true
systemctl enable netfilter-persistent >/dev/null 2>&1 || true
# 不 restart，避免 flush 掉刚写的内存规则；重启时服务会从 rules.v6 加载

# ---------- 6. 处理防火墙 ----------
if [[ "${KEEP_FW:-0}" != "1" ]]; then
  if systemctl is-active --quiet ufw 2>/dev/null; then
    log "6/6 卸载 ufw"
    systemctl disable --now ufw 2>/dev/null || true
    apt-get purge -y ufw 2>/dev/null || true
  fi
  if systemctl is-active --quiet firewalld 2>/dev/null; then
    log "6/6 卸载 firewalld"
    systemctl disable --now firewalld 2>/dev/null || true
    apt-get purge -y firewalld 2>/dev/null || true
  fi
else
  log "6/6 KEEP_FW=1，保留防火墙并放行端口"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q active; then
    ufw allow "${SSH_PORT}/tcp" >/dev/null || true
    ufw allow "${MAP_PORT}/tcp" >/dev/null || true
    ufw allow "${MAP_PORT}/udp" >/dev/null || true
    ufw reload >/dev/null || true
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q running; then
    firewall-cmd --permanent --add-port="${SSH_PORT}/tcp" >/dev/null || true
    firewall-cmd --permanent --add-port="${MAP_PORT}/tcp" >/dev/null || true
    firewall-cmd --permanent --add-port="${MAP_PORT}/udp" >/dev/null || true
    firewall-cmd --reload >/dev/null || true
  fi
fi

# ---------- 检查输出 ----------
sleep 1
echo
echo "--- sshd 端口 ---"
sshd -T | grep -i '^port ' || true
echo "--- 监听 ---"
ss -tlnp | grep -E ":(${NODE_PORT}|${SSH_PORT}) " || true
echo "--- v6 REDIRECT ---"
ip6tables -t nat -S PREROUTING | grep "${MAP_PORT}" || echo "(无)"
echo "--- netfilter-persistent ---"
systemctl is-enabled netfilter-persistent 2>/dev/null || true

if ! systemctl is-active --quiet sing-box 2>/dev/null; then
  warn "sing-box 未运行，请安装并配置监听 ${NODE_PORT}"
fi

cat <<EOF

============================================================
✅ 初始化完成（MAP_PORT=${MAP_PORT}, SSH_PORT=${SSH_PORT}, NODE_PORT=${NODE_PORT}）

拓扑：
  v6:${MAP_PORT}   → REDIRECT → v6:${NODE_PORT}   → sing-box
  v4:${MAP_PORT}   → 商家 NAT → 内部:${NODE_PORT} → sing-box
  v6:${SSH_PORT}   → sshd

后续：
  1. 新终端验证：ssh -6 -p ${SSH_PORT} root@<v6地址>
  2. sing-box 监听 ${NODE_PORT}：
       "listen": "::", "listen_port": ${NODE_PORT}
  3. 客户端统一填 域名:${MAP_PORT}

验证：
  nc -vz -6 <v6地址> ${MAP_PORT}      # v6 直连 → sing-box
  nc -vz <共享v4> ${MAP_PORT}          # v4 NAT → sing-box
  nc -vz -6 <v6地址> ${SSH_PORT}       # v6 SSH

回滚 sshd：
  cp -a $BACKUP /etc/ssh/sshd_config && systemctl reload sshd

注意：
  - 切 legacy 后 Docker 可能异常，必要时 systemctl restart docker
  - 重装后跑同一脚本即可，端口按需改
============================================================
EOF
