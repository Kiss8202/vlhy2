#!/bin/bash

# ============================================================================
# 支持: VLESS+Reality / VLESS+TLS(ws/grpc/httpupgrade+CDN) / Hysteria2(udphop) /
#       XHTTP+TLS(downloadSettings) / XHTTP+Reality(downloadSettings) / SOCKS5 落地
#       多节点共存、中转分流、双栈、三角形路由
# 安全优先：本地化、输入校验、安全权限、无 pipe-to-bash、原子写配置
# 适配内核: Xray >= v26.1.23（Hysteria2 原生 / XHTTP / finalmask）
# ============================================================================
# 注意：本脚本与 sing-box-manager.sh 配置完全不兼容（JSON schema 不同）。
# 切换内核时必须重新安装节点，不能直接复制 config.json。
# OpenWrt 环境: sing-box .srs 规则集 ≠ Xray .dat 规则集，需重建。
# ============================================================================
# 修复版要点（相对原版）：
#  - 补齐缺失的 prompt_port / prompt_domain / prompt_secret / is_port_in_use
#  - 全部 inbound/outbound/routing 改为 Xray schema（原版混入大量 sing-box 字段）
#  - Hysteria2: settings.version=2 + clients[].auth；udphop 为客户端侧能力，
#    不再写入入站（内核会以 "udphop: client only" 拒绝），服务端提示 DNAT 转发
#  - Reality: flow 移入 clients[]；dest/serverNames 正确；x25519 输出大小写兼容
#    （PrivateKey/Password 与 Private key/Public key 两代格式）；私钥持久化
#  - XHTTP: reuseSettings→xmux；paddingBytes→xPaddingBytes；TCP 侧 alpn 改 h2/http1.1
#  - 中转出站改为 Xray vnext/servers 结构，VLESS 中转完整解析 TLS/Reality/传输参数
#  - 改端口/改下行/改 udphop 全部真正重建配置并先校验后落盘
#  - 配置校验统一 xray run -test；保留用户手工 log/routing 扩展字段
# ============================================================================

set -euo pipefail
IFS=$' \t\n'

# --- Bash 版本要求（关联数组 + set -u 空数组展开需 >= 4.4）---
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "[ERROR] 需要 Bash >= 4.4（当前 ${BASH_VERSION}）。请升级 bash 或改用较新发行版。" >&2
    exit 1
fi

# --- 路径配置 ---
XRAY_INSTALL_PATH_EXPECTED="/usr/local/bin/xray"
XRAY_CONFIG_DIR="/usr/local/etc/xray"
XRAY_CONFIG_FILE="${XRAY_CONFIG_DIR}/config.json"
XRAY_SERVICE_FILE="/etc/systemd/system/xray.service"
PERSISTENT_INFO_FILE="${XRAY_CONFIG_DIR}/.last_xray_script_info"
RELAY_FILE="${XRAY_CONFIG_DIR}/relays.conf"
# 二进制归属标记：仅本脚本安装的内核才允许在卸载时删除
XRAY_BIN_MARKER="${XRAY_CONFIG_DIR}/.xray-binary.by-script"
# 证书按端口隔离，避免多节点共享一张证书导致换 CN 时旧节点指纹失效
CERT_ROOT="/etc/xray/certs"
HY2_CERT_ROOT="${CERT_ROOT}/hy2"
VLESS_TLS_CERT_ROOT="${CERT_ROOT}/vless-tls"
# 兼容旧版共享证书目录（卸载时一并清理）
LEGACY_XRAY_CERT_DIR="/etc/xray-certs"

# --- 默认端口（可用环境变量覆盖；修改这里即生效）---
DEFAULT_REALITY_PORT="${DEFAULT_REALITY_PORT:-443}"
DEFAULT_HYSTERIA_PORT="${DEFAULT_HYSTERIA_PORT:-8443}"
DEFAULT_VLESS_TLS_PORT="${DEFAULT_VLESS_TLS_PORT:-2053}"
DEFAULT_XHTTP_TLS_PORT="${DEFAULT_XHTTP_TLS_PORT:-2096}"
DEFAULT_XHTTP_REALITY_PORT="${DEFAULT_XHTTP_REALITY_PORT:-443}"
DEFAULT_SOCKS5_PORT="${DEFAULT_SOCKS5_PORT:-52805}"
DEFAULT_HYSTERIA_MASQUERADE_CN="www.washington.edu"
DEFAULT_REALITY_SNI="www.microsoft.com"

# Hysteria2 带宽（Mbps 整数）：留空则不写 brutalUp/brutalDown，启用 BBR 自适应（推荐）
HY2_UP_MBPS="${HY2_UP_MBPS:-}"
HY2_DOWN_MBPS="${HY2_DOWN_MBPS:-}"

XRAY_CMD=""
LAST_SERVER_IP4=""
LAST_SERVER_IP6=""
LINK_IP_MODE="4"
OUTBOUND_MODE="${OUTBOUND_MODE:-both}"

# 安装过程临时变量
LAST_HY2_PORT=""
LAST_HY2_PASSWORD=""
LAST_HY2_OBFS_PASSWORD=""
LAST_HY2_MASQUERADE_CN=""
LAST_REALITY_PORT=""
LAST_REALITY_PUBLIC_KEY=""
LAST_REALITY_SNI=""
LAST_REALITY_SHORT_ID=""
LAST_REALITY_FINGERPRINT="chrome"
TEMP_REALITY_PRIVATE_KEY=""

# --- 多节点持久化（关联数组：key=端口号）---
declare -A NODE_HY2_PASSWORD=() NODE_HY2_OBFS=() NODE_HY2_SNI=()
declare -A NODE_HY2_UDPHOP_MODE=() NODE_HY2_UDPHOP_INTERVAL=() NODE_HY2_UDPHOP_REMOTE=()
declare -A NODE_REALITY_UUID=() NODE_REALITY_PUBLIC_KEY=() NODE_REALITY_SNI=()
declare -A NODE_REALITY_SHORT_ID=() NODE_REALITY_FP=() NODE_REALITY_PRIVKEY=()
declare -A NODE_VLESS_TLS_UUID=() NODE_VLESS_TLS_TYPE=() NODE_VLESS_TLS_SNI=()
declare -A NODE_VLESS_TLS_PATH=() NODE_VLESS_TLS_SVC=() NODE_VLESS_TLS_CDN=()
declare -A NODE_SOCKS5_USER=() NODE_SOCKS5_PASS=()
declare -A NODE_XHTTP_TLS_UUID=() NODE_XHTTP_TLS_PATH=() NODE_XHTTP_TLS_SNI=()
declare -A NODE_XHTTP_TLS_DOWN_ADDR=() NODE_XHTTP_TLS_DOWN_PORT=() NODE_XHTTP_TLS_DOWN_SNI=()
declare -A NODE_XHTTP_REALITY_UUID=() NODE_XHTTP_REALITY_PATH=() NODE_XHTTP_REALITY_SNI=()
declare -A NODE_XHTTP_REALITY_PUBKEY=() NODE_XHTTP_REALITY_SHORT_ID=() NODE_XHTTP_REALITY_FP=()
declare -A NODE_XHTTP_REALITY_PRIVKEY=()
declare -A NODE_XHTTP_REALITY_DOWN_ADDR=() NODE_XHTTP_REALITY_DOWN_PORT=() NODE_XHTTP_REALITY_DOWN_SNI=()
declare -A NODE_XHTTP_REALITY_DOWN_PUBKEY=() NODE_XHTTP_REALITY_DOWN_SHORT_ID=()
# 中转绑定
declare -A NODE_HY2_RELAY=() NODE_REALITY_RELAY=() NODE_VLESS_TLS_RELAY=()
declare -A NODE_SOCKS5_RELAY=() NODE_XHTTP_TLS_RELAY=() NODE_XHTTP_REALITY_RELAY=()
declare -A RELAY_JSON=() RELAY_DESC=()
declare -a DOMAIN_ROUTES=()

# --- 颜色 ---
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'
# 非 TTY 环境（cron / pipe）降级颜色为无，避免输出控制字符
if [ ! -t 1 ]; then
    RED=''; GREEN=''; YELLOW=''; BLUE=''; MAGENTA=''; CYAN=''; BOLD=''; NC='';
fi

info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; }
success() { echo -e "${GREEN}[OK]${NC} $1"; }

print_header() {
    echo -e "${MAGENTA}${BOLD}================================================${NC}"
    echo -e "${CYAN}${BOLD}       Xray 多协议管理脚本 ${NC}"
    echo -e "${MAGENTA}${BOLD}================================================${NC}"
}

pause() { read -n 1 -s -r -p "${1:-按任意键继续...}" || true; echo; }

# ============================================================================
# 校验辅助
# ============================================================================
is_public_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local a=$((10#${BASH_REMATCH[1]})) b=$((10#${BASH_REMATCH[2]})) c=$((10#${BASH_REMATCH[3]})) d=$((10#${BASH_REMATCH[4]}))
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    (( a == 0 )) && return 1
    (( a == 10 )) && return 1
    (( a == 100 && b >= 64 && b <= 127 )) && return 1
    (( a == 127 )) && return 1
    (( a == 169 && b == 254 )) && return 1
    (( a == 172 && b >= 16 && b <= 31 )) && return 1
    (( a == 192 && b == 0 && c == 0 )) && return 1
    (( a == 192 && b == 0 && c == 2 )) && return 1
    (( a == 192 && b == 168 )) && return 1
    (( a == 198 && (b == 18 || b == 19) )) && return 1
    (( a == 198 && b == 51 && c == 100 )) && return 1
    (( a == 203 && b == 0 && c == 113 )) && return 1
    (( a >= 224 )) && return 1
    return 0
}

check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        error "此脚本需要 root 权限运行。请使用 'sudo bash $0'"
        exit 1
    fi
}

# IPv6 语法校验（仅 hex 与冒号，至多一个 ::，每组 <=4 位，组数 <=8）
is_ipv6_syntax() {
    local ip="$1"
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" == "::" ]] && return 0
    [[ -n "${ip//:/}" ]] || return 1
    [[ "$ip" =~ ^:[^:] || "$ip" =~ [^:]:$ ]] && return 1
    [[ "$ip" == *:::* ]] && return 1
    local marked="${ip//::/X}"
    local noX="${marked//X/}"
    local ndbl=$(( ${#marked} - ${#noX} ))
    (( ndbl <= 1 )) || return 1
    local rest="${ip//::/:}"
    local g gcount
    local IFS=':'
    if (( ndbl == 1 )); then
        gcount=0
        for g in $rest; do [[ -n "$g" ]] && gcount=$((gcount+1)); done
        (( gcount <= 7 )) || return 1
    else
        local n="${rest//[^:]/}"
        local groups=$(( ${#n} + 1 ))
        (( groups == 8 )) || return 1
    fi
    for g in $rest; do
        [[ -z "$g" ]] && continue
        [[ "$g" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
    return 0
}

# 将语法合法的 IPv6 展开为 8 个 4 位 hex 组（空格分隔），供保留段精确匹配
_ipv6_expand_groups() {
    local ip="$1" left right zeros i _vg p
    local -a _vg_lg=() _vg_rg=() _vg_out=()
    local IFS=':'
    if [[ "$ip" == *::* ]]; then
        left="${ip%%::*}"; right="${ip##*::}"
        [ -n "$left" ] && read -ra _vg_lg <<< "$left"
        [ -n "$right" ] && read -ra _vg_rg <<< "$right"
        zeros=$(( 8 - ${#_vg_lg[@]} - ${#_vg_rg[@]} ))
        _vg_out=("${_vg_lg[@]}")
        for ((i=0; i<zeros; i++)); do _vg_out+=("0000"); done
        _vg_out+=("${_vg_rg[@]}")
    else
        read -ra _vg_out <<< "$ip"
    fi
    for _vg in "${_vg_out[@]}"; do
        p="$_vg"
        while (( ${#p} < 4 )); do p="0$p"; done
        printf '%s ' "$p"
    done
}

is_public_ipv6() {
    local ip="${1,,}"
    is_ipv6_syntax "$ip" || return 1
    local -a _vg
    read -ra _vg <<< "$(_ipv6_expand_groups "$ip")"
    [[ "${_vg[0]}" =~ ^[23][0-9a-f]{3}$ ]] || return 1
    [[ "${_vg[0]}" == 00* ]] && return 1
    [[ "${_vg[0]}" =~ ^fe[89ab][0-9a-f]$ ]] && return 1
    [[ "${_vg[0]}" =~ ^fe[c-f][0-9a-f]$ ]] && return 1
    [[ "${_vg[0]}" == fc* || "${_vg[0]}" == fd* ]] && return 1
    [[ "${_vg[0]}" == ff* ]] && return 1
    [[ "${_vg[0]}" == "0100" && "${_vg[1]}" == "0000" && "${_vg[2]}" == "0000" && "${_vg[3]}" == "0000" ]] && return 1
    [[ "${_vg[0]}" == "2001" && "${_vg[1]}" == "0db8" ]] && return 1
    [[ "${_vg[0]}" == "2001" && "${_vg[1]}" == "0000" ]] && return 1
    [[ "${_vg[0]}" == "2001" && "${_vg[1]}" == "0002" ]] && return 1
    [[ "${_vg[0]}" == "2002" ]] && return 1
    [[ "${_vg[0]}" == "0064" && "${_vg[1]}" == "ff9b" ]] && return 1
    [[ "${_vg[0]}" == "3fff" ]] && return 1
    return 0
}

is_ipv6() { [[ "$1" == *:* ]]; }

is_valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }

is_valid_domain() {
    local d="$1"
    [[ -n "$d" && "$d" == *.* ]] || return 1
    (( ${#d} <= 253 )) || return 1
    [[ "$d" =~ \.[0-9]+$ ]] && return 1
    [[ "$d" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]
}

is_valid_uuid() { [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; }

# IP 或 CIDR 合法性（供分流 ip_cidr 值校验）：v4 八位组 ≤255、掩码 0-32；v6 掩码 0-128
is_valid_ip_cidr() {
    local v="$1" ip="${1%/*}" mask="${1#*/}"
    if [[ "$v" == */* ]]; then
        [[ "$mask" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    else
        mask=""
    fi
    if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        (( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 && 10#${BASH_REMATCH[3]} <= 255 && 10#${BASH_REMATCH[4]} <= 255 )) || return 1
        [ -z "$mask" ] || { (( 10#$mask <= 32 )) || return 1; }
    elif is_ipv6_syntax "$ip"; then
        [ -z "$mask" ] || { (( 10#$mask <= 128 )) || return 1; }
    else
        return 1
    fi
    return 0
}

# udphop 跳跃间隔：整数或 min-max，两端 >=5（内核硬性要求），min<=max
is_valid_hop_interval() {
    local v="$1" a b
    [[ "$v" =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || return 1
    a="${v%%-*}"; b="${v##*-}"
    (( 10#$a >= 5 && 10#$b >= 10#$a )) || return 1
    return 0
}

# 端口范围：lo-hi，均在 1-65535 且 lo<=hi
is_valid_port_range() {
    local v="$1" lo hi
    [[ "$v" =~ ^[0-9]{1,5}-[0-9]{1,5}$ ]] || return 1
    lo="${v%%-*}"; hi="${v##*-}"
    (( 10#$lo >= 1 && 10#$hi <= 65535 && 10#$lo <= 10#$hi )) || return 1
    return 0
}

# 用户自定义密码安全字符集：排除会破坏持久化/URI 的字符
is_safe_secret() { local re='^[^"\\|#[:space:]]+$'; [[ "$1" != *"'"* && "$1" =~ $re ]]; }

format_host_for_uri() { if is_ipv6 "$1"; then echo "[$1]"; else echo "$1"; fi; }

url_encode() {
    local LC_ALL=C s="$1" out="" c i
    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [A-Za-z0-9._~-]) out+="$c" ;;
            *) out+=$(printf '%%%02X' "'$c") ;;
        esac
    done
    printf '%s' "$out"
}

url_decode() {
    # 只还原合法 %XX；畸形 % 原样保留；控制字符拒绝还原；不做 + -> 空格替换
    local LC_ALL=C s="$1" out="" hex dec
    while [[ "$s" =~ ^([^%]*)%([0-9A-Fa-f]{2})(.*)$ ]]; do
        hex="${BASH_REMATCH[2]}"; dec=$((16#$hex))
        if (( dec < 32 || dec == 127 )); then
            out+="${BASH_REMATCH[1]}%${hex}"
        else
            out+="${BASH_REMATCH[1]}$(printf "\\x${hex}")"
        fi
        s="${BASH_REMATCH[3]}"
    done
    printf '%s%s' "$out" "$s"
}

# 从分享链接 query 串取参数（自动 url_decode）；不存在返回 1
_link_param() {
    local q="$1" k="$2" kv
    [ -n "$q" ] || return 1
    local IFS='&'
    for kv in $q; do
        if [ "${kv%%=*}" == "$k" ]; then
            url_decode "${kv#*=}"
            return 0
        fi
    done
    return 1
}

# ============================================================================
# 端口占用检测与交互输入（原版缺失，导致所有安装路径直接崩溃）
# ============================================================================
# ss 自己按端口过滤，不依赖列位置（双协议列数会变化）
is_port_in_use() {
    local port="$1" proto="${2:-tcp}"
    if command -v ss &>/dev/null; then
        case "$proto" in
            udp)  ss -H -lun "sport = :$port" 2>/dev/null | grep -q . ;;
            both) ss -H -ltn "sport = :$port" 2>/dev/null | grep -q . || ss -H -lun "sport = :$port" 2>/dev/null | grep -q . ;;
            *)    ss -H -ltn "sport = :$port" 2>/dev/null | grep -q . ;;
        esac
        return $?
    fi
    # 无 ss 时退化为 TCP 连接探测（udp 无法探测，放行交给内核校验）
    if [ "$proto" != "udp" ]; then
        if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            return 0
        fi
    fi
    return 1
}

# 配置文件中同端口同传输层（tcp/udp）的既有节点 tag；无冲突输出空
_port_conflict_tag() {
    local port="$1" proto="$2"
    [ -f "$XRAY_CONFIG_FILE" ] || { echo ""; return 0; }
    jq -r --argjson p "$((10#$port))" --arg proto "$proto" '
        [ .inbounds[]?
          | select((.port // 0) == $p)
          | select(
              if $proto == "both" then true
              elif $proto == "udp" then
                ((.protocol // "") == "hysteria")
                or ((.streamSettings.network // "") == "hysteria")
                or ((.protocol // "") == "socks" and ((.settings.udp // false) == true))
              else
                ((.protocol // "") != "hysteria")
                and ((.streamSettings.network // "") != "hysteria")
              end
            )
          | .tag // empty ][0] // ""
    ' "$XRAY_CONFIG_FILE" 2>/dev/null || echo ""
}

# prompt_port <提示> <默认> <输出变量名> <tcp|udp|both> [自身tag前缀]
# 自身 tag 前缀用于允许"同协议同端口重装覆盖"（如 vless-in）
prompt_port() {
    local prompt="$1" def="$2" __var="$3" proto="${4:-tcp}" own_prefix="${5:-}"
    local in v conflict
    is_valid_port "$def" || def="443"
    while true; do
        read -rp "${prompt} [默认 ${def}]: " in || return 1
        in="${in:-$def}"
        if ! is_valid_port "$in"; then warn "端口必须是 1-65535 的整数（无前导零）。"; continue; fi
        v=$((10#$in))
        conflict=$(_port_conflict_tag "$v" "$proto")
        if [ -n "$conflict" ] && [ "$conflict" == "${own_prefix}-${v}" ]; then
            # 将被本次安装覆盖的同协议节点：放行（重启后生效）
            printf -v "$__var" '%s' "$v"; return 0
        fi
        if [ -n "$conflict" ]; then warn "配置中已有节点 (${conflict}) 使用端口 ${v} 的同传输层，请换一个。"; continue; fi
        if is_port_in_use "$v" "$proto"; then warn "端口 ${v} (${proto}) 已被其他进程占用，请换一个。"; continue; fi
        printf -v "$__var" '%s' "$v"; return 0
    done
}

# prompt_domain <提示> <默认> <输出变量名>
prompt_domain() {
    local prompt="$1" def="$2" __var="$3" in
    while true; do
        read -rp "${prompt} [默认 ${def}]: " in || return 1
        in="${in:-$def}"
        if is_valid_domain "$in"; then
            printf -v "$__var" '%s' "$in"; return 0
        fi
        warn "域名格式无效（需为合法 DNS 域名）。"
    done
}

# prompt_secret <标签> <输出变量名> [长度]
prompt_secret() {
    local label="$1" __var="$2" len="${3:-16}" def in
    def=$(openssl rand -hex $(( (len + 1) / 2 )))
    def="${def:0:len}"
    read -rp "${label} [默认随机 ${len} 位]: " in || return 1
    in="${in:-$def}"
    if [ -z "$in" ] || ! is_safe_secret "$in"; then
        error "密码不能为空，且不能包含引号/反斜杠/竖线/井号/空白字符。"
        return 1
    fi
    printf -v "$__var" '%s' "$in"
}

# ============================================================================
# 密码学辅助（无 xxd 依赖）
# ============================================================================
hex2bin() {
    local h="$1" out="" i
    (( ${#h} % 2 == 0 )) || return 1
    for ((i=0; i<${#h}; i+=2)); do out+="\\x${h:i:2}"; done
    printf '%b' "$out"
}
bin2hex() { od -An -tx1 | tr -d ' \n'; }

# 整证书 DER 的 SHA-256（hex）
cert_fp_hex() { openssl x509 -in "$1" -outform DER 2>/dev/null | openssl dgst -sha256 -binary | bin2hex; }
# 公钥 SPKI 的 SHA-256（base64）
cert_spki_b64() { openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 -binary | base64; }

# 从 Xray config.json 按 tag 取节点证书路径
node_cert_path() {
    [ -f "$XRAY_CONFIG_FILE" ] || { echo ""; return; }
    jq -r --arg t "$1" '.inbounds[]? | select(.tag==$t) | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$XRAY_CONFIG_FILE" 2>/dev/null | head -1
}

# 从现有配置按 tag 取 Reality 私钥（内存缺失时的兜底，供改端口/改下行复用）
_reality_priv_from_cfg() {
    local tag="$1" src=""
    if [ -f "$XRAY_CONFIG_FILE" ]; then
        src=$(jq -r --arg t "$tag" '.inbounds[]? | select(.tag==$t) | .streamSettings.realitySettings.privateKey // empty' "$XRAY_CONFIG_FILE" 2>/dev/null | head -1) || src=""
    fi
    printf '%s' "$src"
}

# ============================================================================
# xr 快捷命令（路径加引号，兼容含空格路径）
# ============================================================================
install_script_shortcut() {
    local dir name src shortcut="/usr/local/bin/xr"
    dir=$(cd "$(dirname "$0")" && pwd) || { error "无法确定脚本所在目录。"; return 1; }
    name=$(basename "$0"); src="${dir}/${name}"
    if [ "$src" == "$shortcut" ]; then
        warn "不能以 xr 快捷命令自身为安装源（会造成自调用循环）。请运行原始脚本文件。"
        return 1
    fi
    if [[ "$name" == "bash" || "$src" == "/dev/fd/"* || ! -f "$src" ]]; then
        warn "检测到脚本通过 pipe 或临时方式运行，无法创建 xr 快捷命令。"
        info "如需 xr 快捷命令，请先下载脚本文件到本地再执行。"
        return 1
    fi
    local pdir="/usr/local/lib/xray-manager"
    local protected="${pdir}/xray-manager.sh"
    mkdir -p "$pdir"; chmod 755 "$pdir"
    if [ "$src" != "$protected" ]; then cp -f "$src" "$protected"; fi
    chown root:root "$pdir" "$protected" 2>/dev/null || true
    chmod 755 "$protected"
    info "安装快捷命令 xr，指向受保护副本: ${protected}"
    if command -v sudo &>/dev/null; then
        printf '#!/bin/bash\nexec sudo bash "%s" "$@"\n' "$protected" > "$shortcut"
    else
        warn "未检测到 sudo，xr 将直接以 root 运行"
        printf '#!/bin/bash\nexec bash "%s" "$@"\n' "$protected" > "$shortcut"
    fi
    chmod 755 "$shortcut"
    success "快捷命令 xr 安装完成，之后可直接输入 xr 进入菜单。"
}

ensure_xr_shortcut() {
    local xr="/usr/local/bin/xr" sp protected="/usr/local/lib/xray-manager/xray-manager.sh"
    sp=$(readlink -f "$0" 2>/dev/null || echo "$0")
    [[ "$sp" == "/dev/fd/"* || "$sp" == "-" || "$sp" == "$xr" ]] && return 0
    [ -f "$sp" ] || return 0
    if [ -x "$xr" ]; then
        local line target
        line=$(grep -m1 '^exec ' "$xr" 2>/dev/null || true)
        target=$(printf '%s' "$line" | sed -n 's/.*bash "\(.*\)".*/\1/p')
        if [ "$target" == "$protected" ] && [ -f "$protected" ] && cmp -s "$sp" "$protected"; then
            return 0
        fi
    fi
    install_script_shortcut >/dev/null 2>&1 || true
}

# ============================================================================
# 持久化（白名单加载，不 source/eval；敏感文件 umask 077）
# ============================================================================
load_persistent_info() {
    [ -f "$PERSISTENT_INFO_FILE" ] || { info "未找到持久化配置信息文件。"; return 0; }
    local key value
    while IFS='=' read -r key value || [ -n "$key" ]; do
        key="${key%$'\r'}"; value="${value%$'\r'}"
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        if (( ${#value} >= 2 )) && [[ "$value" == \"*\" ]]; then
            value="${value:1:${#value}-2}"
        elif (( ${#value} >= 2 )) && [[ "$value" == \'*\' ]]; then
            value="${value:1:${#value}-2}"
        fi
        case "$key" in
            LAST_SERVER_IP4) LAST_SERVER_IP4="$value" ;;
            LAST_SERVER_IP6) LAST_SERVER_IP6="$value" ;;
            LINK_IP_MODE)    case "$value" in 4|6|both) LINK_IP_MODE="$value" ;; esac ;;
            OUTBOUND_MODE)   case "$value" in v4|v6|both) OUTBOUND_MODE="$value" ;; esac ;;
            NODE_HY2_*)
                local r="${key#NODE_HY2_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    PASSWORD)        NODE_HY2_PASSWORD["$p"]="$value" ;;
                    OBFS)            NODE_HY2_OBFS["$p"]="$value" ;;
                    SNI)             NODE_HY2_SNI["$p"]="$value" ;;
                    UDPHOP_MODE)     NODE_HY2_UDPHOP_MODE["$p"]="$value" ;;
                    UDPHOP_INTERVAL) NODE_HY2_UDPHOP_INTERVAL["$p"]="$value" ;;
                    UDPHOP_REMOTE)   NODE_HY2_UDPHOP_REMOTE["$p"]="$value" ;;
                esac ;;
            NODE_REALITY_*)
                local r="${key#NODE_REALITY_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    UUID)       NODE_REALITY_UUID["$p"]="$value" ;;
                    PUBLIC_KEY) NODE_REALITY_PUBLIC_KEY["$p"]="$value" ;;
                    SNI)        NODE_REALITY_SNI["$p"]="$value" ;;
                    SHORT_ID)   NODE_REALITY_SHORT_ID["$p"]="$value" ;;
                    FP)         NODE_REALITY_FP["$p"]="$value" ;;
                    PRIVKEY)    NODE_REALITY_PRIVKEY["$p"]="$value" ;;
                esac ;;
            NODE_VLESS_TLS_*)
                local r="${key#NODE_VLESS_TLS_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    UUID) NODE_VLESS_TLS_UUID["$p"]="$value" ;;
                    TYPE) NODE_VLESS_TLS_TYPE["$p"]="$value" ;;
                    SNI)  NODE_VLESS_TLS_SNI["$p"]="$value" ;;
                    PATH) NODE_VLESS_TLS_PATH["$p"]="$value" ;;
                    SVC)  NODE_VLESS_TLS_SVC["$p"]="$value" ;;
                    CDN)  NODE_VLESS_TLS_CDN["$p"]="$value" ;;
                esac ;;
            NODE_SOCKS5_*)
                local r="${key#NODE_SOCKS5_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    USER) NODE_SOCKS5_USER["$p"]="$value" ;;
                    PASS) NODE_SOCKS5_PASS["$p"]="$value" ;;
                esac ;;
            NODE_XHTTP_TLS_*)
                local r="${key#NODE_XHTTP_TLS_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    UUID)     NODE_XHTTP_TLS_UUID["$p"]="$value" ;;
                    PATH)     NODE_XHTTP_TLS_PATH["$p"]="$value" ;;
                    SNI)      NODE_XHTTP_TLS_SNI["$p"]="$value" ;;
                    DOWN_ADDR) NODE_XHTTP_TLS_DOWN_ADDR["$p"]="$value" ;;
                    DOWN_PORT) NODE_XHTTP_TLS_DOWN_PORT["$p"]="$value" ;;
                    DOWN_SNI)  NODE_XHTTP_TLS_DOWN_SNI["$p"]="$value" ;;
                esac ;;
            NODE_XHTTP_REALITY_*)
                local r="${key#NODE_XHTTP_REALITY_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    UUID)          NODE_XHTTP_REALITY_UUID["$p"]="$value" ;;
                    PATH)          NODE_XHTTP_REALITY_PATH["$p"]="$value" ;;
                    SNI)           NODE_XHTTP_REALITY_SNI["$p"]="$value" ;;
                    PUBKEY)        NODE_XHTTP_REALITY_PUBKEY["$p"]="$value" ;;
                    SHORT_ID)      NODE_XHTTP_REALITY_SHORT_ID["$p"]="$value" ;;
                    FP)            NODE_XHTTP_REALITY_FP["$p"]="$value" ;;
                    PRIVKEY)       NODE_XHTTP_REALITY_PRIVKEY["$p"]="$value" ;;
                    DOWN_ADDR)     NODE_XHTTP_REALITY_DOWN_ADDR["$p"]="$value" ;;
                    DOWN_PORT)     NODE_XHTTP_REALITY_DOWN_PORT["$p"]="$value" ;;
                    DOWN_SNI)      NODE_XHTTP_REALITY_DOWN_SNI["$p"]="$value" ;;
                    DOWN_PUBKEY)   NODE_XHTTP_REALITY_DOWN_PUBKEY["$p"]="$value" ;;
                    DOWN_SHORT_ID) NODE_XHTTP_REALITY_DOWN_SHORT_ID["$p"]="$value" ;;
                esac ;;
        esac
    done < "$PERSISTENT_INFO_FILE"
    success "配置信息加载完成。"
}

