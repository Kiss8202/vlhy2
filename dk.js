#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# NAT VPS 一键初始化：sshd 换端口 + v6 端口重定向到 sing-box
# 运行后会交互询问 MAP_PORT / SSH_PORT / NODE_PORT
# 也可用环境变量预填（传了就不问）：
#   MAP_PORT=20057 SSH_PORT=2200 bash init.sh
# ============================================================

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; NC='\033[0m'
log(){  echo -e "${GRN}[+] $*${NC}"; }
warn(){ echo -e "${YLW}[!] $*${NC}"; }
die(){  echo -e "${RED}[✗] $*${NC}" >&2; exit 1; }

# ---------- 交互收集端口 ----------
ask() {
  # $1=提示 $2=默认值 $3=变量名
  local prompt="$1" def="$2" __var="$3" input
  while true; do
    read -r -p "${prompt} [默认 ${def}]: " input || input=""
    input="${input:-$def}"
    if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 1 && input <= 65535 )); then
      printf -v "$__var" '%s' "$input"
      return 0
    fi
    warn "端口必须是 1-65535 的数字，请重新输入"
  done
}

echo "============================================================"
echo " NAT VPS 初始化"
echo "============================================================"

# 只有环境变量未设置时才交互询问
if [[ -z "${MAP_PORT:-}" ]]; then
  ask "商家映射的外部 v4 端口 (v6 也复用这个端口)" "20052" MAP_PORT
fi
if [[ -z "${SSH_PORT:-}" ]]; then
  ask "sshd 新端口（内部，腾出 22 给 sing-box）" "2222" SSH_PORT
fi
if [[ -z "${NODE_PORT:-}" ]]; then
  ask "sing-box 内部监听端口（须与商家 NAT 目标一致）" "22" NODE_PORT
fi

# 校验
for v in MAP_PORT SSH_PORT NODE_PORT; do
  [[ "${!v}" =~ ^[0-9]+$ ]] && (( ${!v} >= 1 && ${!v} <= 65535 )) || \
    die "$v=${!v} 不是合法端口"
done
[[ "$SSH_PORT" != "$NODE_PORT" ]] || die "SSH_PORT 不能等于 NODE_PORT ($NODE_PORT)"

echo
echo "  外部映射端口 MAP_PORT  = ${MAP_PORT}"
echo "  sshd 端口    SSH_PORT  = ${SSH_PORT}"
echo "  sing-box 端口 NODE_PORT = ${NODE_PORT}"
echo
read -r -p "确认以上配置？[Y/n]: " ok
case "${ok:-Y}" in
  [Nn]*) die "已取消" ;;
esac

# ---------- 前置检查 ----------
[[ $EUID -eq 0 ]] || die "请用 root 运行"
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

[[ -f /etc/ssh/sshd_config.d/00-ipv6-only.conf ]] && rm -f /etc/ssh/sshd_config.d/00-ipv6-only.conf

if grep -qrnE '^\s*#?\s*Port\b' /etc/ssh/sshd_config.d/ 2>/dev/null; then
  warn "  清理 sshd_config.d 里的 Port 行"
  sed -i -E '/^\s*#?\s*Port\b/d' /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true
fi

sed -i -E '/^\s*#?\s*Port\b/d; /^\s*AddressFamily\s+/Id' /etc/ssh/sshd_config
echo "Port ${SSH_PORT}" >> /etc/ssh/sshd_config

if ! sshd -t; then
  cp -a "$BACKUP" /etc/ssh/sshd_config
  die "sshd 配置错误，已回滚"
fi

systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || \
  systemctl restart sshd 2>/dev/null || systemctl restart ssh 2>/dev/null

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
============================================================
EOF