save_persistent_info() {
    local _pdir _ptmp p
    _pdir=$(dirname "$PERSISTENT_INFO_FILE")
    mkdir -p "$_pdir"
    _ptmp=$(mktemp "${PERSISTENT_INFO_FILE}.tmp.XXXXXX") || { error "创建持久化临时文件失败。"; return 1; }
    (
        umask 077
        {
            echo "LAST_SERVER_IP4=\"${LAST_SERVER_IP4}\""
            echo "LAST_SERVER_IP6=\"${LAST_SERVER_IP6}\""
            echo "LINK_IP_MODE=\"${LINK_IP_MODE}\""
            echo "OUTBOUND_MODE=\"${OUTBOUND_MODE}\""
            for p in "${!NODE_HY2_PASSWORD[@]}"; do
                echo "NODE_HY2_${p}_PASSWORD=\"${NODE_HY2_PASSWORD[$p]}\""
                echo "NODE_HY2_${p}_OBFS=\"${NODE_HY2_OBFS[$p]:-}\""
                echo "NODE_HY2_${p}_SNI=\"${NODE_HY2_SNI[$p]:-}\""
                if [ -n "${NODE_HY2_UDPHOP_MODE[$p]:-}" ]; then echo "NODE_HY2_${p}_UDPHOP_MODE=\"${NODE_HY2_UDPHOP_MODE[$p]}\""; fi
                if [ -n "${NODE_HY2_UDPHOP_INTERVAL[$p]:-}" ]; then echo "NODE_HY2_${p}_UDPHOP_INTERVAL=\"${NODE_HY2_UDPHOP_INTERVAL[$p]}\""; fi
                if [ -n "${NODE_HY2_UDPHOP_REMOTE[$p]:-}" ]; then echo "NODE_HY2_${p}_UDPHOP_REMOTE=\"${NODE_HY2_UDPHOP_REMOTE[$p]}\""; fi
            done
            for p in "${!NODE_REALITY_UUID[@]}"; do
                echo "NODE_REALITY_${p}_UUID=\"${NODE_REALITY_UUID[$p]}\""
                echo "NODE_REALITY_${p}_PUBLIC_KEY=\"${NODE_REALITY_PUBLIC_KEY[$p]:-}\""
                echo "NODE_REALITY_${p}_SNI=\"${NODE_REALITY_SNI[$p]:-}\""
                echo "NODE_REALITY_${p}_SHORT_ID=\"${NODE_REALITY_SHORT_ID[$p]:-}\""
                echo "NODE_REALITY_${p}_FP=\"${NODE_REALITY_FP[$p]:-chrome}\""
                echo "NODE_REALITY_${p}_PRIVKEY=\"${NODE_REALITY_PRIVKEY[$p]:-}\""
            done
            for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
                echo "NODE_VLESS_TLS_${p}_UUID=\"${NODE_VLESS_TLS_UUID[$p]}\""
                echo "NODE_VLESS_TLS_${p}_TYPE=\"${NODE_VLESS_TLS_TYPE[$p]:-ws}\""
                echo "NODE_VLESS_TLS_${p}_SNI=\"${NODE_VLESS_TLS_SNI[$p]:-}\""
                echo "NODE_VLESS_TLS_${p}_PATH=\"${NODE_VLESS_TLS_PATH[$p]:-}\""
                echo "NODE_VLESS_TLS_${p}_SVC=\"${NODE_VLESS_TLS_SVC[$p]:-}\""
                echo "NODE_VLESS_TLS_${p}_CDN=\"${NODE_VLESS_TLS_CDN[$p]:-}\""
            done
            for p in "${!NODE_SOCKS5_USER[@]}"; do
                echo "NODE_SOCKS5_${p}_USER=\"${NODE_SOCKS5_USER[$p]}\""
                echo "NODE_SOCKS5_${p}_PASS=\"${NODE_SOCKS5_PASS[$p]:-}\""
            done
            for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do
                echo "NODE_XHTTP_TLS_${p}_UUID=\"${NODE_XHTTP_TLS_UUID[$p]}\""
                echo "NODE_XHTTP_TLS_${p}_PATH=\"${NODE_XHTTP_TLS_PATH[$p]:-}\""
                echo "NODE_XHTTP_TLS_${p}_SNI=\"${NODE_XHTTP_TLS_SNI[$p]:-}\""
                echo "NODE_XHTTP_TLS_${p}_DOWN_ADDR=\"${NODE_XHTTP_TLS_DOWN_ADDR[$p]:-}\""
                echo "NODE_XHTTP_TLS_${p}_DOWN_PORT=\"${NODE_XHTTP_TLS_DOWN_PORT[$p]:-}\""
                echo "NODE_XHTTP_TLS_${p}_DOWN_SNI=\"${NODE_XHTTP_TLS_DOWN_SNI[$p]:-}\""
            done
            for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do
                echo "NODE_XHTTP_REALITY_${p}_UUID=\"${NODE_XHTTP_REALITY_UUID[$p]}\""
                echo "NODE_XHTTP_REALITY_${p}_PATH=\"${NODE_XHTTP_REALITY_PATH[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_SNI=\"${NODE_XHTTP_REALITY_SNI[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_PUBKEY=\"${NODE_XHTTP_REALITY_PUBKEY[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_SHORT_ID=\"${NODE_XHTTP_REALITY_SHORT_ID[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_FP=\"${NODE_XHTTP_REALITY_FP[$p]:-chrome}\""
                echo "NODE_XHTTP_REALITY_${p}_PRIVKEY=\"${NODE_XHTTP_REALITY_PRIVKEY[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_DOWN_ADDR=\"${NODE_XHTTP_REALITY_DOWN_ADDR[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_DOWN_PORT=\"${NODE_XHTTP_REALITY_DOWN_PORT[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_DOWN_SNI=\"${NODE_XHTTP_REALITY_DOWN_SNI[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_DOWN_PUBKEY=\"${NODE_XHTTP_REALITY_DOWN_PUBKEY[$p]:-}\""
                echo "NODE_XHTTP_REALITY_${p}_DOWN_SHORT_ID=\"${NODE_XHTTP_REALITY_DOWN_SHORT_ID[$p]:-}\""
            done
            true
        } > "$_ptmp"
    ) || { rm -f "$_ptmp" 2>/dev/null || true; return 1; }
    chmod 600 "$_ptmp" 2>/dev/null || true
    mv -f "$_ptmp" "$PERSISTENT_INFO_FILE" || { rm -f "$_ptmp" 2>/dev/null || true; return 1; }
}

# ============================================================================
# 系统兼容层（Debian / Alpine）
# ============================================================================
OS_TYPE=""; INIT_SYSTEM=""; PKG_MGR=""
SVC_SYSTEMCTL="systemctl"; SVC_JOURNALCTL="journalctl"

detect_system() {
    if [ -f /etc/alpine-release ]; then
        OS_TYPE="alpine"; INIT_SYSTEM="openrc"; PKG_MGR="apk"
    elif command -v systemctl &>/dev/null && [ -d /run/systemd/system ]; then
        OS_TYPE="systemd"; INIT_SYSTEM="systemd"
        if command -v apt-get &>/dev/null; then PKG_MGR="apt"
        elif command -v dnf &>/dev/null; then PKG_MGR="dnf"
        elif command -v yum &>/dev/null; then PKG_MGR="yum"
        fi
    else
        error "不支持的初始化系统（需 systemd 或 OpenRC）"; exit 1
    fi
    if [ "$OS_TYPE" == "alpine" ]; then
        local need=()
        command -v bash &>/dev/null || need+=("bash")
        command -v curl &>/dev/null || need+=("curl")
        command -v jq &>/dev/null || need+=("jq")
        command -v openssl &>/dev/null || need+=("openssl")
        command -v ip &>/dev/null || need+=("iproute2")
        [ -f /etc/ssl/certs/ca-certificates.crt ] || need+=("ca-certificates")
        if [ ${#need[@]} -gt 0 ]; then
            info "Alpine 基础依赖安装: ${need[*]}"
            apk add --no-cache "${need[@]}" 2>/dev/null || apk add --no-cache bash curl jq openssl ca-certificates iproute2
        fi
    fi
    info "系统: $OS_TYPE | 包管理器: $PKG_MGR | 初始化: $INIT_SYSTEM"
}

svc_start()   { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service xray start; else $SVC_SYSTEMCTL start xray; fi; }
svc_stop()    { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service xray stop; else $SVC_SYSTEMCTL stop xray; fi; }
svc_restart() { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service xray restart; else $SVC_SYSTEMCTL restart xray; fi; }
svc_status()  { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service xray status; else $SVC_SYSTEMCTL status xray --no-pager -l; fi; }
svc_is_active() { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service xray status &>/dev/null; else $SVC_SYSTEMCTL is-active --quiet xray; fi; }
svc_enable()  { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-update add xray default &>/dev/null; else $SVC_SYSTEMCTL enable xray &>/dev/null; fi; }
svc_disable() { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-update del xray default &>/dev/null; else $SVC_SYSTEMCTL disable xray &>/dev/null; fi; }
svc_daemon_reload() { if [ "$INIT_SYSTEM" == "openrc" ]; then true; else $SVC_SYSTEMCTL daemon-reload; fi; }

svc_log_tail() {
    local n="${1:-20}"
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        if [ -f /var/log/messages ]; then tail -n "$n" /var/log/messages | grep -i xray || true
        elif [ -f /var/log/syslog ]; then tail -n "$n" /var/log/syslog | grep -i xray || true
        else logread 2>/dev/null | grep -i xray | tail -n "$n" || true
        fi
    else
        $SVC_JOURNALCTL -u xray -n "$n" --no-pager 2>/dev/null || true
    fi
    return 0
}

svc_log_follow() {
    local n="${1:-50}"
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        if [ -f /var/log/messages ]; then tail -f /var/log/messages
        elif [ -f /var/log/syslog ]; then tail -f /var/log/syslog
        else logread -f 2>/dev/null || echo "无法查看日志（检查 syslog/syslogd）"
        fi
    else
        $SVC_JOURNALCTL -u xray -f --no-pager -n "$n"
    fi
}

attempt_install_package() {
    local pkg="$1" friendly="${2:-$1}"
    command -v "$pkg" &>/dev/null && return 0
    local real="$pkg"
    if [ "$PKG_MGR" == "apk" ]; then
        case "$pkg" in qrencode) real="libqrencode-tools" ;; esac
    fi
    local ok
    read -rp "依赖 '${friendly}' 未安装。是否尝试自动安装? (y/N): " ok || return 1
    [[ "$ok" =~ ^[Yy]$ ]] || { warn "跳过安装 '${friendly}'，部分功能可能不可用。"; return 1; }
    info "正在安装 '${friendly}'..."
    if [ "$PKG_MGR" == "apk" ]; then
        apk add --no-cache "$real" || return 1
    elif [ "$PKG_MGR" == "apt" ]; then
        apt-get update -y >/dev/null 2>&1 || warn "apt-get update 失败，继续尝试安装..."
        apt-get install -y "$real" || return 1
    elif [ "$PKG_MGR" == "dnf" ]; then
        dnf install -y "$real" || return 1
    elif [ "$PKG_MGR" == "yum" ]; then
        yum install -y "$real" || return 1
    else
        error "未识别的包管理器，请手动安装 '${friendly}'。"; return 1
    fi
    command -v "$pkg" &>/dev/null && { success "'${friendly}' 安装成功。"; return 0; }
    error "'${friendly}' 安装失败，请手动安装。"; return 1
}

check_dependencies() {
    info "检查核心依赖..."
    local dep met=true
    for dep in curl openssl jq; do
        command -v "$dep" &>/dev/null || { attempt_install_package "$dep" || met=false; }
    done
    $met || { error "部分核心依赖未能安装，请手动安装后重试。"; exit 1; }
    success "核心依赖检查通过。"
}

check_and_prepare_qrencode() {
    command -v qrencode &>/dev/null && return 0
    attempt_install_package "qrencode" "二维码生成工具(qrencode)" && return 0
    warn "未安装 qrencode，将无法生成二维码。"; return 1
}

find_and_set_xray_cmd() {
    if [ -x "$XRAY_INSTALL_PATH_EXPECTED" ]; then
        XRAY_CMD="$XRAY_INSTALL_PATH_EXPECTED"
    elif command -v xray &>/dev/null; then
        XRAY_CMD=$(command -v xray)
    else
        XRAY_CMD=""
    fi
    if [ -n "$XRAY_CMD" ]; then info "Xray 命令: $XRAY_CMD"; else warn "初始未找到 Xray 命令。"; fi
}

check_xray_version() {
    [ -n "$XRAY_CMD" ] || return 0
    local v
    v=$("$XRAY_CMD" version 2>/dev/null | head -1 | awk '{print $2}') || v=""
    [ -n "$v" ] || return 0
    local ver="${v#v}" major minor patch
    IFS='.' read -r major minor patch <<< "$ver"
    minor="${minor:-0}"; patch="${patch:-0}"
    patch="${patch%%[^0-9]*}"; patch="${patch:-0}"
    if [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ && "$patch" =~ ^[0-9]+$ ]]; then
        local _old=false
        if (( 10#$major < 26 )); then _old=true
        elif (( 10#$major == 26 && 10#$minor < 1 )); then _old=true
        elif (( 10#$major == 26 && 10#$minor == 1 && 10#$patch < 23 )); then _old=true
        fi
        if [ "$_old" == "true" ]; then
            warn "检测到 xray $v，低于 v26.1.23。Hysteria2 原生支持与 XHTTP 需要 >= v26.1.23，建议升级。"
        fi
    fi
    return 0
}

generate_random_password() { openssl rand -hex 8; }

# ============================================================================
# IP 检测（本地优先，无外部服务依赖兜底）
# ============================================================================
get_server_ips() {
    local fb4="$LAST_SERVER_IP4" fb6="$LAST_SERVER_IP6"
    LAST_SERVER_IP4=""; LAST_SERVER_IP6=""
    if command -v ip &>/dev/null; then
        local v4 v6 ip
        v4=$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
        for ip in $v4; do
            if is_public_ipv4 "$ip" && [ -z "$LAST_SERVER_IP4" ]; then LAST_SERVER_IP4="$ip"; fi
        done
        v6=$(ip -o -6 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
        for ip in $v6; do
            if is_public_ipv6 "$ip" && [ -z "$LAST_SERVER_IP6" ]; then LAST_SERVER_IP6="$ip"; fi
        done
    fi
    if [ -z "$LAST_SERVER_IP4" ] || [ -z "$LAST_SERVER_IP6" ]; then
        local hips ip
        hips=$(hostname -I 2>/dev/null || true)
        for ip in $hips; do
            if [ -z "$LAST_SERVER_IP4" ] && is_public_ipv4 "$ip"; then LAST_SERVER_IP4="$ip"
            elif [ -z "$LAST_SERVER_IP6" ] && is_public_ipv6 "$ip"; then LAST_SERVER_IP6="$ip"
            fi
        done
    fi
    if [ -z "$LAST_SERVER_IP4" ]; then
        info "本地未检测到公网 IPv4，通过外部服务获取..."
        local s r
        for s in ifconfig.me api.ipify.org ip.sb ipv4.icanhazip.com; do
            r=$(curl -s4 --connect-timeout 3 --max-time 5 "https://${s}" 2>/dev/null | tr -d '[:space:]' || true)
            if is_public_ipv4 "$r"; then LAST_SERVER_IP4="$r"; info "公网 IPv4 (${s}): $r"; break; fi
        done
    fi
    if [ -z "$LAST_SERVER_IP6" ]; then
        info "本地未检测到公网 IPv6，通过外部服务获取..."
        local s r
        for s in ifconfig.me api6.ipify.org ip.sb ipv6.icanhazip.com; do
            r=$(curl -s6 --connect-timeout 3 --max-time 5 "https://${s}" 2>/dev/null | tr -d '[:space:]' || true)
            if is_public_ipv6 "$r"; then LAST_SERVER_IP6="$r"; info "公网 IPv6 (${s}): $r"; break; fi
        done
    fi
    if [ -z "$LAST_SERVER_IP4" ] && [ -n "$fb4" ] && is_public_ipv4 "$fb4"; then
        LAST_SERVER_IP4="$fb4"; warn "使用上次保存的 IPv4: $fb4"
    fi
    if [ -z "$LAST_SERVER_IP6" ] && [ -n "$fb6" ] && is_public_ipv6 "$fb6"; then
        LAST_SERVER_IP6="$fb6"; warn "使用上次保存的 IPv6: $fb6"
    fi
    if [ -n "$LAST_SERVER_IP4" ] || [ -n "$LAST_SERVER_IP6" ]; then
        info "检测完成: v4=${LAST_SERVER_IP4:-无} v6=${LAST_SERVER_IP6:-无}"
        return 0
    fi
    warn "所有自动检测均失败。NAT VPS 的公网 IP 请从服务商控制面板查看。"
    local m=""
    while [ -z "$m" ]; do
        read -rp "请输入公网 IPv4 或 IPv6（输入 q 取消）: " m || return 1
        [ "$m" == "q" ] && { error "已取消"; return 1; }
        if is_public_ipv4 "$m"; then LAST_SERVER_IP4="$m"
        elif is_public_ipv6 "$m"; then LAST_SERVER_IP6="$m"
        else error "IP 地址无效（不能是私有/保留地址）"; m=""
        fi
    done
    return 0
}

choose_link_ip_mode() {
    echo "------------------------------------------------"
    echo "导入链接 IP 生成选项："
    if [ -n "$LAST_SERVER_IP4" ] && [ -n "$LAST_SERVER_IP6" ]; then
        echo " 1) 仅 IPv4（默认） 2) 仅 IPv6 3) 同时生成 v4+v6"
        local sel; read -rp "请选择 [1-3]（默认 1）: " sel || sel=""
        case "$sel" in
            2) LINK_IP_MODE="6" ;;
            3) LINK_IP_MODE="both" ;;
            *) LINK_IP_MODE="4" ;;
        esac
    elif [ -n "$LAST_SERVER_IP4" ]; then
        echo " 仅检测到 IPv4，将使用 IPv4。"; LINK_IP_MODE="4"
    elif [ -n "$LAST_SERVER_IP6" ]; then
        echo " 仅检测到 IPv6，将使用 IPv6。"; LINK_IP_MODE="6"
        warn "部分客户端对纯 IPv6 导入链接支持较差。"
    fi
    info "导入链接 IP 模式: $LINK_IP_MODE"
}

link_ip_list() {
    if [[ "$LINK_IP_MODE" == "4" || "$LINK_IP_MODE" == "both" ]] && [ -n "$LAST_SERVER_IP4" ]; then echo "$LAST_SERVER_IP4"; fi
    if [[ "$LINK_IP_MODE" == "6" || "$LINK_IP_MODE" == "both" ]] && [ -n "$LAST_SERVER_IP6" ]; then echo "$LAST_SERVER_IP6"; fi
}

# ============================================================================
# Xray 内核安装（官方 install-release.sh，先下载后执行，无 pipe-to-bash）
# ============================================================================
install_xray_core() {
    local force="${1:-false}"
    if [ "$force" != "true" ] && [ "$force" != "force" ] && { [ -x "$XRAY_INSTALL_PATH_EXPECTED" ] || command -v xray &>/dev/null; }; then
        info "Xray 已安装，跳过安装。"
        find_and_set_xray_cmd
        [ -n "$XRAY_CMD" ] && info "当前版本: $("$XRAY_CMD" version 2>/dev/null | head -1)"
        check_xray_version
        info "如需强制更新，请用「系统维护 → 更新内核」。"
        return 0
    fi
    info "正在安装/更新 Xray（官方稳定版）..."
    local url="https://github.com/XTLS/Xray-install/raw/main/install-release.sh" tmp
    tmp=$(mktemp) || { error "创建临时文件失败。"; return 1; }
    trap 'rm -f "$tmp"; trap - RETURN' RETURN
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 60 "$url" -o "$tmp"; then
        error "下载 Xray 官方安装脚本失败。"; return 1
    fi
    local got_sha want_sha
    if command -v sha256sum &>/dev/null; then
        got_sha=$(sha256sum "$tmp" | awk '{print $1}')
    else
        got_sha=$(openssl dgst -sha256 "$tmp" 2>/dev/null | awk '{print $NF}')
    fi
    want_sha="${XRAY_INSTALL_SHA256:-}"
    if [ -n "$want_sha" ]; then
        if [ "${got_sha,,}" != "${want_sha,,}" ]; then
            error "官方安装脚本 SHA256 校验失败，已中止执行。"
            error " 期望: $want_sha"
            error " 实际: $got_sha"
            return 1
        fi
        info "官方安装脚本 SHA256 校验通过: $got_sha"
    else
        warn "未设置 XRAY_INSTALL_SHA256，未校验完整性。"
        info "下载脚本 SHA256: ${got_sha:-获取失败}"
        info "如需强制校验，请设置 XRAY_INSTALL_SHA256=<hash> 后重试。"
        local _confirm
        read -rp "即将以 root 执行远程下载的脚本，确认执行? (y/N): " _confirm || _confirm="n"
        [[ "$_confirm" =~ ^[Yy]$ ]] || { error "已取消内核安装。"; return 1; }
    fi
    info "官方安装脚本已下载，开始执行（稳定版）..."
    if bash "$tmp"; then
        success "Xray 安装/更新成功。"
        find_and_set_xray_cmd
        [ -n "$XRAY_CMD" ] || { error "安装后仍找不到 xray 命令，请检查 PATH。"; return 1; }
        mkdir -p "$XRAY_CONFIG_DIR"; printf '%s\n' "$XRAY_CMD" > "$XRAY_BIN_MARKER"
        check_xray_version
    else
        error "Xray 安装失败。"; return 1
    fi
    return 0
}

# ============================================================================
# 证书生成（按端口隔离）
# ============================================================================
_make_self_signed() {
    local cn="$1" cert="$2" key="$3" days="${4:-3650}"
    mkdir -p "$(dirname "$cert")"; chmod 700 "$(dirname "$cert")" 2>/dev/null || true
    local _old_umask; _old_umask=$(umask)
    umask 077
    if ! openssl ecparam -genkey -name prime256v1 -out "$key" 2>/dev/null; then
        umask "$_old_umask"
        error "生成 EC 密钥失败 ($key): openssl ecparam 出错。"; return 1
    fi
    chmod 600 "$key"
    if ! openssl req -new -x509 -days "$days" -key "$key" -out "$cert" \
        -subj "/CN=${cn}" -addext "subjectAltName=DNS:${cn}" 2>/dev/null; then
        warn "OpenSSL 不支持 -addext，改用临时配置文件生成含 SAN 的证书..."
        local ocfg; ocfg=$(mktemp) || { umask "$_old_umask"; error "创建 OpenSSL 临时配置失败。"; return 1; }
        cat > "$ocfg" <<SANEOF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = ${cn}
[v3]
subjectAltName = DNS:${cn}
SANEOF
        if ! openssl req -new -x509 -days "$days" -key "$key" -out "$cert" -config "$ocfg" -extensions v3 2>/dev/null; then
            rm -f "$ocfg"; umask "$_old_umask"; error "生成证书失败 ($cert): openssl req 出错。"; return 1
        fi
        rm -f "$ocfg"
    fi
    chmod 600 "$cert"
    umask "$_old_umask"
}

generate_hy2_cert() {
    local port="$1" cn="$2"
    local dir="${HY2_CERT_ROOT}/${port}"
    local cert="${dir}/cert.pem" key="${dir}/private.key"
    if [ -f "$cert" ] && [ -f "$key" ]; then
        local ecn; ecn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p' | sed 's/[[:space:]]*$//' || true)
        if [ "$ecn" == "$cn" ]; then
            if openssl x509 -in "$cert" -noout -text 2>/dev/null | grep -q "Subject Alternative Name"; then
                info "复用 Hy2 端口 ${port} 现有证书 (CN=${cn})。"; return 0
            fi
        fi
        info "Hy2 端口 ${port} 证书 CN 变化或缺少 SAN，重新生成（仅影响本端口）。"
    fi
    info "为 Hysteria2 端口 ${port} 生成自签证书 (CN=${cn})..."
    _make_self_signed "$cn" "$cert" "$key" 3650 || { error "Hysteria2 证书生成失败。"; return 1; }
    success "证书: ${cert}"
}

generate_vless_tls_cert() {
    local port="$1" cn="$2"
    local dir="${VLESS_TLS_CERT_ROOT}/${port}"
    local cert="${dir}/cert.pem" key="${dir}/private.key"
    if [ -f "$cert" ] && [ -f "$key" ]; then
        local ecn; ecn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p' | sed 's/[[:space:]]*$//' || true)
        if [ "$ecn" == "$cn" ]; then
            if openssl x509 -in "$cert" -noout -text 2>/dev/null | grep -q "Subject Alternative Name"; then
                info "VLESS+TLS 端口 ${port} 现有证书 (CN=${cn})。"; return 0
            fi
        fi
        info "VLESS+TLS 端口 ${port} 证书 CN 变化或缺少 SAN，重新生成。"
    fi
    info "为 VLESS+TLS 端口 ${port} 生成自签证书 (CN=${cn})..."
    _make_self_signed "$cn" "$cert" "$key" 3650 || { error "VLESS+TLS 证书生成失败。"; return 1; }
    success "证书: ${cert}"
}

generate_xhttp_cert() {
    local port="$1" cn="$2"
    local dir="${VLESS_TLS_CERT_ROOT}/xhttp-${port}"
    local cert="${dir}/cert.pem" key="${dir}/private.key"
    if [ -f "$cert" ] && [ -f "$key" ]; then
        local ecn; ecn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p' | sed 's/[[:space:]]*$//' || true)
        if [ "$ecn" == "$cn" ]; then
            if openssl x509 -in "$cert" -noout -text 2>/dev/null | grep -q "Subject Alternative Name"; then
                info "XHTTP 端口 ${port} 现有证书 (CN=${cn})。"; return 0
            fi
        fi
        info "XHTTP 端口 ${port} 证书 CN 变化或缺少 SAN，重新生成。"
    fi
    info "为 XHTTP 端口 ${port} 生成自签证书 (CN=${cn})..."
    _make_self_signed "$cn" "$cert" "$key" 3650 || { error "XHTTP 证书生成失败。"; return 1; }
    success "证书: ${cert}"
}

# 生成 Reality X25519 密钥对（兼容两代 xray x25519 输出格式）
# 旧版: "Private key:" / "Public key:"；新版: "PrivateKey:" / "Password:" / "Hash32:"
generate_reality_credentials() {
    info "生成 Reality X25519 密钥对..."
    local output
    output=$("$XRAY_CMD" x25519 2>/dev/null) || { error "xray x25519 执行失败，无法生成 Reality 密钥。"; return 1; }
    TEMP_REALITY_PRIVATE_KEY=$(printf '%s\n' "$output" | sed -n 's/^[Pp]rivate[ _]*[Kk]ey:[[:space:]]*//p' | head -1 | tr -d '[:space:]')
    LAST_REALITY_PUBLIC_KEY=$(printf '%s\n' "$output" | sed -n -e 's/^[Pp]ublic[ _]*[Kk]ey:[[:space:]]*//p' -e 's/^[Pp]assword[[:space:]]*([^)]*):[[:space:]]*//p' -e 's/^[Pp]assword:[[:space:]]*//p' | head -1 | tr -d '[:space:]')
    LAST_REALITY_SHORT_ID=$(openssl rand -hex 4)
    if [ -z "$TEMP_REALITY_PRIVATE_KEY" ] || [ -z "$LAST_REALITY_PUBLIC_KEY" ]; then
        error "解析 xray x25519 输出失败（私钥或公钥为空）。"
        return 1
    fi
    info "公钥: $LAST_REALITY_PUBLIC_KEY"
    info "ShortID: $LAST_REALITY_SHORT_ID"
}

# ============================================================================
# 配置文件构建（Xray JSON schema：listen 与 port 分离；freedom/blackhole 出站；
# routing 用 type:field + inboundTag/outboundTag；sniffing 挂在入站上）
# ============================================================================
CFG_INBOUNDS="[]"

cfg_load_inbounds() {
    CFG_INBOUNDS="[]"
    if [ -f "$XRAY_CONFIG_FILE" ]; then
        if ! CFG_INBOUNDS=$(jq '.inbounds // []' "$XRAY_CONFIG_FILE" 2>/dev/null); then
            error "现有配置文件 ${XRAY_CONFIG_FILE} 损坏（JSON 解析失败）。"
            error "为防止丢失其他节点，已中止。请先修复或从备份恢复配置。"
            return 1
        fi
    fi
}

cfg_remove_tag() { CFG_INBOUNDS=$(jq --arg t "$1" 'map(select(.tag != $t))' <<< "$CFG_INBOUNDS") || return 1; }

# Hysteria2 入站（Xray v26 原生）：
#  - settings.version=2 + clients[].auth（不是 users[].password）
#  - 传输层 network:"hysteria" + security:"tls" + hysteriaSettings.version=2
#  - 伪装走 hysteriaSettings.masquerade；obfs 走 finalmask.udp salamander
#  - 带宽走 finalmask.quicParams.brutalUp/brutalDown（带单位字符串）
#  - udphop 是客户端出站能力，绝不写入入站（内核会拒绝 udphop: client only）
add_hy2_inbound() {
    local port="$1" pass="$2" cn="$3" obfs="$4" udphop_mode="$5" udphop_interval="$6" udphop_remote="$7"
    local cert="${HY2_CERT_ROOT}/${port}/cert.pem" key="${HY2_CERT_ROOT}/${port}/private.key"
    cfg_remove_tag "hy2-in-${port}" || return 1
    local up="" down=""
    if [[ "$HY2_UP_MBPS" =~ ^[1-9][0-9]*$ ]] && [[ "$HY2_DOWN_MBPS" =~ ^[1-9][0-9]*$ ]]; then
        up="$HY2_UP_MBPS"; down="$HY2_DOWN_MBPS"
    fi
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg pass "$pass" --arg masq "https://${cn}" \
        --arg cert "$cert" --arg key "$key" --arg sni "$cn" --arg tag "hy2-in-${port}" \
        --arg obfs "$obfs" --arg up "$up" --arg down "$down" '
        . + [{
            tag: $tag, listen: "0.0.0.0", port: $port, protocol: "hysteria",
            settings: { version: 2, clients: [ { auth: $pass } ] },
            streamSettings: {
                network: "hysteria", security: "tls",
                tlsSettings: { serverName: $sni, alpn: ["h3"],
                    certificates: [ { certificateFile: $cert, keyFile: $key } ] },
                hysteriaSettings: { version: 2, masquerade: { type: "proxy", url: $masq } }
            },
            sniffing: { enabled: true, destOverride: ["http", "tls"] }
        }
        | if $obfs != "" then
            .streamSettings.finalmask = ((.streamSettings.finalmask // {})
                + { udp: [ { type: "salamander", settings: { password: $obfs } } ] })
          else . end
        | if $up != "" then
            .streamSettings.finalmask = ((.streamSettings.finalmask // {})
                + { quicParams: { brutalUp: ($up + "mbps"), brutalDown: ($down + "mbps") } })
          else . end
        ]' <<< "$CFG_INBOUNDS") || return 1
}

add_reality_inbound() {
    local port="$1" uuid="$2" priv="$3" sni="$4" sid="$5"
    [ -n "$priv" ] || { error "Reality 私钥为空，无法生成入站。"; return 1; }
    cfg_remove_tag "vless-in-${port}" || return 1
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
        --arg priv "$priv" --arg sid "$sid" --arg tag "vless-in-${port}" '
        . + [{
            tag: $tag, listen: "0.0.0.0", port: $port, protocol: "vless",
            settings: { clients: [ { id: $uuid, flow: "xtls-rprx-vision" } ], decryption: "none" },
            streamSettings: {
                network: "tcp", security: "reality",
                realitySettings: {
                    show: false, dest: ($sni + ":443"), serverNames: [ $sni ],
                    privateKey: $priv, shortIds: [ $sid ]
                }
            },
            sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
        }]' <<< "$CFG_INBOUNDS") || return 1
}

add_vless_tls_inbound() {
    local port="$1" uuid="$2" tp="$3" sni="$4" path="$5" svc="$6"
    local cert="${VLESS_TLS_CERT_ROOT}/${port}/cert.pem" key="${VLESS_TLS_CERT_ROOT}/${port}/private.key"
    cfg_remove_tag "vless-tls-in-${port}" || return 1
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
        --arg cert "$cert" --arg key "$key" --arg tag "vless-tls-in-${port}" \
        --arg tp "$tp" --arg path "$path" --arg svc "$svc" '
        . + [{
            tag: $tag, listen: "0.0.0.0", port: $port, protocol: "vless",
            settings: { clients: [ { id: $uuid } ], decryption: "none" },
            streamSettings: ({
                network: (if $tp == "grpc" then "grpc" elif $tp == "httpupgrade" then "httpupgrade" else "ws" end),
                security: "tls",
                tlsSettings: {
                    serverName: $sni,
                    alpn: (if $tp == "grpc" then ["h2"] else ["http/1.1"] end),
                    certificates: [ { certificateFile: $cert, keyFile: $key } ]
                }
            } + (if $tp == "ws" then { wsSettings: { path: $path } }
                 elif $tp == "grpc" then { grpcSettings: { serviceName: (if $svc == "" then "grpc" else $svc end) } }
                 else { httpupgradeSettings: { path: $path } } end)),
            sniffing: { enabled: true, destOverride: ["http", "tls"] }
        }]' <<< "$CFG_INBOUNDS") || return 1
}

add_socks5_inbound() {
    local port="$1" user="$2" pass="$3"
    cfg_remove_tag "socks-in-${port}" || return 1
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg u "$user" --arg p "$pass" --arg tag "socks-in-${port}" '
        . + [{
            tag: $tag, listen: "0.0.0.0", port: $port, protocol: "socks",
            settings: { auth: "password", accounts: [ { user: $u, pass: $p } ], udp: true },
            sniffing: { enabled: true, destOverride: ["http", "tls"] }
        }]' <<< "$CFG_INBOUNDS") || return 1
}

add_xhttp_tls_inbound() {
    local port="$1" uuid="$2" path="$3" sni="$4" down_addr="$5" down_port="$6" down_sni="$7"
    if [[ "$down_port" =~ ^[0-9]+$ ]] && (( 10#$down_port >= 1 && 10#$down_port <= 65535 )); then
        down_port=$((10#$down_port))
    else
        down_port=0
    fi
    [ -n "$down_sni" ] || down_sni="$sni"
    local cert="${VLESS_TLS_CERT_ROOT}/xhttp-${port}/cert.pem" key="${VLESS_TLS_CERT_ROOT}/xhttp-${port}/private.key"
    local down_pin=""
    if [ -n "$down_addr" ] && [ -f "$cert" ] && [ "$down_sni" == "$sni" ]; then
        down_pin=$(cert_fp_hex "$cert" 2>/dev/null || true)
    fi
    cfg_remove_tag "xhttp-tls-in-${port}" || return 1
    CFG_INBOUNDS=$(jq --argjson port "$((10#$port))" --arg uuid "$uuid" --arg sni "$sni" \
        --arg cert "$cert" --arg key "$key" --arg tag "xhttp-tls-in-${port}" \
        --arg path "$path" --arg down_addr "$down_addr" --argjson down_port "$down_port" \
        --arg down_sni "$down_sni" --arg down_pin "$down_pin" '
        def xmux_cfg: { maxConcurrency: 32, cMaxReuseTimes: 0, hMaxRequestTimes: 900,
                        hMaxReusableSecs: 3000, hKeepAlivePeriod: 30 };
        . + [{
            tag: $tag, listen: "0.0.0.0", port: $port, protocol: "vless",
            settings: { clients: [ { id: $uuid } ], decryption: "none" },
            streamSettings: {
                network: "xhttp", security: "tls",
                xhttpSettings: ({
                    path: $path, mode: "auto", xPaddingBytes: "100-1000", xmux: xmux_cfg
                } + (if $down_addr != "" then {
                    downloadSettings: {
                        address: $down_addr, port: $down_port,
                        network: "xhttp", security: "tls",
                        tlsSettings: ({ serverName: $down_sni, alpn: ["h2", "http/1.1"] }
                            + (if $down_pin != "" then { pinnedPeerCertSha256: $down_pin } else {} end)),
                        xhttpSettings: { path: $path, mode: "auto" }
                    }
                } else {} end)),
                tlsSettings: { serverName: $sni, alpn: ["h2", "http/1.1"],
                    certificates: [ { certificateFile: $cert, keyFile: $key } ] }
            },
            sniffing: { enabled: true, destOverride: ["http", "tls"] }
        }]' <<< "$CFG_INBOUNDS") || return 1
}

add_xhttp_reality_inbound() {
    local port="$1" uuid="$2" path="$3" sni="$4" priv="$5" sid="$6" \
          down_addr="$7" down_port="$8" down_sni="$9" down_pubkey="${10}" down_sid="${11}"
    [ -n "$priv" ] || { error "Reality 私钥为空，无法生成入站。"; return 1; }
    if [[ "$down_port" =~ ^[0-9]+$ ]] && (( 10#$down_port >= 1 && 10#$down_port <= 65535 )); then
        down_port=$((10#$down_port))
    else
        down_port=0
    fi
    [ -n "$down_sni" ] || down_sni="$sni"
    cfg_remove_tag "xhttp-reality-in-${port}" || return 1
    CFG_INBOUNDS=$(jq --argjson port "$((10#$port))" --arg uuid "$uuid" --arg sni "$sni" \
        --arg priv "$priv" --arg sid "$sid" --arg tag "xhttp-reality-in-${port}" \
        --arg path "$path" --arg down_addr "$down_addr" --argjson down_port "$down_port" \
        --arg down_sni "$down_sni" --arg down_pubkey "$down_pubkey" --arg down_sid "$down_sid" '
        def xmux_cfg: { maxConcurrency: 32, cMaxReuseTimes: 0, hMaxRequestTimes: 900,
                        hMaxReusableSecs: 3000, hKeepAlivePeriod: 30 };
        . + [{
            tag: $tag, listen: "0.0.0.0", port: $port, protocol: "vless",
            settings: { clients: [ { id: $uuid } ], decryption: "none" },
            streamSettings: {
                network: "xhttp", security: "reality",
                xhttpSettings: ({
                    path: $path, mode: "auto", xPaddingBytes: "100-1000", xmux: xmux_cfg
                } + (if $down_addr != "" then {
                    downloadSettings: {
                        address: $down_addr, port: $down_port,
                        network: "xhttp", security: "reality",
                        realitySettings: {
                            serverName: $down_sni, publicKey: $down_pubkey,
                            shortId: $down_sid, fingerprint: "chrome"
                        },
                        xhttpSettings: { path: $path, mode: "auto" }
                    }
                } else {} end)),
                realitySettings: {
                    show: false, dest: ($sni + ":443"), serverNames: [ $sni ],
                    privateKey: $priv, shortIds: [ $sid ]
                }
            },
            sniffing: { enabled: true, destOverride: ["http", "tls"] }
        }]' <<< "$CFG_INBOUNDS") || return 1
}

# 构建 direct 出站（Xray freedom，按出站 IP 模式）
_direct_outbound_json() {
    case "${OUTBOUND_MODE:-both}" in
        v4) echo '{"protocol":"freedom","tag":"direct","settings":{"domainStrategy":"UseIPv4"}}' ;;
        v6) echo '{"protocol":"freedom","tag":"direct","settings":{"domainStrategy":"UseIPv6"}}' ;;
        *)  echo '{"protocol":"freedom","tag":"direct"}' ;;
    esac
}

# 先校验后落盘：内核 check 通过才备份原配置并原子替换；失败保留问题配置供排查
_cfg_commit_checked() {
    local tmp="$1"
    if ! "$XRAY_CMD" run -test -format=json -c "$tmp" >/dev/null 2>&1; then
        error "新配置未通过内核校验，原配置未改动。问题配置保留在: $tmp"
        "$XRAY_CMD" run -test -format=json -c "$tmp" 2>&1 | head -5 || true
        return 1
    fi
    if [ -f "$XRAY_CONFIG_FILE" ]; then
        cp -f "$XRAY_CONFIG_FILE" "${XRAY_CONFIG_FILE}.bak.$(date +%s)" 2>/dev/null || true
    fi
    mv -f "$tmp" "$XRAY_CONFIG_FILE"; chmod 600 "$XRAY_CONFIG_FILE"
    return 0
}

# 脚本管理的出站 = direct(按出站模式) + block + 全部中转；一次 jq 合并
_build_script_outbounds() {
    local ob
    ob="[$(_direct_outbound_json),{\"protocol\":\"blackhole\",\"tag\":\"block\"}]"
    if [ ${#RELAY_JSON[@]} -gt 0 ]; then
        ob=$(printf '%s\n' "${RELAY_JSON[@]}" | jq -s --argjson base "$ob" '$base + .') \
            || { error "合并中转出站失败（中转 JSON 非法）。"; return 1; }
    fi
    printf '%s' "$ob"
}

# 构建 Xray 路由规则（type:field + inboundTag/outboundTag；域名前缀 full/domain/keyword）
_relay_build_rules_json() {
    local rules
    rules=$(jq -R -n '
        [ inputs | split("\u001f")
          | if .[0] == "D" and (.[2] == "domain" or .[2] == "domain_suffix" or .[2] == "domain_keyword" or .[2] == "ip_cidr") then
              (if .[1] == "all" then {} else { inboundTag: [ .[1] ] } end)
              + (if .[2] == "domain" then { domain: [ "full:" + .[3] ] }
                 elif .[2] == "domain_suffix" then { domain: [ .[3] ] }
                 elif .[2] == "domain_keyword" then { domain: [ "keyword:" + .[3] ] }
                 else { ip: [ .[3] ] } end)
              + { type: "field", outboundTag: .[4] }
            elif .[0] == "B" then
              { type: "field", inboundTag: [ .[1] ], outboundTag: .[2] }
            else empty end
        ]
    ' < <(
        for r in "${DOMAIN_ROUTES[@]}"; do
            IFS='|' read -r inb m v rt <<< "$r"
            printf 'D\u001f%s\u001f%s\u001f%s\u001f%s\n' "$inb" "$m" "$v" "$rt"
        done
        for p in "${!NODE_HY2_RELAY[@]}"; do
            [ -n "${NODE_HY2_PASSWORD[$p]:-}" ] && [ "${NODE_HY2_RELAY[$p]:-}" != "direct" ] && printf 'B\u001fhy2-in-%s\u001f%s\n' "$p" "${NODE_HY2_RELAY[$p]}"
        done
        for p in "${!NODE_REALITY_RELAY[@]}"; do
            [ -n "${NODE_REALITY_UUID[$p]:-}" ] && [ "${NODE_REALITY_RELAY[$p]:-}" != "direct" ] && printf 'B\u001fvless-in-%s\u001f%s\n' "$p" "${NODE_REALITY_RELAY[$p]}"
        done
        for p in "${!NODE_VLESS_TLS_RELAY[@]}"; do
            [ -n "${NODE_VLESS_TLS_UUID[$p]:-}" ] && [ "${NODE_VLESS_TLS_RELAY[$p]:-}" != "direct" ] && printf 'B\u001fvless-tls-in-%s\u001f%s\n' "$p" "${NODE_VLESS_TLS_RELAY[$p]}"
        done
        for p in "${!NODE_SOCKS5_RELAY[@]}"; do
            [ -n "${NODE_SOCKS5_USER[$p]:-}" ] && [ "${NODE_SOCKS5_RELAY[$p]:-}" != "direct" ] && printf 'B\u001fsocks-in-%s\u001f%s\n' "$p" "${NODE_SOCKS5_RELAY[$p]}"
        done
        for p in "${!NODE_XHTTP_TLS_RELAY[@]}"; do
            [ -n "${NODE_XHTTP_TLS_UUID[$p]:-}" ] && [ "${NODE_XHTTP_TLS_RELAY[$p]:-}" != "direct" ] && printf 'B\u001fxhttp-tls-in-%s\u001f%s\n' "$p" "${NODE_XHTTP_TLS_RELAY[$p]}"
        done
        for p in "${!NODE_XHTTP_REALITY_RELAY[@]}"; do
            [ -n "${NODE_XHTTP_REALITY_UUID[$p]:-}" ] && [ "${NODE_XHTTP_REALITY_RELAY[$p]:-}" != "direct" ] && printf 'B\u001fxhttp-reality-in-%s\u001f%s\n' "$p" "${NODE_XHTTP_REALITY_RELAY[$p]}"
        done
        true
    ) 2>/dev/null)
    [ -n "$rules" ] || rules='[]'
    printf '%s' "$rules"
}

# 共享路由/出站 patch：只替换脚本管理的规则与出站，保留用户手工字段
# （log 其余字段、routing.balancers/domainMatcher、手工出站等全部保留）
_ROUTING_PATCH='
    def is_script_rule: ((.outboundTag // .outbound // "") | test("^(socks|hy2|vless|vmess)-[0-9a-f]{8}$"));
    .routing = ((.routing // {})
        | .domainStrategy = (.domainStrategy // "AsIs")
        | .rules = (((.rules // []) | map(select((is_script_rule | not) and ((.action // "") != "sniff")))) + $rules))
    | .outbounds = ($ob + ((.outbounds // [])
        | map(select(((.tag // "") as $t | ($ob | map(.tag) | index($t)) | not)
              and (((.tag // "") | test("^(socks|hy2|vless|vmess)-[0-9a-f]{8}$")) | not)))))
'

cfg_commit() {
    [ -n "$XRAY_CMD" ] || { error "XRAY_CMD 未设置，无法校验配置。"; return 1; }
    mkdir -p "$XRAY_CONFIG_DIR"; chmod 700 "$XRAY_CONFIG_DIR"
    local loglevel="info"
    if [ -f "$XRAY_CONFIG_FILE" ]; then
        loglevel=$(jq -r '.log.loglevel // "info"' "$XRAY_CONFIG_FILE" 2>/dev/null || echo "info")
    fi
    local ob rules tmp
    ob=$(_build_script_outbounds) || return 1
    rules=$(_relay_build_rules_json) || { error "构建路由规则失败。"; return 1; }
    tmp=$(mktemp "${XRAY_CONFIG_FILE}.tmp.XXXXXX") || { error "创建临时文件失败。"; return 1; }
    if [ -f "$XRAY_CONFIG_FILE" ]; then
        if ! jq --argjson inb "$CFG_INBOUNDS" --argjson ob "$ob" --argjson rules "$rules" --arg ll "$loglevel" \
            ".inbounds = \$inb | .log = ((.log // {}) + {loglevel: \$ll}) | $_ROUTING_PATCH" \
            "$XRAY_CONFIG_FILE" > "$tmp" 2>/dev/null; then
            rm -f "$tmp"; error "生成配置失败（现有配置损坏或 jq 参数有误），原配置未被破坏。"; return 1
        fi
    else
        if ! jq -n --argjson inb "$CFG_INBOUNDS" --argjson ob "$ob" --argjson rules "$rules" --arg ll "$loglevel" \
            "{} | .inbounds = \$inb | .log = {loglevel: \$ll} | $_ROUTING_PATCH" > "$tmp" 2>/dev/null; then
            rm -f "$tmp"; error "生成配置失败（jq 参数有误）。"; return 1
        fi
    fi
    info "校验配置文件..."
    _cfg_commit_checked "$tmp" || return 1
    success "配置语法正确。"
}

create_systemd_service() {
    [ -n "$XRAY_CMD" ] || { error "XRAY_CMD 未设置，无法创建服务。"; return 1; }
    local tmp; tmp=$(mktemp) || { error "创建服务临时文件失败。"; return 1; }
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        cat > "$tmp" <<EOF
#!/sbin/openrc-run
description="Xray Service"
supervisor="supervise-daemon"
command="${XRAY_CMD}"
command_args="run -config ${XRAY_CONFIG_FILE}"
command_background=true
pidfile="/var/run/xray.pid"
respawn_delay=10
respawn_max=0
depend() {
    need net
    after firewall
}
EOF
        if [ -f /etc/init.d/xray ] && cmp -s "$tmp" /etc/init.d/xray; then
            rm -f "$tmp"; info "OpenRC 服务未变化，跳过重写。"; return 0
        fi
        mv -f "$tmp" /etc/init.d/xray || { rm -f "$tmp"; error "写入 OpenRC 服务文件失败。"; return 1; }
        chmod 755 /etc/init.d/xray
        svc_enable || warn "设置 OpenRC 开机自启失败，请手动执行: rc-update add xray default"
        success "OpenRC 服务已创建并设为开机自启。"
    else
        cat > "$tmp" <<EOF
[Unit]
Description=Xray Service
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=root
WorkingDirectory=${XRAY_CONFIG_DIR}
ExecStart=${XRAY_CMD} run -config ${XRAY_CONFIG_FILE}
Restart=on-failure
RestartSec=10
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
        if [ -f "$XRAY_SERVICE_FILE" ] && cmp -s "$tmp" "$XRAY_SERVICE_FILE"; then
            rm -f "$tmp"; info "Systemd 服务未变化，跳过重写。"; return 0
        fi
        mv -f "$tmp" "$XRAY_SERVICE_FILE" || { rm -f "$tmp"; error "写入 Systemd 服务文件失败。"; return 1; }
        chmod 644 "$XRAY_SERVICE_FILE"
        svc_daemon_reload || warn "systemd daemon-reload 失败"
        svc_enable || warn "设置 systemd 开机自启失败，请手动执行: systemctl enable xray"
        success "Systemd 服务已创建并设为开机自启。"
    fi
}

start_xray_service() {
    info "正在启动 Xray 服务..."
    svc_restart || true
    sleep 2
    if svc_is_active; then
        success "Xray 服务启动成功。"
    else
        error "Xray 服务启动失败。"; svc_log_tail 20
        warn "请用「服务控制 → 查看状态」或「实时日志」排查。"
        return 1
    fi
}

# ============================================================================
# 链接生成（统一顶层函数，详情视图与列表视图共用，遵循 LINK_IP_MODE）
# ============================================================================
gen_hy2_link() {
    local port="$1" ip="$2" h pass obfs sni link
    h=$(format_host_for_uri "$ip")
    pass="${NODE_HY2_PASSWORD[$port]}"; obfs="${NODE_HY2_OBFS[$port]:-}"; sni="${NODE_HY2_SNI[$port]:-}"
    # Hysteria2 官方 URI（原版误用 v1 的 hysteria://?builtin= 格式）
    link="hysteria2://$(url_encode "$pass")@${h}:${port}?sni=$(url_encode "$sni")&insecure=1&alpn=h3"
    if [ -n "$obfs" ]; then
        link="${link}&obfs=salamander&obfs-password=$(url_encode "$obfs")"
    fi
    echo "${link}#Hy2-${port}-${ip}"
}

gen_vless_link() {
    local port="$1" ip="$2" h uuid pub sni sid fp
    h=$(format_host_for_uri "$ip")
    uuid="${NODE_REALITY_UUID[$port]}"; pub="${NODE_REALITY_PUBLIC_KEY[$port]:-}"
    sni="${NODE_REALITY_SNI[$port]:-}"; sid="${NODE_REALITY_SHORT_ID[$port]:-}"; fp="${NODE_REALITY_FP[$port]:-chrome}"
    sid="${sid%%,*}"
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=reality&sni=$(url_encode "$sni")&fp=${fp}&pbk=$(url_encode "$pub")&sid=$(url_encode "$sid")&flow=xtls-rprx-vision&type=tcp#Reality-${port}-${ip}"
}

gen_vless_tls_link() {
    local port="$1" addr="$2" link_port="$3" sni="$4" mode="$5" tag="$6"
    local uuid tp path svc h link
    uuid="${NODE_VLESS_TLS_UUID[$port]}"; tp="${NODE_VLESS_TLS_TYPE[$port]:-ws}"
    path="${NODE_VLESS_TLS_PATH[$port]:-}"; svc="${NODE_VLESS_TLS_SVC[$port]:-}"
    h=$(format_host_for_uri "$addr")
    link="vless://${uuid}@${h}:${link_port}?encryption=none&security=tls&sni=$(url_encode "$sni")&fp=chrome&type=${tp}"
    [ "$mode" == "direct" ] && link="${link}&allowInsecure=1"
    if [[ "$tp" == "ws" || "$tp" == "httpupgrade" ]]; then
        link="${link}&path=$(url_encode "$path")&host=$(url_encode "$sni")"
    elif [[ "$tp" == "grpc" ]]; then
        link="${link}&serviceName=$(url_encode "$svc")"
    fi
    echo "${link}#${tag}"
}

gen_xhttp_link() {
    local port="$1" ip="$2" h uuid path sni link down_addr down_port down_sni extra
    h=$(format_host_for_uri "$ip")
    uuid="${NODE_XHTTP_TLS_UUID[$port]}"; path="${NODE_XHTTP_TLS_PATH[$port]:-}"; sni="${NODE_XHTTP_TLS_SNI[$port]:-}"
    down_addr="${NODE_XHTTP_TLS_DOWN_ADDR[$port]:-}"; down_port="${NODE_XHTTP_TLS_DOWN_PORT[$port]:-}"; down_sni="${NODE_XHTTP_TLS_DOWN_SNI[$port]:-}"
    link="vless://${uuid}@${h}:${port}?encryption=none&security=tls&sni=$(url_encode "$sni")&fp=chrome&type=xhttp&path=$(url_encode "$path")&mode=auto&allowInsecure=1"
    if [ -n "$down_addr" ] && is_valid_port "$down_port"; then
        # 三角形路由通过标准 extra 参数携带 downloadSettings（Xray >= v26.2.6 使用 pinnedPeerCertSha256）
        local cert="${VLESS_TLS_CERT_ROOT}/xhttp-${port}/cert.pem" pin=""
        if [ -f "$cert" ] && [ "${down_sni:-$sni}" == "$sni" ]; then
            pin=$(cert_fp_hex "$cert" 2>/dev/null || true)
        fi
        extra=$(jq -nc --arg a "$down_addr" --argjson p "$((10#$down_port))" --arg s "${down_sni:-$sni}" --arg path "$path" --arg pin "$pin" \
            '{downloadSettings:{address:$a,port:$p,network:"xhttp",security:"tls",tlsSettings:({serverName:$s,alpn:["h2","http/1.1"]}+(if $pin != "" then {pinnedPeerCertSha256:$pin} else {} end)),xhttpSettings:{path:$path,mode:"auto"}}}') || extra=""
        [ -n "$extra" ] && link="${link}&extra=$(url_encode "$extra")"
    fi
    echo "${link}#XHTTP-TLS-${port}-${ip}"
}

gen_xhttp_reality_link() {
    local port="$1" ip="$2" h uuid path sni pub sid fp link down_addr down_port down_sni down_pub down_sid extra
    h=$(format_host_for_uri "$ip")
    uuid="${NODE_XHTTP_REALITY_UUID[$port]}"; path="${NODE_XHTTP_REALITY_PATH[$port]:-}"; sni="${NODE_XHTTP_REALITY_SNI[$port]:-}"
    pub="${NODE_XHTTP_REALITY_PUBKEY[$port]:-}"; sid="${NODE_XHTTP_REALITY_SHORT_ID[$port]:-}"; fp="${NODE_XHTTP_REALITY_FP[$port]:-chrome}"
    link="vless://${uuid}@${h}:${port}?encryption=none&security=reality&sni=$(url_encode "$sni")&fp=${fp}&pbk=$(url_encode "$pub")&sid=$(url_encode "$sid")&type=xhttp&path=$(url_encode "$path")&mode=auto"
    down_addr="${NODE_XHTTP_REALITY_DOWN_ADDR[$port]:-}"; down_port="${NODE_XHTTP_REALITY_DOWN_PORT[$port]:-}"
    down_sni="${NODE_XHTTP_REALITY_DOWN_SNI[$port]:-}"; down_pub="${NODE_XHTTP_REALITY_DOWN_PUBKEY[$port]:-}"; down_sid="${NODE_XHTTP_REALITY_DOWN_SHORT_ID[$port]:-}"
    if [ -n "$down_addr" ] && is_valid_port "$down_port"; then
        extra=$(jq -nc --arg a "$down_addr" --argjson p "$((10#$down_port))" --arg s "${down_sni:-$sni}" \
            --arg pk "${down_pub:-$pub}" --arg dsid "${down_sid:-$sid}" --arg path "$path" \
            '{downloadSettings:{address:$a,port:$p,network:"xhttp",security:"reality",realitySettings:{serverName:$s,publicKey:$pk,shortId:$dsid,fingerprint:"chrome"},xhttpSettings:{path:$path,mode:"auto"}}}') || extra=""
        [ -n "$extra" ] && link="${link}&extra=$(url_encode "$extra")"
    fi
    echo "${link}#XHTTP-Reality-${port}-${ip}"
}

gen_socks5_link() {
    local port="$1" ip="$2" h user pass
    h=$(format_host_for_uri "$ip")
    user="${NODE_SOCKS5_USER[$port]}"; pass="${NODE_SOCKS5_PASS[$port]:-}"
    echo "socks5://$(url_encode "$user"):$(url_encode "$pass")@${h}:${port}#Socks5-${port}-${ip}"
}

# CDN 端口：CF 代理支持的同端口回源；非 CF 端口需 Origin Rule
cf_https_ports="443 2053 2083 2087 2096 8443"
gen_vless_tls_cdn_link() {
    local port="$1" cdn="$2" lp
    if [[ " $cf_https_ports " == *" $port "* ]]; then lp="$port"; else lp="443"; fi
    gen_vless_tls_link "$port" "$cdn" "$lp" "$cdn" "cdn" "VLESS-TLS-${port}-CDN"
}

# ============================================================================
# 安装函数（菜单层统一 || 兜底，避免 set -e 直接退出脚本）
# ============================================================================
install_reality_only() {
    info "开始安装 Reality (VLESS+Vision)..."
    install_xray_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    prompt_port "请输入 Reality 监听端口" "$DEFAULT_REALITY_PORT" LAST_REALITY_PORT tcp "vless-in" || return 1
    prompt_domain "请输入 Reality 目标 SNI/握手服务器" "$DEFAULT_REALITY_SNI" LAST_REALITY_SNI || return 1
    generate_reality_credentials || return 1
    local uuid
    uuid=$("$XRAY_CMD" uuid 2>/dev/null) || { error "生成 UUID 失败"; return 1; }
    is_valid_uuid "$uuid" || { error "生成的 UUID 格式异常: $uuid"; return 1; }
    info "生成的 UUID: $uuid"
    cfg_load_inbounds || return 1
    add_reality_inbound "$LAST_REALITY_PORT" "$uuid" "$TEMP_REALITY_PRIVATE_KEY" "$LAST_REALITY_SNI" "$LAST_REALITY_SHORT_ID" || return 1
    cfg_commit || return 1
    NODE_REALITY_UUID["$LAST_REALITY_PORT"]="$uuid"
    NODE_REALITY_PUBLIC_KEY["$LAST_REALITY_PORT"]="$LAST_REALITY_PUBLIC_KEY"
    NODE_REALITY_SNI["$LAST_REALITY_PORT"]="$LAST_REALITY_SNI"
    NODE_REALITY_SHORT_ID["$LAST_REALITY_PORT"]="$LAST_REALITY_SHORT_ID"
    NODE_REALITY_FP["$LAST_REALITY_PORT"]="$LAST_REALITY_FINGERPRINT"
    NODE_REALITY_PRIVKEY["$LAST_REALITY_PORT"]="$TEMP_REALITY_PRIVATE_KEY"
    TEMP_REALITY_PRIVATE_KEY=""
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_xray_service || return 1
    success "Reality 安装配置完成！"
    display_and_store_config_info "reality" "$LAST_REALITY_PORT"
}

install_hysteria2_only() {
    info "开始安装 Hysteria2（原生）..."
    install_xray_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    prompt_port "请输入 Hysteria2 监听端口" "$DEFAULT_HYSTERIA_PORT" LAST_HY2_PORT udp "hy2-in" || return 1
    # udphop 为客户端侧能力：这里只记录参数用于展示/客户端配置，不写入服务端入站
    local _udphop_mode="" _udphop_interval="" _udphop_remote=""
    local yn; read -rp "是否记录 UDP 端口跳跃（udphop）客户端参数? (y/N): " yn || yn="n"
    if [[ "$yn" =~ ^[Yy]$ ]]; then
        echo " 模式选择:"
        echo " 1) intervalLocal（仅客户端换源端口，服务端单端口即可，推荐）"
        echo " 2) intervalRemote（客户端跳跃目标端口，服务端需把跳跃范围 DNAT 转发到监听端口）"
        local ms; read -rp "选择 [1-2]（默认 1）: " ms || ms="1"
        case "$ms" in
            2) _udphop_mode="intervalRemote" ;;
            *) _udphop_mode="intervalLocal" ;;
        esac
        while true; do
            read -rp "跳跃间隔（秒，整数或范围如 5-10，最小 5）[默认 5-10]: " _udphop_interval || _udphop_interval=""
            _udphop_interval="${_udphop_interval:-5-10}"
            if is_valid_hop_interval "$_udphop_interval"; then break; fi
            warn "间隔格式无效：需为整数或 min-max，且两端 >= 5。"
        done
        if [ "$_udphop_mode" == "intervalRemote" ]; then
            while true; do
                read -rp "远端跳跃端口范围（如 20000-50000）[默认 20000-50000]: " _udphop_remote || _udphop_remote=""
                _udphop_remote="${_udphop_remote:-20000-50000}"
                if is_valid_port_range "$_udphop_remote"; then break; fi
                warn "端口范围无效：需为 lo-hi 且均在 1-65535。"
            done
        fi
    fi
    prompt_domain "请输入 Hysteria2 伪装域名/证书 CN" "$DEFAULT_HYSTERIA_MASQUERADE_CN" LAST_HY2_MASQUERADE_CN || return 1
    LAST_HY2_PASSWORD=$(generate_random_password)
    LAST_HY2_OBFS_PASSWORD=$(generate_random_password)
    info "生成的 Hysteria2 密码: ${LAST_HY2_PASSWORD}"
    info "生成的混淆密码: ${LAST_HY2_OBFS_PASSWORD}"
    generate_hy2_cert "$LAST_HY2_PORT" "$LAST_HY2_MASQUERADE_CN" || return 1
    cfg_load_inbounds || return 1
    add_hy2_inbound "$LAST_HY2_PORT" "$LAST_HY2_PASSWORD" "$LAST_HY2_MASQUERADE_CN" "$LAST_HY2_OBFS_PASSWORD" "$_udphop_mode" "$_udphop_interval" "$_udphop_remote" || return 1
    cfg_commit || return 1
    NODE_HY2_PASSWORD["$LAST_HY2_PORT"]="$LAST_HY2_PASSWORD"
    NODE_HY2_OBFS["$LAST_HY2_PORT"]="$LAST_HY2_OBFS_PASSWORD"
    NODE_HY2_SNI["$LAST_HY2_PORT"]="$LAST_HY2_MASQUERADE_CN"
    if [ -n "$_udphop_mode" ]; then
        NODE_HY2_UDPHOP_MODE["$LAST_HY2_PORT"]="$_udphop_mode"
        NODE_HY2_UDPHOP_INTERVAL["$LAST_HY2_PORT"]="$_udphop_interval"
        if [ -n "$_udphop_remote" ]; then
            NODE_HY2_UDPHOP_REMOTE["$LAST_HY2_PORT"]="$_udphop_remote"
        else
            unset "NODE_HY2_UDPHOP_REMOTE[$LAST_HY2_PORT]"
        fi
    else
        unset "NODE_HY2_UDPHOP_MODE[$LAST_HY2_PORT]" "NODE_HY2_UDPHOP_INTERVAL[$LAST_HY2_PORT]" "NODE_HY2_UDPHOP_REMOTE[$LAST_HY2_PORT]"
    fi
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_xray_service || return 1
    success "Hysteria2 安装配置完成！"
    if [ -n "$_udphop_mode" ]; then
        info "udphop 客户端参数已记录: mode=${_udphop_mode} interval=${_udphop_interval}${_udphop_remote:+ remotePorts=${_udphop_remote}}"
        if [ "$_udphop_mode" == "intervalRemote" ]; then
            warn "服务端需将 UDP ${_udphop_remote} 转发到 ${LAST_HY2_PORT}，例如:"
            warn "  iptables -t nat -A PREROUTING -p udp --dport ${_udphop_remote//-/:} -j REDIRECT --to-ports ${LAST_HY2_PORT}"
        fi
    fi
    display_and_store_config_info "hysteria2" "$LAST_HY2_PORT"
}

install_vless_tls() {
    info "开始安装 VLESS + TLS ..."
    install_xray_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    local port sni transport path svc cdn uuid
    prompt_port "请输入 VLESS+TLS 监听端口" "$DEFAULT_VLESS_TLS_PORT" port tcp "vless-tls-in" || return 1
    echo "传输协议选择:"
    echo " 1) WebSocket (默认) 2) gRPC 3) HTTPUpgrade"
    local tp_sel; read -rp "选择 [1-3]（默认 1）: " tp_sel || tp_sel="1"
    case "$tp_sel" in
        2) transport="grpc" ;;
        3) transport="httpupgrade" ;;
        *) transport="ws" ;;
    esac
    prompt_domain "请输入 SNI / 证书 CN" "$DEFAULT_REALITY_SNI" sni || return 1
    if [[ "$transport" == "ws" || "$transport" == "httpupgrade" ]]; then
        read -rp "Path [默认 /]: " path || path=""
        path="${path:-/}"
        [[ "$path" == /* ]] || path="/$path"
        if [[ "$path" =~ [[:space:]] ]]; then error "Path 不能包含空白字符。"; return 1; fi
        svc=""
    else
        read -rp "gRPC ServiceName [默认 grpc]: " svc || svc=""
        svc="${svc:-grpc}"
        path=""
    fi
    echo ""
    echo "是否绑定 CDN 域名？(用于生成 CDN 链接，可留空跳过)"
    echo " 前提: 域名已托管 CF 且开启橙色云代理，SSL/TLS 模式 Full 或 Full(strict)"
    read -rp "CDN 域名 [留空跳过]: " cdn || cdn=""
    if [ -n "$cdn" ] && ! is_valid_domain "$cdn"; then warn "CDN 域名无效，已忽略"; cdn=""; fi
    uuid=$("$XRAY_CMD" uuid 2>/dev/null) || uuid=""
    is_valid_uuid "$uuid" || { error "生成 UUID 失败"; return 1; }
    info "生成的 UUID: $uuid"
    generate_vless_tls_cert "$port" "$sni" || return 1
    cfg_load_inbounds || return 1
    add_vless_tls_inbound "$port" "$uuid" "$transport" "$sni" "$path" "$svc" || return 1
    cfg_commit || return 1
    NODE_VLESS_TLS_UUID["$port"]="$uuid"
    NODE_VLESS_TLS_TYPE["$port"]="$transport"
    NODE_VLESS_TLS_SNI["$port"]="$sni"
    NODE_VLESS_TLS_PATH["$port"]="$path"
    NODE_VLESS_TLS_SVC["$port"]="$svc"
    NODE_VLESS_TLS_CDN["$port"]="$cdn"
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_xray_service || return 1
    success "VLESS + TLS ($transport) 安装配置完成！"
    if [ -n "$cdn" ]; then
        echo -e "${GREEN}${BOLD}CDN 节点已就绪${NC}: 域名 ${cdn}"
        echo -e "${YELLOW}CF 面板确认: 橙色云开启，SSL/TLS 模式 Full 或 Full(strict)；自签源站需装 Origin Certificate 或用 Full 模式${NC}"
    fi
    display_and_store_config_info "vless_tls" "$port"
}

install_socks5() {
    info "开始安装 SOCKS5 落地节点 ..."
    install_xray_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    local port user pass def_user
    prompt_port "请输入 SOCKS5 监听端口" "$DEFAULT_SOCKS5_PORT" port both "socks-in" || return 1
    def_user=$(openssl rand -hex 8)
    read -rp "用户名 [默认随机: ${def_user}]: " user || return 1
    user="${user:-$def_user}"
    if ! [[ "$user" =~ ^[a-zA-Z0-9_]{1,64}$ ]]; then
        error "用户名仅支持 1-64 位字母/数字/下划线"; return 1
    fi
    prompt_secret "密码" pass 16 || return 1
    cfg_load_inbounds || return 1
    add_socks5_inbound "$port" "$user" "$pass" || return 1
    cfg_commit || return 1
    NODE_SOCKS5_USER["$port"]="$user"
    NODE_SOCKS5_PASS["$port"]="$pass"
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_xray_service || return 1
    success "SOCKS5 落地节点安装配置完成！"
    echo -e "${YELLOW}SOCKS5 明文协议，仅建议服务器间中转/自用落地，切勿直接暴露公网给不可信客户端${NC}"
    display_and_store_config_info "socks5" "$port"
}

install_xhttp_tls() {
    info "开始安装 XHTTP + TLS（支持三角形路由）..."
    install_xray_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    local port sni path uuid down_addr="" down_port="" down_sni=""
    prompt_port "请输入 XHTTP+TLS 监听端口" "$DEFAULT_XHTTP_TLS_PORT" port tcp "xhttp-tls-in" || return 1
    prompt_domain "请输入 SNI / 证书 CN" "$DEFAULT_REALITY_SNI" sni || return 1
    read -rp "XHTTP Path [默认 /xhttp]: " path || path=""
    path="${path:-/xhttp}"
    [[ "$path" == /* ]] || path="/$path"
    if [[ "$path" =~ [[:space:]] ]]; then error "Path 不能包含空白字符。"; return 1; fi
    uuid=$("$XRAY_CMD" uuid 2>/dev/null) || uuid=""
    is_valid_uuid "$uuid" || { error "生成 UUID 失败"; return 1; }
    info "生成的 UUID: $uuid"
    generate_xhttp_cert "$port" "$sni" || return 1
    local yn; read -rp "是否配置独立下行出口（三角形路由）? (y/N): " yn || yn="n"
    if [[ "$yn" =~ ^[Yy]$ ]]; then
        local _def_down="${LAST_SERVER_IP4:-$LAST_SERVER_IP6}"
        read -rp "下行出口地址（IP 或域名）[默认 ${_def_down:-无}]: " down_addr || down_addr=""
        down_addr="${down_addr:-$_def_down}"
        if ! { is_valid_domain "$down_addr" || is_public_ipv4 "$down_addr" || is_public_ipv6 "$down_addr"; }; then
            error "下行出口地址无效。"; return 1
        fi
        read -rp "下行出口端口 [默认 443]: " down_port || down_port=""
        down_port="${down_port:-443}"
        is_valid_port "$down_port" || { error "下行出口端口无效。"; return 1; }
        read -rp "下行出口 SNI [默认同上行 SNI: ${sni}]: " down_sni || down_sni=""
        down_sni="${down_sni:-$sni}"
        is_valid_domain "$down_sni" || { error "下行出口 SNI 域名无效。"; return 1; }
        info "下行出口: ${down_addr}:${down_port} (SNI: ${down_sni})"
    fi
    cfg_load_inbounds || return 1
    add_xhttp_tls_inbound "$port" "$uuid" "$path" "$sni" "$down_addr" "$down_port" "$down_sni" || return 1
    cfg_commit || return 1
    NODE_XHTTP_TLS_UUID["$port"]="$uuid"
    NODE_XHTTP_TLS_PATH["$port"]="$path"
    NODE_XHTTP_TLS_SNI["$port"]="$sni"
    if [ -n "$down_addr" ]; then
        NODE_XHTTP_TLS_DOWN_ADDR["$port"]="$down_addr"
        NODE_XHTTP_TLS_DOWN_PORT["$port"]="$down_port"
        NODE_XHTTP_TLS_DOWN_SNI["$port"]="$down_sni"
    else
        unset "NODE_XHTTP_TLS_DOWN_ADDR[$port]" "NODE_XHTTP_TLS_DOWN_PORT[$port]" "NODE_XHTTP_TLS_DOWN_SNI[$port]"
    fi
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_xray_service || return 1
    success "XHTTP + TLS 安装配置完成！"
    if [ -n "$down_addr" ]; then
        echo -e "${YELLOW}三角形路由已启用：去程走本节点，回程由 ${down_addr}:${down_port} 直出${NC}"
    fi
    display_and_store_config_info "xhttp_tls" "$port"
}

install_xhttp_reality() {
    info "开始安装 XHTTP + Reality（二合一，零证书管理）..."
    install_xray_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    local port sni path sid uuid pub priv down_addr="" down_port="" down_sni="" down_pub="" down_sid=""
    prompt_port "请输入 XHTTP+Reality 监听端口" "$DEFAULT_XHTTP_REALITY_PORT" port tcp "xhttp-reality-in" || return 1
    prompt_domain "请输入 SNI / 伪装域名" "$DEFAULT_REALITY_SNI" sni || return 1
    read -rp "XHTTP Path [默认 /xhttp]: " path || path=""
    path="${path:-/xhttp}"
    [[ "$path" == /* ]] || path="/$path"
    if [[ "$path" =~ [[:space:]] ]]; then error "Path 不能包含空白字符。"; return 1; fi
    generate_reality_credentials || return 1
    priv="$TEMP_REALITY_PRIVATE_KEY"; pub="$LAST_REALITY_PUBLIC_KEY"; sid="$LAST_REALITY_SHORT_ID"
    TEMP_REALITY_PRIVATE_KEY=""
    uuid=$("$XRAY_CMD" uuid 2>/dev/null) || uuid=""
    is_valid_uuid "$uuid" || { error "生成 UUID 失败"; return 1; }
    info "UUID: $uuid | 公钥: $pub | ShortID: $sid"
    local yn; read -rp "是否配置独立下行出口（三角形路由）? (y/N): " yn || yn="n"
    if [[ "$yn" =~ ^[Yy]$ ]]; then
        local _def_down="${LAST_SERVER_IP4:-$LAST_SERVER_IP6}"
        read -rp "下行出口地址（IP 或域名）[默认 ${_def_down:-无}]: " down_addr || down_addr=""
        down_addr="${down_addr:-$_def_down}"
        if ! { is_valid_domain "$down_addr" || is_public_ipv4 "$down_addr" || is_public_ipv6 "$down_addr"; }; then
            error "下行出口地址无效。"; return 1
        fi
        read -rp "下行出口端口 [默认 443]: " down_port || down_port=""
        down_port="${down_port:-443}"
        is_valid_port "$down_port" || { error "下行出口端口无效。"; return 1; }
        read -rp "下行出口 SNI [默认同上行: ${sni}]: " down_sni || down_sni=""
        down_sni="${down_sni:-$sni}"
        is_valid_domain "$down_sni" || { error "下行出口 SNI 域名无效。"; return 1; }
        read -rp "下行出口公钥 [默认同上行公钥]: " down_pub || down_pub=""
        down_pub="${down_pub:-$pub}"
        read -rp "下行出口 ShortID [默认同上行: ${sid}]: " down_sid || down_sid=""
        down_sid="${down_sid:-$sid}"
        if [ -n "$down_sid" ] && ! [[ "$down_sid" =~ ^([0-9a-fA-F]{2}){1,8}$ ]]; then
            error "下行出口 ShortID 格式无效（需为偶数位 hex，最长 16 位）。"; return 1
        fi
        info "下行出口: ${down_addr}:${down_port} (SNI: ${down_sni}, pub: ${down_pub:0:16}...)"
    fi
    cfg_load_inbounds || return 1
    add_xhttp_reality_inbound "$port" "$uuid" "$path" "$sni" "$priv" "$sid" \
        "$down_addr" "$down_port" "$down_sni" "$down_pub" "$down_sid" || return 1
    cfg_commit || return 1
    NODE_XHTTP_REALITY_UUID["$port"]="$uuid"
    NODE_XHTTP_REALITY_PATH["$port"]="$path"
    NODE_XHTTP_REALITY_SNI["$port"]="$sni"
    NODE_XHTTP_REALITY_PUBKEY["$port"]="$pub"
    NODE_XHTTP_REALITY_SHORT_ID["$port"]="$sid"
    NODE_XHTTP_REALITY_FP["$port"]="chrome"
    NODE_XHTTP_REALITY_PRIVKEY["$port"]="$priv"
    if [ -n "$down_addr" ]; then
        NODE_XHTTP_REALITY_DOWN_ADDR["$port"]="$down_addr"
        NODE_XHTTP_REALITY_DOWN_PORT["$port"]="$down_port"
        NODE_XHTTP_REALITY_DOWN_SNI["$port"]="$down_sni"
        NODE_XHTTP_REALITY_DOWN_PUBKEY["$port"]="$down_pub"
        NODE_XHTTP_REALITY_DOWN_SHORT_ID["$port"]="$down_sid"
    else
        unset "NODE_XHTTP_REALITY_DOWN_ADDR[$port]" "NODE_XHTTP_REALITY_DOWN_PORT[$port]" "NODE_XHTTP_REALITY_DOWN_SNI[$port]" \
            "NODE_XHTTP_REALITY_DOWN_PUBKEY[$port]" "NODE_XHTTP_REALITY_DOWN_SHORT_ID[$port]"
    fi
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_xray_service || return 1
    success "XHTTP + Reality 安装配置完成！"
    if [ -n "$down_addr" ]; then
        echo -e "${YELLOW}三角形路由已启用：去程走本节点，回程由 ${down_addr}:${down_port} 直出（Reality 公钥固定）${NC}"
    fi
    display_and_store_config_info "xhttp_reality" "$port"
}

install_node_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 安装节点${NC}"
        echo "================================================"
        echo " 1. VLESS + Reality + Vision（抗审查首选）"
        echo " 2. VLESS + TLS（ws/grpc/httpupgrade，可套 CDN）"
        echo " 3. Hysteria2 + udphop（UDP 高速，客户端端口跳跃）"
        echo " 4. XHTTP + TLS（三角形路由，downloadSettings）"
        echo " 5. XHTTP + Reality（二合一，零证书）"
        echo " 6. SOCKS5 落地（明文，仅中转/落地）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-6]: " c || return
        case "$c" in
            1) install_reality_only || warn "安装未完成或已取消。" ;;
            2) install_vless_tls || warn "安装未完成或已取消。" ;;
            3) install_hysteria2_only || warn "安装未完成或已取消。" ;;
            4) install_xhttp_tls || warn "安装未完成或已取消。" ;;
            5) install_xhttp_reality || warn "安装未完成或已取消。" ;;
            6) install_socks5 || warn "安装未完成或已取消。" ;;
            0) return ;;
            *) warn "无效选项"; sleep 1; continue ;;
        esac
        pause "按任意键返回子菜单..."
    done
}

# ============================================================================
# 详情展示 + 持久化
# ============================================================================
display_and_store_config_info() {
    local mode="${1:-all}" target_port="${2:-}" qr_ready=false want_qr="n"
    read -rp "是否生成二维码？(y/N): " want_qr || want_qr="n"
    if [[ "$want_qr" =~ ^[Yy]$ ]]; then
        if check_and_prepare_qrencode; then qr_ready=true; fi
    fi
    local p ip link
    _show_qr() {
        if $qr_ready && command -v qrencode &>/dev/null; then
            echo "二维码:"; qrencode -t ANSIUTF8 "$1" || true
        fi
        return 0
    }
    if [[ "$mode" == "all" || "$mode" == "hysteria2" ]]; then
        for p in "${!NODE_HY2_PASSWORD[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} Hysteria2 (端口 ${p})${NC}"
            echo -e "SNI: ${GREEN}${NODE_HY2_SNI[$p]:-}${NC} 端口: ${GREEN}${p}${NC}"
            echo -e "密码: ${GREEN}${NODE_HY2_PASSWORD[$p]}${NC}"
            echo -e "混淆密码: ${GREEN}${NODE_HY2_OBFS[$p]:-未启用}${NC}"
            if [ -n "${NODE_HY2_UDPHOP_MODE[$p]:-}" ]; then
                echo -e "udphop(客户端侧): ${GREEN}${NODE_HY2_UDPHOP_MODE[$p]}${NC} (interval: ${NODE_HY2_UDPHOP_INTERVAL[$p]:-}, remotePorts: ${NODE_HY2_UDPHOP_REMOTE[$p]:-})"
                if [ "${NODE_HY2_UDPHOP_MODE[$p]}" == "intervalRemote" ]; then
                    echo -e "${YELLOW}提示: 服务端需把 UDP ${NODE_HY2_UDPHOP_REMOTE[$p]:-} DNAT/REDIRECT 到 ${p}${NC}"
                fi
            fi
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_hy2_link "$p" "$ip") || continue
                echo -e "${CYAN}导入链接:${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "reality" ]]; then
        for p in "${!NODE_REALITY_UUID[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} Reality (端口 ${p})${NC}"
            echo -e "UUID: ${GREEN}${NODE_REALITY_UUID[$p]}${NC}"
            echo -e "SNI: ${GREEN}${NODE_REALITY_SNI[$p]:-}${NC} FP: ${GREEN}${NODE_REALITY_FP[$p]:-chrome}${NC}"
            echo -e "PublicKey: ${GREEN}${NODE_REALITY_PUBLIC_KEY[$p]:-}${NC}"
            echo -e "ShortID: ${GREEN}${NODE_REALITY_SHORT_ID[$p]:-}${NC}"
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_vless_link "$p" "$ip") || continue
                echo -e "${CYAN}导入链接:${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "vless_tls" ]]; then
        for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            local tp="${NODE_VLESS_TLS_TYPE[$p]:-ws}" cdn="${NODE_VLESS_TLS_CDN[$p]:-}" sni="${NODE_VLESS_TLS_SNI[$p]:-}"
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} VLESS+TLS (端口 ${p}, ${tp})${NC}"
            echo -e "UUID: ${GREEN}${NODE_VLESS_TLS_UUID[$p]}${NC}"
            echo -e "SNI: ${GREEN}${sni}${NC} Type: ${GREEN}${tp}${NC}"
            [ -n "${NODE_VLESS_TLS_PATH[$p]:-}" ] && echo -e "Path: ${GREEN}${NODE_VLESS_TLS_PATH[$p]}${NC}"
            [ -n "${NODE_VLESS_TLS_SVC[$p]:-}" ] && echo -e "ServiceName: ${GREEN}${NODE_VLESS_TLS_SVC[$p]}${NC}"
            if [ -n "$cdn" ]; then
                link=$(gen_vless_tls_cdn_link "$p" "$cdn") || link=""
                if [ -n "$link" ]; then echo -e "${CYAN}CDN 链接(推荐):${NC} ${GREEN}${link}${NC}"; _show_qr "$link"; fi
            fi
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_vless_tls_link "$p" "$ip" "$p" "$sni" "direct" "VLESS-TLS-${p}-Direct") || continue
                echo -e "${CYAN}直连链接(自签, allowInsecure=1):${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "xhttp_tls" ]]; then
        for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} XHTTP+TLS (端口 ${p})${NC}"
            echo -e "UUID: ${GREEN}${NODE_XHTTP_TLS_UUID[$p]}${NC} SNI: ${GREEN}${NODE_XHTTP_TLS_SNI[$p]:-}${NC} Path: ${GREEN}${NODE_XHTTP_TLS_PATH[$p]:-}${NC}"
            if [ -n "${NODE_XHTTP_TLS_DOWN_ADDR[$p]:-}" ]; then
                echo -e "${YELLOW}三角形路由: 下行出口 ${GREEN}${NODE_XHTTP_TLS_DOWN_ADDR[$p]}:${NODE_XHTTP_TLS_DOWN_PORT[$p]:-443}${NC} (SNI: ${NODE_XHTTP_TLS_DOWN_SNI[$p]:-})"
            fi
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_xhttp_link "$p" "$ip") || continue
                echo -e "${CYAN}导入链接:${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "xhttp_reality" ]]; then
        for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} XHTTP+Reality (端口 ${p})${NC}"
            echo -e "UUID: ${GREEN}${NODE_XHTTP_REALITY_UUID[$p]}${NC}"
            echo -e "SNI: ${GREEN}${NODE_XHTTP_REALITY_SNI[$p]:-}${NC} PubKey: ${GREEN}${NODE_XHTTP_REALITY_PUBKEY[$p]:-}${NC} SID: ${GREEN}${NODE_XHTTP_REALITY_SHORT_ID[$p]:-}${NC}"
            if [ -n "${NODE_XHTTP_REALITY_DOWN_ADDR[$p]:-}" ]; then
                echo -e "${YELLOW}三角形路由: 下行出口 ${GREEN}${NODE_XHTTP_REALITY_DOWN_ADDR[$p]}:${NODE_XHTTP_REALITY_DOWN_PORT[$p]:-443}${NC} (SNI: ${NODE_XHTTP_REALITY_DOWN_SNI[$p]:-})"
            fi
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_xhttp_reality_link "$p" "$ip") || continue
                echo -e "${CYAN}导入链接:${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "socks5" ]]; then
        for p in "${!NODE_SOCKS5_USER[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} SOCKS5 落地 (端口 ${p})${NC}"
            echo -e "用户名: ${GREEN}${NODE_SOCKS5_USER[$p]}${NC} 密码: ${GREEN}${NODE_SOCKS5_PASS[$p]:-}${NC}"
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_socks5_link "$p" "$ip") || continue
                echo -e "${CYAN}链接:${NC} ${GREEN}${link}${NC}"
            done < <(link_ip_list)
            echo -e "${YELLOW}SOCKS5 明文协议，仅适合服务器间中转/落地，不建议公网直连${NC}"
        done
    fi
    unset -f _show_qr 2>/dev/null || true
    save_persistent_info || true
}

# ============================================================================
# 节点删除
# ============================================================================
delete_node() {
    echo "================================================"; echo "当前所有节点（同端口可能多协议，按序号选择）："
    local any=false p sel_idx=0
    local -a sel_port=() sel_proto=()
    for p in "${!NODE_HY2_PASSWORD[@]}"; do sel_port+=("$p"); sel_proto+=(hy2); any=true; done
    for p in "${!NODE_REALITY_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(reality); any=true; done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(vless-tls); any=true; done
    for p in "${!NODE_SOCKS5_USER[@]}"; do sel_port+=("$p"); sel_proto+=(socks5); any=true; done
    for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(xhttp-tls); any=true; done
    for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(xhttp-reality); any=true; done
    $any || { warn "当前没有任何节点。"; return; }
    local i=1
    for p in "${sel_port[@]}"; do
        sel_idx=$((i-1))
        case "${sel_proto[$sel_idx]}" in
            vless-tls) echo " [$i] vless-tls 端口 $p (${NODE_VLESS_TLS_TYPE[$p]:-})" ;;
            *) echo " [$i] ${sel_proto[$sel_idx]} 端口 $p" ;;
        esac
        i=$((i+1))
    done
    echo "================================================"
    local dp; read -rp "请输入要删除的序号（直接回车取消）: " dp || return
    [ -z "$dp" ] && { info "已取消。"; return; }
    if ! [[ "$dp" =~ ^[0-9]+$ ]] || (( 10#$dp < 1 || 10#$dp > i - 1 )); then error "无效序号。"; pause; return; fi
    dp=$((10#$dp - 1))
    [ -n "${sel_port[$dp]:-}" ] || { error "未找到对应节点。"; return; }
    local _port _proto _ptag
    _port="${sel_port[$dp]}"; _proto="${sel_proto[$dp]}"
    case "$_proto" in
        hy2) _ptag="hy2-in-${_port}" ;;
        reality) _ptag="vless-in-${_port}" ;;
        vless-tls) _ptag="vless-tls-in-${_port}" ;;
        socks5) _ptag="socks-in-${_port}" ;;
        xhttp-tls) _ptag="xhttp-tls-in-${_port}" ;;
        xhttp-reality) _ptag="xhttp-reality-in-${_port}" ;;
    esac
    # 先修改配置文件并通过内核校验，成功后才更新内存状态
    if [ -f "$XRAY_CONFIG_FILE" ]; then
        [ -n "$XRAY_CMD" ] || find_and_set_xray_cmd
        local tmp; tmp=$(mktemp "${XRAY_CONFIG_FILE}.tmp.XXXXXX") || { error "创建临时文件失败。"; return; }
        if jq --arg tg "$_ptag" '.inbounds |= map(select(.tag != $tg))' "$XRAY_CONFIG_FILE" > "$tmp" 2>/dev/null; then
            if [ -n "$XRAY_CMD" ]; then
                _cfg_commit_checked "$tmp" || { warn "新配置未通过内核校验，放弃删除。"; return; }
            else
                mv -f "$tmp" "$XRAY_CONFIG_FILE"; chmod 600 "$XRAY_CONFIG_FILE"
            fi
        else
            rm -f "$tmp" 2>/dev/null || true
            error "从配置文件移除该节点失败（配置可能损坏）。"; return
        fi
    fi
    # 同步内存
    case "$_proto" in
        hy2) unset "NODE_HY2_PASSWORD[${_port}]" "NODE_HY2_OBFS[${_port}]" "NODE_HY2_SNI[${_port}]" \
            "NODE_HY2_UDPHOP_MODE[${_port}]" "NODE_HY2_UDPHOP_INTERVAL[${_port}]" "NODE_HY2_UDPHOP_REMOTE[${_port}]" "NODE_HY2_RELAY[${_port}]" ;;
        reality) unset "NODE_REALITY_UUID[${_port}]" "NODE_REALITY_PUBLIC_KEY[${_port}]" "NODE_REALITY_SNI[${_port}]" \
            "NODE_REALITY_SHORT_ID[${_port}]" "NODE_REALITY_FP[${_port}]" "NODE_REALITY_PRIVKEY[${_port}]" "NODE_REALITY_RELAY[${_port}]" ;;
        vless-tls) unset "NODE_VLESS_TLS_UUID[${_port}]" "NODE_VLESS_TLS_TYPE[${_port}]" "NODE_VLESS_TLS_SNI[${_port}]" \
            "NODE_VLESS_TLS_PATH[${_port}]" "NODE_VLESS_TLS_SVC[${_port}]" "NODE_VLESS_TLS_CDN[${_port}]" "NODE_VLESS_TLS_RELAY[${_port}]" ;;
        socks5) unset "NODE_SOCKS5_USER[${_port}]" "NODE_SOCKS5_PASS[${_port}]" "NODE_SOCKS5_RELAY[${_port}]" ;;
        xhttp-tls) unset "NODE_XHTTP_TLS_UUID[${_port}]" "NODE_XHTTP_TLS_PATH[${_port}]" "NODE_XHTTP_TLS_SNI[${_port}]" \
            "NODE_XHTTP_TLS_DOWN_ADDR[${_port}]" "NODE_XHTTP_TLS_DOWN_PORT[${_port}]" "NODE_XHTTP_TLS_DOWN_SNI[${_port}]" "NODE_XHTTP_TLS_RELAY[${_port}]" ;;
        xhttp-reality) unset "NODE_XHTTP_REALITY_UUID[${_port}]" "NODE_XHTTP_REALITY_PATH[${_port}]" "NODE_XHTTP_REALITY_SNI[${_port}]" \
            "NODE_XHTTP_REALITY_PUBKEY[${_port}]" "NODE_XHTTP_REALITY_SHORT_ID[${_port}]" "NODE_XHTTP_REALITY_FP[${_port}]" "NODE_XHTTP_REALITY_PRIVKEY[${_port}]" \
            "NODE_XHTTP_REALITY_DOWN_ADDR[${_port}]" "NODE_XHTTP_REALITY_DOWN_PORT[${_port}]" "NODE_XHTTP_REALITY_DOWN_SNI[${_port}]" \
            "NODE_XHTTP_REALITY_DOWN_PUBKEY[${_port}]" "NODE_XHTTP_REALITY_DOWN_SHORT_ID[${_port}]" "NODE_XHTTP_REALITY_RELAY[${_port}]" ;;
    esac
    # 清理指向该入站的域名分流规则，避免悬空引用
    local -a _kept_routes=()
    local _r
    for _r in "${DOMAIN_ROUTES[@]}"; do
        if [[ "$_r" == "${_ptag}|"* ]]; then continue; fi
        _kept_routes+=("$_r")
    done
    DOMAIN_ROUTES=("${_kept_routes[@]}")
    # 清理证书
    case "$_proto" in
        hy2) rm -rf "${HY2_CERT_ROOT}/${_port:?}" 2>/dev/null || true ;;
        vless-tls) rm -rf "${VLESS_TLS_CERT_ROOT}/${_port:?}" 2>/dev/null || true ;;
        xhttp-tls) rm -rf "${VLESS_TLS_CERT_ROOT}/xhttp-${_port:?}" 2>/dev/null || true ;;
    esac
    info "已移除 ${_proto} 端口 ${_port} 节点"
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    save_relays_to_file >/dev/null 2>&1 || true
    if [ -f "$XRAY_CONFIG_FILE" ] && [ -n "$XRAY_CMD" ]; then
        if rebuild_route_and_outbounds; then
            success "节点已删除，路由与服务已同步。"
        else
            warn "节点已删除，但路由重建/重启失败，请用「实时日志」排查。"
        fi
    fi
}

# ============================================================================
# XHTTP 下行出口管理（三角形路由）——真正重建入站 downloadSettings 并校验落盘
# ============================================================================
manage_xhttp_downlink() {
    local target_port="" proto=""
    local -a ports=() types=()
    local p
    for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do ports+=("$p"); types+=(xhttp-tls); done
    for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do ports+=("$p"); types+=(xhttp-reality); done
    if [ ${#ports[@]} -eq 0 ]; then warn "当前没有 XHTTP 节点。请先安装 XHTTP 节点。"; return 0; fi
    echo ""
    echo "选择要修改下行出口的 XHTTP 节点:"
    local i=1
    for p in "${ports[@]}"; do
        echo " [$i] ${types[$((i-1))]} 端口 $p"
        i=$((i+1))
    done
    local sel; read -rp "序号（回车取消）: " sel || return 0
    [ -z "$sel" ] && { info "已取消。"; return 0; }
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( 10#$sel < 1 || 10#$sel > ${#ports[@]} )); then error "无效序号。"; return 0; fi
    target_port="${ports[$((10#$sel - 1))]}"
    proto="${types[$((10#$sel - 1))]}"
    local down_addr="" down_port="" down_sni="" down_pub="" down_sid=""
    echo ""
    info "当前下行出口: ${proto} 端口 ${target_port}"
    if [[ "$proto" == "xhttp-tls" ]]; then
        echo " 地址: ${NODE_XHTTP_TLS_DOWN_ADDR[$target_port]:-未配置} 端口: ${NODE_XHTTP_TLS_DOWN_PORT[$target_port]:-} SNI: ${NODE_XHTTP_TLS_DOWN_SNI[$target_port]:-}"
    else
        echo " 地址: ${NODE_XHTTP_REALITY_DOWN_ADDR[$target_port]:-未配置} 端口: ${NODE_XHTTP_REALITY_DOWN_PORT[$target_port]:-} SNI: ${NODE_XHTTP_REALITY_DOWN_SNI[$target_port]:-}"
    fi
    echo "提示: 直接按回车表示清除下行出口（改为单路径模式）。"
    echo "------------------------------------------------"
    local in_addr=""
    read -rp "下行出口地址（IP/域名，留空清除）: " in_addr || return 0
    if [ -n "$in_addr" ]; then
        is_valid_domain "$in_addr" || is_public_ipv4 "$in_addr" || is_public_ipv6 "$in_addr" || { error "地址无效"; return 1; }
        down_addr="$in_addr"
        local in_port=""
        read -rp "下行出口端口 [默认 443]: " in_port || in_port=""
        down_port="${in_port:-443}"
        is_valid_port "$down_port" || { error "端口无效"; return 1; }
        local in_sni=""
        read -rp "下行出口 SNI [默认同上行]: " in_sni || in_sni=""
        down_sni="${in_sni:-}"
        if [ -n "$down_sni" ] && ! is_valid_domain "$down_sni"; then error "下行出口 SNI 域名无效。"; return 1; fi
        if [[ "$proto" == "xhttp-reality" ]]; then
            local in_pub in_sid
            read -rp "下行出口公钥 [默认同上行]: " in_pub || in_pub=""
            down_pub="${in_pub:-${NODE_XHTTP_REALITY_PUBKEY[$target_port]:-}}"
            read -rp "下行出口 ShortID [默认同上行]: " in_sid || in_sid=""
            down_sid="${in_sid:-${NODE_XHTTP_REALITY_SHORT_ID[$target_port]:-}}"
            if [ -n "$down_sid" ] && ! [[ "$down_sid" =~ ^([0-9a-fA-F]{2}){1,8}$ ]]; then
                error "下行出口 ShortID 格式无效（需为偶数位 hex，最长 16 位）。"; return 1
            fi
        fi
    fi
    # 先用新参数重建配置并校验，成功后才更新内存（原版只改内存+重启，配置根本不更新）
    cfg_load_inbounds || return 1
    if [[ "$proto" == "xhttp-tls" ]]; then
        add_xhttp_tls_inbound "$target_port" "${NODE_XHTTP_TLS_UUID[$target_port]}" \
            "${NODE_XHTTP_TLS_PATH[$target_port]:-/xhttp}" "${NODE_XHTTP_TLS_SNI[$target_port]:-}" \
            "$down_addr" "$down_port" "$down_sni" || return 1
    else
        local priv="${NODE_XHTTP_REALITY_PRIVKEY[$target_port]:-}"
        [ -n "$priv" ] || priv=$(_reality_priv_from_cfg "xhttp-reality-in-${target_port}")
        [ -n "$priv" ] || { error "找不到该节点的 Reality 私钥，无法重建配置。"; return 1; }
        add_xhttp_reality_inbound "$target_port" "${NODE_XHTTP_REALITY_UUID[$target_port]}" \
            "${NODE_XHTTP_REALITY_PATH[$target_port]:-/xhttp}" "${NODE_XHTTP_REALITY_SNI[$target_port]:-}" \
            "$priv" "${NODE_XHTTP_REALITY_SHORT_ID[$target_port]:-}" \
            "$down_addr" "$down_port" "$down_sni" "$down_pub" "$down_sid" || return 1
    fi
    if ! cfg_commit; then
        cfg_load_inbounds >/dev/null 2>&1 || true
        error "配置重建失败，内存状态未改动。"
        return 1
    fi
    if [[ "$proto" == "xhttp-tls" ]]; then
        if [ -n "$down_addr" ]; then
            NODE_XHTTP_TLS_DOWN_ADDR["$target_port"]="$down_addr"
            NODE_XHTTP_TLS_DOWN_PORT["$target_port"]="$down_port"
            NODE_XHTTP_TLS_DOWN_SNI["$target_port"]="$down_sni"
        else
            unset "NODE_XHTTP_TLS_DOWN_ADDR[$target_port]" "NODE_XHTTP_TLS_DOWN_PORT[$target_port]" "NODE_XHTTP_TLS_DOWN_SNI[$target_port]"
        fi
    else
        if [ -n "$down_addr" ]; then
            NODE_XHTTP_REALITY_DOWN_ADDR["$target_port"]="$down_addr"
            NODE_XHTTP_REALITY_DOWN_PORT["$target_port"]="$down_port"
            NODE_XHTTP_REALITY_DOWN_SNI["$target_port"]="$down_sni"
            NODE_XHTTP_REALITY_DOWN_PUBKEY["$target_port"]="$down_pub"
            NODE_XHTTP_REALITY_DOWN_SHORT_ID["$target_port"]="$down_sid"
        else
            unset "NODE_XHTTP_REALITY_DOWN_ADDR[$target_port]" "NODE_XHTTP_REALITY_DOWN_PORT[$target_port]" "NODE_XHTTP_REALITY_DOWN_SNI[$target_port]" \
                "NODE_XHTTP_REALITY_DOWN_PUBKEY[$target_port]" "NODE_XHTTP_REALITY_DOWN_SHORT_ID[$target_port]"
        fi
    fi
    save_persistent_info || warn "持久化保存失败"
    if [ -n "$down_addr" ]; then
        info "下行出口已更新: ${down_addr}:${down_port} (SNI: ${down_sni:-同上行})"
    else
        info "已清除下行出口配置（单路径模式）。"
    fi
    local yn; read -rp "立即重启服务生效? (Y/n): " yn || yn="y"
    if [[ ! "$yn" =~ ^[Nn]$ ]]; then
        svc_restart || true; sleep 1
        svc_is_active && success "服务已重启，新配置生效。" || warn "重启失败，请查看日志。"
    else
        info "请稍后手动重启服务使新配置生效。"
    fi
}

# ============================================================================
# 修改节点端口（先重建配置并校验，成功后才迁移内存/证书；Reality 私钥复用）
# ============================================================================
modify_node_config() {
    local -a sel_port=() sel_proto=()
    local p
    for p in "${!NODE_HY2_PASSWORD[@]}"; do sel_port+=("$p"); sel_proto+=(hy2); done
    for p in "${!NODE_REALITY_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(reality); done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(vless-tls); done
    for p in "${!NODE_SOCKS5_USER[@]}"; do sel_port+=("$p"); sel_proto+=(socks5); done
    for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(xhttp-tls); done
    for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(xhttp-reality); done
    if [ ${#sel_port[@]} -eq 0 ]; then warn "没有可修改的节点"; return 0; fi
    local i=1
    echo "================================================"
    echo " 当前节点:"
    for p in "${sel_port[@]}"; do
        case "${sel_proto[$((i-1))]}" in
            hy2) echo " [$i] hy2 端口: ${p} | SNI: ${NODE_HY2_SNI[$p]:-无}" ;;
            reality) echo " [$i] reality 端口: ${p} | SNI: ${NODE_REALITY_SNI[$p]:-无}" ;;
            vless-tls) echo " [$i] vless-tls 端口: ${p} (${NODE_VLESS_TLS_TYPE[$p]:-ws}) | SNI: ${NODE_VLESS_TLS_SNI[$p]:-无}" ;;
            socks5) echo " [$i] socks5 端口: ${p}" ;;
            xhttp-tls) echo " [$i] xhttp-tls 端口: ${p} | SNI: ${NODE_XHTTP_TLS_SNI[$p]:-无}" ;;
            xhttp-reality) echo " [$i] xhttp-reality 端口: ${p} | SNI: ${NODE_XHTTP_REALITY_SNI[$p]:-无}" ;;
        esac
        i=$((i+1))
    done
    echo "================================================"
    local choice
    read -rp "请选择要修改的节点序号（直接回车取消）: " choice || return 0
    [ -z "$choice" ] && { info "已取消。"; return 0; }
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( 10#$choice < 1 || 10#$choice > ${#sel_port[@]} )); then error "无效序号。"; return 0; fi
    local idx=$((10#$choice - 1))
    local old_port="${sel_port[$idx]}"
    local target_proto="${sel_proto[$idx]}"
    info "正在修改: ${target_proto} (当前端口: ${old_port})"
    echo "------------------------------------------------"
    local proto_layer="tcp" tag_prefix="" old_tag=""
    case "$target_proto" in
        hy2) proto_layer="udp"; tag_prefix="hy2-in" ;;
        reality) tag_prefix="vless-in" ;;
        vless-tls) tag_prefix="vless-tls-in" ;;
        socks5) proto_layer="both"; tag_prefix="socks-in" ;;
        xhttp-tls) tag_prefix="xhttp-tls-in" ;;
        xhttp-reality) tag_prefix="xhttp-reality-in" ;;
    esac
    old_tag="${tag_prefix}-${old_port}"
    local new_port=""
    prompt_port "请输入新的监听端口（回车保持不变: ${old_port}）" "$old_port" new_port "$proto_layer" "$tag_prefix" || return 0
    if [ "$new_port" == "$old_port" ]; then info "端口未变，无需修改。"; return 0; fi

    # Reality 私钥：内存优先，缺失时从现有配置兜底（原版传空串导致校验必败）
    local priv=""
    if [ "$target_proto" == "reality" ]; then
        priv="${NODE_REALITY_PRIVKEY[$old_port]:-}"
        [ -n "$priv" ] || priv=$(_reality_priv_from_cfg "$old_tag")
        [ -n "$priv" ] || { error "找不到 Reality 私钥（内存与配置均缺失），无法迁移。"; return 1; }
    elif [ "$target_proto" == "xhttp-reality" ]; then
        priv="${NODE_XHTTP_REALITY_PRIVKEY[$old_port]:-}"
        [ -n "$priv" ] || priv=$(_reality_priv_from_cfg "$old_tag")
        [ -n "$priv" ] || { error "找不到 Reality 私钥（内存与配置均缺失），无法迁移。"; return 1; }
    fi

    # 证书目录先迁移（内核校验会读取证书文件）；失败时回滚
    local cert_old="" cert_new=""
    case "$target_proto" in
        hy2) cert_old="${HY2_CERT_ROOT}/${old_port}"; cert_new="${HY2_CERT_ROOT}/${new_port}" ;;
        vless-tls) cert_old="${VLESS_TLS_CERT_ROOT}/${old_port}"; cert_new="${VLESS_TLS_CERT_ROOT}/${new_port}" ;;
        xhttp-tls) cert_old="${VLESS_TLS_CERT_ROOT}/xhttp-${old_port}"; cert_new="${VLESS_TLS_CERT_ROOT}/xhttp-${new_port}" ;;
    esac
    local cert_moved=false cert_bak=""
    if [ -n "$cert_old" ] && [ -d "$cert_old" ]; then
        if [ -e "$cert_new" ]; then
            cert_bak="${cert_new}.bak.$$"
            mv -f "$cert_new" "$cert_bak" || { error "备份目标证书目录失败。"; return 1; }
        fi
        if ! mv -f "$cert_old" "$cert_new"; then
            [ -n "$cert_bak" ] && mv -f "$cert_bak" "$cert_new" 2>/dev/null || true
            error "迁移证书目录失败。"; return 1
        fi
        cert_moved=true
    fi
    _rollback_cert() {
        if [ "$cert_moved" == "true" ]; then
            mv -f "$cert_new" "$cert_old" 2>/dev/null || true
            [ -n "$cert_bak" ] && mv -f "$cert_bak" "$cert_new" 2>/dev/null || true
        fi
    }

    # 重建配置：移除旧 tag 入站 + 添加新端口入站
    if ! cfg_load_inbounds || ! cfg_remove_tag "$old_tag"; then
        _rollback_cert; unset -f _rollback_cert 2>/dev/null || true; return 1
    fi
    local add_ok=true
    case "$target_proto" in
        hy2) add_hy2_inbound "$new_port" "${NODE_HY2_PASSWORD[$old_port]}" "${NODE_HY2_SNI[$old_port]}" \
                "${NODE_HY2_OBFS[$old_port]:-}" "${NODE_HY2_UDPHOP_MODE[$old_port]:-}" \
                "${NODE_HY2_UDPHOP_INTERVAL[$old_port]:-}" "${NODE_HY2_UDPHOP_REMOTE[$old_port]:-}" || add_ok=false ;;
        reality) add_reality_inbound "$new_port" "${NODE_REALITY_UUID[$old_port]}" "$priv" \
                "${NODE_REALITY_SNI[$old_port]}" "${NODE_REALITY_SHORT_ID[$old_port]}" || add_ok=false ;;
        vless-tls) add_vless_tls_inbound "$new_port" "${NODE_VLESS_TLS_UUID[$old_port]}" "${NODE_VLESS_TLS_TYPE[$old_port]:-ws}" \
                "${NODE_VLESS_TLS_SNI[$old_port]}" "${NODE_VLESS_TLS_PATH[$old_port]:-}" "${NODE_VLESS_TLS_SVC[$old_port]:-}" || add_ok=false ;;
        socks5) add_socks5_inbound "$new_port" "${NODE_SOCKS5_USER[$old_port]}" "${NODE_SOCKS5_PASS[$old_port]:-}" || add_ok=false ;;
        xhttp-tls) add_xhttp_tls_inbound "$new_port" "${NODE_XHTTP_TLS_UUID[$old_port]}" "${NODE_XHTTP_TLS_PATH[$old_port]:-}" \
                "${NODE_XHTTP_TLS_SNI[$old_port]:-}" "${NODE_XHTTP_TLS_DOWN_ADDR[$old_port]:-}" \
                "${NODE_XHTTP_TLS_DOWN_PORT[$old_port]:-}" "${NODE_XHTTP_TLS_DOWN_SNI[$old_port]:-}" || add_ok=false ;;
        xhttp-reality) add_xhttp_reality_inbound "$new_port" "${NODE_XHTTP_REALITY_UUID[$old_port]}" "${NODE_XHTTP_REALITY_PATH[$old_port]:-}" \
                "${NODE_XHTTP_REALITY_SNI[$old_port]:-}" "$priv" "${NODE_XHTTP_REALITY_SHORT_ID[$old_port]:-}" \
                "${NODE_XHTTP_REALITY_DOWN_ADDR[$old_port]:-}" "${NODE_XHTTP_REALITY_DOWN_PORT[$old_port]:-}" \
                "${NODE_XHTTP_REALITY_DOWN_SNI[$old_port]:-}" "${NODE_XHTTP_REALITY_DOWN_PUBKEY[$old_port]:-}" \
                "${NODE_XHTTP_REALITY_DOWN_SHORT_ID[$old_port]:-}" || add_ok=false ;;
    esac

    # 先迁移路由/中转引用到临时视图再提交 cfg_commit，确保新 config.json 中的路由规则指向 new_port（失败则完整回滚）
    local -a _orig_routes=("${DOMAIN_ROUTES[@]}") _mig_routes=()
    local _r
    for _r in "${DOMAIN_ROUTES[@]}"; do
        if [[ "$_r" == "${old_tag}|"* ]]; then
            _mig_routes+=("${tag_prefix}-${new_port}|${_r#*|}")
        else
            _mig_routes+=("$_r")
        fi
    done
    local _old_relay="" _old_new_id_present=false
    case "$target_proto" in
        hy2)
            _old_relay="${NODE_HY2_RELAY[$old_port]:-}"
            [ -n "${NODE_HY2_PASSWORD[$new_port]+x}" ] && _old_new_id_present=true
            NODE_HY2_PASSWORD["$new_port"]="${NODE_HY2_PASSWORD[$old_port]}"
            if [ -n "$_old_relay" ]; then NODE_HY2_RELAY["$new_port"]="$_old_relay"; fi
            unset "NODE_HY2_RELAY[$old_port]" ;;
        reality)
            _old_relay="${NODE_REALITY_RELAY[$old_port]:-}"
            [ -n "${NODE_REALITY_UUID[$new_port]+x}" ] && _old_new_id_present=true
            NODE_REALITY_UUID["$new_port"]="${NODE_REALITY_UUID[$old_port]}"
            if [ -n "$_old_relay" ]; then NODE_REALITY_RELAY["$new_port"]="$_old_relay"; fi
            unset "NODE_REALITY_RELAY[$old_port]" ;;
        vless-tls)
            _old_relay="${NODE_VLESS_TLS_RELAY[$old_port]:-}"
            [ -n "${NODE_VLESS_TLS_UUID[$new_port]+x}" ] && _old_new_id_present=true
            NODE_VLESS_TLS_UUID["$new_port"]="${NODE_VLESS_TLS_UUID[$old_port]}"
            if [ -n "$_old_relay" ]; then NODE_VLESS_TLS_RELAY["$new_port"]="$_old_relay"; fi
            unset "NODE_VLESS_TLS_RELAY[$old_port]" ;;
        socks5)
            _old_relay="${NODE_SOCKS5_RELAY[$old_port]:-}"
            [ -n "${NODE_SOCKS5_USER[$new_port]+x}" ] && _old_new_id_present=true
            NODE_SOCKS5_USER["$new_port"]="${NODE_SOCKS5_USER[$old_port]}"
            if [ -n "$_old_relay" ]; then NODE_SOCKS5_RELAY["$new_port"]="$_old_relay"; fi
            unset "NODE_SOCKS5_RELAY[$old_port]" ;;
        xhttp-tls)
            _old_relay="${NODE_XHTTP_TLS_RELAY[$old_port]:-}"
            [ -n "${NODE_XHTTP_TLS_UUID[$new_port]+x}" ] && _old_new_id_present=true
            NODE_XHTTP_TLS_UUID["$new_port"]="${NODE_XHTTP_TLS_UUID[$old_port]}"
            if [ -n "$_old_relay" ]; then NODE_XHTTP_TLS_RELAY["$new_port"]="$_old_relay"; fi
            unset "NODE_XHTTP_TLS_RELAY[$old_port]" ;;
        xhttp-reality)
            _old_relay="${NODE_XHTTP_REALITY_RELAY[$old_port]:-}"
            [ -n "${NODE_XHTTP_REALITY_UUID[$new_port]+x}" ] && _old_new_id_present=true
            NODE_XHTTP_REALITY_UUID["$new_port"]="${NODE_XHTTP_REALITY_UUID[$old_port]}"
            if [ -n "$_old_relay" ]; then NODE_XHTTP_REALITY_RELAY["$new_port"]="$_old_relay"; fi
            unset "NODE_XHTTP_REALITY_RELAY[$old_port]" ;;
    esac
    DOMAIN_ROUTES=("${_mig_routes[@]}")

    if [ "$add_ok" != "true" ] || ! cfg_commit; then
        _rollback_cert; unset -f _rollback_cert 2>/dev/null || true
        DOMAIN_ROUTES=("${_orig_routes[@]}")
        case "$target_proto" in
            hy2)
                [ -n "$_old_relay" ] && NODE_HY2_RELAY["$old_port"]="$_old_relay"
                unset "NODE_HY2_RELAY[$new_port]"
                [ "$_old_new_id_present" == "false" ] && unset "NODE_HY2_PASSWORD[$new_port]" ;;
            reality)
                [ -n "$_old_relay" ] && NODE_REALITY_RELAY["$old_port"]="$_old_relay"
                unset "NODE_REALITY_RELAY[$new_port]"
                [ "$_old_new_id_present" == "false" ] && unset "NODE_REALITY_UUID[$new_port]" ;;
            vless-tls)
                [ -n "$_old_relay" ] && NODE_VLESS_TLS_RELAY["$old_port"]="$_old_relay"
                unset "NODE_VLESS_TLS_RELAY[$new_port]"
                [ "$_old_new_id_present" == "false" ] && unset "NODE_VLESS_TLS_UUID[$new_port]" ;;
            socks5)
                [ -n "$_old_relay" ] && NODE_SOCKS5_RELAY["$old_port"]="$_old_relay"
                unset "NODE_SOCKS5_RELAY[$new_port]"
                [ "$_old_new_id_present" == "false" ] && unset "NODE_SOCKS5_USER[$new_port]" ;;
            xhttp-tls)
                [ -n "$_old_relay" ] && NODE_XHTTP_TLS_RELAY["$old_port"]="$_old_relay"
                unset "NODE_XHTTP_TLS_RELAY[$new_port]"
                [ "$_old_new_id_present" == "false" ] && unset "NODE_XHTTP_TLS_UUID[$new_port]" ;;
            xhttp-reality)
                [ -n "$_old_relay" ] && NODE_XHTTP_REALITY_RELAY["$old_port"]="$_old_relay"
                unset "NODE_XHTTP_REALITY_RELAY[$new_port]"
                [ "$_old_new_id_present" == "false" ] && unset "NODE_XHTTP_REALITY_UUID[$new_port]" ;;
        esac
        cfg_load_inbounds >/dev/null 2>&1 || true
        error "配置重建/校验失败，已回滚，内存状态未改动。"
        return 1
    fi
    unset -f _rollback_cert 2>/dev/null || true
    [ -n "$cert_bak" ] && rm -rf "${cert_bak:?}" 2>/dev/null || true

    # 配置落盘成功后才迁移剩余内存状态
    case "$target_proto" in
        hy2)
            NODE_HY2_PASSWORD["$new_port"]="${NODE_HY2_PASSWORD[$old_port]}"
            NODE_HY2_OBFS["$new_port"]="${NODE_HY2_OBFS[$old_port]:-}"
            NODE_HY2_SNI["$new_port"]="${NODE_HY2_SNI[$old_port]:-}"
            NODE_HY2_UDPHOP_MODE["$new_port"]="${NODE_HY2_UDPHOP_MODE[$old_port]:-}"
            NODE_HY2_UDPHOP_INTERVAL["$new_port"]="${NODE_HY2_UDPHOP_INTERVAL[$old_port]:-}"
            NODE_HY2_UDPHOP_REMOTE["$new_port"]="${NODE_HY2_UDPHOP_REMOTE[$old_port]:-}"
            if [ -n "${NODE_HY2_RELAY[$old_port]:-}" ]; then NODE_HY2_RELAY["$new_port"]="${NODE_HY2_RELAY[$old_port]}"; fi
            unset "NODE_HY2_PASSWORD[$old_port]" "NODE_HY2_OBFS[$old_port]" "NODE_HY2_SNI[$old_port]" \
                "NODE_HY2_UDPHOP_MODE[$old_port]" "NODE_HY2_UDPHOP_INTERVAL[$old_port]" "NODE_HY2_UDPHOP_REMOTE[$old_port]" "NODE_HY2_RELAY[$old_port]" ;;
        reality)
            NODE_REALITY_UUID["$new_port"]="${NODE_REALITY_UUID[$old_port]}"
            NODE_REALITY_PUBLIC_KEY["$new_port"]="${NODE_REALITY_PUBLIC_KEY[$old_port]:-}"
            NODE_REALITY_SNI["$new_port"]="${NODE_REALITY_SNI[$old_port]:-}"
            NODE_REALITY_SHORT_ID["$new_port"]="${NODE_REALITY_SHORT_ID[$old_port]:-}"
            NODE_REALITY_FP["$new_port"]="${NODE_REALITY_FP[$old_port]:-chrome}"
            NODE_REALITY_PRIVKEY["$new_port"]="$priv"
            if [ -n "${NODE_REALITY_RELAY[$old_port]:-}" ]; then NODE_REALITY_RELAY["$new_port"]="${NODE_REALITY_RELAY[$old_port]}"; fi
            unset "NODE_REALITY_UUID[$old_port]" "NODE_REALITY_PUBLIC_KEY[$old_port]" "NODE_REALITY_SNI[$old_port]" \
                "NODE_REALITY_SHORT_ID[$old_port]" "NODE_REALITY_FP[$old_port]" "NODE_REALITY_PRIVKEY[$old_port]" "NODE_REALITY_RELAY[$old_port]" ;;
        vless-tls)
            NODE_VLESS_TLS_UUID["$new_port"]="${NODE_VLESS_TLS_UUID[$old_port]}"
            NODE_VLESS_TLS_TYPE["$new_port"]="${NODE_VLESS_TLS_TYPE[$old_port]:-ws}"
            NODE_VLESS_TLS_SNI["$new_port"]="${NODE_VLESS_TLS_SNI[$old_port]:-}"
            NODE_VLESS_TLS_PATH["$new_port"]="${NODE_VLESS_TLS_PATH[$old_port]:-}"
            NODE_VLESS_TLS_SVC["$new_port"]="${NODE_VLESS_TLS_SVC[$old_port]:-}"
            NODE_VLESS_TLS_CDN["$new_port"]="${NODE_VLESS_TLS_CDN[$old_port]:-}"
            if [ -n "${NODE_VLESS_TLS_RELAY[$old_port]:-}" ]; then NODE_VLESS_TLS_RELAY["$new_port"]="${NODE_VLESS_TLS_RELAY[$old_port]}"; fi
            unset "NODE_VLESS_TLS_UUID[$old_port]" "NODE_VLESS_TLS_TYPE[$old_port]" "NODE_VLESS_TLS_SNI[$old_port]" \
                "NODE_VLESS_TLS_PATH[$old_port]" "NODE_VLESS_TLS_SVC[$old_port]" "NODE_VLESS_TLS_CDN[$old_port]" "NODE_VLESS_TLS_RELAY[$old_port]" ;;
        socks5)
            NODE_SOCKS5_USER["$new_port"]="${NODE_SOCKS5_USER[$old_port]}"
            NODE_SOCKS5_PASS["$new_port"]="${NODE_SOCKS5_PASS[$old_port]:-}"
            if [ -n "${NODE_SOCKS5_RELAY[$old_port]:-}" ]; then NODE_SOCKS5_RELAY["$new_port"]="${NODE_SOCKS5_RELAY[$old_port]}"; fi
            unset "NODE_SOCKS5_USER[$old_port]" "NODE_SOCKS5_PASS[$old_port]" "NODE_SOCKS5_RELAY[$old_port]" ;;
        xhttp-tls)
            NODE_XHTTP_TLS_UUID["$new_port"]="${NODE_XHTTP_TLS_UUID[$old_port]}"
            NODE_XHTTP_TLS_PATH["$new_port"]="${NODE_XHTTP_TLS_PATH[$old_port]:-}"
            NODE_XHTTP_TLS_SNI["$new_port"]="${NODE_XHTTP_TLS_SNI[$old_port]:-}"
            NODE_XHTTP_TLS_DOWN_ADDR["$new_port"]="${NODE_XHTTP_TLS_DOWN_ADDR[$old_port]:-}"
            NODE_XHTTP_TLS_DOWN_PORT["$new_port"]="${NODE_XHTTP_TLS_DOWN_PORT[$old_port]:-}"
            NODE_XHTTP_TLS_DOWN_SNI["$new_port"]="${NODE_XHTTP_TLS_DOWN_SNI[$old_port]:-}"
            if [ -n "${NODE_XHTTP_TLS_RELAY[$old_port]:-}" ]; then NODE_XHTTP_TLS_RELAY["$new_port"]="${NODE_XHTTP_TLS_RELAY[$old_port]}"; fi
            unset "NODE_XHTTP_TLS_UUID[$old_port]" "NODE_XHTTP_TLS_PATH[$old_port]" "NODE_XHTTP_TLS_SNI[$old_port]" \
                "NODE_XHTTP_TLS_DOWN_ADDR[$old_port]" "NODE_XHTTP_TLS_DOWN_PORT[$old_port]" "NODE_XHTTP_TLS_DOWN_SNI[$old_port]" "NODE_XHTTP_TLS_RELAY[$old_port]" ;;
        xhttp-reality)
            NODE_XHTTP_REALITY_UUID["$new_port"]="${NODE_XHTTP_REALITY_UUID[$old_port]}"
            NODE_XHTTP_REALITY_PATH["$new_port"]="${NODE_XHTTP_REALITY_PATH[$old_port]:-}"
            NODE_XHTTP_REALITY_SNI["$new_port"]="${NODE_XHTTP_REALITY_SNI[$old_port]:-}"
            NODE_XHTTP_REALITY_PUBKEY["$new_port"]="${NODE_XHTTP_REALITY_PUBKEY[$old_port]:-}"
            NODE_XHTTP_REALITY_SHORT_ID["$new_port"]="${NODE_XHTTP_REALITY_SHORT_ID[$old_port]:-}"
            NODE_XHTTP_REALITY_FP["$new_port"]="${NODE_XHTTP_REALITY_FP[$old_port]:-chrome}"
            NODE_XHTTP_REALITY_PRIVKEY["$new_port"]="$priv"
            NODE_XHTTP_REALITY_DOWN_ADDR["$new_port"]="${NODE_XHTTP_REALITY_DOWN_ADDR[$old_port]:-}"
            NODE_XHTTP_REALITY_DOWN_PORT["$new_port"]="${NODE_XHTTP_REALITY_DOWN_PORT[$old_port]:-}"
            NODE_XHTTP_REALITY_DOWN_SNI["$new_port"]="${NODE_XHTTP_REALITY_DOWN_SNI[$old_port]:-}"
            NODE_XHTTP_REALITY_DOWN_PUBKEY["$new_port"]="${NODE_XHTTP_REALITY_DOWN_PUBKEY[$old_port]:-}"
            NODE_XHTTP_REALITY_DOWN_SHORT_ID["$new_port"]="${NODE_XHTTP_REALITY_DOWN_SHORT_ID[$old_port]:-}"
            if [ -n "${NODE_XHTTP_REALITY_RELAY[$old_port]:-}" ]; then NODE_XHTTP_REALITY_RELAY["$new_port"]="${NODE_XHTTP_REALITY_RELAY[$old_port]}"; fi
            unset "NODE_XHTTP_REALITY_UUID[$old_port]" "NODE_XHTTP_REALITY_PATH[$old_port]" "NODE_XHTTP_REALITY_SNI[$old_port]" \
                "NODE_XHTTP_REALITY_PUBKEY[$old_port]" "NODE_XHTTP_REALITY_SHORT_ID[$old_port]" "NODE_XHTTP_REALITY_FP[$old_port]" "NODE_XHTTP_REALITY_PRIVKEY[$old_port]" \
                "NODE_XHTTP_REALITY_DOWN_ADDR[$old_port]" "NODE_XHTTP_REALITY_DOWN_PORT[$old_port]" "NODE_XHTTP_REALITY_DOWN_SNI[$old_port]" \
                "NODE_XHTTP_REALITY_DOWN_PUBKEY[$old_port]" "NODE_XHTTP_REALITY_DOWN_SHORT_ID[$old_port]" "NODE_XHTTP_REALITY_RELAY[$old_port]" ;;
    esac
    # DOMAIN_ROUTES 已在 cfg_commit 前完成迁移
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    save_relays_to_file >/dev/null 2>&1 || true
    create_systemd_service || true
    svc_restart || true; sleep 1
    if svc_is_active; then
        success "节点已从端口 ${old_port} 迁移到 ${new_port}，服务已重启。"
    else
        error "迁移后服务启动失败，请查看日志。"
        return 1
    fi
}

node_manage_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 节点管理（删除 / 修改 / XHTTP下行 / Hy2跳跃）${NC}"
        echo "================================================"
        echo " 1. 删除指定端口节点"
        echo " 2. 修改节点端口"
        echo " 3. XHTTP 下行出口管理（三角形路由）"
        echo " 4. 修改 Hysteria2 udphop 客户端参数"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-4]: " c || return
        case "$c" in
            1) delete_node || warn "删除未完成。"; echo ""; pause ;;
            2) modify_node_config || warn "修改未完成。"; echo ""; pause ;;
            3) manage_xhttp_downlink || true; echo ""; pause ;;
            4) _manage_hy2_udphop || true; echo ""; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

# Hy2 udphop 参数修改（客户端侧参数，只影响展示/客户端配置，无需改服务端配置）
_manage_hy2_udphop() {
    local -a ports=()
    local p
    for p in "${!NODE_HY2_PASSWORD[@]}"; do ports+=("$p"); done
    if [ ${#ports[@]} -eq 0 ]; then warn "没有 Hy2 节点"; return 0; fi
    local i=1
    echo "Hy2 节点:"
    for p in "${ports[@]}"; do
        echo " [$i] 端口 $p (当前 mode: ${NODE_HY2_UDPHOP_MODE[$p]:-未启用})"
        i=$((i+1))
    done
    local sel; read -rp "选择节点序号: " sel || return 0
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( 10#$sel < 1 || 10#$sel > ${#ports[@]} )); then error "无效序号"; return 0; fi
    local target="${ports[$((10#$sel - 1))]}"
    local mode="${NODE_HY2_UDPHOP_MODE[$target]:-}" in_mode=""
    while true; do
        read -rp "当前 mode: ${mode:-未启用}，输入新值 [intervalLocal/intervalRemote/留空关闭]: " in_mode || in_mode=""
        [ -z "$in_mode" ] && { mode=""; break; }
        case "${in_mode,,}" in
            intervallocal) mode="intervalLocal"; break ;;
            intervalremote) mode="intervalRemote"; break ;;
            *) warn "无效模式，仅支持 intervalLocal / intervalRemote / 留空关闭。" ;;
        esac
    done
    local interval="${NODE_HY2_UDPHOP_INTERVAL[$target]:-}" in_interval=""
    local remote="${NODE_HY2_UDPHOP_REMOTE[$target]:-}" in_remote=""
    if [ -n "$mode" ]; then
        while true; do
            read -rp "跳跃间隔（>=5 秒）[${interval:-5-10}]: " in_interval || in_interval=""
            in_interval="${in_interval:-${NODE_HY2_UDPHOP_INTERVAL[$target]:-5-10}}"
            if is_valid_hop_interval "$in_interval"; then interval="$in_interval"; break; fi
            warn "间隔格式无效：需为整数或 min-max，且两端 >= 5。"
        done
        if [ "$mode" == "intervalRemote" ]; then
            while true; do
                read -rp "远端端口范围 [${remote:-20000-50000}]: " in_remote || in_remote=""
                in_remote="${in_remote:-${NODE_HY2_UDPHOP_REMOTE[$target]:-20000-50000}}"
                if is_valid_port_range "$in_remote"; then remote="$in_remote"; break; fi
                warn "端口范围无效：需为 lo-hi 且均在 1-65535。"
            done
        else
            remote=""
        fi
    fi
    if [ -z "$mode" ]; then
        unset "NODE_HY2_UDPHOP_MODE[$target]" "NODE_HY2_UDPHOP_INTERVAL[$target]" "NODE_HY2_UDPHOP_REMOTE[$target]"
    else
        NODE_HY2_UDPHOP_MODE["$target"]="$mode"
        NODE_HY2_UDPHOP_INTERVAL["$target"]="$interval"
        if [ -n "$remote" ]; then NODE_HY2_UDPHOP_REMOTE["$target"]="$remote"; else unset "NODE_HY2_UDPHOP_REMOTE[$target]"; fi
    fi
    save_persistent_info || warn "保存失败"
    info "udphop 客户端参数已更新（服务端配置无需变更，无需重启）。"
    if [ "$mode" == "intervalRemote" ]; then
        warn "请确认服务端已将 UDP ${remote} DNAT/REDIRECT 到 ${target}。"
    fi
}

# ============================================================================
# 中转管理（按端口绑定）
# ============================================================================
is_valid_relay_host() {
    local h="$1"
    [ -n "$h" ] || return 1
    is_valid_domain "$h" && return 0
    is_ipv6_syntax "$h" && return 0
    if [[ "$h" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        (( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 && 10#${BASH_REMATCH[3]} <= 255 && 10#${BASH_REMATCH[4]} <= 255 )) && return 0
    fi
    return 1
}

relay_gen_tag() { echo "$1-$(openssl rand -hex 4)"; }

relay_parse_server_port() {
    local input="$1"
    input="${input%%/*}"; input="${input%%#*}"
    input="${input#"${input%%[![:space:]]*}"}"; input="${input%"${input##*[![:space:]]}"}"
    if [[ "$input" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[1]}"; echo "${BASH_REMATCH[2]}"
    elif [[ "$input" != *"["* && "$input" == *:*:* ]]; then
        echo ""; echo ""
    elif [[ "$input" != *"["* && "$input" != *"]"* && "$input" == *:* ]]; then
        echo "${input%:*}"; echo "${input##*:}"
    else
        echo ""; echo ""
    fi
}

save_relays_to_file() {
    mkdir -p "$(dirname "$RELAY_FILE")"
    local tmp t b64 d p
    tmp=$(mktemp "${RELAY_FILE}.tmp.XXXXXX") || return 1
    (
        umask 077
        {
            echo "# Xray 中转配置（按端口绑定）"
            echo "# RELAY|<tag>|<desc>|<base64(json)>"
            echo "# BIND|<type>|<port>|<relay_tag>"
            for t in "${!RELAY_JSON[@]}"; do
                b64=$(printf '%s' "${RELAY_JSON[$t]}" | openssl base64 -A 2>/dev/null)
                d="${RELAY_DESC[$t]:-}"; d="${d//|/｜}"
                echo "RELAY|${t}|${d}|${b64}"
            done
            for p in "${!NODE_HY2_RELAY[@]}"; do
                if [ -n "${NODE_HY2_PASSWORD[$p]:-}" ]; then echo "BIND|hy2|${p}|${NODE_HY2_RELAY[$p]}"; fi
            done
            for p in "${!NODE_REALITY_RELAY[@]}"; do
                if [ -n "${NODE_REALITY_UUID[$p]:-}" ]; then echo "BIND|reality|${p}|${NODE_REALITY_RELAY[$p]}"; fi
            done
            for p in "${!NODE_VLESS_TLS_RELAY[@]}"; do
                if [ -n "${NODE_VLESS_TLS_UUID[$p]:-}" ]; then echo "BIND|vless-tls|${p}|${NODE_VLESS_TLS_RELAY[$p]}"; fi
            done
            for p in "${!NODE_SOCKS5_RELAY[@]}"; do
                if [ -n "${NODE_SOCKS5_USER[$p]:-}" ]; then echo "BIND|socks5|${p}|${NODE_SOCKS5_RELAY[$p]}"; fi
            done
            for p in "${!NODE_XHTTP_TLS_RELAY[@]}"; do
                if [ -n "${NODE_XHTTP_TLS_UUID[$p]:-}" ]; then echo "BIND|xhttp-tls|${p}|${NODE_XHTTP_TLS_RELAY[$p]}"; fi
            done
            for p in "${!NODE_XHTTP_REALITY_RELAY[@]}"; do
                if [ -n "${NODE_XHTTP_REALITY_UUID[$p]:-}" ]; then echo "BIND|xhttp-reality|${p}|${NODE_XHTTP_REALITY_RELAY[$p]}"; fi
            done
            local r
            for r in "${DOMAIN_ROUTES[@]}"; do echo "ROUTE|${r}"; done
            true
        } > "$tmp"
    ) || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    if [ -s "$tmp" ]; then
        mv -f "$tmp" "$RELAY_FILE"; chmod 600 "$RELAY_FILE" 2>/dev/null || true; return 0
    fi
    rm -f "$tmp" 2>/dev/null || true; return 1
}

load_relays_from_file() {
    RELAY_JSON=(); RELAY_DESC=()
    NODE_HY2_RELAY=(); NODE_REALITY_RELAY=(); NODE_VLESS_TLS_RELAY=()
    NODE_SOCKS5_RELAY=(); NODE_XHTTP_TLS_RELAY=(); NODE_XHTTP_REALITY_RELAY=()
    DOMAIN_ROUTES=()
    [ -f "$RELAY_FILE" ] || return 0
    local kind a b c d json
    while IFS='|' read -r kind a b c d || [ -n "$kind" ]; do
        kind="${kind%$'\r'}"; a="${a%$'\r'}"; b="${b%$'\r'}"; c="${c%$'\r'}"; d="${d%$'\r'}"
        [[ -z "$kind" || "$kind" == \#* ]] && continue
        case "$kind" in
            RELAY)
                [[ "$a" =~ ^(socks|hy2|vless|vmess)-[0-9a-f]{8}$ ]] || { warn "中转 tag [$a] 格式无效，已跳过"; continue; }
                json=$(printf '%s' "$c" | base64 -d 2>/dev/null) || json=""
                if [ -z "$json" ]; then json=$(printf '%s' "$c" | openssl base64 -d -A 2>/dev/null) || json=""; fi
                [ -z "$json" ] && { warn "中转 [$a] base64 解码失败，已跳过"; continue; }
                jq -e 'type == "object"' >/dev/null 2>&1 <<< "$json" || { warn "中转 [$a] JSON 无效，已跳过"; continue; }
                RELAY_JSON["$a"]="$json"; RELAY_DESC["$a"]="$b" ;;
            BIND)
                is_valid_port "$b" || continue
                case "$a" in
                    hy2) NODE_HY2_RELAY["$b"]="$c" ;;
                    reality) NODE_REALITY_RELAY["$b"]="$c" ;;
                    vless-tls) NODE_VLESS_TLS_RELAY["$b"]="$c" ;;
                    socks5) NODE_SOCKS5_RELAY["$b"]="$c" ;;
                    xhttp-tls) NODE_XHTTP_TLS_RELAY["$b"]="$c" ;;
                    xhttp-reality) NODE_XHTTP_REALITY_RELAY["$b"]="$c" ;;
                esac ;;
            ROUTE)
                [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ] || continue
                [[ "$a" =~ ^(all|(hy2-in|vless-in|vless-tls-in|socks-in|xhttp-tls-in|xhttp-reality-in)-[0-9]+)$ ]] || continue
                case "$b" in
                    domain|domain_suffix|domain_keyword)
                        [[ "$c" =~ ^[A-Za-z0-9.-]+$ ]] || continue ;;
                    ip_cidr)
                        is_valid_ip_cidr "$c" || continue ;;
                    *) continue ;;
                esac
                [[ "$c" == *$'\x1f'* || "$c" == *$'\r'* ]] && continue
                [[ "$d" =~ ^(socks|hy2|vless|vmess)-[0-9a-f]{8}$ ]] || continue
                DOMAIN_ROUTES+=("$a|$b|$c|$d") ;;
        esac
    done < "$RELAY_FILE"
    return 0
}

# 中转解析（SOCKS5 + VLESS，输出 Xray 出站 schema）
parse_relay_socks5() {
    local link="$1" desc="$2" data userinfo="" hostport=""
    data="${link#*://}"; data="${data%%#*}"
    if [[ "$data" == *"@"* ]]; then
        userinfo="${data%@*}"; hostport="${data##*@}"
    else
        hostport="$data"
    fi
    hostport="${hostport%%\?*}"
    local sp server port
    sp=$(relay_parse_server_port "$hostport"); server=$(echo "$sp" | sed -n 1p); port=$(echo "$sp" | sed -n 2p)
    is_valid_relay_host "$server" || { error "服务器地址无效: $server"; return 1; }
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    local username="" password=""
    if [ -n "$userinfo" ]; then
        username=$(url_decode "${userinfo%%:*}")
        if [[ "$userinfo" == *:* ]]; then password=$(url_decode "${userinfo#*:}"); fi
    fi
    local tag; tag=$(relay_gen_tag "socks")
    local json
    json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$port" \
        --arg u "$username" --arg p "$password" '
        { protocol: "socks", tag: $tag,
          settings: { servers: [ ({ address: $server, port: $port }
            + (if $u != "" then { users: [ { user: $u, pass: $p } ] } else {} end)) ] } }') \
        || { error "构造 JSON 失败"; return 1; }
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="${desc:-SOCKS5 ${server}:${port}}"
    success "已添加 SOCKS5: ${RELAY_DESC[$tag]}"
}

parse_relay_vless() {
    local link="$1" desc="$2" data uuid rest hostport query=""
    data="${link#*://}"; data="${data%%#*}"
    [[ "$data" == *"@"* ]] || { error "VLESS 链接缺少 UUID 部分"; return 1; }
    uuid="${data%%@*}"; rest="${data#*@}"
    is_valid_uuid "$uuid" || { error "UUID 格式无效: $uuid"; return 1; }
    hostport="${rest%%\?*}"
    if [[ "$rest" == *"?"* ]]; then query="${rest#*\?}"; fi
    local sp server port
    sp=$(relay_parse_server_port "$hostport"); server=$(echo "$sp" | sed -n 1p); port=$(echo "$sp" | sed -n 2p)
    is_valid_relay_host "$server" || { error "服务器地址无效: $server"; return 1; }
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    # 完整解析传输层与安全层参数（原版全部丢弃，TLS/Reality 中转必然连不上）
    local sec ntype sni fp pbk sid path svc host flow ins pcs alpn mode
    sec=$(_link_param "$query" security || true); sec="${sec,,}"; sec="${sec:-none}"
    ntype=$(_link_param "$query" type || true); ntype="${ntype,,}"; ntype="${ntype:-tcp}"
    sni=$(_link_param "$query" sni || true); sni="${sni:-}"
    fp=$(_link_param "$query" fp || true); fp="${fp:-chrome}"
    pbk=$(_link_param "$query" pbk || true); pbk="${pbk:-}"
    sid=$(_link_param "$query" sid || true); sid="${sid:-}"
    path=$(_link_param "$query" path || true); path="${path:-/}"
    svc=$(_link_param "$query" serviceName || true); svc="${svc:-grpc}"
    host=$(_link_param "$query" host || true); host="${host:-}"
    flow=$(_link_param "$query" flow || true); flow="${flow:-}"
    alpn=$(_link_param "$query" alpn || true); alpn="${alpn:-}"
    mode=$(_link_param "$query" mode || true); mode="${mode:-auto}"
    pcs=$(_link_param "$query" pcs || true)
    if [ -z "$pcs" ]; then pcs=$(_link_param "$query" pinnedPeerCertSha256 || true); fi
    pcs="${pcs//:/}"
    if [ -n "$pcs" ] && ! [[ "$pcs" =~ ^[0-9a-fA-F]{64}(,[0-9a-fA-F]{64})*$ ]]; then
        warn "忽略格式无效的 pcs/pinnedPeerCertSha256 参数。"; pcs=""
    fi
    ins=$(_link_param "$query" allowInsecure || true)
    if [ -z "$ins" ]; then ins=$(_link_param "$query" insecure || true); fi
    ins="${ins,,}"; ins="${ins:-0}"
    if [ "$sec" == "tls" ] && { [ "$ins" == "1" ] || [ "$ins" == "true" ]; } && [ -z "$pcs" ]; then
        warn "Xray >= v26.2.6 已移除 allowInsecure，未写入配置；如为自签证书请在链接中附带 pcs=<sha256>。"
    fi
    case "$ntype" in tcp|ws|grpc|httpupgrade|xhttp|raw) ;; *) warn "未知传输类型 ${ntype}，按 tcp 处理"; ntype="tcp" ;; esac
    [ "$ntype" == "raw" ] && ntype="tcp"
    if [ "$sec" == "reality" ] && [ -z "$pbk" ]; then error "Reality 中转缺少 pbk 公钥参数"; return 1; fi
    if [ "$sec" == "tls" ] && [ -z "$sni" ]; then sni="$server"; fi
    if [ "$sec" == "reality" ] && [ -z "$sni" ]; then error "Reality 中转缺少 sni 参数"; return 1; fi
    local tag; tag=$(relay_gen_tag "vless")
    local json
    json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$((10#$port))" \
        --arg uuid "$uuid" --arg sec "$sec" --arg ntype "$ntype" --arg sni "$sni" \
        --arg fp "$fp" --arg pbk "$pbk" --arg sid "$sid" --arg path "$path" \
        --arg svc "$svc" --arg host "$host" --arg flow "$flow" --arg pcs "$pcs" \
        --arg alpn "$alpn" --arg mode "$mode" '
        { protocol: "vless", tag: $tag,
          settings: { vnext: [ { address: $server, port: $port,
              users: [ ({ id: $uuid, encryption: "none" }
                + (if $flow != "" then { flow: $flow } else {} end)) ] } ] },
          streamSettings: ({
              network: $ntype,
              security: (if $sec == "reality" then "reality" elif $sec == "tls" then "tls" else "none" end)
            }
            + (if $sec == "tls" then
                { tlsSettings: ({ serverName: $sni, fingerprint: $fp }
                    + (if $alpn != "" then { alpn: ($alpn | split(",") | map(gsub("^\\s+|\\s+$";"")) | map(select(. != ""))) } else {} end)
                    + (if $pcs != "" then { pinnedPeerCertSha256: $pcs } else {} end)) }
              elif $sec == "reality" then
                { realitySettings: { serverName: $sni, publicKey: $pbk,
                    shortId: $sid, fingerprint: $fp } }
              else {} end)
            + (if $ntype == "ws" then
                { wsSettings: ({ path: $path } + (if $host != "" then { headers: { Host: $host } } else {} end)) }
              elif $ntype == "grpc" then
                { grpcSettings: { serviceName: $svc } }
              elif $ntype == "httpupgrade" then
                { httpupgradeSettings: ({ path: $path } + (if $host != "" then { host: $host } else {} end)) }
              elif $ntype == "xhttp" then
                { xhttpSettings: ({ path: $path, mode: $mode } + (if $host != "" then { host: $host } else {} end)) }
              else {} end))
        }') || { error "构造 VLESS JSON 失败"; return 1; }
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="${desc:-VLESS ${server}:${port}}"
    success "已添加 VLESS: ${RELAY_DESC[$tag]}"
}

add_relay_from_link() {
    local link="$1" desc="$2"
    if [[ "$link" =~ ^(socks5|socks):// ]]; then
        parse_relay_socks5 "$link" "$desc"
    elif [[ "$link" =~ ^vless:// ]]; then
        parse_relay_vless "$link" "$desc"
    else
        error "当前仅支持: socks5:// 和 vless://（后续版本将增加 hy2/vmess）"; return 1
    fi
}

rebuild_route_and_outbounds() {
    [ -f "$XRAY_CONFIG_FILE" ] || { warn "配置文件不存在，请先安装节点"; return 1; }
    [ -n "$XRAY_CMD" ] || { error "XRAY_CMD 未设置"; return 1; }
    local ob rules tmp
    ob=$(_build_script_outbounds) || return 1
    rules=$(_relay_build_rules_json) || { error "构建路由规则失败。"; return 1; }
    tmp=$(mktemp "${XRAY_CONFIG_FILE}.tmp.XXXXXX") || return 1
    if ! jq --argjson ob "$ob" --argjson rules "$rules" "$_ROUTING_PATCH" "$XRAY_CONFIG_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true; error "路由重建失败，配置未被修改。"; return 1
    fi
    _cfg_commit_checked "$tmp" || return 1
    svc_restart || true; sleep 1
    svc_is_active && { success "配置已更新，服务已重启"; return 0; }
    error "服务重启失败，请用「实时日志」排查"; return 1
}

relay_list_nodes_status() {
    local p rt desc any=false
    for p in "${!NODE_HY2_PASSWORD[@]}"; do
        desc="直连"; rt="${NODE_HY2_RELAY[$p]:-}"
        if [ -n "$rt" ] && [ "$rt" != "direct" ]; then desc="中转: ${RELAY_DESC[$rt]:-$rt}"; fi
        echo " hy2 端口 $p → $desc"; any=true
    done
    for p in "${!NODE_REALITY_UUID[@]}"; do
        desc="直连"; rt="${NODE_REALITY_RELAY[$p]:-}"
        if [ -n "$rt" ] && [ "$rt" != "direct" ]; then desc="中转: ${RELAY_DESC[$rt]:-$rt}"; fi
        echo " reality 端口 $p → $desc"; any=true
    done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
        desc="直连"; rt="${NODE_VLESS_TLS_RELAY[$p]:-}"
        if [ -n "$rt" ] && [ "$rt" != "direct" ]; then desc="中转: ${RELAY_DESC[$rt]:-$rt}"; fi
        echo " vless-tls 端口 $p → $desc"; any=true
    done
    for p in "${!NODE_SOCKS5_USER[@]}"; do
        desc="直连"; rt="${NODE_SOCKS5_RELAY[$p]:-}"
        if [ -n "$rt" ] && [ "$rt" != "direct" ]; then desc="中转: ${RELAY_DESC[$rt]:-$rt}"; fi
        echo " socks5 端口 $p → $desc"; any=true
    done
    for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do
        desc="直连"; rt="${NODE_XHTTP_TLS_RELAY[$p]:-}"
        if [ -n "$rt" ] && [ "$rt" != "direct" ]; then desc="中转: ${RELAY_DESC[$rt]:-$rt}"; fi
        echo " xhttp-tls 端口 $p → $desc"; any=true
    done
    for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do
        desc="直连"; rt="${NODE_XHTTP_REALITY_RELAY[$p]:-}"
        if [ -n "$rt" ] && [ "$rt" != "direct" ]; then desc="中转: ${RELAY_DESC[$rt]:-$rt}"; fi
        echo " xhttp-reality 端口 $p → $desc"; any=true
    done
    $any || echo " （无节点）"
}

# ============================================================================
# 出站 IP 模式
# ============================================================================
_io_mode_label() { case "$1" in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈 (v4+v6)" ;; esac; }

apply_outbound_mode() {
    [ -f "$XRAY_CONFIG_FILE" ] || { warn "配置文件不存在，请先安装节点"; return 1; }
    [ -n "$XRAY_CMD" ] || { error "XRAY_CMD 未设置"; return 1; }
    local nd tmp; nd=$(_direct_outbound_json)
    tmp=$(mktemp "${XRAY_CONFIG_FILE}.tmp.XXXXXX") || return 1
    if ! jq --argjson d "$nd" '
        .outbounds = ([$d] + ((.outbounds // []) | map(select(.tag != "direct"))))
    ' "$XRAY_CONFIG_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"; error "修改配置失败"; return 1
    fi
    _cfg_commit_checked "$tmp" || return 1
    svc_restart || true; sleep 1
    if svc_is_active; then
        success "已应用: 出站=$(_io_mode_label "$OUTBOUND_MODE")"
    else
        error "服务重启失败"; return 1
    fi
    save_persistent_info || true
}

io_mode_menu() {
    info "刷新服务器 IP 检测..."; get_server_ips || true
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 出站 IP 模式${NC}"
        echo "================================================"
        echo " 当前出站: $(_io_mode_label "$OUTBOUND_MODE")"
        echo " 服务器 IP: v4=${LAST_SERVER_IP4:-无} v6=${LAST_SERVER_IP6:-无}"
        echo ""
        echo " 说明: 这里只控制 Xray 访问外网时使用的 IP 版本（仅影响直连流量）。"
        echo " 客户端按需选 v4/v6 链接。"
        echo "------------------------------------------------"
        echo " 1. 双栈出站（默认/还原） 2. 仅 IPv4 出站 3. 仅 IPv6 出站 0. 返回"
        echo "================================================"
        local c new_out=""
        read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) new_out="both" ;;
            2) new_out="v4" ;;
            3) new_out="v6" ;;
            0) return ;;
            *) warn "无效选项"; sleep 1; continue ;;
        esac
        if [ "$new_out" = "v6" ] && [ -z "${LAST_SERVER_IP6:-}" ]; then
            error "服务器未检测到公网 IPv6，无法启用仅 v6 出站"; pause; continue
        fi
        info "即将应用: 出站=$(_io_mode_label "$new_out")"
        local yn; read -rp "确认应用并重启 xray? (y/N): " yn || yn="n"
        if [[ "$yn" =~ ^[Yy]$ ]]; then
            local old_out="$OUTBOUND_MODE"
            OUTBOUND_MODE="$new_out"
            if ! apply_outbound_mode; then
                OUTBOUND_MODE="$old_out"; warn "回滚出站模式。"
            fi
        fi
        pause
    done
}

# ============================================================================
# 重载节点 / 同步 / 清理 / 所有节点链接
# ============================================================================
reload_nodes_from_config() {
    [ -f "$XRAY_CONFIG_FILE" ] || { warn "配置文件不存在"; return 1; }
    local _cfg_tags_src
    if ! _cfg_tags_src=$(jq -r '.inbounds[]?.tag // empty' "$XRAY_CONFIG_FILE" 2>/dev/null); then
        warn "解析配置文件失败，跳过内存清理"
    else
        local -A _cfg_tags=()
        local _t _p
        while IFS= read -r _t; do
            [ -n "$_t" ] && _cfg_tags["$_t"]=1
        done <<< "$_cfg_tags_src"
        for _p in "${!NODE_HY2_PASSWORD[@]}"; do
            if [ -z "${_cfg_tags["hy2-in-${_p}"]:-}" ]; then
                unset "NODE_HY2_PASSWORD[$_p]" "NODE_HY2_OBFS[$_p]" "NODE_HY2_SNI[$_p]" "NODE_HY2_UDPHOP_MODE[$_p]" "NODE_HY2_UDPHOP_INTERVAL[$_p]" "NODE_HY2_UDPHOP_REMOTE[$_p]" "NODE_HY2_RELAY[$_p]"
            fi
        done
        for _p in "${!NODE_REALITY_UUID[@]}"; do
            if [ -z "${_cfg_tags["vless-in-${_p}"]:-}" ]; then
                unset "NODE_REALITY_UUID[$_p]" "NODE_REALITY_PUBLIC_KEY[$_p]" "NODE_REALITY_SNI[$_p]" "NODE_REALITY_SHORT_ID[$_p]" "NODE_REALITY_FP[$_p]" "NODE_REALITY_PRIVKEY[$_p]" "NODE_REALITY_RELAY[$_p]"
            fi
        done
        for _p in "${!NODE_VLESS_TLS_UUID[@]}"; do
            if [ -z "${_cfg_tags["vless-tls-in-${_p}"]:-}" ]; then
                unset "NODE_VLESS_TLS_UUID[$_p]" "NODE_VLESS_TLS_TYPE[$_p]" "NODE_VLESS_TLS_SNI[$_p]" "NODE_VLESS_TLS_PATH[$_p]" "NODE_VLESS_TLS_SVC[$_p]" "NODE_VLESS_TLS_CDN[$_p]" "NODE_VLESS_TLS_RELAY[$_p]"
            fi
        done
        for _p in "${!NODE_SOCKS5_USER[@]}"; do
            if [ -z "${_cfg_tags["socks-in-${_p}"]:-}" ]; then
                unset "NODE_SOCKS5_USER[$_p]" "NODE_SOCKS5_PASS[$_p]" "NODE_SOCKS5_RELAY[$_p]"
            fi
        done
        for _p in "${!NODE_XHTTP_TLS_UUID[@]}"; do
            if [ -z "${_cfg_tags["xhttp-tls-in-${_p}"]:-}" ]; then
                unset "NODE_XHTTP_TLS_UUID[$_p]" "NODE_XHTTP_TLS_PATH[$_p]" "NODE_XHTTP_TLS_SNI[$_p]" "NODE_XHTTP_TLS_DOWN_ADDR[$_p]" "NODE_XHTTP_TLS_DOWN_PORT[$_p]" "NODE_XHTTP_TLS_DOWN_SNI[$_p]" "NODE_XHTTP_TLS_RELAY[$_p]"
            fi
        done
        for _p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do
            if [ -z "${_cfg_tags["xhttp-reality-in-${_p}"]:-}" ]; then
                unset "NODE_XHTTP_REALITY_UUID[$_p]" "NODE_XHTTP_REALITY_PATH[$_p]" "NODE_XHTTP_REALITY_SNI[$_p]" "NODE_XHTTP_REALITY_PUBKEY[$_p]" "NODE_XHTTP_REALITY_SHORT_ID[$_p]" "NODE_XHTTP_REALITY_FP[$_p]" "NODE_XHTTP_REALITY_PRIVKEY[$_p]" "NODE_XHTTP_REALITY_DOWN_ADDR[$_p]" "NODE_XHTTP_REALITY_DOWN_PORT[$_p]" "NODE_XHTTP_REALITY_DOWN_SNI[$_p]" "NODE_XHTTP_REALITY_DOWN_PUBKEY[$_p]" "NODE_XHTTP_REALITY_DOWN_SHORT_ID[$_p]" "NODE_XHTTP_REALITY_RELAY[$_p]"
            fi
        done
    fi
    save_persistent_info >/dev/null 2>&1 || true
    success "已从配置文件重新加载节点信息。"
}

sync_nodes_on_startup() {
    [ -f "$XRAY_CONFIG_FILE" ] || return 0
    command -v jq &>/dev/null || return 0
    reload_nodes_from_config >/dev/null 2>&1 || true
    local _rt _rp
    for _rp in "${!NODE_HY2_RELAY[@]}"; do _rt="${NODE_HY2_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || unset "NODE_HY2_RELAY[$_rp]"; done
    for _rp in "${!NODE_REALITY_RELAY[@]}"; do _rt="${NODE_REALITY_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || unset "NODE_REALITY_RELAY[$_rp]"; done
    for _rp in "${!NODE_VLESS_TLS_RELAY[@]}"; do _rt="${NODE_VLESS_TLS_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || unset "NODE_VLESS_TLS_RELAY[$_rp]"; done
    for _rp in "${!NODE_SOCKS5_RELAY[@]}"; do _rt="${NODE_SOCKS5_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || unset "NODE_SOCKS5_RELAY[$_rp]"; done
    for _rp in "${!NODE_XHTTP_TLS_RELAY[@]}"; do _rt="${NODE_XHTTP_TLS_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || unset "NODE_XHTTP_TLS_RELAY[$_rp]"; done
    for _rp in "${!NODE_XHTTP_REALITY_RELAY[@]}"; do _rt="${NODE_XHTTP_REALITY_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || unset "NODE_XHTTP_REALITY_RELAY[$_rp]"; done
    save_relays_to_file >/dev/null 2>&1 || true
}

show_all_node_links() {
    echo "================================================"
    echo " 所有节点导入链接"
    echo "================================================"
    local p ip link
    for p in "${!NODE_HY2_PASSWORD[@]}"; do
        echo -e "${GREEN}--- Hysteria2 端口 ${p} ---${NC}"
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            link=$(gen_hy2_link "$p" "$ip") || continue
            echo -e "${CYAN}${link}${NC}"
        done < <(link_ip_list)
    done
    for p in "${!NODE_REALITY_UUID[@]}"; do
        echo -e "${GREEN}--- VLESS+Reality 端口 ${p} ---${NC}"
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            link=$(gen_vless_link "$p" "$ip") || continue
            echo -e "${CYAN}${link}${NC}"
        done < <(link_ip_list)
    done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
        echo -e "${GREEN}--- VLESS+TLS 端口 ${p} ---${NC}"
        local _cdn="${NODE_VLESS_TLS_CDN[$p]:-}"
        if [ -n "$_cdn" ]; then
            link=$(gen_vless_tls_cdn_link "$p" "$_cdn") || link=""
            [ -n "$link" ] && echo -e "${CYAN}${link}${NC}"
        fi
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            link=$(gen_vless_tls_link "$p" "$ip" "$p" "${NODE_VLESS_TLS_SNI[$p]:-}" "direct" "VLESS-TLS-${p}") || continue
            echo -e "${CYAN}${link}${NC}"
        done < <(link_ip_list)
    done
    for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do
        echo -e "${GREEN}--- XHTTP+TLS 端口 ${p} ---${NC}"
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            link=$(gen_xhttp_link "$p" "$ip") || continue
            echo -e "${CYAN}${link}${NC}"
        done < <(link_ip_list)
    done
    for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do
        echo -e "${GREEN}--- XHTTP+Reality 端口 ${p} ---${NC}"
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            link=$(gen_xhttp_reality_link "$p" "$ip") || continue
            echo -e "${CYAN}${link}${NC}"
        done < <(link_ip_list)
    done
    for p in "${!NODE_SOCKS5_USER[@]}"; do
        echo -e "${GREEN}--- SOCKS5 端口 ${p} ---${NC}"
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            link=$(gen_socks5_link "$p" "$ip") || continue
            echo -e "${CYAN}${link}${NC}"
        done < <(link_ip_list)
    done
    echo "================================================"
}

# ============================================================================
# 服务管理（所有 svc 调用加 || 兜底，避免 set -e 退出脚本）
# ============================================================================
manage_xray() {
    local action="$1"
    if [ -z "$XRAY_CMD" ]; then
        find_and_set_xray_cmd
        if [ -z "$XRAY_CMD" ]; then error "无法找到 Xray 命令，操作中止。"; return 0; fi
    fi
    case "$action" in
        start)
            svc_start || true
            if svc_is_active; then success "Xray 服务已启动。"
            else error "启动失败。"; svc_log_tail 20 || true; fi ;;
        stop)
            svc_stop || true
            if svc_is_active; then error "停止失败。"
            else success "Xray 服务已停止。"; fi ;;
        restart)
            if [ -f "$XRAY_CONFIG_FILE" ]; then
                info "重启前检查配置..."
                if ! "$XRAY_CMD" run -test -c "$XRAY_CONFIG_FILE"; then
                    error "配置检查失败，无法重启，请先修复。"; return 0
                fi
            fi
            svc_restart || true; sleep 1
            if svc_is_active; then success "Xray 服务已重启。"
            else error "重启失败。"; svc_log_tail 20 || true; fi ;;
        status) svc_status || true ;;
        log) svc_log_follow 50 || true ;;
        view_config)
            if [ -f "$XRAY_CONFIG_FILE" ]; then info "当前配置文件:"; cat "$XRAY_CONFIG_FILE"
            else error "配置文件不存在: $XRAY_CONFIG_FILE"; fi ;;
        edit_config)
            if [ ! -f "$XRAY_CONFIG_FILE" ]; then error "配置文件不存在"; return 0; fi
            local bak
            bak="${XRAY_CONFIG_FILE}.edit.bak.$(date +%s)"
            if ! (umask 077; cp -f "$XRAY_CONFIG_FILE" "$bak"); then
                error "创建配置备份失败: ${bak}"; return 0
            fi
            chmod 600 "$bak" 2>/dev/null || true
            if command -v nano &>/dev/null; then nano "$XRAY_CONFIG_FILE"
            elif command -v vim &>/dev/null; then vim "$XRAY_CONFIG_FILE"
            else error "nano/vim 未安装，请手动编辑: $XRAY_CONFIG_FILE"; rm -f "$bak"; return 0
            fi
            if cmp -s "$XRAY_CONFIG_FILE" "$bak"; then info "配置未修改。"; rm -f "$bak"; return 0; fi
            info "校验修改..."
            if ! "$XRAY_CMD" run -test -c "$XRAY_CONFIG_FILE"; then
                error "配置语法错误，修改已保留。回滚命令: cp ${bak} ${XRAY_CONFIG_FILE}"; return 0
            fi
            success "配置语法正确。"
            local rc; read -rp "是否立即重启并重新加载节点信息? (y/N): " rc || rc="n"
            if [[ ! "$rc" =~ ^[Yy]$ ]]; then info "已保留修改，未重启。备份: ${bak}"; return 0; fi
            svc_restart || true; sleep 2
            if svc_is_active; then
                success "已重启，新配置生效。"
                reload_nodes_from_config || true
                save_relays_to_file >/dev/null 2>&1 || true
                rm -f "$bak"
            else
                error "启动失败！新配置可能有语义错误。"; svc_log_tail 20 || true
                local rb; read -rp "是否回滚到修改前配置? (Y/n): " rb || rb="y"
                if [[ ! "$rb" =~ ^[Nn]$ ]]; then
                    cp -f "$bak" "$XRAY_CONFIG_FILE" && chmod 600 "$XRAY_CONFIG_FILE" 2>/dev/null || error "回滚拷贝失败，请手动恢复: ${bak}"
                    svc_restart || true; sleep 1
                    if svc_is_active; then success "已回滚并恢复。"; rm -f "$bak"
                    else error "回滚后仍失败，请查看实时日志。"
                    fi
                fi
            fi ;;
        *) error "无效的管理操作: $action" ;;
    esac
    return 0
}

service_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 服务控制${NC}"
        echo "================================================"
        echo " 1. 启动服务 2. 停止服务 3. 重启服务"
        echo " 4. 查看状态 5. 查看实时日志 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-5]: " c || return
        case "$c" in
            1) manage_xray start || true; pause ;;
            2) manage_xray stop || true; pause ;;
            3) manage_xray restart || true; pause ;;
            4) manage_xray status || true; pause ;;
            5) manage_xray log || true ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

network_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 网络设置${NC}"
        echo "================================================"
        echo " 当前: 链接 IP 模式=${LINK_IP_MODE} 出站模式=$(_io_mode_label "$OUTBOUND_MODE")"
        echo "------------------------------------------------"
        echo " 1. 切换导入链接 IP（v4/v6/both）"
        echo " 2. 切换出站 IP 模式（v4/v6/both）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-2]: " c || return
        case "$c" in
            1) if get_server_ips; then choose_link_ip_mode; save_persistent_info || warn "网络设置保存失败"; fi; pause ;;
            2) io_mode_menu ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

maintenance_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 系统维护${NC}"
        echo "================================================"
        echo " 1. 更新 Xray 内核"
        echo " 2. 清理备份与日志"
        echo " 3. 重载节点信息（从 config.json 同步）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) if install_xray_core "force"; then manage_xray restart || true; fi; pause ;;
            2) _cleanup_backups; pause ;;
            3) reload_nodes_from_config; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

_cleanup_backups() {
    echo "================================================"
    echo -e "${CYAN}${BOLD} 清理备份与日志${NC}"
    echo "================================================"
    echo -e "${YELLOW}[1/2] 清理配置备份（保留最新 1 份）${NC}"
    _prune_bak_pattern() {
        local pat="$1" label="$2" n
        n=$(find "$XRAY_CONFIG_DIR" -maxdepth 1 -name "$pat" 2>/dev/null | wc -l) || n=0
        if [ "$n" -le 0 ]; then info "无${label}"; return 0; fi
        if find "$XRAY_CONFIG_DIR" -maxdepth 0 -printf '' >/dev/null 2>&1; then
            find "$XRAY_CONFIG_DIR" -maxdepth 1 -name "$pat" -printf '%T@ %p\0' 2>/dev/null \
                | sort -z -rn | tail -z -n +2 | cut -z -d' ' -f2- | xargs -0 -r rm -f 2>/dev/null || true
        else
            local _kept=false _f
            for _f in $(ls -1t "${XRAY_CONFIG_DIR}"/${pat} 2>/dev/null || true); do
                if [ "$_kept" == "false" ]; then _kept=true; continue; fi
                rm -f "$_f" 2>/dev/null || true
            done
        fi
        success "${label}清理完成"
    }
    _prune_bak_pattern 'config.json.bak.*' '配置备份'
    _prune_bak_pattern 'config.json.edit.bak.*' '编辑备份'
    unset -f _prune_bak_pattern 2>/dev/null || true
    echo -e "${YELLOW}[2/2] 清理系统日志（可选）${NC}"
    if [ "$INIT_SYSTEM" == "systemd" ] && command -v journalctl &>/dev/null; then
        local yn
        read -rp "是否执行 journalctl --vacuum-size=50M？(y/N): " yn || yn="n"
        if [[ "$yn" =~ ^[Yy]$ ]]; then journalctl --vacuum-size=50M; info "日志已瘦身。"; fi
    fi
}

uninstall_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 卸载${NC}"
        echo "================================================"
        echo " 1. 卸载 Xray（可选保留配置/证书）"
        echo " 2. 一键完全卸载（删除全部数据）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-2]: " c || return
        case "$c" in
            1) _uninstall_xray; pause ;;
            2) _uninstall_all; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

_uninstall_xray() {
    info "正在卸载 Xray..."
    svc_stop &>/dev/null || true
    svc_disable &>/dev/null || true
    local keep_cert=false yn
    read -rp "保留证书文件？(y/N): " yn || yn="n"
    [[ "$yn" =~ ^[Yy]$ ]] && keep_cert=true
    # 仅删除本脚本安装的内核
    if [ -f "$XRAY_BIN_MARKER" ]; then
        rm -f "$XRAY_INSTALL_PATH_EXPECTED" 2>/dev/null || true
    fi
    rm -f "$XRAY_SERVICE_FILE" /etc/init.d/xray 2>/dev/null || true
    svc_daemon_reload || true
    rm -f "$XRAY_BIN_MARKER"
    if [ "$keep_cert" == "false" ]; then
        warn "即将删除证书目录: $CERT_ROOT"
        rm -rf "$CERT_ROOT" "$LEGACY_XRAY_CERT_DIR" 2>/dev/null || true
    fi
    rm -f "$PERSISTENT_INFO_FILE" "$RELAY_FILE" 2>/dev/null || true
    rm -rf /usr/local/lib/xray-manager 2>/dev/null || true
    rm -f /usr/local/bin/xr 2>/dev/null || true
    success "Xray 已卸载。"
}

_uninstall_all() {
    info "一键完全卸载 Xray（删除全部配置/证书/数据）"
    local yn; read -rp "确认执行？此操作不可逆 (yes/NO): " yn || return
    [ "$yn" == "yes" ] || { info "已取消。"; return; }
    _uninstall_xray
    rm -rf "${XRAY_CONFIG_DIR:?}" 2>/dev/null || true
    success "已完全卸载。"
}

# ============================================================================
# 中转管理菜单
# ============================================================================
relay_menu() {
    load_relays_from_file
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 中转管理（按端口绑定落地）${NC}"
        echo "================================================"
        echo "当前中转列表:"
        if [ ${#RELAY_JSON[@]} -eq 0 ]; then
            echo " （空，请先添加中转）"
        else
            local i=1 t; for t in "${!RELAY_JSON[@]}"; do echo " [$i] ${RELAY_DESC[$t]}"; i=$((i+1)); done
        fi
        echo "------------------------------------------------"
        echo "节点端口绑定状态:"; relay_list_nodes_status
        local bc=$(( ${#NODE_HY2_RELAY[@]} + ${#NODE_REALITY_RELAY[@]} + ${#NODE_VLESS_TLS_RELAY[@]} + ${#NODE_SOCKS5_RELAY[@]} + ${#NODE_XHTTP_TLS_RELAY[@]} + ${#NODE_XHTTP_REALITY_RELAY[@]} ))
        echo "------------------------------------------------"
        echo "统计: 中转 ${#RELAY_JSON[@]} 个 | 已绑定端口 ${bc} 个"
        if [ "${#RELAY_JSON[@]}" -gt 0 ] && [ "$bc" -eq 0 ]; then
            echo -e "${YELLOW}注意: 有中转但没绑定端口，所有节点仍走直连${NC}"
        fi
        echo "------------------------------------------------"
        echo " 1. 添加中转（粘贴链接）"
        echo " 2. 为节点端口绑定中转"
        echo " 3. 删除中转"
        echo " 0. 返回主菜单"
        echo "================================================"
        local c; read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) _relay_add_ui ;;
            2) _relay_bind_ui ;;
            3) _relay_delete_ui ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

_relay_add_ui() {
    echo ""; echo "支持格式:"
    echo " socks5://user:pass@host:port"
    echo " vless://uuid@host:port?security=tls|reality&type=...（完整解析传输/安全参数）"
    local link desc
    read -rp "粘贴中转链接: " link || return
    [ -z "$link" ] && { info "已取消"; return; }
    read -rp "描述（可留空自动生成）: " desc || desc=""
    if add_relay_from_link "$link" "$desc"; then
        if save_relays_to_file; then
            info "中转已保存"
            rebuild_route_and_outbounds && success "路由已重建" || warn "路由重建失败"
        else
            error "保存 relays.conf 失败，已跳过路由重建以避免状态不一致"
        fi
        info "提示：添加后需「为节点端口绑定中转」才会生效"
    fi
    pause
}

_relay_bind_ui() {
    if [ ${#RELAY_JSON[@]} -eq 0 ]; then warn "请先添加中转"; pause; return; fi
    local -a ports=() types=(); local i=1 p
    echo ""; echo "选择要绑定的节点:"
    for p in "${!NODE_HY2_PASSWORD[@]}"; do echo " [$i] hy2 端口 $p"; ports+=("$p"); types+=(hy2); i=$((i+1)); done
    for p in "${!NODE_REALITY_UUID[@]}"; do echo " [$i] reality 端口 $p"; ports+=("$p"); types+=(reality); i=$((i+1)); done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do echo " [$i] vless-tls 端口 $p"; ports+=("$p"); types+=(vless-tls); i=$((i+1)); done
    for p in "${!NODE_SOCKS5_USER[@]}"; do echo " [$i] socks5 端口 $p"; ports+=("$p"); types+=(socks5); i=$((i+1)); done
    for p in "${!NODE_XHTTP_TLS_UUID[@]}"; do echo " [$i] xhttp-tls 端口 $p"; ports+=("$p"); types+=(xhttp-tls); i=$((i+1)); done
    for p in "${!NODE_XHTTP_REALITY_UUID[@]}"; do echo " [$i] xhttp-reality 端口 $p"; ports+=("$p"); types+=(xhttp-reality); i=$((i+1)); done
    if [ ${#ports[@]} -eq 0 ]; then warn "没有节点"; pause; return; fi
    local idx; read -rp "节点序号: " idx || return
    if ! [[ "$idx" =~ ^[0-9]+$ ]] || (( 10#$idx < 1 || 10#$idx > ${#ports[@]} )); then error "无效序号"; pause; return; fi
    local sel_port="${ports[$((10#$idx-1))]}" sel_type="${types[$((10#$idx-1))]}"
    local -a tags=(); local j=1 t
    echo ""; echo "可用中转:"
    for t in "${!RELAY_JSON[@]}"; do echo " [$j] ${RELAY_DESC[$t]}"; tags+=("$t"); j=$((j+1)); done
    local ri; read -rp "中转序号: " ri || return
    if ! [[ "$ri" =~ ^[0-9]+$ ]] || (( 10#$ri < 1 || 10#$ri > ${#tags[@]} )); then error "无效序号"; pause; return; fi
    local sel_tag="${tags[$((10#$ri-1))]}"
    case "$sel_type" in
        hy2) NODE_HY2_RELAY["$sel_port"]="$sel_tag" ;;
        reality) NODE_REALITY_RELAY["$sel_port"]="$sel_tag" ;;
        vless-tls) NODE_VLESS_TLS_RELAY["$sel_port"]="$sel_tag" ;;
        socks5) NODE_SOCKS5_RELAY["$sel_port"]="$sel_tag" ;;
        xhttp-tls) NODE_XHTTP_TLS_RELAY["$sel_port"]="$sel_tag" ;;
        xhttp-reality) NODE_XHTTP_REALITY_RELAY["$sel_port"]="$sel_tag" ;;
    esac
    success "已绑定: $sel_type 端口 $sel_port → ${RELAY_DESC[$sel_tag]}"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "路由重建失败"
    else
        error "保存 relays.conf 失败"
    fi
    pause
}

_relay_delete_ui() {
    if [ ${#RELAY_JSON[@]} -eq 0 ]; then warn "没有中转"; pause; return; fi
    local -a tags=(); local j=1 t
    echo ""
    for t in "${!RELAY_JSON[@]}"; do echo " [$j] ${RELAY_DESC[$t]} (tag: $t)"; tags+=("$t"); j=$((j+1)); done
    local di; read -rp "要删除的中转序号: " di || return
    if ! [[ "$di" =~ ^[0-9]+$ ]] || (( 10#$di < 1 || 10#$di > ${#tags[@]} )); then error "无效序号"; pause; return; fi
    local dt="${tags[$((10#$di-1))]}" yn
    read -rp "确认删除 ${RELAY_DESC[$dt]}? (y/N): " yn || return
    [[ "$yn" =~ ^[Yy]$ ]] || { info "已取消"; return; }
    unset "RELAY_JSON[$dt]" "RELAY_DESC[$dt]"
    local p
    for p in "${!NODE_HY2_RELAY[@]}"; do if [ "${NODE_HY2_RELAY[$p]}" == "$dt" ]; then unset "NODE_HY2_RELAY[$p]"; fi; done
    for p in "${!NODE_REALITY_RELAY[@]}"; do if [ "${NODE_REALITY_RELAY[$p]}" == "$dt" ]; then unset "NODE_REALITY_RELAY[$p]"; fi; done
    for p in "${!NODE_VLESS_TLS_RELAY[@]}"; do if [ "${NODE_VLESS_TLS_RELAY[$p]}" == "$dt" ]; then unset "NODE_VLESS_TLS_RELAY[$p]"; fi; done
    for p in "${!NODE_SOCKS5_RELAY[@]}"; do if [ "${NODE_SOCKS5_RELAY[$p]}" == "$dt" ]; then unset "NODE_SOCKS5_RELAY[$p]"; fi; done
    for p in "${!NODE_XHTTP_TLS_RELAY[@]}"; do if [ "${NODE_XHTTP_TLS_RELAY[$p]}" == "$dt" ]; then unset "NODE_XHTTP_TLS_RELAY[$p]"; fi; done
    for p in "${!NODE_XHTTP_REALITY_RELAY[@]}"; do if [ "${NODE_XHTTP_REALITY_RELAY[$p]}" == "$dt" ]; then unset "NODE_XHTTP_REALITY_RELAY[$p]"; fi; done
    # 清理引用该中转的域名分流规则
    local -a _kept=()
    local _r
    for _r in "${DOMAIN_ROUTES[@]}"; do
        if [[ "$_r" == *"|$dt" ]]; then continue; fi
        _kept+=("$_r")
    done
    DOMAIN_ROUTES=("${_kept[@]}")
    success "已删除中转 $dt"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "路由重建失败"
    else
        error "保存 relays.conf 失败"
    fi
    pause
}

# ============================================================================
# 节点信息菜单
# ============================================================================
node_info_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 节点信息与导入链接${NC}"
        echo "================================================"
        echo " 1. 显示所有节点详情与导入链接"
        echo " 2. 仅显示纯链接（方便复制）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-2]: " c || return
        case "$c" in
            1) display_and_store_config_info "all"; pause ;;
            2) show_all_node_links; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ============================================================================
# 主菜单
# ============================================================================
show_menu() {
    clear; print_header
    local ver="未安装"
    if [ -n "$XRAY_CMD" ] && [ -x "$XRAY_CMD" ]; then
        ver=$("$XRAY_CMD" version 2>/dev/null | head -1 | awk '{print $2}' || echo "未知")
    fi
    local node_cnt=$(( ${#NODE_HY2_PASSWORD[@]} + ${#NODE_REALITY_UUID[@]} + ${#NODE_VLESS_TLS_UUID[@]} + ${#NODE_SOCKS5_USER[@]} + ${#NODE_XHTTP_TLS_UUID[@]} + ${#NODE_XHTTP_REALITY_UUID[@]} ))
    echo -e "${BLUE}系统:${NC} ${OS_TYPE:-未检测} ${BLUE}内核:${NC} ${ver} ${BLUE}出站:${NC} $(_io_mode_label "$OUTBOUND_MODE") ${BLUE}节点数:${NC} ${node_cnt}"
    echo ""
    echo -e "${GREEN}${BOLD}━━━ 节点 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 1. 安装节点（Reality / VLESS-TLS / Hy2 / XHTTP-TLS / XHTTP-Reality / SOCKS5）"
    echo " 2. 节点信息与导入链接"
    echo " 3. 节点管理（删除 / 修改 / XHTTP下行 / Hy2跳跃）"
    echo -e "${YELLOW}${BOLD}━━━ 中转与网络 ━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 4. 中转管理（按端口绑定落地）"
    echo " 5. 网络设置（链接 IP / 出站 IP 模式）"
    echo -e "${CYAN}${BOLD}━━━ 服务与配置 ━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 6. 服务控制（启动/停止/重启/状态/日志）"
    echo " 7. 编辑配置文件（校验+重启+重载，失败可回滚）"
    echo -e "${MAGENTA}${BOLD}━━━ 系统 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 8. 系统维护（更新内核 / 清理 / 重载节点）"
    echo " 9. 卸载"
    echo ""
    echo " 0. 退出"
    echo -e "${MAGENTA}${BOLD}════════════════════════════════════════${NC}"
    local choice; read -rp "请输入选项 [0-9]: " choice || exit 0
    case "$choice" in
        1) install_node_menu ;;
        2) node_info_menu || true ;;
        3) node_manage_menu ;;
        4) relay_menu ;;
        5) network_menu ;;
        6) service_menu ;;
        7) manage_xray "edit_config" || true; echo ""; pause ;;
        8) maintenance_menu ;;
        9) uninstall_menu ;;
        0) exit 0 ;;
        *) error "无效选项，请输入 0 到 9。"; sleep 1 ;;
    esac
}

# ============================================================================
# 入口
# ============================================================================
main_entry() {
    check_root
    detect_system
    check_dependencies
    find_and_set_xray_cmd
    load_persistent_info
    load_relays_from_file
    sync_nodes_on_startup
    ensure_xr_shortcut
    while true; do show_menu; done
}

main_entry "$@"
exit 0
