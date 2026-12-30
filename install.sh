#!/bin/bash

# ============================================================================
# 支持: VLESS+Reality / VLESS+TLS(ws/grpc/httpupgrade+CDN) / Hysteria2 /
#       AnyTLS / SOCKS5 落地，多节点共存、中转分流、双栈
# 安全优先：本地化、输入校验、安全权限、无 pipe-to-bash、原子写配置
# 适配内核: sing-box >= 1.12（AnyTLS / 新版 DNS / domain_resolver）
# ============================================================================

set -euo pipefail
IFS=$' \t\n'

# --- Bash 版本要求（关联数组 + set -u 空数组展开需 >= 4.4）---
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "[ERROR] 需要 Bash >= 4.4（当前 ${BASH_VERSION}）。请升级 bash 或改用较新发行版。" >&2
    exit 1
fi

# --- 路径配置 ---
SINGBOX_INSTALL_PATH_EXPECTED="/usr/local/bin/sing-box"
SINGBOX_CONFIG_DIR="/usr/local/etc/sing-box"
SINGBOX_CONFIG_FILE="${SINGBOX_CONFIG_DIR}/config.json"
SINGBOX_SERVICE_FILE="/etc/systemd/system/sing-box.service"
PERSISTENT_INFO_FILE="${SINGBOX_CONFIG_DIR}/.last_singbox_script_info"
RELAY_FILE="${SINGBOX_CONFIG_DIR}/relays.conf"
# 二进制归属标记：仅本脚本安装的内核才允许在卸载时删除
SINGBOX_BIN_MARKER="${SINGBOX_CONFIG_DIR}/.sing-box-binary.by-script"

# 证书按端口隔离，避免多节点共享一张证书导致换 CN 时旧节点指纹失效
CERT_ROOT="/etc/sing-box/certs"
HY2_CERT_ROOT="${CERT_ROOT}/hy2"
VLESS_TLS_CERT_ROOT="${CERT_ROOT}/vless-tls"
ANYTLS_CERT_ROOT="${CERT_ROOT}/anytls"
ANYTLS_CA_DIR="${CERT_ROOT}/anytls/ca"
ANYTLS_CA_KEY="${ANYTLS_CA_DIR}/ca.key"
ANYTLS_CA_PEM="${ANYTLS_CA_DIR}/ca.pem"
# 兼容旧版共享证书目录（卸载时一并清理）
LEGACY_HYSTERIA_CERT_DIR="/etc/hysteria"
LEGACY_VLESS_TLS_CERT_DIR="/etc/sing-box/vless-tls"
LEGACY_ANYTLS_CERT_DIR="/etc/sing-box/anytls"

# --- 默认端口（可用环境变量覆盖；修改这里即生效）---
DEFAULT_REALITY_PORT="${DEFAULT_REALITY_PORT:-443}"
DEFAULT_HYSTERIA_PORT="${DEFAULT_HYSTERIA_PORT:-8443}"
DEFAULT_VLESS_TLS_PORT="${DEFAULT_VLESS_TLS_PORT:-2053}"
DEFAULT_ANYTLS_PORT="${DEFAULT_ANYTLS_PORT:-28128}"
DEFAULT_SOCKS5_PORT="${DEFAULT_SOCKS5_PORT:-52805}"
for _dp in DEFAULT_REALITY_PORT DEFAULT_HYSTERIA_PORT DEFAULT_VLESS_TLS_PORT DEFAULT_ANYTLS_PORT DEFAULT_SOCKS5_PORT; do
    [[ "${!_dp}" =~ ^[1-9][0-9]{0,4}$ ]] && (( ${!_dp} <= 65535 )) || printf -v "$_dp" '%s' "443"
done
unset _dp
DEFAULT_HYSTERIA_MASQUERADE_CN="www.washington.edu"
DEFAULT_REALITY_SNI="www.washington.edu"

# Hysteria2 带宽：留空则不写 up/down_mbps，启用 BBR 自适应（推荐）
HY2_UP_MBPS="${HY2_UP_MBPS:-}"
HY2_DOWN_MBPS="${HY2_DOWN_MBPS:-}"

SINGBOX_CMD=""
LAST_SERVER_IP4=""
LAST_SERVER_IP6=""
LINK_IP_MODE="4"
OUTBOUND_MODE="${OUTBOUND_MODE:-both}"
case "$OUTBOUND_MODE" in v4|v6|both) ;; *) OUTBOUND_MODE="both" ;; esac

# 安装过程临时变量
LAST_HY2_PORT=""
LAST_HY2_PASSWORD=""
LAST_HY2_OBFS_PASSWORD=""
LAST_HY2_MASQUERADE_CN=""
LAST_REALITY_PORT=""
LAST_REALITY_UUID=""
LAST_REALITY_PUBLIC_KEY=""
LAST_REALITY_SNI=""
LAST_REALITY_SHORT_ID=""
LAST_REALITY_FINGERPRINT="chrome"
TEMP_REALITY_PRIVATE_KEY=""

# --- 多节点持久化（关联数组：key=端口号）---
declare -A NODE_HY2_PASSWORD=() NODE_HY2_OBFS=() NODE_HY2_SNI=()
declare -A NODE_HY2_HOP=()
declare -A NODE_REALITY_UUID=() NODE_REALITY_PUBLIC_KEY=() NODE_REALITY_SNI=()
declare -A NODE_REALITY_SHORT_ID=() NODE_REALITY_FP=()
declare -A NODE_VLESS_TLS_UUID=() NODE_VLESS_TLS_TYPE=() NODE_VLESS_TLS_SNI=()
declare -A NODE_VLESS_TLS_PATH=() NODE_VLESS_TLS_SVC=() NODE_VLESS_TLS_CDN=()
declare -A NODE_SOCKS5_USER=() NODE_SOCKS5_PASS=()
declare -A NODE_ANYTLS_PASSWORD=() NODE_ANYTLS_SNI=()
# 中转绑定
declare -A NODE_HY2_RELAY=() NODE_REALITY_RELAY=() NODE_VLESS_TLS_RELAY=()
declare -A NODE_SOCKS5_RELAY=() NODE_ANYTLS_RELAY=()
declare -A RELAY_JSON=() RELAY_DESC=()
declare -a DOMAIN_ROUTES=()

# --- 颜色 ---
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'
# 非 TTY 环境（cron / pipe）降级颜色为无，避免输出控制字符
if [ ! -t 1 ]; then RED=''; GREEN=''; YELLOW=''; BLUE=''; MAGENTA=''; CYAN=''; BOLD=''; NC=''; fi
info()    { printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "$1"; }
warn()    { printf '%b[WARN]%b %s\n' "$YELLOW" "$NC" "$1"; }
error()   { printf '%b[ERROR]%b %s\n' "$RED" "$NC" "$1"; }
success() { printf '%b[OK]%b %s\n' "$GREEN" "$NC" "$1"; }
print_header() {
    echo -e "${MAGENTA}${BOLD}================================================${NC}"
    echo -e "${CYAN}${BOLD}        Sing-Box 多协议管理脚本        ${NC}"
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
# IPv6 语法校验（仅 hex 与冒号，至多一个 ::，每组 <=4 位，组数 <=8）
is_ipv6_syntax() {
    local ip="$1"
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" == "::" ]] && return 0
    # 至少一个非空分组（排除 ":" 这类全空输入）
    [[ -n "${ip//:/}" ]] || return 1
    # 单冒号开头/结尾非法（:: 双冒号由 ndbl 统计单独放行）
    [[ "$ip" =~ ^:[^:] || "$ip" =~ [^:]:$ ]] && return 1
    [[ "$ip" == *:::* ]] && return 1
    # 统计 :: 出现次数（用非 hex 字符做标记，拦分离的双 ::）
    local marked="${ip//::/X}"
    local noX="${marked//X/}"
    local ndbl=$(( ${#marked} - ${#noX} ))
    (( ndbl <= 1 )) || return 1
    local rest="${ip//::/:}"
    local g gcount
    local IFS=':'
    # 有 :: 时显式非空段 <=7（:: 至少代表一组）；无 :: 时必须恰好 8 组
    if (( ndbl == 1 )); then
        gcount=0
        for g in $rest; do [[ -n "$g" ]] && gcount=$((gcount+1)); done
        (( gcount <= 7 )) || return 1
    else
        local n="${rest//[^:]/}"
        local groups=$(( ${#n} + 1 ))
        (( groups == 8 )) || return 1
    fi
    for g in $rest; do [[ -z "$g" ]] && continue; [[ "$g" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1; done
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
        p="$_vg"; while (( ${#p} < 4 )); do p="0$p"; done
        printf '%s ' "$p"
    done
}
is_public_ipv6() {
    # 先转小写：内核/输入可能给大写 hex（FE80::1），不归一会让保留前缀匹配漏过
    local ip="${1,,}"
    is_ipv6_syntax "$ip" || return 1
    local -a _vg
    read -ra _vg <<< "$(_ipv6_expand_groups "$ip")"
    [[ "${_vg[0]}" =~ ^[23] ]] || return 1                                  # 仅 2000::/3 全球单播
    [[ "${_vg[0]}" == 00* ]] && return 1                                  # 0000::/8 保留（含 :: / ::1 / ::ffff: 映射）
    [[ "${_vg[0]}" =~ ^fe[89ab][0-9a-f]$ ]] && return 1                      # fe80::/10 链路本地
    [[ "${_vg[0]}" =~ ^fe[c-f][0-9a-f]$ ]] && return 1                      # fec0::/10 站点本地（RFC 3879）
    [[ "${_vg[0]}" == fc* || "${_vg[0]}" == fd* ]] && return 1                 # fc00::/7 ULA
    [[ "${_vg[0]}" == ff* ]] && return 1                                     # ff00::/8 组播
    [[ "${_vg[0]}" == "0100" && "${_vg[1]}" == "0000" && "${_vg[2]}" == "0000" && "${_vg[3]}" == "0000" ]] && return 1  # 100::/64 discard
    [[ "${_vg[0]}" == "2001" && "${_vg[1]}" == "0db8" ]] && return 1           # 2001:db8::/32 文档
    [[ "${_vg[0]}" == "2002" ]] && return 1                                  # 2002::/16 6to4
    [[ "${_vg[0]}" == "2001" && "${_vg[1]}" == "0000" ]] && return 1         # 2001:0::/32 Teredo (RFC 4380, deprecated)
    [[ "${_vg[0]}" == "3fff" ]] && return 1                                  # 3fff::/20 文档
    [[ "${_vg[0]}" == "0064" && "${_vg[1]}" == "ff9b" ]] && return 1           # 64:ff9b::/96 NAT64
    return 0
}
is_ipv6() { [[ "$1" == *:* ]]; }
is_valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
is_valid_domain() {
    local d="$1"
    [[ -n "$d" && "$d" == *.* ]] || return 1
    (( ${#d} <= 253 )) || return 1
    [[ "$d" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]] || return 1
    [[ "${d##*.}" =~ ^[0-9]+$ ]] && return 1
    return 0
}
# IP 或 CIDR 合法性（供域名分流 ip_cidr 值校验）：v4 八位组 ≤255、掩码 0-32；v6 掩码 0-128
is_valid_ip_cidr() {
    local v="$1" ip="${1%/*}" mask="${1#*/}"
    if [[ "$v" == */* ]]; then
        [[ "$mask" =~ ^[0-9]{1,3}$ ]] || return 1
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
# 用户自定义密码安全字符集：排除会破坏持久化/URI 的字符（双引号、单引号、反斜杠、竖线、空白）
is_safe_secret() { local re='^[^"\\|#[:space:]]+$'; (( ${#1} <= 256 )) && [[ "$1" != *"'"* && "$1" =~ $re ]]; }
format_host_for_uri() { if is_ipv6 "$1"; then echo "[$1]"; else echo "$1"; fi; }
url_encode() {
    # 以字节为单位迭代：LC_ALL=C 让 ${#s}/子串按单字节计数，避免多字节 UTF-8 字符被拆坏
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
    # 逐字符扫描：畸形 % 原样保留且不阻断后续合法 %XX 解码
    # %00-%1F / %7F 控制字符拒绝还原（原样保留）；+ 不转空格（base64/密码字面 +）
    local LC_ALL=C s="$1" out="" i c hex dec
    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"
        if [[ "$c" == "%" && "${s:i+1:2}" =~ ^[0-9A-Fa-f]{2}$ ]]; then
            hex="${s:i+1:2}"; dec=$((16#$hex))
            if (( dec < 32 || dec == 127 )); then
                out+="%${hex}"
            else
                out+=$(printf "\\x${hex}")
            fi
            i=$((i+2))
        else
            out+="$c"
        fi
    done
    printf '%s' "$out"
}

# ============================================================================
# 密码学辅助（无 xxd 依赖）
# ============================================================================
hex2bin() { local h="$1" out="" i; [[ "$h" =~ ^[0-9A-Fa-f]*$ ]] && (( ${#h} % 2 == 0 )) || { printf '%s' ''; return 1; }; for ((i=0; i<${#h}; i+=2)); do out+="\\x${h:i:2}"; done; printf '%b' "$out"; }
bin2hex() { od -An -tx1 | tr -d ' \n'; }
# 由 Reality 私钥(base64url X25519 种子)推导公钥，用于持久化丢失后恢复
# 注意：X25519 DER 编码在 OpenSSL 1.1.1 与 3.x 之间可能不同。
# 若推导失败，不影响核心功能（仅导入链接缺少 pbk 参数），用户可手动补充。
reality_pubkey_from_private() {
    local priv="$1" b64 rawhex pad der pubhex
    b64="${priv//-/+}"; b64="${b64//_//}"
    pad=$(( (4 - ${#b64} % 4) % 4 ))
    (( pad > 0 )) && b64="$b64$(printf '%*s' "$pad" '' | tr ' ' '=')"
    rawhex=$(printf '%s' "$b64" | base64 -d 2>/dev/null | bin2hex) || return 1
    [[ ${#rawhex} -eq 64 ]] || return 1
    der="302e020100300506032b656e04220420${rawhex}"
    pubhex=$(hex2bin "$der" | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | bin2hex) || return 1
    pubhex="${pubhex: -64}"
    [[ ${#pubhex} -eq 64 ]] || return 1
    hex2bin "$pubhex" | base64 | tr '+/' '-_' | tr -d '='
}
# 整证书 DER 的 SHA-256（hex）—— Hysteria2 官方 pinSHA256 用 hex
cert_fp_hex() { [ -f "$1" ] || return 1; openssl x509 -in "$1" -outform DER 2>/dev/null | openssl dgst -sha256 -binary | bin2hex; }
# 公钥 SPKI 的 SHA-256（base64）—— sing-box certificate_public_key_sha256 用 base64
cert_spki_b64() { [ -f "$1" ] || return 1; openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 -binary | base64; }
# 从配置文件按 tag 取节点证书路径
node_cert_path() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { echo ""; return; }
    jq -r --arg t "$1" '.inbounds[]? | select(.tag==$t) | .tls.certificate_path // empty' "$SINGBOX_CONFIG_FILE" 2>/dev/null | head -1
}

# ============================================================================
# 端口 / 域名 / 密码 交互
# ============================================================================
is_port_in_use() {
    local port="$1" proto="${2:-both}" flag="-tuln"
    case "$proto" in udp) flag="-uln" ;; tcp) flag="-tln" ;; esac
    if command -v ss &>/dev/null; then
        # 让 ss 自己按端口过滤：单协议 5 列 / 双协议 6 列(多 Netid)，固定 awk 列号在双协议下会取错
        # 用 awk 读完整输出：grep -q 提前退出会让 ss 收到 SIGPIPE，pipefail 下误判端口空闲
        ss -H $flag "sport = :$port" 2>/dev/null | awk 'NF{f=1} END{exit !f}' && return 0
        return 1
    fi
    if command -v netstat &>/dev/null; then
        netstat $flag 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {f=1} END{exit !f}' && return 0
    fi
    return 1
}
get_port_process() {
    local port="$1" proto="${2:-both}" flag="-tulnp" proc=""
    # 从 ss/netstat 输出中提取进程名，格式依赖: ss "users:((\\"prog\",pid=\",fd=\")"
    case "$proto" in udp) flag="-ulnp" ;; tcp) flag="-tlnp" ;; esac
    if command -v ss &>/dev/null; then
        proc=$(ss -H $flag "sport = :$port" 2>/dev/null | head -1 \
            | grep -oE 'users:\(\("[^"]+' | sed 's|users:(("||' || true)
    fi
    if [ -z "$proc" ] && command -v netstat &>/dev/null; then
        local nflag="-tulnp"
        case "$proto" in udp) nflag="-ulnp" ;; tcp) nflag="-tlnp" ;; esac
        proc=$(netstat $nflag 2>/dev/null | awk -v p=":$port" '$4 ~ p"$"' | head -1 \
            | awk '{print $NF}' | sed 's|.*/||' || true)
    fi
    echo "$proc"
}
# 检查 config.json 中是否已有节点占用该端口（服务停止时 ss 查不到，需查配置）
_port_used_in_config() {
    local port="$1" proto="${2:-both}" t x
    [ -f "$SINGBOX_CONFIG_FILE" ] || return 1
    t=$(jq -r --argjson p "$port" '.inbounds[]? | select(.listen_port==$p) | .type // empty' "$SINGBOX_CONFIG_FILE" 2>/dev/null) || return 1
    for x in $t; do
        case "$x" in
            hysteria2|tuic) [ "$proto" != "tcp" ] && return 0 ;;
            socks) return 0 ;;
            *) [ "$proto" != "udp" ] && return 0 ;;
        esac
    done
    return 1
}
prompt_port() {
    local msg="$1" def="$2" var="$3" proto="${4:-both}" input
    [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    while true; do
        read -rp "${msg} (默认: ${def}): " input || return 1
        input="${input:-$def}"
        if ! is_valid_port "$input"; then warn "端口号必须是 1-65535 之间的整数。"; continue; fi
        if is_port_in_use "$input" "$proto"; then
            local proc; proc=$(get_port_process "$input" "$proto")
            if [[ "$proc" == *sing-box* ]]; then
                warn "端口 ${input} 已被现有 sing-box 节点占用，请换一个端口。"
                info "如需复用此端口，请先用「删除节点」移除该端口的节点。"
            elif [ -n "$proc" ]; then
                warn "端口 ${input} 已被进程 '${proc}' 占用，请换一个端口。"
            else
                warn "端口 ${input} 已被占用（进程未知，可能无权限查看），请换一个端口。"
            fi
            continue
        fi
        if [[ "$proto" == "udp" || "$proto" == "both" ]] && _port_in_hop_range "$input"; then
            warn "端口 ${input} 落在已有 HY2 跳跃段内，UDP 流量会被重定向劫持，请换一个端口。"
            continue
        fi
        if _port_used_in_config "$input" "$proto"; then
            warn "端口 ${input} 已被配置文件中现有节点占用（服务可能未运行），请换一个端口。"
            info "如需复用此端口，请先用「删除节点」移除该端口的节点。"
            continue
        fi
        printf -v "$var" '%s' "$input"; break
    done
}
prompt_domain() {
    local msg="$1" def="$2" var="$3" input
    [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    while true; do
        read -rp "${msg} (默认: ${def}): " input || return 1
        input="${input:-$def}"
        if is_valid_domain "$input"; then printf -v "$var" '%s' "$input"; break
        else warn "请输入有效的域名。"; fi
    done
}
# 读取用户自定义密码（留空自动生成）；校验安全字符集
prompt_secret() {
    local msg="$1" var="$2" gen_bytes="${3:-16}" input
    [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    while true; do
        read -rsp "${msg} [留空自动生成，输入不回显]: " input || return 1
        echo ""
        if [ -z "$input" ]; then input=$(openssl rand -hex "$gen_bytes"); info "已生成随机密码（将在节点信息中展示）。"; fi
        if ! is_safe_secret "$input"; then
            warn "密码不能包含空格、单引号、双引号、反斜杠或竖线 |，请重新输入。"; continue
        fi
        if (( ${#input} < 12 )); then
            local _weak
            read -rp "密码长度不足 12 位，公网暴露有被爆破风险。仍要使用? (y/N): " _weak || _weak="n"
            [[ "$_weak" =~ ^[Yy]$ ]] || continue
        fi
        printf -v "$var" '%s' "$input"; break
    done
}

# ============================================================================
# sb 快捷命令（路径加引号，兼容含空格路径）
# ============================================================================
install_script_shortcut() {
    local dir name src shortcut="/usr/local/bin/sb" legacy="/usr/local/bin/install.sh"
    dir=$(cd "$(dirname "$0")" && pwd); name=$(basename "$0"); src="${dir}/${name}"
    src=$(readlink -f "$src" 2>/dev/null || echo "$src")
    if [ "$src" == "$shortcut" ] || [ "$src" == "/usr/local/lib/sing-box-manager/sing-box-manager.sh" ]; then
        warn "不能以 sb 快捷命令自身为安装源（会造成自调用循环）。请运行原始脚本文件。"
        return 1
    fi
    if [[ "$name" == "bash" || "$src" == "/dev/fd/"* || ! -f "$src" ]]; then
        warn "检测到脚本通过 pipe 或临时方式运行，无法创建 sb 快捷命令。"
        info "如需 sb 快捷命令，请先下载脚本文件到本地再执行。"
        return 1
    fi
    # 仅当确认是本脚本的历史副本时才清理，避免误删无关同名文件
    if [ -f "$legacy" ] && [ "$legacy" != "$src" ] && grep -q "Sing-Box 多协议管理脚本" "$legacy" 2>/dev/null; then
        info "清理历史副本 ${legacy}"; rm -f "$legacy" 2>/dev/null || true
    fi
    if ! grep -q "Sing-Box 多协议管理脚本" "$src" 2>/dev/null; then
        warn "源文件未包含本脚本标记，拒绝安装为 sb 快捷命令。"
        return 1
    fi
    # sb 经 sudo 执行：指向 root 拥有的受保护副本，避免脚本在用户可写目录被篡改后提权
    local pdir="/usr/local/lib/sing-box-manager"
    local protected="${pdir}/sing-box-manager.sh"
    mkdir -p "$pdir" || return 1; chmod 755 "$pdir" || return 1
    [ -L "$protected" ] && rm -f "$protected"
    [ -L "$shortcut" ] && rm -f "$shortcut"
    if [ "$src" != "$protected" ]; then
        local _stmp; _stmp=$(mktemp "${pdir}/.manager.XXXXXX") || return 1
        if ! cp -f "$src" "$_stmp" || ! chmod 755 "$_stmp" || ! mv -f "$_stmp" "$protected"; then
            rm -f "$_stmp"; error "写入受保护副本失败。"; return 1
        fi
    fi
    if ! chown root:root "$pdir" "$protected" 2>/dev/null; then
        error "无法将受保护副本设为 root 所有，已中止 sb 安装（防提权篡改）。"
        return 1
    fi
    chmod 755 "$protected"
    local quoted="'${protected//\'/\'\\\'\'}'"
    info "安装快捷命令 sb，指向受保护副本: ${protected}"
    local _btmp; _btmp=$(mktemp "/usr/local/bin/.sb.XXXXXX") || return 1
    if command -v sudo &>/dev/null; then
        printf '#!/bin/bash\nexec sudo bash %s "$@"\n' "$quoted" > "$_btmp"
    else
        warn "未检测到 sudo，sb 将直接以 root 运行"
        printf '#!/bin/bash\nexec bash %s "$@"\n' "$quoted" > "$_btmp"
    fi
    chmod 755 "$_btmp"
    chown root:root "$_btmp" 2>/dev/null || { rm -f "$_btmp"; error "无法将 sb 设为 root 所有，已中止。"; return 1; }
    mv -f "$_btmp" "$shortcut" || { rm -f "$_btmp"; return 1; }
    success "快捷命令 sb 安装完成，之后可直接输入 sb 进入菜单。"
}
ensure_sb_shortcut() {
    local sb="/usr/local/bin/sb" sp protected="/usr/local/lib/sing-box-manager/sing-box-manager.sh"
    sp=$(readlink -f "$0" 2>/dev/null || echo "$0")
    [[ "$sp" == "/dev/fd/"* || "$sp" == "-" || "$sp" == "$sb" ]] && return 0
    [ -f "$sp" ] || return 0
    if [ -x "$sb" ]; then
        local line target
        line=$(grep -m1 '^exec ' "$sb" 2>/dev/null || true)
        target=$(printf '%s' "$line" | sed -n "s/.*bash '\(.*\)'.*/\1/p")
        # 指向受保护副本且内容与当前脚本一致才跳过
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
    [ -f "$PERSISTENT_INFO_FILE" ] || { info "未找到持久化配置信息文件。"; return; }
    local key value
    while IFS='=' read -r key value || [ -n "$key" ]; do
        value="${value%$'\r'}"
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        # 只剥离成对包裹引号，避免吞掉值本身的首尾单引号（历史 bug：abc' 被还原成 abc）
        if (( ${#value} >= 2 )) && [[ "$value" == \"*\" ]]; then value="${value:1:${#value}-2}"
        elif (( ${#value} >= 2 )) && [[ "$value" == \'*\' ]]; then value="${value:1:${#value}-2}"
        fi
        case "$key" in
            LAST_SERVER_IP4) is_public_ipv4 "$value" && LAST_SERVER_IP4="$value" ;;
            LAST_SERVER_IP6) is_public_ipv6 "$value" && LAST_SERVER_IP6="$value" ;;
            LINK_IP_MODE) LINK_IP_MODE="$value" ;;
            OUTBOUND_MODE) OUTBOUND_MODE="$value" ;;
            NODE_HY2_*)
                local r="${key#NODE_HY2_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    PASSWORD) NODE_HY2_PASSWORD["$p"]="$value" ;;
                    OBFS) NODE_HY2_OBFS["$p"]="$value" ;;
                    HOP) NODE_HY2_HOP["$p"]="$value" ;;
                    SNI) NODE_HY2_SNI["$p"]="$value" ;;
                esac ;;
            NODE_REALITY_*)
                local r="${key#NODE_REALITY_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    UUID) NODE_REALITY_UUID["$p"]="$value" ;;
                    PUBLIC_KEY) NODE_REALITY_PUBLIC_KEY["$p"]="$value" ;;
                    SNI) NODE_REALITY_SNI["$p"]="$value" ;;
                    SHORT_ID) NODE_REALITY_SHORT_ID["$p"]="$value" ;;
                    FP) NODE_REALITY_FP["$p"]="$value" ;;
                esac ;;
            NODE_VLESS_TLS_*)
                local r="${key#NODE_VLESS_TLS_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    UUID) NODE_VLESS_TLS_UUID["$p"]="$value" ;;
                    TYPE) NODE_VLESS_TLS_TYPE["$p"]="$value" ;;
                    SNI) NODE_VLESS_TLS_SNI["$p"]="$value" ;;
                    PATH) NODE_VLESS_TLS_PATH["$p"]="$value" ;;
                    SVC) NODE_VLESS_TLS_SVC["$p"]="$value" ;;
                    CDN) NODE_VLESS_TLS_CDN["$p"]="$value" ;;
                esac ;;
            NODE_SOCKS5_*)
                local r="${key#NODE_SOCKS5_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    USER) NODE_SOCKS5_USER["$p"]="$value" ;;
                    PASS) NODE_SOCKS5_PASS["$p"]="$value" ;;
                esac ;;
            NODE_ANYTLS_*)
                local r="${key#NODE_ANYTLS_}"; local p="${r%%_*}"; local f="${r#*_}"
                is_valid_port "$p" || continue
                case "$f" in
                    PASSWORD) NODE_ANYTLS_PASSWORD["$p"]="$value" ;;
                    SNI) NODE_ANYTLS_SNI["$p"]="$value" ;;
                esac ;;
        esac
    done < "$PERSISTENT_INFO_FILE"
    case "$OUTBOUND_MODE" in v4|v6|both) ;; *) OUTBOUND_MODE="both" ;; esac
    case "$LINK_IP_MODE" in 4|6|both) ;; *) LINK_IP_MODE="4" ;; esac
    # HOP 值校验：畸形值会在 iptables 算术中触发 unbound/误操作，加载时剔除
    local _hp _hv
    for _hp in "${!NODE_HY2_HOP[@]}"; do
        _hv="${NODE_HY2_HOP[$_hp]:-}"
        if [[ ! "$_hv" =~ ^[0-9]+:[0-9]+$ ]] || ! is_valid_port "${_hv%%:*}" || ! is_valid_port "${_hv##*:}" || (( 10#${_hv%%:*} >= 10#${_hv##*:} )); then
            warn "忽略畸形的 HY2 跳跃范围（端口 ${_hp}: ${_hv}）"
            unset 'NODE_HY2_HOP[$_hp]'
        fi
    done
    success "配置信息加载完成。"
}
save_persistent_info() {
    local _pdir _ptmp _arr _k _v
    _pdir=$(dirname "$PERSISTENT_INFO_FILE")
    mkdir -p "$_pdir" || return 1
    chmod 700 "$_pdir" 2>/dev/null || true
    for _v in "$LAST_SERVER_IP4" "$LAST_SERVER_IP6" "$LINK_IP_MODE" "$OUTBOUND_MODE"; do
        if [[ "$_v" == *'"'* || "$_v" == *$'\n'* || "$_v" =~ [[:cntrl:]] ]]; then
            error "持久化值含非法字符，已拒绝保存。"; return 1
        fi
    done
    for _arr in NODE_HY2_PASSWORD NODE_HY2_OBFS NODE_HY2_SNI NODE_HY2_HOP NODE_REALITY_UUID NODE_REALITY_PUBLIC_KEY NODE_REALITY_SNI NODE_REALITY_SHORT_ID NODE_REALITY_FP NODE_VLESS_TLS_UUID NODE_VLESS_TLS_TYPE NODE_VLESS_TLS_SNI NODE_VLESS_TLS_PATH NODE_VLESS_TLS_SVC NODE_VLESS_TLS_CDN NODE_SOCKS5_USER NODE_SOCKS5_PASS NODE_ANYTLS_PASSWORD NODE_ANYTLS_SNI; do
        local -n _ref="$_arr"
        for _k in "${!_ref[@]}"; do
            _v="${_ref[$_k]:-}"
            if [[ "$_v" == *'"'* || "$_v" == *$'\n'* || "$_v" =~ [[:cntrl:]] ]]; then
                error "持久化值含非法字符（${_arr}[${_k}]），已拒绝保存。"; return 1
            fi
        done
    done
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
                if [ -n "${NODE_HY2_HOP[$p]:-}" ]; then
                    echo "NODE_HY2_${p}_HOP=\"${NODE_HY2_HOP[$p]}\""
                fi
            done
            for p in "${!NODE_REALITY_UUID[@]}"; do
                echo "NODE_REALITY_${p}_UUID=\"${NODE_REALITY_UUID[$p]}\""
                echo "NODE_REALITY_${p}_PUBLIC_KEY=\"${NODE_REALITY_PUBLIC_KEY[$p]:-}\""
                echo "NODE_REALITY_${p}_SNI=\"${NODE_REALITY_SNI[$p]:-}\""
                echo "NODE_REALITY_${p}_SHORT_ID=\"${NODE_REALITY_SHORT_ID[$p]:-}\""
                echo "NODE_REALITY_${p}_FP=\"${NODE_REALITY_FP[$p]:-chrome}\""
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
            for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
                echo "NODE_ANYTLS_${p}_PASSWORD=\"${NODE_ANYTLS_PASSWORD[$p]}\""
                echo "NODE_ANYTLS_${p}_SNI=\"${NODE_ANYTLS_SNI[$p]:-}\""
            done
            echo "# end"
        } > "$_ptmp"
    ) || { rm -f "$_ptmp" 2>/dev/null || true; return 1; }
    chmod 600 "$_ptmp" 2>/dev/null || true
    mv -f "$_ptmp" "$PERSISTENT_INFO_FILE" || { rm -f "$_ptmp" 2>/dev/null || true; return 1; }
    sync -f "$PERSISTENT_INFO_FILE" 2>/dev/null || true
}
check_root() {
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        error "此脚本需要 root 权限运行。请使用 'sudo bash $0'"; exit 1
    fi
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
        elif command -v yum &>/dev/null; then PKG_MGR="yum"; fi
    elif command -v rc-service &>/dev/null; then
        OS_TYPE="openrc"; INIT_SYSTEM="openrc"
        if command -v apk &>/dev/null; then PKG_MGR="apk"
        elif command -v apt-get &>/dev/null; then PKG_MGR="apt"
        elif command -v dnf &>/dev/null; then PKG_MGR="dnf"
        elif command -v yum &>/dev/null; then PKG_MGR="yum"; fi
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
            apk add --no-cache "${need[@]}" 2>/dev/null || apk add --no-cache bash curl jq openssl ca-certificates iproute2 || { error "Alpine 基础依赖安装失败，请检查网络/apk 源后重试。"; exit 1; }
        fi
    fi
    info "系统: $OS_TYPE | 包管理器: $PKG_MGR | 初始化: $INIT_SYSTEM"
}
svc_start()   { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service sing-box start; else $SVC_SYSTEMCTL start sing-box; fi; }
svc_stop()    { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service sing-box stop; else $SVC_SYSTEMCTL stop sing-box; fi; }
svc_restart() { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service sing-box restart; else $SVC_SYSTEMCTL restart sing-box; fi; }
svc_status()  { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service sing-box status; else $SVC_SYSTEMCTL status sing-box --no-pager -l; fi; }
svc_is_active() { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-service sing-box status &>/dev/null; else $SVC_SYSTEMCTL is-active --quiet sing-box; fi; }
svc_enable()  { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-update add sing-box default &>/dev/null; else $SVC_SYSTEMCTL enable sing-box &>/dev/null; fi; }
svc_disable() { if [ "$INIT_SYSTEM" == "openrc" ]; then rc-update del sing-box default &>/dev/null; else $SVC_SYSTEMCTL disable sing-box &>/dev/null; fi; }
svc_daemon_reload() { if [ "$INIT_SYSTEM" == "openrc" ]; then true; else $SVC_SYSTEMCTL daemon-reload; fi; }
svc_log_tail() {
    local n="${1:-20}"
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        logread 2>/dev/null | grep -i sing-box | tail -n "$n" || tail -n "$n" /var/log/messages 2>/dev/null || true
    else
        $SVC_JOURNALCTL -u sing-box -n "$n" --no-pager 2>/dev/null || true
    fi
    return 0
}
svc_log_follow() {
    local n="${1:-50}"
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        if [ -f /var/log/messages ]; then tail -f /var/log/messages
        elif [ -f /var/log/syslog ]; then tail -f /var/log/syslog
        else logread -f 2>/dev/null || echo "无法查看日志（检查 syslog/syslogd）"; fi
    else $SVC_JOURNALCTL -u sing-box -f --no-pager -n "$n"; fi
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
    if [ "$PKG_MGR" == "apk" ]; then apk add --no-cache "$real" || return 1
    elif [ "$PKG_MGR" == "apt" ]; then
        apt-get update -y >/dev/null 2>&1 || warn "apt-get update 失败，继续尝试安装..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y "$real" || return 1
    elif [ "$PKG_MGR" == "dnf" ]; then dnf install -y "$real" || return 1
    elif [ "$PKG_MGR" == "yum" ]; then yum install -y "$real" || return 1
    else error "未识别的包管理器，请手动安装 '${friendly}'。"; return 1; fi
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
    if ! command -v ss &>/dev/null && ! command -v netstat &>/dev/null; then
        warn "未找到 ss/netstat（iproute2），端口占用检测将仅依据配置文件，外部进程冲突可能漏检。"
    fi
    success "核心依赖检查通过。"
}
check_and_prepare_qrencode() {
    command -v qrencode &>/dev/null && return 0
    attempt_install_package "qrencode" "二维码生成工具(qrencode)" && return 0
    warn "未安装 qrencode，将无法生成二维码。"; return 1
}
find_and_set_singbox_cmd() {
    if [ -f "$SINGBOX_INSTALL_PATH_EXPECTED" ] && [ -x "$SINGBOX_INSTALL_PATH_EXPECTED" ]; then SINGBOX_CMD="$SINGBOX_INSTALL_PATH_EXPECTED"
    elif command -v sing-box &>/dev/null && [ -f "$(command -v sing-box)" ]; then SINGBOX_CMD=$(command -v sing-box)
    else SINGBOX_CMD=""; fi
    if [ -n "$SINGBOX_CMD" ]; then info "Sing-box 命令: $SINGBOX_CMD"; else warn "初始未找到 Sing-box 命令。"; fi
}
# 校验内核版本 >= 1.12（AnyTLS / 新 DNS 格式所需）
check_singbox_version() {
    [ -n "$SINGBOX_CMD" ] || return 0
    # 解析 sing-box version 输出的第 3 列（格式: "sing-box version 1.12.0"）
    # 若格式变化，v 为空时跳过检查（已有 warn 提示）
    local v major minor
    v=$("$SINGBOX_CMD" version 2>/dev/null | awk '{print $3}' | head -1) || v=""
    [ -n "$v" ] || return 0
    major="${v%%.*}"; minor="${v#*.}"; minor="${minor%%.*}"
    if [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]]; then
        if (( 10#$major < 1 || (10#$major == 1 && 10#$minor < 12) )); then
            warn "检测到 sing-box $v，低于 1.12。AnyTLS 与新版 DNS 格式需要 >= 1.12，建议用「更新内核」升级。"
        fi
    fi
    return 0
}

# ============================================================================
# IP 检测（本地优先，无外部服务依赖兜底）
# ============================================================================
get_server_ips() {
    local fb4="$LAST_SERVER_IP4" fb6="$LAST_SERVER_IP6"
    LAST_SERVER_IP4=""; LAST_SERVER_IP6=""
    if command -v ip &>/dev/null; then
        local v4 v6 ip _src
        _src=$(ip -o route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
        is_public_ipv4 "$_src" && LAST_SERVER_IP4="$_src"
        _src=$(ip -o -6 route get 2606:4700:4700::1111 2>/dev/null | sed -n 's/.* src \([0-9a-fA-F:]*\).*/\1/p' | head -1)
        is_public_ipv6 "$_src" && LAST_SERVER_IP6="$_src"
        v4=$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
        for ip in $v4; do is_public_ipv4 "$ip" && [ -z "$LAST_SERVER_IP4" ] && LAST_SERVER_IP4="$ip"; done
        v6=$(ip -o -6 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
        for ip in $v6; do is_public_ipv6 "$ip" && [ -z "$LAST_SERVER_IP6" ] && LAST_SERVER_IP6="$ip"; done
    fi
    if [ -z "$LAST_SERVER_IP4" ] || [ -z "$LAST_SERVER_IP6" ]; then
        local hips ip
        hips=$(hostname -I 2>/dev/null || true)
        for ip in $hips; do
            if [ -z "$LAST_SERVER_IP4" ] && is_public_ipv4 "$ip"; then LAST_SERVER_IP4="$ip"
            elif [ -z "$LAST_SERVER_IP6" ] && is_public_ipv6 "$ip"; then LAST_SERVER_IP6="$ip"; fi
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
    [ -z "$LAST_SERVER_IP4" ] && [ -n "$fb4" ] && is_public_ipv4 "$fb4" && { LAST_SERVER_IP4="$fb4"; warn "使用上次保存的 IPv4: $fb4"; }
    [ -z "$LAST_SERVER_IP6" ] && [ -n "$fb6" ] && is_public_ipv6 "$fb6" && { LAST_SERVER_IP6="$fb6"; warn "使用上次保存的 IPv6: $fb6"; }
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
        else error "IP 地址无效（不能是私有/保留地址）"; m=""; fi
    done
    return 0
}
choose_link_ip_mode() {
    echo "------------------------------------------------"
    echo "导入链接 IP 生成选项："
    if [ -n "$LAST_SERVER_IP4" ] && [ -n "$LAST_SERVER_IP6" ]; then
        echo " 1) 仅 IPv4（默认）  2) 仅 IPv6  3) 同时生成 v4+v6"
        local sel; read -rp "请选择 [1-3]（默认 1）: " sel || sel=""
        case "$sel" in 2) LINK_IP_MODE="6" ;; 3) LINK_IP_MODE="both" ;; *) LINK_IP_MODE="4" ;; esac
    elif [ -n "$LAST_SERVER_IP4" ]; then
        echo " 仅检测到 IPv4，将使用 IPv4。"; LINK_IP_MODE="4"
    elif [ -n "$LAST_SERVER_IP6" ]; then
        echo " 仅检测到 IPv6，将使用 IPv6。"; LINK_IP_MODE="6"
        warn "部分客户端对纯 IPv6 导入链接支持较差。"
    fi
    info "导入链接 IP 模式: $LINK_IP_MODE"
}
# 按 LINK_IP_MODE 输出可用 IP 列表（供链接生成统一消费）
link_ip_list() {
    if [[ "$LINK_IP_MODE" == "4" || "$LINK_IP_MODE" == "both" ]] && [ -n "$LAST_SERVER_IP4" ]; then echo "$LAST_SERVER_IP4"; fi
    if [[ "$LINK_IP_MODE" == "6" || "$LINK_IP_MODE" == "both" ]] && [ -n "$LAST_SERVER_IP6" ]; then echo "$LAST_SERVER_IP6"; fi
}
generate_random_password() { openssl rand -hex 16; }

# ============================================================================
# 内核安装（官方指导：默认稳定版，先下载后执行，无 pipe-to-bash）
# ============================================================================
install_singbox_core() {
    local force="${1:-false}"
    if [ "$force" != "true" ] && [ "$force" != "force" ] && { [ -x "$SINGBOX_INSTALL_PATH_EXPECTED" ] || command -v sing-box &>/dev/null; }; then
        info "Sing-box 已安装，跳过安装。"
        local drop_in="/etc/systemd/system/sing-box.service.d/10-donot_touch.conf"
        if [ -f "$drop_in" ] && [ ! -x "$SINGBOX_INSTALL_PATH_EXPECTED" ]; then
            local real; real=$(command -v sing-box 2>/dev/null || true)
            if [ -n "$real" ] && [ -x "$real" ]; then
                info "补齐 drop-in 期望路径: 从 ${real} 复制到 ${SINGBOX_INSTALL_PATH_EXPECTED}"
                [ -L "$SINGBOX_INSTALL_PATH_EXPECTED" ] && rm -f "$SINGBOX_INSTALL_PATH_EXPECTED"
                cp -f "$real" "$SINGBOX_INSTALL_PATH_EXPECTED"; chmod 755 "$SINGBOX_INSTALL_PATH_EXPECTED"
                mkdir -p "$SINGBOX_CONFIG_DIR"; printf '%s\n' "$SINGBOX_INSTALL_PATH_EXPECTED" > "$SINGBOX_BIN_MARKER"
            fi
        fi
        find_and_set_singbox_cmd
        [ -n "$SINGBOX_CMD" ] && info "当前版本: $("$SINGBOX_CMD" version 2>/dev/null | awk '{print $3}' | head -1)"
        check_singbox_version
        info "如需强制更新，请用「系统维护 → 更新内核」。"
        return 0
    fi
    info "正在安装/更新 Sing-box（官方稳定版）..."
    local url="https://sing-box.app/install.sh" tmp
    tmp=$(mktemp /tmp/.singbox-dl.XXXXXX)
    trap 'rm -f "$tmp"; trap - RETURN EXIT' RETURN
    trap 'rm -f "$tmp"' EXIT
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 60 --max-filesize 1048576 "$url" -o "$tmp"; then
        error "下载 Sing-box 官方安装脚本失败。"; return 1
    fi
    # 完整性校验：设置 SINGBOX_INSTALL_SHA256 可强制校验官方安装脚本哈希
    local got_sha want_sha
    if command -v sha256sum &>/dev/null; then got_sha=$(sha256sum "$tmp" | awk '{print $1}')
    else got_sha=$(openssl dgst -sha256 "$tmp" 2>/dev/null | awk '{print $NF}'); fi
    want_sha="${SINGBOX_INSTALL_SHA256:-}"; want_sha="${want_sha,,}"
    if [ -n "$want_sha" ]; then
        if [ "$got_sha" != "$want_sha" ]; then
            error "官方安装脚本 SHA256 校验失败，已中止执行。"
            error "  期望: $want_sha"
            error "  实际: $got_sha"
            return 1
        fi
        info "官方安装脚本 SHA256 校验通过: $got_sha"
    else
        warn "未设置 SINGBOX_INSTALL_SHA256，未校验完整性。"
        info "下载脚本 SHA256: ${got_sha:-获取失败}"
        info "如需强制校验，请设置 SINGBOX_INSTALL_SHA256=<hash> 后重试。"
        # 安全确认：执行远程脚本前要求用户确认（防供应链攻击）
        local _confirm
        read -rp "即将以 root 执行远程下载的脚本，确认执行? (y/N): " _confirm || _confirm="n"
        [[ "$_confirm" =~ ^[Yy]$ ]] || { error "已取消内核安装。"; rm -f "$tmp"; return 1; }
    fi
    info "官方安装脚本已下载，开始执行（稳定版）..."
    # 官方 install.sh 默认安装稳定版；如需测试版可设 SINGBOX_BETA=true
    local args=()
    [ "${SINGBOX_BETA:-false}" == "true" ] && args+=(--beta)
    if bash "$tmp" "${args[@]}"; then
        success "Sing-box 安装/更新成功。"
        find_and_set_singbox_cmd
        [ -n "$SINGBOX_CMD" ] || { error "安装后仍找不到 sing-box 命令，请检查 PATH。"; return 1; }
        mkdir -p "$SINGBOX_CONFIG_DIR"; printf '%s\n' "$SINGBOX_CMD" > "$SINGBOX_BIN_MARKER"
        check_singbox_version
    else
        error "Sing-box 安装失败。"; return 1
    fi
    return 0
}

# ============================================================================
# 证书生成（按端口隔离）
# ============================================================================
# 生成自签证书到指定路径（含 SAN，兼容现代客户端）
_make_self_signed() {
    local cn="$1" cert="$2" key="$3" days="${4:-3650}"
    is_valid_domain "$cn" || { error "证书 CN 不是合法域名: $cn"; return 1; }
    mkdir -p "$(dirname "$cert")" || return 1; chmod 700 "$(dirname "$cert")" || return 1
    umask 077
    openssl ecparam -genkey -name prime256v1 -out "$key" 2>/dev/null || { error "生成 EC 密钥失败 ($key): openssl ecparam 出错。"; return 1; }
    chmod 600 "$key"
    if ! openssl req -new -x509 -days "$days" -key "$key" -out "$cert" \
        -subj "/CN=${cn}" -addext "subjectAltName=DNS:${cn}" 2>/dev/null; then
        warn "OpenSSL 不支持 -addext，改用临时配置文件生成含 SAN 的证书..."
        # 回退路径也必须有 SAN：现代客户端(Go 1.15+)忽略 CN
        local ocfg; ocfg=$(mktemp /tmp/.singbox-ocfg.XXXXXX)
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
        openssl req -new -x509 -days "$days" -key "$key" -out "$cert" -config "$ocfg" -extensions v3 2>/dev/null || { rm -f "$ocfg"; error "生成证书失败 ($cert): openssl req 出错。"; return 1; }
        rm -f "$ocfg"
    fi
    chmod 600 "$cert"
}
# 证书可复用判定：CN 匹配 + 有 SAN + 未过期（30 天内到期也重生成）+ 证书公钥与私钥配对
_cert_reusable() {
    local cert="$1" key="$2" cn="$3" ecn cpub kpub
    [ -f "$cert" ] && [ -f "$key" ] || return 1
    ecn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p' || true)
    [ "$ecn" == "$cn" ] || return 1
    openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | grep -qE "DNS:${cn//./\\.}([,[:space:]]|$)" || return 1
    openssl x509 -in "$cert" -noout -checkend 2592000 >/dev/null 2>&1 || return 1
    cpub=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null) || return 1
    kpub=$(openssl pkey -in "$key" -pubout 2>/dev/null) || return 1
    [ -n "$cpub" ] && [ "$cpub" == "$kpub" ]
}
generate_hy2_cert() {
    local port="$1" cn="$2"
    is_valid_port "$port" || { error "证书端口无效: $port"; return 1; }
    is_valid_domain "$cn" || { error "证书 CN 不是合法域名: $cn"; return 1; }
    local dir="${HY2_CERT_ROOT}/${port}"
    local cert="${dir}/cert.pem" key="${dir}/private.key"
    if _cert_reusable "$cert" "$key" "$cn"; then
        info "复用 Hy2 端口 ${port} 现有证书 (CN=${cn})。"; return 0
    fi
    if [ -f "$cert" ] && [ -f "$key" ]; then
        info "Hy2 端口 ${port} 证书 CN 变化/缺少 SAN/已过期或临近到期/与私钥不配对，重新生成（仅影响本端口）。"
    fi
    info "为 Hysteria2 端口 ${port} 生成自签证书 (CN=${cn})..."
    _make_self_signed "$cn" "$cert" "$key" 3650 || { error "Hysteria2 证书生成失败。"; return 1; }
    success "证书: ${cert}"
}
generate_vless_tls_cert() {
    local port="$1" cn="$2"
    is_valid_port "$port" || { error "证书端口无效: $port"; return 1; }
    is_valid_domain "$cn" || { error "证书 CN 不是合法域名: $cn"; return 1; }
    local dir="${VLESS_TLS_CERT_ROOT}/${port}"
    local cert="${dir}/cert.pem" key="${dir}/private.key"
    if _cert_reusable "$cert" "$key" "$cn"; then
        info "复用 VLESS+TLS 端口 ${port} 现有证书 (CN=${cn})。"; return 0
    fi
    if [ -f "$cert" ] && [ -f "$key" ]; then
        info "VLESS+TLS 端口 ${port} 证书 CN 变化/缺少 SAN/已过期或临近到期/与私钥不配对，重新生成（仅影响本端口）。"
    fi
    info "为 VLESS+TLS 端口 ${port} 生成自签证书 (CN=${cn})..."
    _make_self_signed "$cn" "$cert" "$key" 3650 || { error "VLESS+TLS 证书生成失败。"; return 1; }
    success "证书: ${cert}"
}
# AnyTLS：共享根 CA + 按端口签发服务器证书
generate_anytls_cert() {
    local port="$1" cn="$2"
    is_valid_port "$port" || { error "证书端口无效: $port"; return 1; }
    is_valid_domain "$cn" || { error "证书 CN 不是合法域名: $cn"; return 1; }
    local dir="${ANYTLS_CERT_ROOT}/${port}"
    local cert="${dir}/cert.pem" key="${dir}/private.key"
    mkdir -p "$ANYTLS_CA_DIR" "$dir"; chmod 700 "$ANYTLS_CA_DIR" "$dir" 2>/dev/null || true
    if [ -f "$ANYTLS_CA_KEY" ] && [ -f "$ANYTLS_CA_PEM" ]; then
        local _capub _ckpub
        _capub=$(openssl x509 -in "$ANYTLS_CA_PEM" -pubkey -noout 2>/dev/null || true)
        _ckpub=$(openssl pkey -in "$ANYTLS_CA_KEY" -pubout 2>/dev/null || true)
        if [ -z "$_capub" ] || [ "$_capub" != "$_ckpub" ] || ! openssl x509 -in "$ANYTLS_CA_PEM" -noout -checkend 2592000 >/dev/null 2>&1; then
            warn "AnyTLS 根 CA 已过期/临近到期或与私钥不配对，将重新生成 CA（客户端需重新导入根 CA）。"
            rm -f "$ANYTLS_CA_KEY" "$ANYTLS_CA_PEM"
        fi
    fi
    if [ ! -f "$ANYTLS_CA_KEY" ] || [ ! -f "$ANYTLS_CA_PEM" ]; then
        info "生成 AnyTLS 自签根 CA（10 年）..."
        openssl ecparam -genkey -name prime256v1 -out "$ANYTLS_CA_KEY" 2>/dev/null \
            || { error "生成 AnyTLS CA 私钥失败。"; return 1; }
        chmod 600 "$ANYTLS_CA_KEY"
        if ! openssl req -new -x509 -days 3650 -key "$ANYTLS_CA_KEY" -out "$ANYTLS_CA_PEM" \
            -subj "/C=US/O=Secure Web Services/CN=Secure Web Services Root CA" \
            -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null; then
            # 旧 OpenSSL 不支持 -addext：用临时配置显式声明 CA 约束（Go 系客户端要求信任锚 IsCA）
            local cacfg; cacfg=$(mktemp /tmp/.singbox-cacfg.XXXXXX) || { error "创建 CA 配置临时文件失败。"; return 1; }
            cat > "$cacfg" <<CAEOF
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
C = US
O = Secure Web Services
CN = Secure Web Services Root CA
[v3_ca]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
CAEOF
            openssl req -new -x509 -days 3650 -key "$ANYTLS_CA_KEY" -out "$ANYTLS_CA_PEM" \
                -config "$cacfg" -extensions v3_ca 2>/dev/null \
                || { rm -f "$cacfg"; error "生成 AnyTLS 根 CA 失败。"; return 1; }
            rm -f "$cacfg"
        fi
        chmod 644 "$ANYTLS_CA_PEM"
    fi
    if _cert_reusable "$cert" "$key" "$cn" && openssl verify -CAfile "$ANYTLS_CA_PEM" "$cert" >/dev/null 2>&1; then
        info "复用 AnyTLS 端口 ${port} 现有证书 (CN=${cn})。"; return 0
    fi
    info "为 AnyTLS 端口 ${port} 签发服务器证书 (CN=${cn}, 3650 天)..."
    openssl ecparam -genkey -name prime256v1 -out "$key" 2>/dev/null \
        || { error "生成 AnyTLS 服务器私钥失败。"; return 1; }
    chmod 600 "$key"
    local csr="${dir}/server.csr" ext="${dir}/server.ext"
    openssl req -new -key "$key" -out "$csr" -subj "/C=US/O=Secure Web Services/CN=${cn}" 2>/dev/null \
        || { error "生成 AnyTLS CSR 失败。"; return 1; }
    cat > "$ext" <<EXTEOF
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:${cn}
EXTEOF
    if ! openssl x509 -req -in "$csr" -CA "$ANYTLS_CA_PEM" -CAkey "$ANYTLS_CA_KEY" -CAcreateserial \
        -out "$cert" -days 3650 -sha256 -extfile "$ext" 2>/dev/null; then
        warn "证书链签发失败，回退为自签单证书。"
        _make_self_signed "$cn" "$cert" "$key" 3650 || { error "AnyTLS 证书生成失败（自签回退也失败）。"; return 1; }
    fi
    rm -f "$csr" "$ext" 2>/dev/null || true
    chmod 600 "$cert"
    success "AnyTLS 端口 ${port} 证书就绪: ${cert}"
}
# 续期所有 AnyTLS 服务器证书（复用原私钥与 CA，保持公钥指纹不变）
renew_anytls_certs() {
    [ -f "$ANYTLS_CA_PEM" ] && [ -f "$ANYTLS_CA_KEY" ] || { warn "未找到 AnyTLS 根 CA，无需续期。"; return 0; }
    # 持久化丢失/为空时从 config.json 兜底恢复节点，避免 cron 续期静默空转
    if [ ${#NODE_ANYTLS_PASSWORD[@]} -eq 0 ] && [ -f "$SINGBOX_CONFIG_FILE" ]; then
        reload_nodes_from_config >/dev/null 2>&1 || true
    fi
    local port cn dir cert key csr ext renewed=false
    for port in "${!NODE_ANYTLS_PASSWORD[@]}"; do
        dir="${ANYTLS_CERT_ROOT}/${port}"; cert="${dir}/cert.pem"; key="${dir}/private.key"
        [ -f "$cert" ] && [ -f "$key" ] || continue
        # 仅当 30 天内到期才续期
        if openssl x509 -in "$cert" -noout -checkend 2592000 >/dev/null 2>&1; then
            info "AnyTLS 端口 ${port} 证书尚未临近到期，跳过。"; continue
        fi
        cn=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p' || true)
        [ -n "$cn" ] || cn="${NODE_ANYTLS_SNI[$port]:-localhost}"
        csr="${dir}/renew.csr"; ext="${dir}/renew.ext"
        openssl req -new -key "$key" -out "$csr" -subj "/C=US/O=Secure Web Services/CN=${cn}" 2>/dev/null \
            || { error "AnyTLS 端口 ${port} 续期 CSR 生成失败，跳过。"; continue; }
        cat > "$ext" <<EXTEOF
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:${cn}
EXTEOF
        if openssl x509 -req -in "$csr" -CA "$ANYTLS_CA_PEM" -CAkey "$ANYTLS_CA_KEY" -CAcreateserial \
            -out "$cert" -days 3650 -sha256 -extfile "$ext" 2>/dev/null; then
            success "AnyTLS 端口 ${port} 证书已续期（公钥不变，客户端无需重新配置）。"
            renewed=true
        else
            error "AnyTLS 端口 ${port} 续期失败。"
        fi
        rm -f "$csr" "$ext" 2>/dev/null || true
    done
    if $renewed; then
        info "重启 sing-box 使新证书生效..."
        svc_restart || true; _wait_svc_active || true
        svc_is_active && success "服务已重启。" || error "服务重启失败，请查看实时日志。"
    else
        info "没有需要续期的证书。"
    fi
}
generate_reality_credentials() {
    if [ -z "$SINGBOX_CMD" ]; then
        find_and_set_singbox_cmd
        [ -n "$SINGBOX_CMD" ] || { error "Sing-box 命令未设置，无法生成凭证。"; return 1; }
    fi
    info "生成 Reality UUID 与密钥对..."
    local uuid kp priv pub
    uuid=$("$SINGBOX_CMD" generate uuid)
    [ -n "$uuid" ] || { error "生成 UUID 失败。"; return 1; }
    LAST_REALITY_UUID="$uuid"
    LAST_REALITY_SHORT_ID=$(openssl rand -hex 8)
    kp=$("$SINGBOX_CMD" generate reality-keypair)
    [ -n "$kp" ] || { error "生成 Reality 密钥对失败。"; return 1; }
    priv=$(echo "$kp" | awk -F': ' '/PrivateKey:/ {print $2}' | xargs)
    pub=$(echo "$kp" | awk -F': ' '/PublicKey:/ {print $2}' | xargs)
    [ -n "$priv" ] && [ -n "$pub" ] || { error "解析 Reality 密钥对失败。"; return 1; }
    TEMP_REALITY_PRIVATE_KEY="$priv"
    LAST_REALITY_PUBLIC_KEY="$pub"
    # 仅显示公钥与 UUID，私钥不回显（避免进入终端缓冲/日志）
    success "Reality UUID: $uuid"
    success "Reality Public Key: $pub"
    info "Reality Short ID: $LAST_REALITY_SHORT_ID（私钥仅写入配置文件，不回显）"
}
get_listen_address() { if [ ! -f /proc/net/if_inet6 ]; then echo "0.0.0.0"; else echo "::"; fi; }

# ============================================================================
# 配置文件构建（拆分：加载 → 追加 inbound → 提交；损坏即中止，保留日志级别）
# ============================================================================
CFG_INBOUNDS="[]"
_cfg_tmp() {
    local t; t=$(mktemp "${SINGBOX_CONFIG_FILE}.tmp.XXXXXX") || return 1
    mv -f "$t" "$t.json" || { rm -f "$t"; return 1; }
    printf '%s' "$t.json"
}
cfg_load_inbounds() {
    CFG_INBOUNDS="[]"
    if [ -f "$SINGBOX_CONFIG_FILE" ] && [ -s "$SINGBOX_CONFIG_FILE" ]; then
        if ! CFG_INBOUNDS=$(jq 'if type != "object" then error("top-level not object") elif (.inbounds // []) | type != "array" then error("inbounds not array") else (.inbounds // []) end' "$SINGBOX_CONFIG_FILE" 2>/dev/null); then
            error "现有配置文件 ${SINGBOX_CONFIG_FILE} 损坏（JSON 解析失败）。"
            error "为防止丢失其他节点，已中止。请先修复或从备份恢复配置。"
            return 1
        fi
    fi
    local listen; listen=$(get_listen_address)
    CFG_INBOUNDS=$(jq --arg l "$listen" 'map(if .type=="tun" then . elif ((.tag // "") | test("^(hy2-in|vless-in|vless-tls-in|socks-in|anytls-in)-[0-9]+$")) then .listen=$l else . end)' <<< "$CFG_INBOUNDS") || return 1
}
cfg_remove_tag() { CFG_INBOUNDS=$(jq --arg t "$1" 'map(select(.tag != $t))' <<< "$CFG_INBOUNDS") || return 1; }
# 从配置 JSON(stdin) 移除指定 inbound 并清理其路由规则：
# 多 inbound 规则只剔除该 tag，数组清空才删整条规则，避免误伤其他存活节点的分流
cfg_strip_node_json() {
    jq --arg tg "$1" '
        .inbounds |= map(select(.tag != $tg))
        | .route.rules = ((.route.rules // [])
            | map(if (.inbound | type) == "array" then .inbound |= map(select(. != $tg)) else . end)
            | map(select(
                (.inbound == null)
                or ((.inbound | type) == "string" and .inbound != $tg)
                or ((.inbound | type) == "array" and (.inbound | length) > 0)
              )))'
}
add_hy2_inbound() {
    local port="$1" pass="$2" cn="$3" obfs="$4"
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    is_valid_domain "$cn" || { error "SNI 不是合法域名: $cn"; return 1; }
    local cert="${HY2_CERT_ROOT}/${port}/cert.pem" key="${HY2_CERT_ROOT}/${port}/private.key"
    cfg_remove_tag "hy2-in-${port}"
    # 带宽：留空走 BBR 自适应；设置时构造合法 JSON 对象（需为正整数）
    local bw="null"
    if [[ "$HY2_UP_MBPS" =~ ^[1-9][0-9]*$ ]] && [[ "$HY2_DOWN_MBPS" =~ ^[1-9][0-9]*$ ]]; then
        bw="{\"up_mbps\":${HY2_UP_MBPS},\"down_mbps\":${HY2_DOWN_MBPS}}"
    elif [ -n "$HY2_UP_MBPS" ] || [ -n "$HY2_DOWN_MBPS" ]; then
        warn "HY2_UP_MBPS/HY2_DOWN_MBPS 需同时为正整数（当前 up=${HY2_UP_MBPS:-空} down=${HY2_DOWN_MBPS:-空}），已忽略带宽限制走 BBR 自适应。"
    fi
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg pass "$pass" --arg masq "https://${cn}" \
        --arg cert "$cert" --arg key "$key" --arg sni "$cn" --arg tag "hy2-in-${port}" \
        --arg obfs "$obfs" --argjson bw "$bw" '
        . + [({type:"hysteria2",tag:$tag,listen_port:$port,users:[{password:$pass}],
              masquerade:$masq,
              tls:{enabled:true,alpn:["h3"],certificate_path:$cert,key_path:$key,server_name:$sni}}
             + (if $obfs != "" then {obfs:{type:"salamander",password:$obfs}} else {} end)
             + (if $bw != null then $bw else {} end))]' <<< "$CFG_INBOUNDS") || return 1
}
add_reality_inbound() {
    local port="$1" uuid="$2" priv="$3" sni="$4" sid="$5"
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    is_valid_domain "$sni" || { error "SNI 不是合法域名: $sni"; return 1; }
    cfg_remove_tag "vless-in-${port}"
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
        --arg priv "$priv" --arg sid "$sid" --arg tag "vless-in-${port}" '
        . + [{type:"vless",tag:$tag,listen_port:$port,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],
             tls:{enabled:true,server_name:$sni,
                  reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$priv,short_id:[$sid]}}}]' <<< "$CFG_INBOUNDS") || return 1
}
add_vless_tls_inbound() {
    local port="$1" uuid="$2" tp="$3" sni="$4" path="$5" svc="$6"
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    case "$tp" in ws|grpc|httpupgrade) ;; *) error "未知 VLESS+TLS transport: $tp"; return 1 ;; esac
    is_valid_domain "$sni" || { error "SNI 不是合法域名: $sni"; return 1; }
    local cert="${VLESS_TLS_CERT_ROOT}/${port}/cert.pem" key="${VLESS_TLS_CERT_ROOT}/${port}/private.key"
    cfg_remove_tag "vless-tls-in-${port}"
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg uuid "$uuid" --arg sni "$sni" \
        --arg cert "$cert" --arg key "$key" --arg tag "vless-tls-in-${port}" \
        --arg tp "$tp" --arg path "$path" --arg svc "$svc" '
        . + [({type:"vless",tag:$tag,listen_port:$port,users:[{uuid:$uuid}],
              tls:{enabled:true,server_name:$sni,certificate_path:$cert,key_path:$key,
                   alpn:(if $tp=="grpc" then ["h2"]
                         elif $tp=="ws" or $tp=="httpupgrade" then ["http/1.1"]
                         else ["h2","http/1.1"] end)}}
             + (if $tp=="ws" then {transport:{type:"ws",path:$path}}
                elif $tp=="httpupgrade" then {transport:{type:"httpupgrade",path:$path}}
                elif $tp=="grpc" then {transport:{type:"grpc",service_name:$svc}}
                else {} end))]' <<< "$CFG_INBOUNDS") || return 1
}
add_socks5_inbound() {
    local port="$1" user="$2" pass="$3"
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    cfg_remove_tag "socks-in-${port}"
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg u "$user" --arg p "$pass" --arg tag "socks-in-${port}" '
        . + [{type:"socks",tag:$tag,listen_port:$port,users:[{username:$u,password:$p}]}]' <<< "$CFG_INBOUNDS") || return 1
}
_generate_random_anytls_padding() {
    # 使用 /dev/urandom（非 $RANDOM LCG），避免可预测的 padding scheme
    local _r _raw
    _raw=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
    [[ "$_raw" =~ ^[0-9]+$ ]] || return 1
    _r=$((10#$_raw))
    local stop_num=$(( (_r % 5) + 6 ))
    local scheme=("stop=${stop_num}")
    local p0_min=$(( (_r % 16) + 16 ))
    local p0_max=$(( p0_min + _r % 64 ))
    scheme+=("0=${p0_min}-${p0_max}")
    local i min max segs
    for (( i = 1; i < stop_num; i++ )); do
        # 每行仅一个 range（避免多 range 混合 ,c 时被客户端按逗号拆分误解析）
        _raw=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
        [[ "$_raw" =~ ^[0-9]+$ ]] || return 1
        _r=$((10#$_raw))
        min=$(( (_r % 200) + 64 ))
        max=$(( min + (_r % 600) + 64 ))
        segs="${min}-${max}"
        if (( _r % 10 < 3 )); then segs+=",c"; fi
        scheme+=("${i}=${segs}")
    done
    printf '%s\n' "${scheme[@]}"
}
add_anytls_inbound() {
    local port="$1" pass="$2" sni="$3"
    is_valid_port "$port" || { error "端口无效: $port"; return 1; }
    is_valid_domain "$sni" || { error "SNI 不是合法域名: $sni"; return 1; }
    local cert="${ANYTLS_CERT_ROOT}/${port}/cert.pem" key="${ANYTLS_CERT_ROOT}/${port}/private.key"
    cfg_remove_tag "anytls-in-${port}"
    local pad_json
    pad_json=$(_generate_random_anytls_padding | jq -R . | jq -s -c . 2>/dev/null)
    [ -n "$pad_json" ] || { error "生成随机 padding_scheme 失败。"; return 1; }
    CFG_INBOUNDS=$(jq --argjson port "$port" --arg pass "$pass" --arg sni "$sni" \
        --arg cert "$cert" --arg key "$key" --arg tag "anytls-in-${port}" --argjson pad "$pad_json" '
        . + [{type:"anytls",tag:$tag,listen_port:$port,users:[{password:$pass}],
             padding_scheme:$pad,
             tls:{enabled:true,server_name:$sni,certificate_path:$cert,key_path:$key}}]' <<< "$CFG_INBOUNDS") || return 1
}
# 构建 direct 出站（按出站 IP 模式）
_direct_outbound_json() {
    case "${OUTBOUND_MODE:-both}" in
        v4) echo '{"type":"direct","tag":"direct","domain_resolver":{"server":"local","strategy":"ipv4_only"}}' ;;
        v6) echo '{"type":"direct","tag":"direct","domain_resolver":{"server":"local","strategy":"ipv6_only"}}' ;;
        *)  echo '{"type":"direct","tag":"direct"}' ;;
    esac
}
# 先校验后落盘：内核 check 通过才备份原配置并原子替换；失败保留问题配置供排查
_cfg_commit_checked() {
    local tmp="$1"
    if ! "$SINGBOX_CMD" check -c "$tmp" >/dev/null 2>&1; then
        error "新配置未通过内核校验，原配置未改动。问题配置保留在: $tmp"
        "$SINGBOX_CMD" check -c "$tmp" 2>&1 | head -5 || true
        return 1
    fi
    if [ -f "$SINGBOX_CONFIG_FILE" ]; then
        local _bak="${SINGBOX_CONFIG_FILE}.bak.$(date +%s).$$"
        [ -L "$_bak" ] && rm -f "$_bak"
        if cp -f "$SINGBOX_CONFIG_FILE" "$_bak" 2>/dev/null; then chmod 600 "$_bak" 2>/dev/null || true; info "原配置备份: $_bak"; else warn "原配置备份失败，仍继续提交。"; fi
    fi
    mv -f "$tmp" "$SINGBOX_CONFIG_FILE"; chmod 600 "$SINGBOX_CONFIG_FILE"
    return 0
}

# 脚本管理的出站 = direct(按出站模式) + block + 全部中转；一次 jq 合并
_build_script_outbounds() {
    local ob
    ob="[$(_direct_outbound_json),{\"type\":\"block\",\"tag\":\"block\"}]"
    if [ ${#RELAY_JSON[@]} -gt 0 ]; then
        ob=$(printf '%s\n' "${RELAY_JSON[@]}" | jq -s --argjson base "$ob" '$base + .') \
            || { error "合并中转出站失败（中转 JSON 非法）。"; return 1; }
    fi
    printf '%s' "$ob"
}

cfg_commit() {
    [ -n "$SINGBOX_CMD" ] || { error "SINGBOX_CMD 未设置，无法校验配置。"; return 1; }
    mkdir -p "$SINGBOX_CONFIG_DIR"; chmod 700 "$SINGBOX_CONFIG_DIR"
    local listen; listen=$(get_listen_address)
    if [ "$listen" == "::" ] && [ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)" == "1" ]; then
        warn "检测到 net.ipv6.bindv6only=1：listen :: 将仅接受 IPv6，IPv4 链接可能连不上。建议 sysctl -w net.ipv6.bindv6only=0 后重启服务。"
    fi
    CFG_INBOUNDS=$(jq --arg l "$listen" 'map(if .type=="tun" then . elif ((.tag // "") | test("^(hy2-in|vless-in|vless-tls-in|socks-in|anytls-in)-[0-9]+$")) then .listen=$l else . end)' <<< "$CFG_INBOUNDS") \
        || { error "规范化 listen 字段失败。"; return 1; }
    # 保留现有日志级别
    local loglevel="info"
    if [ -f "$SINGBOX_CONFIG_FILE" ]; then
        loglevel=$(jq -r '.log.level // "info"' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo "info")
    fi
    local ob rules tmp
    ob=$(_build_script_outbounds) || return 1
    rules=$(_relay_build_rules_json "$CFG_INBOUNDS") || { error "构建路由规则失败。"; return 1; }
    # 同目录临时文件，保证 mv 为原子 rename
    tmp=$(_cfg_tmp) || { error "创建临时文件失败。"; return 1; }
    # 增量 patch：只替换脚本管理的部分；保留 ntp/experimental/route.rule_set/自定义 DNS/手工出站等
    # 出站保留规则：tag 不在本次脚本出站集合，且不是脚本生成的中转 tag（socks|hy2|vless|vmess-8位hex）
    local patch='
        def is_script_rule:
          ((.action // "") == "sniff" and (has("outbound") | not) and (has("tag") | not) and (has("domain") | not) and (has("domain_suffix") | not) and (has("ip_cidr") | not) and (has("domain_keyword") | not))
          or ((.outbound // "") | test("^(socks|hy2|vless|vmess)-[0-9a-f]{8}$"));
        .log = ((.log // {}) | .level = $ll | .timestamp = (if has("timestamp") then .timestamp else true end))
        | .dns = ((.dns // {}) | .servers = (if ((.servers // []) | map(select(.tag=="local")) | length) > 0 then .servers else ((.servers // []) + [{type:"local",tag:"local"}]) end))
        | .inbounds = $inb
        | .outbounds = ($ob + ((.outbounds // []) | map(select(((.tag // "") as $t | ($ob | map(.tag) | index($t)) | not) and ((.tag // "") | test("^(socks|hy2|vless|vmess)-[0-9a-f]{8}$") | not)))))
        | .outbounds as $obs
        | .route = ((.route // {}) | .rules = ([{action:"sniff"}] + ((.rules // []) | map(select(is_script_rule | not))) + ($rules | map(select(.action != "sniff")))) | .final = ((.final // "direct") as $f | if ($obs | map(.tag // "") | index($f)) then $f else "direct" end))
    '
    if [ -f "$SINGBOX_CONFIG_FILE" ]; then
        if ! jq --argjson inb "$CFG_INBOUNDS" --argjson ob "$ob" --argjson rules "$rules" --arg ll "$loglevel" \
            "$patch" "$SINGBOX_CONFIG_FILE" > "$tmp" 2>/dev/null; then
            rm -f "$tmp"; error "生成配置失败（现有配置损坏或 jq 参数有误），原配置未被破坏。"; return 1
        fi
    else
        if ! jq -n --argjson inb "$CFG_INBOUNDS" --argjson ob "$ob" --argjson rules "$rules" --arg ll "$loglevel" \
            "{} | $patch" > "$tmp" 2>/dev/null; then
            rm -f "$tmp"; error "生成配置失败（jq 参数有误）。"; return 1
        fi
    fi
    info "校验配置文件..."
    _cfg_commit_checked "$tmp" || return 1
    success "配置语法正确。"
    local _fmt; _fmt=$(_cfg_tmp) || _fmt=""
    if [ -n "$_fmt" ] && cp -f "$SINGBOX_CONFIG_FILE" "$_fmt" 2>/dev/null && "$SINGBOX_CMD" format -c "$_fmt" -w >/dev/null 2>&1 && "$SINGBOX_CMD" check -c "$_fmt" >/dev/null 2>&1; then
        chmod 600 "$_fmt"; mv -f "$_fmt" "$SINGBOX_CONFIG_FILE"
    else
        [ -n "$_fmt" ] && rm -f "$_fmt"
        warn "格式化失败或格式化后校验未通过，保留未格式化配置（语法已校验）。"
    fi
}
create_systemd_service() {
    [ -n "$SINGBOX_CMD" ] || { error "SINGBOX_CMD 未设置，无法创建服务。"; return 1; }
    if ! [[ "$SINGBOX_CMD" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        error "SINGBOX_CMD 路径含非法字符，拒绝写入服务文件: $SINGBOX_CMD"; return 1
    fi
    hy2_hop_install_helper >/dev/null 2>&1 || warn "HY2 跳跃 helper 安装失败，服务重启后跳跃规则不会自动恢复。"
    local tmp; tmp=$(mktemp /tmp/.singbox-unit.XXXXXX) || return 1
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        cat > "$tmp" <<EOF
#!/sbin/openrc-run
description="Sing-Box Service"
supervisor="supervise-daemon"
command="${SINGBOX_CMD}"
command_args="run -c ${SINGBOX_CONFIG_FILE}"
command_background=true
pidfile="/var/run/sing-box.pid"
respawn_delay=10
respawn_max=0
start_pre() {
    /usr/local/lib/sing-box-manager/hy2-hop.sh apply >/dev/null 2>&1 || true
}
stop_post() {
    /usr/local/lib/sing-box-manager/hy2-hop.sh flush >/dev/null 2>&1 || true
}
depend() {
    need net
    after firewall
}
EOF
        if [ -f /etc/init.d/sing-box ] && cmp -s "$tmp" /etc/init.d/sing-box; then
            rm -f "$tmp"; touch /etc/init.d/sing-box.by-script 2>/dev/null || true
            chown root:root /etc/init.d/sing-box 2>/dev/null || true; chmod 755 /etc/init.d/sing-box
            info "OpenRC 服务未变化，跳过重写。"; return 0
        fi
        if [ -f /etc/init.d/sing-box ] && [ ! -f /etc/init.d/sing-box.by-script ]; then
            cp -f /etc/init.d/sing-box "/etc/init.d/sing-box.bak.$(date +%s)" 2>/dev/null && warn "已备份原有非本脚本 OpenRC 服务文件。"
        fi
        [ -L /etc/init.d/sing-box ] && rm -f /etc/init.d/sing-box
        mv -f "$tmp" /etc/init.d/sing-box || { rm -f "$tmp"; error "写入 OpenRC 服务失败。"; return 1; }
        chmod 755 /etc/init.d/sing-box; chown root:root /etc/init.d/sing-box 2>/dev/null || true
        touch /etc/init.d/sing-box.by-script 2>/dev/null || true
        svc_enable || { error "OpenRC 服务开机自启设置失败。"; return 1; }
        success "OpenRC 服务已创建并设为开机自启。"
    else
        cat > "$tmp" <<EOF
[Unit]
Description=Sing-Box Service
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=root
WorkingDirectory=${SINGBOX_CONFIG_DIR}
ExecStartPre=-/usr/local/lib/sing-box-manager/hy2-hop.sh apply
ExecStart=${SINGBOX_CMD} run -c ${SINGBOX_CONFIG_FILE}
ExecStopPost=-/usr/local/lib/sing-box-manager/hy2-hop.sh flush
Restart=on-failure
RestartSec=10
LimitNPROC=10000
# 超系统上限时 systemd 自动 clamp
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
        if [ -f "$SINGBOX_SERVICE_FILE" ] && cmp -s "$tmp" "$SINGBOX_SERVICE_FILE"; then
            rm -f "$tmp"; touch /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
            chown root:root "$SINGBOX_SERVICE_FILE" 2>/dev/null || true; chmod 644 "$SINGBOX_SERVICE_FILE"
            info "Systemd 服务单元未变化，跳过重写。"; return 0
        fi
        if [ -f "$SINGBOX_SERVICE_FILE" ] && [ ! -f /etc/systemd/system/sing-box.service.by-script ]; then
            cp -f "$SINGBOX_SERVICE_FILE" "${SINGBOX_SERVICE_FILE}.bak.$(date +%s)" 2>/dev/null && warn "已备份原有非本脚本 systemd 服务单元。"
        fi
        [ -L "$SINGBOX_SERVICE_FILE" ] && rm -f "$SINGBOX_SERVICE_FILE"
        mv -f "$tmp" "$SINGBOX_SERVICE_FILE" || { rm -f "$tmp"; error "写入 systemd 服务单元失败。"; return 1; }
        chmod 644 "$SINGBOX_SERVICE_FILE"; chown root:root "$SINGBOX_SERVICE_FILE" 2>/dev/null || true
        touch /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
        chmod 644 /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
        svc_daemon_reload || warn "systemctl daemon-reload 失败。"
        svc_enable || { error "Systemd 服务开机自启设置失败。"; return 1; }
        success "Systemd 服务已创建并设为开机自启。"
    fi
}
# 轮询等待服务 active（慢启动不误报），最多约 10 秒
_wait_svc_active() {
    local i
    for ((i=0; i<20; i++)); do
        svc_is_active && return 0
        sleep 0.5
    done
    svc_is_active
}
start_singbox_service() {
    info "正在启动 Sing-box 服务..."
    svc_restart || true
    if _wait_svc_active; then
        success "Sing-box 服务启动成功。"
        info "提示: 若客户端连不上，请确认云厂商安全组与本机防火墙（ufw/firewalld/iptables）已放行节点端口（Hy2 为 UDP，其余为 TCP）。"
    else
        error "Sing-box 服务启动失败。"; svc_log_tail 20
        warn "请用「服务控制 → 查看状态」或「实时日志」排查。"
        local _lb; _lb=$(ls -t "${SINGBOX_CONFIG_FILE}".bak.* 2>/dev/null | head -1)
        [ -n "$_lb" ] && warn "如需回滚到上一份配置: cp -f '$_lb' '$SINGBOX_CONFIG_FILE' 后重启服务。"
        return 1
    fi
}

# ============================================================================
# 链接生成（统一顶层函数，详情视图与列表视图共用，遵循 LINK_IP_MODE）
# ============================================================================
gen_hy2_link() {
    local port="$1" ip="$2" h pass obfs sni link
    h=$(format_host_for_uri "$ip")
    pass="${NODE_HY2_PASSWORD[$port]:-}"; obfs="${NODE_HY2_OBFS[$port]:-}"; sni="${NODE_HY2_SNI[$port]:-}"
    [ -n "$pass" ] && [ -n "$sni" ] && [ -n "$ip" ] || return 1
    # 默认只给 insecure=1（最简、全客户端兼容）
    # 需要证书 pinning 的用户，从「节点信息 → 5. 证书详情」复制 pinSHA256 手动配置
    link="hy2://$(url_encode "$pass")@${h}:${port}?sni=$(url_encode "$sni")&alpn=h3&insecure=1"
    [ -n "$obfs" ] && link="${link}&obfs=salamander&obfs-password=$(url_encode "$obfs")"
    echo "${link}#Hy2-${port}-${ip}"
}

# ── HY2 端口跳跃辅助（支持 IPv4 + IPv6 双栈）─────────────────────────────

# 检测 iptables 是否支持端口范围语法（--dport start:end，需 iptables >= 1.8.5）
_iptables_supports_range() {
    local rc
    iptables -t nat -C PREROUTING -p udp --dport "59999:60000" -j REDIRECT --to-ports 59999 >/dev/null 2>&1
    rc=$?
    (( rc < 2 ))
}
_iptables_supports_range6() {
    local rc
    ip6tables -t nat -C PREROUTING -p udp --dport "59999:60000" -j REDIRECT --to-ports 59999 >/dev/null 2>&1
    rc=$?
    (( rc < 2 ))
}
hy2_hop_iptables_apply_one() {
    local port="$1" hop_start="$2" hop_end="$3" p
    if ! is_valid_port "$port" || ! is_valid_port "$hop_start" || ! is_valid_port "$hop_end" || (( 10#$hop_start >= 10#$hop_end )); then
        warn "跳跃范围无效（主端口 $port，范围 $hop_start:$hop_end），已跳过。"; return 1
    fi
    hop_start=$((10#$hop_start)); hop_end=$((10#$hop_end))
    local _rc=0
    if ! command -v iptables &>/dev/null; then
        warn "未找到 iptables，IPv4 跳跃规则未应用。"; _rc=1
    fi
    if command -v iptables &>/dev/null; then
        if _iptables_supports_range; then
            if ! iptables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; then
                if ! iptables -t nat -A PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; then
                    warn "iptables 规则添加失败（主端口 $port，跳跃 $hop_start:$hop_end）"
                    _rc=1
                fi
            fi
        else
            if (( hop_end - hop_start > 100 )); then
                warn "旧版 iptables 不支持端口范围且跨度>100（$hop_start:$hop_end），已跳过 IPv4 跳跃"; _rc=1
            else
                for (( p=hop_start; p<=hop_end; p++ )); do
                    iptables -t nat -C PREROUTING -p udp --dport "$p" -j REDIRECT --to-ports "$port" 2>/dev/null || \
                        iptables -t nat -A PREROUTING -p udp --dport "$p" -j REDIRECT --to-ports "$port" 2>/dev/null || true
                done
            fi
        fi
    fi
    if ! command -v ip6tables &>/dev/null; then
        [ -n "${LAST_SERVER_IP6:-}" ] && { warn "未找到 ip6tables，IPv6 跳跃规则未应用。"; _rc=1; }
    elif command -v ip6tables &>/dev/null; then
        if _iptables_supports_range6; then
            if ! ip6tables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; then
                ip6tables -t nat -A PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null || { warn "ip6tables 规则添加失败，IPv6 跳跃不可用。"; _rc=1; }
            fi
        else
            if (( hop_end - hop_start > 100 )); then
                warn "旧版 ip6tables 不支持端口范围且跨度>100，已跳过 IPv6 跳跃"; _rc=1
            else
                for (( p=hop_start; p<=hop_end; p++ )); do
                    ip6tables -t nat -C PREROUTING -p udp --dport "$p" -j REDIRECT --to-ports "$port" 2>/dev/null || \
                        ip6tables -t nat -A PREROUTING -p udp --dport "$p" -j REDIRECT --to-ports "$port" 2>/dev/null || true
                done
            fi
        fi
    fi
    return $_rc
}

hy2_hop_iptables_remove_one() {
    local port="$1" hop_start="$2" hop_end="$3" p
    if ! is_valid_port "$port" || ! is_valid_port "$hop_start" || ! is_valid_port "$hop_end" || (( 10#$hop_start >= 10#$hop_end )); then
        warn "跳跃范围无效（主端口 $port，范围 $hop_start:$hop_end），已跳过清理。"; return 1
    fi
    hop_start=$((10#$hop_start)); hop_end=$((10#$hop_end))
    # 范围与逐端口两种形态都尝试清理（iptables 版本变化后旧形态规则不能残留）
    local _tool
    for _tool in iptables ip6tables; do
        command -v "$_tool" &>/dev/null || continue
        while "$_tool" -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; do
            "$_tool" -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null || break
        done
        if (( hop_end - hop_start <= 1000 )); then
            for (( p=hop_start; p<=hop_end; p++ )); do
                while "$_tool" -t nat -C PREROUTING -p udp --dport "$p" -j REDIRECT --to-ports "$port" 2>/dev/null; do
                    "$_tool" -t nat -D PREROUTING -p udp --dport "$p" -j REDIRECT --to-ports "$port" 2>/dev/null || break
                done
            done
        fi
    done
    return 0
}

hy2_hop_rules_sync() {
    local port hop_range hop_start hop_end
    for port in "${!NODE_HY2_HOP[@]}"; do
        hop_range="${NODE_HY2_HOP[$port]:-}"
        [ -n "$hop_range" ] || continue
        IFS=':' read -r hop_start hop_end <<< "$hop_range"
        hy2_hop_iptables_apply_one "$port" "$hop_start" "$hop_end" || true
    done
    return 0
}

hy2_hop_rules_flush() {
    local port hop_range hop_start hop_end
    for port in "${!NODE_HY2_HOP[@]}"; do
        hop_range="${NODE_HY2_HOP[$port]:-}"
        [ -n "$hop_range" ] || continue
        IFS=':' read -r hop_start hop_end <<< "$hop_range"
        hy2_hop_iptables_remove_one "$port" "$hop_start" "$hop_end" || true
    done
    return 0
}

gen_hy2_link_hop() {
    local port="$1" ip="$2" hop_range base hop_uri
    hop_range="${NODE_HY2_HOP[$port]:-}"
    [ -n "$hop_range" ] || return 0
    base=$(gen_hy2_link "$port" "$ip") || return 0
    [ -n "$base" ] || return 0
    hop_uri="${hop_range/:/-}"
    echo "$base" | sed -E "s|#([^#]+)$|\&mport=${hop_uri}#\1-hop|"
}

# 端口是否落入任一已有 HY2 跳跃段（exclude_port 为该段主端口时跳过）
_port_in_hop_range() {
    local port="$1" exclude="${2:-}" ep er es ee
    is_valid_port "$port" || return 1
    for ep in "${!NODE_HY2_HOP[@]}"; do
        [ "$ep" == "$exclude" ] && continue
        er="${NODE_HY2_HOP[$ep]:-}"; [ -n "$er" ] || continue
        IFS=':' read -r es ee <<< "$er"
        is_valid_port "$es" && is_valid_port "$ee" || continue
        if (( 10#$es <= 10#$port && 10#$port <= 10#$ee )); then return 0; fi
    done
    return 1
}
# 跳跃段 [hs,he] 是否与已有 UDP/both 节点端口或本机 UDP 监听冲突；冲突时打印原因
_hop_range_conflict() {
    local hs="$1" he="$2" exclude="${3:-}" ep lp
    for ep in "${!NODE_HY2_PASSWORD[@]}" "${!NODE_SOCKS5_USER[@]}"; do
        [ "$ep" == "$exclude" ] && continue
        if (( hs <= 10#$ep && 10#$ep <= he )); then echo "已有 UDP 节点端口 $ep"; return 0; fi
    done
    if command -v ss &>/dev/null; then
        while read -r lp; do
            [ -n "$lp" ] || continue
            if (( hs <= 10#$lp && 10#$lp <= he )); then echo "本机 UDP 监听端口 $lp"; return 0; fi
        done < <(ss -ulnH 2>/dev/null | awk '{print $5}' | sed -E 's/.*:([0-9]+)$/\1/' | grep -E '^[0-9]+$' || true)
    fi
    return 1
}
prompt_hop_range() {
    local main_port="$1" var="$2" yn hop_start hop_end existing_p existing_range es ee
    read -rp "是否开启 HY2 端口跳跃（UDP 端口重定向，可对抗单端口限速）? (y/N): " yn || yn="n"
    if [[ ! "$yn" =~ ^[Yy]$ ]]; then
        printf -v "$var" '%s' ""
        return 0
    fi
    if ! command -v iptables &>/dev/null; then
        warn "端口跳跃依赖 iptables 进行 UDP 端口转发。"
        if ! attempt_install_package "iptables" "端口跳跃转发工具(iptables)"; then
            warn "未安装 iptables，已自动跳过端口跳跃，将按普通单端口模式创建节点。"
            printf -v "$var" '%s' ""
            return 0
        fi
    fi
    while true; do
        read -rp "跳跃起始端口 [建议 20000]: " hop_start || return 1
        read -rp "跳跃结束端口 [建议范围 1000 内，如 21000]: " hop_end || return 1
        if ! is_valid_port "$hop_start" || ! is_valid_port "$hop_end"; then
            warn "端口必须是 1-65535 的整数"; continue
        fi
        hop_start=$((10#$hop_start))
        hop_end=$((10#$hop_end))
        if (( hop_start >= hop_end )); then
            warn "起始端口必须小于结束端口"; continue
        fi
        if (( hop_end - hop_start < 10 )); then
            read -rp "跳跃范围太小（至少 10 个端口）；仍要用? (y/N): " yn || yn="n"
            [[ "$yn" =~ ^[Yy]$ ]] || continue
        fi
        if (( hop_end - hop_start > 5000 )); then
            read -rp "跳跃范围超过 5000，可能触发异常流量告警；继续? (y/N): " yn || yn="n"
            [[ "$yn" =~ ^[Yy]$ ]] || continue
        fi
        if (( hop_start <= 10#$main_port && 10#$main_port <= hop_end )); then
            warn "跳跃范围不能包含主端口 $main_port"; continue
        fi
        local conflict=""
        conflict=$(_hop_range_conflict "$hop_start" "$hop_end" "$main_port") || conflict=""
        if [ -n "$conflict" ]; then
            warn "跳跃范围包含已占用端口（$conflict），请重新输入"; continue
        fi
        for existing_p in "${!NODE_HY2_HOP[@]}"; do
            existing_range="${NODE_HY2_HOP[$existing_p]:-}"
            [ -n "$existing_range" ] || continue
            IFS=':' read -r es ee <<< "$existing_range"
            if (( hop_start <= 10#$ee && 10#$es <= hop_end )); then
                warn "与端口 $existing_p 的跳跃范围 $es:$ee 重叠，请重新输入"; continue 2
            fi
        done
        printf -v "$var" '%s' "${hop_start}:${hop_end}"
        success "跳跃范围确认: $hop_start:$hop_end"
        return 0
    done
}

hy2_hop_install_helper() {
    local helper_dir="/usr/local/lib/sing-box-manager"
    local helper="$helper_dir/hy2-hop.sh"
    local conf_file="$PERSISTENT_INFO_FILE"
    mkdir -p "$helper_dir" || return 1
    [ -L "$helper" ] && rm -f "$helper"
    cat > "$helper" <<HELPEOF
#!/bin/bash
# HY2 端口跳跃 iptables/ip6tables 规则管理（由主脚本生成，勿手动编辑）
set -u

CONF_FILE="$conf_file"

apply_rules() {
    [ -f "\$CONF_FILE" ] || return 0
    local key value port start end p
    # 检测 iptables 是否支持端口范围语法（需 >= 1.8.5）
    local _range_ok=false _range6_ok=false
    if command -v iptables &>/dev/null; then
        iptables -t nat -C PREROUTING -p udp --dport "59999:60000" -j REDIRECT --to-ports 59999 >/dev/null 2>&1
        (( \$? < 2 )) && _range_ok=true
    fi
    if command -v ip6tables &>/dev/null; then
        ip6tables -t nat -C PREROUTING -p udp --dport "59999:60000" -j REDIRECT --to-ports 59999 >/dev/null 2>&1
        (( \$? < 2 )) && _range6_ok=true
    fi
    while IFS='=' read -r key value; do
        [[ "\$key" =~ ^NODE_HY2_([0-9]+)_HOP\$ ]] || continue
        port="\${BASH_REMATCH[1]}"
        value="\${value%\"}"; value="\${value#\"}"
        [[ "\$value" =~ ^([0-9]+):([0-9]+)\$ ]] || continue
        start="\${BASH_REMATCH[1]}"; end="\${BASH_REMATCH[2]}"
        (( 10#\$port >= 1 && 10#\$port <= 65535 && 10#\$start >= 1 && 10#\$start < 10#\$end && 10#\$end <= 65535 )) || continue
        start=\$((10#\$start)); end=\$((10#\$end))
        if command -v iptables &>/dev/null; then
            if \$_range_ok; then
                iptables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null \\
                    || iptables -t nat -A PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || true
            elif (( end - start > 100 )); then
                echo "旧版 iptables 不支持端口范围且跨度>100，已跳过 IPv4 跳跃" >&2
            else
                for (( p=start; p<=end; p++ )); do
                    iptables -t nat -C PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null \\
                        || iptables -t nat -A PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null || true
                done
            fi
        fi
        if command -v ip6tables &>/dev/null; then
            if \$_range6_ok; then
                ip6tables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null \\
                    || ip6tables -t nat -A PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || true
            elif (( end - start > 100 )); then
                echo "旧版 ip6tables 不支持端口范围且跨度>100，已跳过 IPv6 跳跃" >&2
            else
                for (( p=start; p<=end; p++ )); do
                    ip6tables -t nat -C PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null \\
                        || ip6tables -t nat -A PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null || true
                done
            fi
        fi
    done < "\$CONF_FILE"
}

flush_rules() {
    [ -f "\$CONF_FILE" ] || return 0
    local key value port start end p
    local _range_ok=false _range6_ok=false
    if command -v iptables &>/dev/null; then
        iptables -t nat -C PREROUTING -p udp --dport "59999:60000" -j REDIRECT --to-ports 59999 >/dev/null 2>&1
        (( \$? < 2 )) && _range_ok=true
    fi
    if command -v ip6tables &>/dev/null; then
        ip6tables -t nat -C PREROUTING -p udp --dport "59999:60000" -j REDIRECT --to-ports 59999 >/dev/null 2>&1
        (( \$? < 2 )) && _range6_ok=true
    fi
    while IFS='=' read -r key value; do
        [[ "\$key" =~ ^NODE_HY2_([0-9]+)_HOP\$ ]] || continue
        port="\${BASH_REMATCH[1]}"
        value="\${value%\"}"; value="\${value#\"}"
        [[ "\$value" =~ ^([0-9]+):([0-9]+)\$ ]] || continue
        start="\${BASH_REMATCH[1]}"; end="\${BASH_REMATCH[2]}"
        (( 10#\$port >= 1 && 10#\$port <= 65535 && 10#\$start >= 1 && 10#\$start < 10#\$end && 10#\$end <= 65535 )) || continue
        start=\$((10#\$start)); end=\$((10#\$end))
        if command -v iptables &>/dev/null; then
            if \$_range_ok; then
                while iptables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null; do
                    iptables -t nat -D PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || break
                done
            else
                for (( p=start; p<=end; p++ )); do
                    while iptables -t nat -C PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null; do
                        iptables -t nat -D PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null || break
                    done
                done
            fi
        fi
        if command -v ip6tables &>/dev/null; then
            if \$_range6_ok; then
                while ip6tables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null; do
                    ip6tables -t nat -D PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || break
                done
            else
                for (( p=start; p<=end; p++ )); do
                    while ip6tables -t nat -C PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null; do
                        ip6tables -t nat -D PREROUTING -p udp --dport "\$p" -j REDIRECT --to-ports "\$port" 2>/dev/null || break
                    done
                done
            fi
        fi
    done < "\$CONF_FILE"
}

case "\${1:-}" in
    apply) apply_rules ;;
    flush) flush_rules ;;
    *) echo "用法: \$0 {apply|flush}" >&2; exit 1 ;;
esac
exit 0
HELPEOF
    chmod 755 "$helper"
    chown root:root "$helper" 2>/dev/null || true
    return 0
}
gen_vless_link() {
    local port="$1" ip="$2" h uuid pub sni sid fp
    h=$(format_host_for_uri "$ip")
    uuid="${NODE_REALITY_UUID[$port]:-}"; pub="${NODE_REALITY_PUBLIC_KEY[$port]:-}"
    sni="${NODE_REALITY_SNI[$port]:-}"; sid="${NODE_REALITY_SHORT_ID[$port]:-}"; fp="${NODE_REALITY_FP[$port]:-chrome}"
    sid="${sid%%,*}"  # 多 short_id 时导入链接取首个（客户端任选一个有效值即可）
    [ -n "$uuid" ] && [ -n "$pub" ] && [ -n "$sni" ] && [ -n "$ip" ] || return 1
    # pbk/sni/sid 做 URL 编码，避免标准 base64 的 +/= 被客户端误解
    echo "vless://${uuid}@${h}:${port}?encryption=none&security=reality&sni=$(url_encode "$sni")&fp=$(url_encode "$fp")&pbk=$(url_encode "$pub")&sid=$(url_encode "$sid")&flow=xtls-rprx-vision&type=tcp#Reality-${port}-${ip}"
}
# VLESS+TLS 直连：自签证书用 allowInsecure=1（sing-box/v2rayN/NekoBox 通用）
# CDN：用 CF 真证书，不需要 insecure
gen_vless_tls_link() {
    local port="$1" addr="$2" link_port="$3" sni="$4" mode="$5" tag="$6"
    local uuid tp path svc h link
    uuid="${NODE_VLESS_TLS_UUID[$port]:-}"; tp="${NODE_VLESS_TLS_TYPE[$port]:-ws}"
    [ -n "$uuid" ] && [ -n "$sni" ] && [ -n "$addr" ] || return 1
    case "$tp" in ws|grpc|httpupgrade) ;; *) return 1 ;; esac
    path="${NODE_VLESS_TLS_PATH[$port]:-}"; svc="${NODE_VLESS_TLS_SVC[$port]:-}"
    h=$(format_host_for_uri "$addr")
    link="vless://${uuid}@${h}:${link_port}?encryption=none&security=tls&sni=$(url_encode "$sni")&fp=chrome&type=$(url_encode "$tp")"
    [ "$mode" == "direct" ] && link="${link}&allowInsecure=1"
    if [[ "$tp" == "ws" || "$tp" == "httpupgrade" ]]; then
        link="${link}&path=$(url_encode "$path")&host=$(url_encode "$sni")"
    elif [[ "$tp" == "grpc" ]]; then
        link="${link}&serviceName=$(url_encode "$svc")"
    fi
    echo "${link}#${tag}"
}
gen_anytls_link() {
    local port="$1" ip="$2" h pass sni
    h=$(format_host_for_uri "$ip")
    pass="${NODE_ANYTLS_PASSWORD[$port]:-}"; sni="${NODE_ANYTLS_SNI[$port]:-}"
    [ -n "$pass" ] && [ -n "$sni" ] && [ -n "$ip" ] || return 1
    echo "anytls://$(url_encode "$pass")@${h}:${port}?sni=$(url_encode "$sni")&insecure=1#AnyTLS-${port}-${ip}"
}
gen_socks5_link() {
    local port="$1" ip="$2" h user pass
    h=$(format_host_for_uri "$ip")
    user="${NODE_SOCKS5_USER[$port]:-}"; pass="${NODE_SOCKS5_PASS[$port]:-}"
    [ -n "$user" ] && [ -n "$ip" ] || return 1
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
# 详情展示 + 持久化
# ============================================================================
display_and_store_config_info() {
    local mode="${1:-all}" target_port="${2:-}" qr_ready=false want_qr="n"
    read -rp "是否生成二维码？(y/N): " want_qr || want_qr="n"
    if [[ "$want_qr" =~ ^[Yy]$ ]]; then
        if check_and_prepare_qrencode; then qr_ready=true; fi
    fi
    local p ip link hop_link=""
    if [ -z "$(link_ip_list)" ]; then
        warn "当前没有可用的公网 IP（LINK_IP_MODE=${LINK_IP_MODE}），以下仅展示凭据、不生成导入链接。请先检测/填写公网 IP。"
    fi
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
            echo -e "SNI: ${GREEN}${NODE_HY2_SNI[$p]:-}${NC}  端口: ${GREEN}${p}${NC}"
            echo -e "密码: ${GREEN}${NODE_HY2_PASSWORD[$p]}${NC}"
            echo -e "混淆密码: ${GREEN}${NODE_HY2_OBFS[$p]:-未启用}${NC}"
            echo -e "${YELLOW}安全提示: Hy2 链接带 insecure=1（不校验自签证书），存在中间人风险；高安全需求请在客户端配置 pinSHA256（见证书详情）。${NC}"
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_hy2_link "$p" "$ip") || continue
                hop_link=$(gen_hy2_link_hop "$p" "$ip") || hop_link=""
                if [ -n "$hop_link" ]; then
                    echo -e "${CYAN}跳跃模式(mport):${NC} ${GREEN}${hop_link}${NC}"
                    echo -e "${YELLOW}  ↑ Hysteria2官方/sing-box 1.11+/NekoBox/Mihomo 认 mport 参数${NC}"
                fi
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
            echo -e "SNI: ${GREEN}${NODE_REALITY_SNI[$p]:-}${NC}  FP: ${GREEN}${NODE_REALITY_FP[$p]:-chrome}${NC}"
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
            echo -e "SNI: ${GREEN}${sni}${NC}  Type: ${GREEN}${tp}${NC}"
            [ -n "${NODE_VLESS_TLS_PATH[$p]:-}" ] && echo -e "Path: ${GREEN}${NODE_VLESS_TLS_PATH[$p]}${NC}"
            [ -n "${NODE_VLESS_TLS_SVC[$p]:-}" ] && echo -e "ServiceName: ${GREEN}${NODE_VLESS_TLS_SVC[$p]}${NC}"
            if [ -n "$cdn" ]; then
                link=$(gen_vless_tls_cdn_link "$p" "$cdn") || link=""
                [ -n "$link" ] && { echo -e "${CYAN}CDN 链接(推荐):${NC} ${GREEN}${link}${NC}"; _show_qr "$link"; }
                if [[ " $cf_https_ports " != *" $p "* ]]; then
                    echo -e "${YELLOW}注意: 源站端口 ${p} 非 CF 标准端口，CDN 链接用 443，需在 CF 配 Origin Rule 回源到 ${p}${NC}"
                fi
            fi
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_vless_tls_link "$p" "$ip" "$p" "$sni" "direct" "VLESS-TLS-${p}-Direct") || continue
                echo -e "${CYAN}直连链接(自签, allowInsecure=1):${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
            local cp spki
            cp=$(node_cert_path "vless-tls-in-${p}") || cp=""
            if [ -n "$cp" ] && [ -f "$cp" ]; then
                if spki=$(cert_spki_b64 "$cp" 2>/dev/null) && [ -n "$spki" ]; then
                    echo -e "${YELLOW}安全增强(可选): sing-box 客户端在出站 tls 里设 certificate_public_key_sha256=[\"${spki}\"] 并去掉 insecure，即可固定证书公钥${NC}"
                fi
            fi
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "anytls" ]]; then
        for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} AnyTLS (端口 ${p})${NC}"
            echo -e "密码: ${GREEN}${NODE_ANYTLS_PASSWORD[$p]}${NC}  SNI: ${GREEN}${NODE_ANYTLS_SNI[$p]:-}${NC}"
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_anytls_link "$p" "$ip") || continue
                echo -e "${CYAN}导入链接(insecure=1):${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
            if [ -f "$ANYTLS_CA_PEM" ]; then
                echo -e "${YELLOW}安全增强: 导入根 CA 后关闭 insecure（见「节点信息 → 导出 AnyTLS Pinning 配置」）${NC}"
                echo -e " 根 CA: ${GREEN}${ANYTLS_CA_PEM}${NC}"
            fi
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "socks5" ]]; then
        for p in "${!NODE_SOCKS5_USER[@]}"; do
            [ -n "$target_port" ] && [ "$p" != "$target_port" ] && continue
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} SOCKS5 落地 (端口 ${p})${NC}"
            echo -e "用户名: ${GREEN}${NODE_SOCKS5_USER[$p]}${NC}  密码: ${GREEN}${NODE_SOCKS5_PASS[$p]:-}${NC}"
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_socks5_link "$p" "$ip") || continue
                echo -e "${CYAN}链接:${NC} ${GREEN}${link}${NC}"
            done < <(link_ip_list)
            echo -e "${YELLOW}SOCKS5 明文协议，仅适合服务器间中转/落地，不建议公网直连${NC}"
        done
    fi
    unset -f _show_qr 2>/dev/null || true
    save_persistent_info || true  # display 函数末尾保存，失败不影响已展示内容
}

# ============================================================================
# 安装函数（菜单层统一 || 兜底，避免 set -e 直接退出脚本）
# ============================================================================
install_reality_only() {
    info "开始安装 Reality (VLESS+Vision)..."
    install_singbox_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    prompt_port "请输入 Reality 监听端口" "$DEFAULT_REALITY_PORT" LAST_REALITY_PORT tcp || return 1
    prompt_domain "请输入 Reality 目标 SNI/握手服务器" "$DEFAULT_REALITY_SNI" LAST_REALITY_SNI || return 1
    generate_reality_credentials || return 1
    cfg_load_inbounds || return 1
    add_reality_inbound "$LAST_REALITY_PORT" "$LAST_REALITY_UUID" "$TEMP_REALITY_PRIVATE_KEY" "$LAST_REALITY_SNI" "$LAST_REALITY_SHORT_ID" || return 1
    cfg_commit || return 1
    NODE_REALITY_UUID["$LAST_REALITY_PORT"]="$LAST_REALITY_UUID"
    NODE_REALITY_PUBLIC_KEY["$LAST_REALITY_PORT"]="$LAST_REALITY_PUBLIC_KEY"
    NODE_REALITY_SNI["$LAST_REALITY_PORT"]="$LAST_REALITY_SNI"
    NODE_REALITY_SHORT_ID["$LAST_REALITY_PORT"]="$LAST_REALITY_SHORT_ID"
    NODE_REALITY_FP["$LAST_REALITY_PORT"]="$LAST_REALITY_FINGERPRINT"
    TEMP_REALITY_PRIVATE_KEY=""
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_singbox_service || return 1
    success "Reality 安装配置完成！"
    display_and_store_config_info "reality" "$LAST_REALITY_PORT"
}
install_hysteria2_only() {
    info "开始安装 Hysteria2..."
    install_singbox_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    prompt_port "请输入 Hysteria2 监听端口" "$DEFAULT_HYSTERIA_PORT" LAST_HY2_PORT udp || return 1
    local _hop_range="" _hs _he
    prompt_hop_range "$LAST_HY2_PORT" _hop_range || return 1
    prompt_domain "请输入 Hysteria2 伪装域名/证书 CN" "$DEFAULT_HYSTERIA_MASQUERADE_CN" LAST_HY2_MASQUERADE_CN || return 1
    LAST_HY2_PASSWORD=$(generate_random_password)
    LAST_HY2_OBFS_PASSWORD=$(generate_random_password)
    info "生成的 Hysteria2 密码: ${LAST_HY2_PASSWORD}"
    info "生成的混淆密码: ${LAST_HY2_OBFS_PASSWORD}"
    generate_hy2_cert "$LAST_HY2_PORT" "$LAST_HY2_MASQUERADE_CN" || return 1
    cfg_load_inbounds || return 1
    add_hy2_inbound "$LAST_HY2_PORT" "$LAST_HY2_PASSWORD" "$LAST_HY2_MASQUERADE_CN" "$LAST_HY2_OBFS_PASSWORD" || return 1
    cfg_commit || return 1
    NODE_HY2_PASSWORD["$LAST_HY2_PORT"]="$LAST_HY2_PASSWORD"
    NODE_HY2_OBFS["$LAST_HY2_PORT"]="$LAST_HY2_OBFS_PASSWORD"
    NODE_HY2_SNI["$LAST_HY2_PORT"]="$LAST_HY2_MASQUERADE_CN"
    if [ -n "${_hop_range:-}" ]; then
        NODE_HY2_HOP["$LAST_HY2_PORT"]="$_hop_range"
        hy2_hop_install_helper || warn "helper 脚本生成失败"
        IFS=':' read -r _hs _he <<< "$_hop_range"
        hy2_hop_iptables_apply_one "$LAST_HY2_PORT" "$_hs" "$_he" || warn "iptables 规则应用失败"
        info "跳跃已开启: 主端口 $LAST_HY2_PORT ← 跳跃范围 $_hop_range"
    fi
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_singbox_service || return 1
    success "Hysteria2 安装配置完成！"
    display_and_store_config_info "hysteria2" "$LAST_HY2_PORT"
}
install_vless_tls() {
    info "开始安装 VLESS + TLS ..."
    install_singbox_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    echo ""; echo "选择传输层（均支持套 CDN）:"
    echo " 1. WebSocket (ws)  2. gRPC  3. HTTPUpgrade"
    local t transport
    read -rp "请选择 [1-3]: " t || return 1
    case "$t" in 1) transport="ws" ;; 2) transport="grpc" ;; 3) transport="httpupgrade" ;; *) error "无效选择"; return 1 ;; esac
    echo ""; echo "CF 支持端口（客户端可经这些端口走 CDN）:"
    echo " 443系: 443 2053 2083 2087 2096 8443"
    echo " 80系 : 80 8080 8880 2052 2082 2086 2095"
    echo " 选上述端口可同端口回源；选其他端口仅直连或需 CF Origin Rule"
    local port sni path="" svc="" cdn="" uuid
    prompt_port "请输入 VLESS+TLS 监听端口" "$DEFAULT_VLESS_TLS_PORT" port tcp || return 1
    prompt_domain "请输入 SNI / 证书 CN" "$DEFAULT_REALITY_SNI" sni || return 1
    if [[ "$transport" == "ws" || "$transport" == "httpupgrade" ]]; then
        # path 会写入持久化文件（双引号包裹）与分享链接：禁止空白/引号/反斜杠，防止破坏持久化格式
        local path_re='^/[^"\\[:space:]]*$'
        while true; do
            read -rp "路径 [默认 /vless]: " path || return 1; path="${path:-/vless}"
            [[ "$path" != *"'"* && "$path" =~ $path_re ]] && break
            warn "路径必须以 / 开头且不能包含空白、单引号、双引号或反斜杠，请重新输入。"
        done
    elif [[ "$transport" == "grpc" ]]; then
        local svc_re='^[a-zA-Z0-9._-]+$'
        while true; do
            read -rp "gRPC serviceName [默认 grpc]: " svc || return 1; svc="${svc:-grpc}"
            [[ "$svc" =~ $svc_re ]] && break
            warn "serviceName 仅支持字母、数字、点、下划线和短横线，请重新输入。"
        done
    fi
    echo ""; echo "是否绑定 CDN 域名？(用于生成 CDN 链接，可留空跳过)"
    echo " 前提: 域名已托管 CF 且开启橙色云代理，SSL/TLS 模式 Full 或 Full(strict)"
    read -rp "CDN 域名 [留空跳过]: " cdn || cdn=""
    if [ -n "$cdn" ] && ! is_valid_domain "$cdn"; then warn "CDN 域名无效，已忽略"; cdn=""; fi
    uuid=$("$SINGBOX_CMD" generate uuid)
    [ -n "$uuid" ] || { error "生成 UUID 失败"; return 1; }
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
    start_singbox_service || return 1
    success "VLESS + TLS ($transport) 安装配置完成！"
    if [ -n "$cdn" ]; then
        echo -e "${GREEN}${BOLD}CDN 节点已就绪${NC}: 域名 ${cdn}"
        echo -e "${YELLOW}CF 面板确认: 橙色云开启，SSL/TLS 模式 Full 或 Full(strict)；自签源站需装 Origin Certificate 或用 Full 模式${NC}"
    fi
    display_and_store_config_info "vless_tls" "$port"
}
install_anytls() {
    info "开始安装 AnyTLS ..."
    install_singbox_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    local port sni password
    prompt_port "请输入 AnyTLS 监听端口" "$DEFAULT_ANYTLS_PORT" port tcp || return 1
    prompt_domain "请输入 SNI / 证书 CN" "$DEFAULT_REALITY_SNI" sni || return 1
    prompt_secret "密码" password 16 || return 1
    generate_anytls_cert "$port" "$sni" || return 1
    cfg_load_inbounds || return 1
    add_anytls_inbound "$port" "$password" "$sni" || return 1
    cfg_commit || return 1
    NODE_ANYTLS_PASSWORD["$port"]="$password"
    NODE_ANYTLS_SNI["$port"]="$sni"
    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
    create_systemd_service || return 1
    start_singbox_service || return 1
    success "AnyTLS 安装配置完成！"
    echo -e "${YELLOW}安全提示: 分享链接带 insecure=1（自签便捷模式）。如需安全第一，导入根 CA 并关闭 insecure（见节点信息菜单的导出功能）。${NC}"
    echo -e " 根 CA: ${ANYTLS_CA_PEM}（10 年）；服务器证书 3650 天，可用「系统维护 → 续期 AnyTLS 证书」续期"
    display_and_store_config_info "anytls" "$port"
}
install_socks5() {
    info "开始安装 SOCKS5 落地节点 ..."
    install_singbox_core || return 1
    get_server_ips || return 1
    choose_link_ip_mode
    local port user pass def_user
    prompt_port "请输入 SOCKS5 监听端口" "$DEFAULT_SOCKS5_PORT" port both || return 1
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
    start_singbox_service || return 1
    success "SOCKS5 落地节点安装配置完成！"
    echo -e "${YELLOW}SOCKS5 明文协议，仅建议服务器间中转/自用落地，切勿直接暴露公网给不可信客户端${NC}"
    display_and_store_config_info "socks5" "$port"
}
install_node_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 安装节点${NC}"
        echo "================================================"
        echo " 1. VLESS + Reality + Vision（抗审查首选）"
        echo " 2. VLESS + TLS（ws/grpc/httpupgrade，可套 CDN）"
        echo " 3. Hysteria2（UDP 高速）"
        echo " 4. AnyTLS（TLS 伪装，补充协议）"
        echo " 5. SOCKS5 落地（明文，仅中转/落地）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-5]: " c || return
        case "$c" in
            1) install_reality_only || warn "安装未完成或已取消。" ;;
            2) install_vless_tls || warn "安装未完成或已取消。" ;;
            3) install_hysteria2_only || warn "安装未完成或已取消。" ;;
            4) install_anytls || warn "安装未完成或已取消。" ;;
            5) install_socks5 || warn "安装未完成或已取消。" ;;
            0) return ;;
            *) warn "无效选项"; sleep 1; continue ;;
        esac
        pause "按任意键返回子菜单..."
    done
}

# ============================================================================
# 节点删除 / 卸载
# ============================================================================

# ============================================================================
# 修改 / 开关已有 Hysteria2 节点的端口跳跃
# ============================================================================
manage_hy2_port_hop() {
    if [ ${#NODE_HY2_PASSWORD[@]} -eq 0 ]; then
        warn "当前没有任何 Hysteria2 节点。"
        return 0
    fi
    echo "================================================"
    echo -e "${CYAN}${BOLD} 修改 Hysteria2 端口跳跃${NC}"
    echo "================================================"
    local -a hy2_ports=()
    local i=1 p cur
    for p in "${!NODE_HY2_PASSWORD[@]}"; do
        cur="${NODE_HY2_HOP[$p]:-未开启}"
        echo " [$i] Hysteria2 端口 ${p}  (当前跳跃: ${cur})"
        hy2_ports+=("$p")
        i=$((i+1))
    done
    echo "================================================"
    local sel; read -rp "请选择要修改的节点序号（直接回车取消）: " sel || return 0
    [ -z "$sel" ] && { info "已取消。"; return 0; }
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( 10#$sel < 1 || 10#$sel > ${#hy2_ports[@]} )); then
        error "无效序号。"; return 0
    fi
    local target_p="${hy2_ports[$((10#$sel - 1))]}"
    local old_range="${NODE_HY2_HOP[$target_p]:-}"

    echo ""
    echo "当前节点: Hysteria2 端口 ${target_p}（跳跃状态: ${old_range:-未开启}）"
    echo " 1. 开启 / 修改跳跃端口段"
    echo " 2. 关闭端口跳跃（恢复仅主端口）"
    echo " 0. 取消"
    local act; read -rp "请选择 [0-2]: " act || return 0

    case "$act" in
        1)
            if ! command -v iptables &>/dev/null; then
                warn "端口跳跃依赖 iptables 进行 UDP 端口转发。"
                if ! attempt_install_package "iptables" "端口跳跃转发工具(iptables)"; then
                    warn "未安装 iptables，操作已取消。"; return 0
                fi
            fi
            local hop_start hop_end existing_p existing_range es ee yn
            while true; do
                read -rp "新的跳跃起始端口 [建议 20000]: " hop_start || return 0
                read -rp "新的跳跃结束端口 [建议范围 1000 内，如 21000]: " hop_end || return 0
                if ! is_valid_port "$hop_start" || ! is_valid_port "$hop_end"; then
                    warn "端口必须是 1-65535 的整数"; continue
                fi
                hop_start=$((10#$hop_start))
                hop_end=$((10#$hop_end))
                if (( hop_start >= hop_end )); then
                    warn "起始端口必须小于结束端口"; continue
                fi
                if (( hop_end - hop_start < 10 )); then
                    read -rp "跳跃范围太小（至少 10 个端口）；仍要用? (y/N): " yn || yn="n"
                    [[ "$yn" =~ ^[Yy]$ ]] || continue
                fi
                if (( hop_end - hop_start > 5000 )); then
                    read -rp "跳跃范围超过 5000，可能触发异常流量告警；继续? (y/N): " yn || yn="n"
                    [[ "$yn" =~ ^[Yy]$ ]] || continue
                fi
                if (( hop_start <= 10#$target_p && 10#$target_p <= hop_end )); then
                    warn "跳跃范围不能包含主端口 $target_p"; continue
                fi
                local conflict=""
                conflict=$(_hop_range_conflict "$hop_start" "$hop_end" "$target_p") || conflict=""
                if [ -n "$conflict" ]; then
                    warn "跳跃范围包含已占用端口（$conflict），请重新输入"; continue
                fi
                for existing_p in "${!NODE_HY2_HOP[@]}"; do
                    [ "$existing_p" == "$target_p" ] && continue
                    existing_range="${NODE_HY2_HOP[$existing_p]:-}"
                    [ -n "$existing_range" ] || continue
                    IFS=':' read -r es ee <<< "$existing_range"
                    if (( hop_start <= 10#$ee && 10#$es <= hop_end )); then
                        warn "与端口 $existing_p 的跳跃范围 $es:$ee 重叠，请重新输入"; continue 2
                    fi
                done
                break
            done

            if [ -n "$old_range" ]; then
                IFS=':' read -r _os _oe <<< "$old_range"
                hy2_hop_iptables_remove_one "$target_p" "$_os" "$_oe" || true
            fi
            NODE_HY2_HOP["$target_p"]="${hop_start}:${hop_end}"
            hy2_hop_install_helper >/dev/null 2>&1 || true
            hy2_hop_iptables_apply_one "$target_p" "$hop_start" "$hop_end" || warn "iptables 规则应用失败"
            save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
            success "已更新 Hysteria2 端口 ${target_p} 跳跃范围为: ${hop_start}:${hop_end}"
            echo ""
            display_and_store_config_info "hysteria2" "$target_p"
            ;;
        2)
            if [ -z "$old_range" ]; then
                info "该节点本未开启端口跳跃，无需关闭。"
                return 0
            fi
            IFS=':' read -r _os _oe <<< "$old_range"
            hy2_hop_iptables_remove_one "$target_p" "$_os" "$_oe" || true
            unset 'NODE_HY2_HOP[$target_p]'
            hy2_hop_install_helper >/dev/null 2>&1 || true
            save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
            success "已关闭 Hysteria2 端口 ${target_p} 的端口跳跃（旧规则 ${_os}:${_oe} 已清理）。"
            ;;
        *)
            info "已取消。"
            ;;
    esac
}


# ============================================================================
# 统一修改节点配置（端口 / SNI / VLESS-TLS 参数合并交互，未改动则不重启）
# ============================================================================
modify_node_config() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { warn "配置文件不存在，请先安装节点。"; return 0; }
    [ -n "$SINGBOX_CMD" ] || find_and_set_singbox_cmd
    [ -n "$SINGBOX_CMD" ] || { error "未找到 sing-box 命令。"; return 0; }

    local -a sel_port=() sel_proto=()
    local p any=false
    for p in "${!NODE_HY2_PASSWORD[@]}"; do sel_port+=("$p"); sel_proto+=(hy2); any=true; done
    for p in "${!NODE_REALITY_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(reality); any=true; done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(vless-tls); any=true; done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do sel_port+=("$p"); sel_proto+=(anytls); any=true; done
    for p in "${!NODE_SOCKS5_USER[@]}"; do sel_port+=("$p"); sel_proto+=(socks5); any=true; done

    $any || { warn "当前没有任何节点。"; return 0; }

    echo "================================================"
    echo -e "${CYAN}${BOLD} 修改节点配置（端口 / SNI / VLESS-TLS 参数）${NC}"
    echo "================================================"
    local i=1 idx proto
    for p in "${sel_port[@]}"; do
        idx=$((i-1))
        proto="${sel_proto[$idx]}"
        case "$proto" in
            hy2)       echo " [$i] hy2       端口: ${p} | SNI: ${NODE_HY2_SNI[$p]:-无}" ;;
            reality)   echo " [$i] reality   端口: ${p} | SNI: ${NODE_REALITY_SNI[$p]:-无}" ;;
            vless-tls)
                local _tp="${NODE_VLESS_TLS_TYPE[$p]:-ws}" _extra=""
                if [[ "$_tp" == "ws" || "$_tp" == "httpupgrade" ]]; then
                    _extra=" | Path: ${NODE_VLESS_TLS_PATH[$p]:-/}"
                elif [[ "$_tp" == "grpc" ]]; then
                    _extra=" | Svc: ${NODE_VLESS_TLS_SVC[$p]:-grpc}"
                fi
                [ -n "${NODE_VLESS_TLS_CDN[$p]:-}" ] && _extra="${_extra} | CDN: ${NODE_VLESS_TLS_CDN[$p]}"
                echo " [$i] vless-tls 端口: ${p} (${_tp}) | SNI: ${NODE_VLESS_TLS_SNI[$p]:-无}${_extra}" ;;
            anytls)    echo " [$i] anytls    端口: ${p} | SNI: ${NODE_ANYTLS_SNI[$p]:-无}" ;;
            socks5)    echo " [$i] socks5    端口: ${p} | (无 SNI)" ;;
        esac
        i=$((i+1))
    done
    echo "================================================"

    local choice
    read -rp "请选择要修改的节点序号（直接回车取消）: " choice || return 0
    [ -z "$choice" ] && { info "已取消。"; return 0; }
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( 10#$choice < 1 || 10#$choice > ${#sel_port[@]} )); then
        error "无效序号。"; return 0
    fi

    idx=$((10#$choice - 1))
    local old_port="${sel_port[$idx]}"
    local target_proto="${sel_proto[$idx]}"
    local old_sni="" l4_proto="tcp" old_tag="" tag_prefix="" disp_mode=""
    local vless_tp="" old_path="" old_svc="" old_cdn=""

    case "$target_proto" in
        hy2)
            old_sni="${NODE_HY2_SNI[$old_port]:-}"
            l4_proto="udp"; tag_prefix="hy2-in-"; disp_mode="hysteria2" ;;
        reality)
            old_sni="${NODE_REALITY_SNI[$old_port]:-}"
            l4_proto="tcp"; tag_prefix="vless-in-"; disp_mode="reality" ;;
        vless-tls)
            old_sni="${NODE_VLESS_TLS_SNI[$old_port]:-}"
            vless_tp="${NODE_VLESS_TLS_TYPE[$old_port]:-ws}"
            old_path="${NODE_VLESS_TLS_PATH[$old_port]:-}"
            old_svc="${NODE_VLESS_TLS_SVC[$old_port]:-}"
            old_cdn="${NODE_VLESS_TLS_CDN[$old_port]:-}"
            l4_proto="tcp"; tag_prefix="vless-tls-in-"; disp_mode="vless_tls" ;;
        anytls)
            old_sni="${NODE_ANYTLS_SNI[$old_port]:-}"
            l4_proto="tcp"; tag_prefix="anytls-in-"; disp_mode="anytls" ;;
        socks5)
            old_sni=""
            l4_proto="both"; tag_prefix="socks-in-"; disp_mode="socks5" ;;
    esac
    old_tag="${tag_prefix}${old_port}"
    local _match
    _match=$(jq --arg t "$old_tag" '[.inbounds[]? | select(.tag==$t)] | length' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo 0)
    if [ "$_match" != "1" ]; then
        error "配置中 tag=${old_tag} 匹配数=${_match}（应为 1），状态与配置已脱节，已中止修改以免假成功/覆盖。"
        return 0
    fi

    echo ""
    info "正在修改: ${target_proto} (当前端口: ${old_port}${old_sni:+, 当前 SNI: ${old_sni}})"
    echo "提示: 直接按回车表示保持该项原值不变。"
    echo "------------------------------------------------"

    # 1. 询问新 SNI（SOCKS5 跳过）
    local new_sni="$old_sni" in_sni=""
    if [ "$target_proto" != "socks5" ]; then
        while true; do
            read -rp "请输入新的 SNI [回车保持不变: ${old_sni}]: " in_sni || return 0
            if [ -z "$in_sni" ]; then
                new_sni="$old_sni"
                break
            elif is_valid_domain "$in_sni"; then
                new_sni="$in_sni"
                break
            else
                warn "请输入有效的域名。"
            fi
        done
    fi

    # 2. 询问新端口
    local new_port="$old_port" in_port=""
    while true; do
        read -rp "请输入新的监听端口 [回车保持不变: ${old_port}]: " in_port || return 0
        if [ -z "$in_port" ]; then
            new_port="$old_port"
            break
        fi
        if ! is_valid_port "$in_port"; then
            warn "端口号必须是 1-65535 之间的整数。"; continue
        fi
        in_port=$((10#$in_port))
        if [ "$in_port" == "$old_port" ]; then
            new_port="$old_port"
            break
        fi
        if is_port_in_use "$in_port" "$l4_proto"; then
            local proc; proc=$(get_port_process "$in_port" "$l4_proto")
            warn "端口 ${in_port} 已被进程 '${proc:-未知}' 占用，请换一个端口。"; continue
        fi
        if _port_used_in_config "$in_port" "$l4_proto"; then
            warn "端口 ${in_port} 已被配置文件中其他节点占用，请换一个端口。"; continue
        fi
        if [[ "$l4_proto" == "udp" || "$l4_proto" == "both" ]]; then
            local own_hop="${NODE_HY2_HOP[$old_port]:-}"
            if [ -n "$own_hop" ]; then
                local _os _oe
                IFS=':' read -r _os _oe <<< "$own_hop"
                if (( 10#_os <= in_port && in_port <= 10#_oe )); then
                    warn "新端口 ${in_port} 落在了当前节点的跳跃区间 (${_os}-${_oe}) 内，请先修改跳跃区间或换个端口。"; continue
                fi
            fi
            local hp hr _hs _he hop_conflict=false
            for hp in "${!NODE_HY2_HOP[@]}"; do
                [ "$hp" == "$old_port" ] && continue
                hr="${NODE_HY2_HOP[$hp]:-}"
                [ -n "$hr" ] || continue
                IFS=':' read -r _hs _he <<< "$hr"
                if (( 10#_hs <= in_port && in_port <= 10#_he )); then
                    warn "新端口 ${in_port} 落在了 Hy2 端口 ${hp} 的跳跃区间 (${_hs}-${_he}) 内，请换个端口。"; hop_conflict=true; break
                fi
            done
            $hop_conflict && continue
        fi
        new_port="$in_port"
        break
    done

    # 3. 若为 VLESS+TLS，额外询问 path / serviceName / CDN 域名
    local new_path="$old_path" new_svc="$old_svc" new_cdn="$old_cdn"
    if [ "$target_proto" == "vless-tls" ]; then
        if [[ "$vless_tp" == "ws" || "$vless_tp" == "httpupgrade" ]]; then
            local path_re='^/[^"\\[:space:]]*$' in_path=""
            while true; do
                read -rp "请输入新的路径 path [回车保持不变: ${old_path:-/vless}]: " in_path || return 0
                if [ -z "$in_path" ]; then
                    new_path="$old_path"
                    break
                elif [[ "$in_path" != *"'"* && "$in_path" =~ $path_re ]]; then
                    new_path="$in_path"
                    break
                else
                    warn "路径必须以 / 开头且不能包含空白、单引号、双引号或反斜杠。"
                fi
            done
        elif [[ "$vless_tp" == "grpc" ]]; then
            local svc_re='^[a-zA-Z0-9._-]+$' in_svc=""
            while true; do
                read -rp "请输入新的 gRPC serviceName [回车保持不变: ${old_svc:-grpc}]: " in_svc || return 0
                if [ -z "$in_svc" ]; then
                    new_svc="$old_svc"
                    break
                elif [[ "$in_svc" =~ $svc_re ]]; then
                    new_svc="$in_svc"
                    break
                else
                    warn "serviceName 仅支持字母、数字、点、下划线和短横线。"
                fi
            done
        fi

        local in_cdn=""
        while true; do
            read -rp "请输入新的 CDN 域名 [回车保持: ${old_cdn:-未绑定}; 输入 - 清空]: " in_cdn || return 0
            if [ -z "$in_cdn" ]; then
                new_cdn="$old_cdn"
                break
            elif [[ "$in_cdn" == "-" || "$in_cdn" == "none" ]]; then
                new_cdn=""
                break
            elif is_valid_domain "$in_cdn"; then
                new_cdn="$in_cdn"
                break
            else
                warn "请输入有效的 CDN 域名，或输入 - 清空。"
            fi
        done
    fi

    # 4. 判断是否有任何改动
    local cfg_changed=false cdn_changed=false
    if [ "$new_sni" != "$old_sni" ] || [ "$new_port" != "$old_port" ] || [ "$new_path" != "$old_path" ] || [ "$new_svc" != "$old_svc" ]; then
        cfg_changed=true
    fi
    if [ "$new_cdn" != "$old_cdn" ]; then
        cdn_changed=true
    fi

    if ! $cfg_changed && ! $cdn_changed; then
        info "所有参数均未修改，无需重新生成配置或重启服务。"
        return 0
    fi

    # 若仅修改了 CDN 域名（config.json 无需改动也不需重启）
    if ! $cfg_changed && $cdn_changed; then
        NODE_VLESS_TLS_CDN["$old_port"]="$new_cdn"
        save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
        success "CDN 域名已更新（服务端配置未变，无需重启 sing-box）："
        display_and_store_config_info "$disp_mode" "$old_port"
        return 0
    fi

    local new_tag="${tag_prefix}${new_port}"
    local cert_root="" new_cert="" new_key="" moved_cert=false
    case "$target_proto" in
        hy2)       cert_root="$HY2_CERT_ROOT" ;;
        vless-tls) cert_root="$VLESS_TLS_CERT_ROOT" ;;
        anytls)    cert_root="$ANYTLS_CERT_ROOT" ;;
    esac

    # 5. 处理证书（先删再移，防嵌套目录冲突）
    if [ -n "$cert_root" ]; then
        new_cert="${cert_root}/${new_port}/cert.pem"
        new_key="${cert_root}/${new_port}/private.key"
        if [ "$new_sni" != "$old_sni" ]; then
            case "$target_proto" in
                hy2)       generate_hy2_cert "$new_port" "$new_sni" || return 1 ;;
                vless-tls) generate_vless_tls_cert "$new_port" "$new_sni" || return 1 ;;
                anytls)    generate_anytls_cert "$new_port" "$new_sni" || return 1 ;;
            esac
        elif [ "$new_port" != "$old_port" ] && [ -d "${cert_root}/${old_port}" ]; then
            mkdir -p "$cert_root"
            rm -rf "${cert_root}/${new_port:?}" 2>/dev/null || true
            mv -f "${cert_root}/${old_port}" "${cert_root}/${new_port}"
            moved_cert=true
        fi
    fi

    # 6. 生成并校验新 config.json
    local tmp
    tmp=$(_cfg_tmp) || { error "创建临时文件失败。"; return 1; }
    if ! jq --arg old_tag "$old_tag" --arg new_tag "$new_tag" \
            --argjson new_port "$new_port" --arg new_sni "$new_sni" \
            --arg proto "$target_proto" --arg new_cert "$new_cert" --arg new_key "$new_key" --arg old_sni "$old_sni" \
            --arg vless_tp "$vless_tp" --arg new_path "$new_path" --arg new_svc "$new_svc" '
        .inbounds |= map(
            if .tag == $old_tag then
                .tag = $new_tag
                | .listen_port = $new_port
                | if $proto == "reality" then
                    .tls.server_name = $new_sni
                    | if .tls.reality.handshake.server == $old_sni then .tls.reality.handshake.server = $new_sni else . end
                  elif $proto == "hy2" then
                    .masquerade = ("https://" + $new_sni)
                    | .tls.server_name = $new_sni
                    | .tls.certificate_path = $new_cert
                    | .tls.key_path = $new_key
                  elif $proto == "vless-tls" then
                    .tls.server_name = $new_sni
                    | .tls.certificate_path = $new_cert
                    | .tls.key_path = $new_key
                    | if ($vless_tp == "ws" or $vless_tp == "httpupgrade") then
                        .transport.path = $new_path
                      elif $vless_tp == "grpc" then
                        .transport.service_name = $new_svc
                      else . end
                  elif $proto == "anytls" then
                    .tls.server_name = $new_sni
                    | .tls.certificate_path = $new_cert
                    | .tls.key_path = $new_key
                  else . end
            else . end
        )
    ' "$SINGBOX_CONFIG_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        if $moved_cert && [ -d "${cert_root}/${new_port}" ]; then
            mv -f "${cert_root}/${new_port}" "${cert_root}/${old_port}" 2>/dev/null || true
        fi
        error "更新配置 JSON 失败。"; return 1
    fi

    if ! _cfg_commit_checked "$tmp"; then
        if $moved_cert && [ -d "${cert_root}/${new_port}" ]; then
            mv -f "${cert_root}/${new_port}" "${cert_root}/${old_port}" 2>/dev/null || true
        fi
        return 1
    fi

    if [ -n "$cert_root" ] && [ "$new_port" != "$old_port" ] && [ -d "${cert_root}/${old_port}" ]; then
        rm -rf "${cert_root}/${old_port:?}" 2>/dev/null || true
    fi

    # 7. 迁移持久化关联数组与路由绑定
    if [ "$new_port" != "$old_port" ]; then
        case "$target_proto" in
            hy2)
                NODE_HY2_PASSWORD["$new_port"]="${NODE_HY2_PASSWORD[$old_port]}"
                NODE_HY2_OBFS["$new_port"]="${NODE_HY2_OBFS[$old_port]:-}"
                NODE_HY2_SNI["$new_port"]="$new_sni"
                if [ -n "${NODE_HY2_RELAY[$old_port]:-}" ]; then NODE_HY2_RELAY["$new_port"]="${NODE_HY2_RELAY[$old_port]}"; fi
                unset 'NODE_HY2_PASSWORD[$old_port]' 'NODE_HY2_OBFS[$old_port]' 'NODE_HY2_SNI[$old_port]' 'NODE_HY2_RELAY[$old_port]'
                if [ -n "${NODE_HY2_HOP[$old_port]:-}" ]; then
                    local hop_val="${NODE_HY2_HOP[$old_port]}" _hs _he
                    IFS=':' read -r _hs _he <<< "$hop_val"
                    hy2_hop_iptables_remove_one "$old_port" "$_hs" "$_he" || true
                    NODE_HY2_HOP["$new_port"]="$hop_val"
                    unset 'NODE_HY2_HOP[$old_port]'
                    save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
                    hy2_hop_install_helper >/dev/null 2>&1 || true
                    hy2_hop_iptables_apply_one "$new_port" "$_hs" "$_he" || warn "新端口跳跃规则应用失败"
                fi
                ;;
            reality)
                NODE_REALITY_UUID["$new_port"]="${NODE_REALITY_UUID[$old_port]}"
                NODE_REALITY_PUBLIC_KEY["$new_port"]="${NODE_REALITY_PUBLIC_KEY[$old_port]:-}"
                NODE_REALITY_SNI["$new_port"]="$new_sni"
                NODE_REALITY_SHORT_ID["$new_port"]="${NODE_REALITY_SHORT_ID[$old_port]:-}"
                NODE_REALITY_FP["$new_port"]="${NODE_REALITY_FP[$old_port]:-chrome}"
                if [ -n "${NODE_REALITY_RELAY[$old_port]:-}" ]; then NODE_REALITY_RELAY["$new_port"]="${NODE_REALITY_RELAY[$old_port]}"; fi
                unset 'NODE_REALITY_UUID[$old_port]' 'NODE_REALITY_PUBLIC_KEY[$old_port]' 'NODE_REALITY_SNI[$old_port]' 'NODE_REALITY_SHORT_ID[$old_port]' 'NODE_REALITY_FP[$old_port]' 'NODE_REALITY_RELAY[$old_port]'
                ;;
            vless-tls)
                NODE_VLESS_TLS_UUID["$new_port"]="${NODE_VLESS_TLS_UUID[$old_port]}"
                NODE_VLESS_TLS_TYPE["$new_port"]="$vless_tp"
                NODE_VLESS_TLS_SNI["$new_port"]="$new_sni"
                NODE_VLESS_TLS_PATH["$new_port"]="$new_path"
                NODE_VLESS_TLS_SVC["$new_port"]="$new_svc"
                NODE_VLESS_TLS_CDN["$new_port"]="$new_cdn"
                if [ -n "${NODE_VLESS_TLS_RELAY[$old_port]:-}" ]; then NODE_VLESS_TLS_RELAY["$new_port"]="${NODE_VLESS_TLS_RELAY[$old_port]}"; fi
                unset 'NODE_VLESS_TLS_UUID[$old_port]' 'NODE_VLESS_TLS_TYPE[$old_port]' 'NODE_VLESS_TLS_SNI[$old_port]' 'NODE_VLESS_TLS_PATH[$old_port]' 'NODE_VLESS_TLS_SVC[$old_port]' 'NODE_VLESS_TLS_CDN[$old_port]' 'NODE_VLESS_TLS_RELAY[$old_port]'
                ;;
            anytls)
                NODE_ANYTLS_PASSWORD["$new_port"]="${NODE_ANYTLS_PASSWORD[$old_port]}"
                NODE_ANYTLS_SNI["$new_port"]="$new_sni"
                if [ -n "${NODE_ANYTLS_RELAY[$old_port]:-}" ]; then NODE_ANYTLS_RELAY["$new_port"]="${NODE_ANYTLS_RELAY[$old_port]}"; fi
                unset 'NODE_ANYTLS_PASSWORD[$old_port]' 'NODE_ANYTLS_SNI[$old_port]' 'NODE_ANYTLS_RELAY[$old_port]'
                ;;
            socks5)
                NODE_SOCKS5_USER["$new_port"]="${NODE_SOCKS5_USER[$old_port]}"
                NODE_SOCKS5_PASS["$new_port"]="${NODE_SOCKS5_PASS[$old_port]:-}"
                if [ -n "${NODE_SOCKS5_RELAY[$old_port]:-}" ]; then NODE_SOCKS5_RELAY["$new_port"]="${NODE_SOCKS5_RELAY[$old_port]}"; fi
                unset 'NODE_SOCKS5_USER[$old_port]' 'NODE_SOCKS5_PASS[$old_port]' 'NODE_SOCKS5_RELAY[$old_port]'
                ;;
        esac

        if [ ${#DOMAIN_ROUTES[@]} -gt 0 ]; then
            local -a _updated_routes=()
            local _r _rib _rm _rv _rrt
            for _r in "${DOMAIN_ROUTES[@]}"; do
                IFS='|' read -r _rib _rm _rv _rrt <<< "$_r"
                [ "$_rib" == "$old_tag" ] && _rib="$new_tag"
                _updated_routes+=("${_rib}|${_rm}|${_rv}|${_rrt}")
            done
            DOMAIN_ROUTES=("${_updated_routes[@]}")
        fi

        save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
        save_relays_to_file >/dev/null 2>&1 || true
        rebuild_route_and_outbounds || return 1
    else
        case "$target_proto" in
            hy2)       NODE_HY2_SNI["$old_port"]="$new_sni" ;;
            reality)   NODE_REALITY_SNI["$old_port"]="$new_sni" ;;
            vless-tls)
                NODE_VLESS_TLS_SNI["$old_port"]="$new_sni"
                NODE_VLESS_TLS_PATH["$old_port"]="$new_path"
                NODE_VLESS_TLS_SVC["$old_port"]="$new_svc"
                NODE_VLESS_TLS_CDN["$old_port"]="$new_cdn"
                ;;
            anytls)    NODE_ANYTLS_SNI["$old_port"]="$new_sni" ;;
        esac
        save_persistent_info || warn "持久化保存失败（请检查磁盘空间/权限）"
        info "正在重启 Sing-box 服务使新配置生效..."
        svc_restart || true; _wait_svc_active || true
        if svc_is_active; then
            success "Sing-box 服务已重启。"
        else
            error "服务重启失败，请用「实时日志」排查。"; return 1
        fi
    fi

    success "节点修改完成！新配置信息如下："
    display_and_store_config_info "$disp_mode" "$new_port"
}


# ============================================================================
# 修改 Reality 回落伪装目标（handshake server / server_port）
# ============================================================================
manage_reality_handshake() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { warn "配置文件不存在，请先安装节点。"; return 0; }
    [ -n "$SINGBOX_CMD" ] || find_and_set_singbox_cmd
    [ -n "$SINGBOX_CMD" ] || { error "未找到 sing-box 命令。"; return 0; }

    if [ ${#NODE_REALITY_UUID[@]} -eq 0 ]; then
        warn "当前没有任何 Reality 节点。"
        return 0
    fi

    echo "================================================"
    echo -e "${CYAN}${BOLD} 修改 Reality 回落伪装目标 (handshake)${NC}"
    echo "================================================"
    local -a r_ports=()
    local i=1 p cur_srv cur_port
    for p in "${!NODE_REALITY_UUID[@]}"; do
        cur_srv=$(jq -r --arg t "vless-in-${p}" '.inbounds[]? | select(.tag==$t) | .tls.reality.handshake.server // "未知"' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo "未知")
        cur_port=$(jq -r --arg t "vless-in-${p}" '.inbounds[]? | select(.tag==$t) | .tls.reality.handshake.server_port // "未知"' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo "未知")
        echo " [$i] Reality 端口: ${p} | SNI: ${NODE_REALITY_SNI[$p]:-无} | 当前回落: ${cur_srv}:${cur_port}"
        r_ports+=("$p")
        i=$((i+1))
    done
    echo "================================================"

    local sel
    read -rp "请选择要修改的 Reality 节点序号（直接回车取消）: " sel || return 0
    [ -z "$sel" ] && { info "已取消。"; return 0; }
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( 10#$sel < 1 || 10#$sel > ${#r_ports[@]} )); then
        error "无效序号。"; return 0
    fi

    local target_p="${r_ports[$((10#$sel - 1))]}"
    local target_tag="vless-in-${target_p}"
    cur_srv=$(jq -r --arg t "$target_tag" '.inbounds[]? | select(.tag==$t) | .tls.reality.handshake.server // ""' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo "")
    cur_port=$(jq -r --arg t "$target_tag" '.inbounds[]? | select(.tag==$t) | .tls.reality.handshake.server_port // ""' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo "")

    local _hmatch
    _hmatch=$(jq --arg t "$target_tag" '[.inbounds[]? | select(.tag==$t)] | length' "$SINGBOX_CONFIG_FILE" 2>/dev/null || echo 0)
    if [ "$_hmatch" != "1" ]; then
        error "配置中 tag=${target_tag} 匹配数=${_hmatch}（应为 1），状态与配置已脱节，已中止。"
        return 0
    fi
    echo ""
    info "当前节点: Reality 端口 ${target_p}（SNI: ${NODE_REALITY_SNI[$target_p]:-无}，当前回落: ${cur_srv}:${cur_port}）"
    echo "提示: 直接按回车表示保持当前值不变（如需本地回落请显式输入 127.0.0.1 和 8443）。"
    echo "------------------------------------------------"

    local new_srv="" in_srv=""
    while true; do
        read -rp "请输入回落目标地址 [回车保持不变: ${cur_srv}]: " in_srv || return 0
        in_srv="${in_srv:-$cur_srv}"
        if is_valid_relay_host "$in_srv"; then
            new_srv="$in_srv"
            break
        else
            warn "地址无效，请输入合法的 IPv4、IPv6 或域名。"
        fi
    done

    local new_port="" in_port=""
    while true; do
        read -rp "请输入回落目标端口 [回车保持不变: ${cur_port}]: " in_port || return 0
        in_port="${in_port:-$cur_port}"
        if is_valid_port "$in_port"; then
            new_port=$((10#$in_port))
            break
        else
            warn "端口号必须是 1-65535 之间的整数。"
        fi
    done

    if [ "$new_srv" == "$cur_srv" ] && [ "$new_port" == "$cur_port" ]; then
        info "回落目标仍为 ${new_srv}:${new_port}，未发生变化，无需重启服务。"
        return 0
    fi

    local tmp
    tmp=$(_cfg_tmp) || { error "创建临时文件失败。"; return 1; }
    if ! jq --arg t "$target_tag" --arg srv "$new_srv" --argjson port "$new_port" '
        .inbounds |= map(
            if .tag == $t then
                .tls.reality.handshake.server = $srv
                | .tls.reality.handshake.server_port = $port
            else . end
        )
    ' "$SINGBOX_CONFIG_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        error "更新配置 JSON 失败。"; return 1
    fi

    _cfg_commit_checked "$tmp" || return 1

    info "正在重启 Sing-box 服务使新的回落目标生效..."
    svc_restart || true; _wait_svc_active || true
    if svc_is_active; then
        success "Reality 端口 ${target_p} 回落目标已更新为 ${new_srv}:${new_port}，服务已重启！"
        info "提示：客户端分享链接（SNI / 公钥 / UUID）无需任何改动，可直接使用。"
    else
        error "服务重启失败，请用「实时日志」排查。"; return 1
    fi
}
node_manage_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 节点管理（删除 / 修改配置 / Hy2跳跃 / Reality回落）${NC}"
        echo "================================================"
        echo " 1. 删除指定端口节点"
        echo " 2. 修改节点配置（端口 / SNI / VLESS-TLS）"
        echo " 3. 修改 / 开关 Hysteria2 端口跳跃"
        echo " 4. 修改 Reality 回落伪装目标"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-4]: " c || return
        case "$c" in
            1) delete_node || warn "删除未完成。"; echo ""; pause ;;
            2) modify_node_config || warn "修改未完成。"; echo ""; pause ;;
            3) manage_hy2_port_hop || true; echo ""; pause ;;
            4) manage_reality_handshake || warn "修改未完成。"; echo ""; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
delete_node() {
    echo "================================================"; echo "当前所有节点（同端口可能多协议，按序号选择）："
    local any=false p sel_idx=0
    local -a sel_port=() sel_proto=()
    for p in "${!NODE_HY2_PASSWORD[@]}"; do sel_port+=("$p"); sel_proto+=(hy2); any=true; done
    for p in "${!NODE_REALITY_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(reality); any=true; done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do sel_port+=("$p"); sel_proto+=(vless-tls); any=true; done
    for p in "${!NODE_SOCKS5_USER[@]}"; do sel_port+=("$p"); sel_proto+=(socks5); any=true; done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do sel_port+=("$p"); sel_proto+=(anytls); any=true; done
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
    [ -n "${sel_port[dp]:-}" ] || { error "未找到对应节点。"; return; }
    local _confirm
    read -rp "确认删除 ${sel_proto[$dp]} 端口 ${sel_port[$dp]} 节点（含其证书目录，不可恢复）? (y/N): " _confirm || return
    [[ "$_confirm" =~ ^[Yy]$ ]] || { info "已取消删除。"; return; }
    local _port _proto _ptag
    _port="${sel_port[$dp]}"; _proto="${sel_proto[$dp]}"
    case "$_proto" in
        hy2) _ptag="hy2-in-${_port}" ;;
        reality) _ptag="vless-in-${_port}" ;;
        vless-tls) _ptag="vless-tls-in-${_port}" ;;
        socks5) _ptag="socks-in-${_port}" ;;
        anytls) _ptag="anytls-in-${_port}" ;;
    esac

    # 先修改配置文件并通过内核校验，成功后才更新内存状态，
    # 避免删除失败时内存已清、磁盘未动造成的状态不一致
    if [ -f "$SINGBOX_CONFIG_FILE" ]; then
        [ -n "$SINGBOX_CMD" ] || find_and_set_singbox_cmd
        local tmp; tmp=$(_cfg_tmp) || { error "创建临时文件失败。"; return; }
        if cfg_strip_node_json "$_ptag" < "$SINGBOX_CONFIG_FILE" > "$tmp" 2>/dev/null; then
            if [ -n "$SINGBOX_CMD" ]; then
                _cfg_commit_checked "$tmp" || { warn "新配置未通过内核校验，配置文件未改动，已放弃本次删除（问题配置保留在上方提示的临时文件中）。"; return; }
            else
                mv -f "$tmp" "$SINGBOX_CONFIG_FILE"; chmod 600 "$SINGBOX_CONFIG_FILE"
            fi
        else
            rm -f "$tmp" 2>/dev/null || true
            error "从配置文件移除该节点失败（配置可能损坏）。"
            warn "配置文件未修改，已放弃本次删除（内存状态未改动）。"
            return
        fi
    fi

    # 配置已提交（或无配置文件），现在同步内存节点状态（只删选中的协议，不动同端口其他节点）
    case "${sel_proto[$dp]}" in
        hy2)
            unset 'NODE_HY2_PASSWORD[${_port}]' 'NODE_HY2_OBFS[${_port}]' \
                  'NODE_HY2_SNI[${_port}]' 'NODE_HY2_RELAY[${_port}]'
            if [ -n "${NODE_HY2_HOP[${_port}]:-}" ]; then
                local _hs="" _he=""
                IFS=':' read -r _hs _he <<< "${NODE_HY2_HOP[${_port}]}"
                if [ -n "$_hs" ] && [ -n "$_he" ]; then
                    hy2_hop_iptables_remove_one "$_port" "$_hs" "$_he" || true
                fi
                unset 'NODE_HY2_HOP[${_port}]'
            fi
            ;;
        reality)
            unset 'NODE_REALITY_UUID[${_port}]' 'NODE_REALITY_PUBLIC_KEY[${_port}]' \
                  'NODE_REALITY_SNI[${_port}]' 'NODE_REALITY_SHORT_ID[${_port}]' \
                  'NODE_REALITY_FP[${_port}]' 'NODE_REALITY_RELAY[${_port}]'
            ;;
        vless-tls)
            unset 'NODE_VLESS_TLS_UUID[${_port}]' 'NODE_VLESS_TLS_TYPE[${_port}]' \
                  'NODE_VLESS_TLS_SNI[${_port}]' 'NODE_VLESS_TLS_PATH[${_port}]' \
                  'NODE_VLESS_TLS_SVC[${_port}]' 'NODE_VLESS_TLS_CDN[${_port}]' \
                  'NODE_VLESS_TLS_RELAY[${_port}]'
            ;;
        socks5)
            unset 'NODE_SOCKS5_USER[${_port}]' 'NODE_SOCKS5_PASS[${_port}]' \
                  'NODE_SOCKS5_RELAY[${_port}]'
            ;;
        anytls)
            unset 'NODE_ANYTLS_PASSWORD[${_port}]' 'NODE_ANYTLS_SNI[${_port}]' \
                  'NODE_ANYTLS_RELAY[${_port}]'
            ;;
    esac
    info "已移除 ${sel_proto[$dp]} 端口 ${sel_port[$dp]} 节点"
    # 清理引用已删 inbound 的域名分流规则（保留 all 与引用其他 inbound 的规则）
    if [ ${#DOMAIN_ROUTES[@]} -gt 0 ]; then
        local -a _kept=(); local _rule _rib
        for _rule in "${DOMAIN_ROUTES[@]}"; do
            IFS='|' read -r _rib _ _ _ <<< "$_rule"
            if [ "$_rib" != "$_ptag" ]; then _kept+=("$_rule"); fi
        done
        DOMAIN_ROUTES=("${_kept[@]}")
    fi
    # 只清理选中协议的证书目录（按端口隔离，不影响同端口的其他节点）
    case "${sel_proto[$dp]}" in
        hy2) rm -rf "${HY2_CERT_ROOT}/${sel_port[$dp]:?}" 2>/dev/null || true ;;
        vless-tls) rm -rf "${VLESS_TLS_CERT_ROOT}/${sel_port[$dp]:?}" 2>/dev/null || true ;;
        anytls) rm -rf "${ANYTLS_CERT_ROOT}/${sel_port[$dp]:?}" 2>/dev/null || true ;;
    esac
    save_persistent_info || warn "持久化节点信息失败，请稍后用「查看配置」确认。"
    # 同步中转绑定文件（save 会按现存节点过滤 BIND，自动清掉悬空绑定）
    save_relays_to_file >/dev/null 2>&1 || true
    # 重建路由并重启：清掉引用已删除 inbound 的悬空规则
    if [ -f "$SINGBOX_CONFIG_FILE" ] && [ -n "$SINGBOX_CMD" ]; then
        if rebuild_route_and_outbounds; then
            success "节点已删除，路由与服务已同步。"
        else
            warn "节点已删除，但路由重建/重启失败，请用「实时日志」排查。"
        fi
    else
        warn "内核未就绪或配置不存在，跳过路由重建与重启。"
    fi
}
_clear_node_state() {
    NODE_HY2_PASSWORD=(); NODE_HY2_OBFS=(); NODE_HY2_SNI=(); NODE_HY2_HOP=()
    NODE_REALITY_UUID=(); NODE_REALITY_PUBLIC_KEY=(); NODE_REALITY_SNI=()
    NODE_REALITY_SHORT_ID=(); NODE_REALITY_FP=()
    NODE_VLESS_TLS_UUID=(); NODE_VLESS_TLS_TYPE=(); NODE_VLESS_TLS_SNI=()
    NODE_VLESS_TLS_PATH=(); NODE_VLESS_TLS_SVC=(); NODE_VLESS_TLS_CDN=()
    NODE_SOCKS5_USER=(); NODE_SOCKS5_PASS=()
    NODE_ANYTLS_PASSWORD=(); NODE_ANYTLS_SNI=()
    NODE_HY2_RELAY=(); NODE_REALITY_RELAY=(); NODE_VLESS_TLS_RELAY=()
    NODE_SOCKS5_RELAY=(); NODE_ANYTLS_RELAY=()
    RELAY_JSON=(); RELAY_DESC=()
    DOMAIN_ROUTES=()
}
_remove_service_files() {
    svc_stop &>/dev/null || true
    # 清理 HY2 跳跃 iptables 规则
    hy2_hop_rules_flush 2>/dev/null || true
    svc_disable &>/dev/null || true
    # 仅删除本脚本创建的服务单元（marker 或内容签名），避免误删用户/官方自定义单元
    if [ -f "$SINGBOX_SERVICE_FILE" ]; then
        if [ -f "${SINGBOX_SERVICE_FILE}.by-script" ] || grep -qF "WorkingDirectory=${SINGBOX_CONFIG_DIR}" "$SINGBOX_SERVICE_FILE" 2>/dev/null; then
            rm -f "$SINGBOX_SERVICE_FILE"
        else
            warn "服务单元非本脚本创建，已保留: ${SINGBOX_SERVICE_FILE}"
        fi
    fi
    rm -f "${SINGBOX_SERVICE_FILE}.by-script" 2>/dev/null || true
    if [ "$INIT_SYSTEM" == "openrc" ] && [ -f /etc/init.d/sing-box ]; then
        if [ -f /etc/init.d/sing-box.by-script ] || grep -q 'description="Sing-Box Service"' /etc/init.d/sing-box 2>/dev/null; then
            rc-update del sing-box default 2>/dev/null || true; rm -f /etc/init.d/sing-box
        else
            warn "OpenRC 服务非本脚本创建，已保留: /etc/init.d/sing-box"
        fi
        rm -f /etc/init.d/sing-box.by-script 2>/dev/null || true
    fi
    # 只清理官方 install.sh 的已知 drop-in，保留用户自定义 drop-in
    rm -f /etc/systemd/system/sing-box.service.d/10-donot_touch.conf 2>/dev/null || true
    rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
    svc_daemon_reload || true
}
# 仅当 sb/manager 确为本脚本产物时才删除，避免误删用户自有同名命令
_remove_shortcut_files() {
    if [ -f /usr/local/bin/sb ]; then
        if grep -q "sing-box-manager" /usr/local/bin/sb 2>/dev/null; then
            rm -f /usr/local/bin/sb
        else
            warn "/usr/local/bin/sb 非本脚本快捷命令，已保留"
        fi
    fi
    if [ -d /usr/local/lib/sing-box-manager ]; then
        if [ -f /usr/local/lib/sing-box-manager/sing-box-manager.sh ] || [ -f /usr/local/lib/sing-box-manager/hy2-hop.sh ]; then
            rm -rf /usr/local/lib/sing-box-manager
        else
            warn "/usr/local/lib/sing-box-manager 非本脚本目录，已保留"
        fi
    fi
}
_remove_binaries() {
    # 仅删除本脚本安装的内核（以 marker 为凭），避免误删官方脚本/包管理器安装的二进制
    if [ ! -f "$SINGBOX_BIN_MARKER" ]; then
        warn "未检测到本脚本的二进制安装标记，跳过删除 sing-box 可执行文件。"
        info "如确认要删除，请手动执行: rm -f ${SINGBOX_INSTALL_PATH_EXPECTED}"
        return 0
    fi
    local recorded=""
    recorded=$(head -1 "$SINGBOX_BIN_MARKER" 2>/dev/null || true)
    rm -f "$SINGBOX_INSTALL_PATH_EXPECTED" 2>/dev/null || true
    if [ -n "$recorded" ] && [ "$recorded" != "$SINGBOX_INSTALL_PATH_EXPECTED" ] && [ -f "$recorded" ]; then
        case "$recorded" in
            /usr/local/bin/*|/usr/bin/*|/bin/*|/opt/sing-box/*) rm -f "$recorded" 2>/dev/null || true ;;
            *) warn "marker 记录的二进制路径不在白名单内，跳过删除: $recorded" ;;
        esac
    fi
    rm -f "$SINGBOX_BIN_MARKER" 2>/dev/null || true
    return 0
}
uninstall_singbox() {
    warn "确定要卸载 Sing-box 吗？（可选保留配置/证书数据）"
    local c; read -rp "停止并禁用服务、删除可执行文件。是否继续? (y/N): " c || return
    [[ "$c" =~ ^[Yy]$ ]] || { info "卸载已取消。"; return; }
    _remove_service_files
    _remove_binaries
    local d cfg_removed=false
    read -rp "是否删除配置目录 ${SINGBOX_CONFIG_DIR} (含导入信息缓存/中转)? (y/N): " d || d="n"
    if [[ "$d" =~ ^[Yy]$ ]]; then
        [ -d "$SINGBOX_CONFIG_DIR" ] && rm -rf "$SINGBOX_CONFIG_DIR"
        cfg_removed=true
    else
        info "配置目录已保留。"
    fi
    read -rp "是否删除全部证书目录 (新/旧)? (y/N): " d || d="n"
    if [[ "$d" =~ ^[Yy]$ ]]; then
    warn "即将删除证书目录: $CERT_ROOT（含所有节点证书/密钥/CA）"
        rm -rf "$CERT_ROOT" "$LEGACY_HYSTERIA_CERT_DIR" "$LEGACY_VLESS_TLS_CERT_DIR" "$LEGACY_ANYTLS_CERT_DIR"
    else
        info "证书目录已保留。"
    fi
    read -rp "是否删除 sb 快捷命令与历史脚本副本? (y/N): " d || d="n"
    if [[ "$d" =~ ^[Yy]$ ]]; then
        _remove_shortcut_files
        # 仅当确认是本脚本的历史副本时才删除（与 install_script_shortcut 的签名检查一致），避免误删无关同名文件
        if [ -f /usr/local/bin/install.sh ] && grep -q "Sing-Box 多协议管理脚本" /usr/local/bin/install.sh 2>/dev/null; then
            rm -f /usr/local/bin/install.sh
            info "已删除 sb 与历史副本。"
        else
            if [ -f /usr/local/bin/install.sh ]; then
                warn "/usr/local/bin/install.sh 非本脚本副本，已保留"
            fi
            info "已删除 sb。"
        fi
    fi
    # 配置保留时节点仍在配置文件里，不清空内存状态，避免菜单显示与实际不一致
    if $cfg_removed; then _clear_node_state; fi
    SINGBOX_CMD=""
    success "Sing-box 卸载完成。"
}
uninstall_all() {
    warn "!!! 一键全部卸载 !!!"
    warn "将删除: 服务/二进制、配置目录、全部证书目录、sb 快捷命令、持久化信息、定时清理任务、证书导出文件(/root/certs-export 等)"
    local c; read -rp "输入大写 YES 确认全部删除: " c || return
    [ "$c" == "YES" ] || { info "已取消。"; return; }
    _remove_service_files
    _remove_binaries
    info "删除配置目录..."; rm -rf "$SINGBOX_CONFIG_DIR"
    info "删除证书目录..."; rm -rf "$CERT_ROOT" "$LEGACY_HYSTERIA_CERT_DIR" "$LEGACY_VLESS_TLS_CERT_DIR" "$LEGACY_ANYTLS_CERT_DIR"
    info "删除 sb 快捷命令与历史副本..."
    _remove_shortcut_files
    # 仅当确认是本脚本的历史副本时才删除，避免误删无关同名文件
    if [ -f /usr/local/bin/install.sh ] && grep -q "Sing-Box 多协议管理脚本" /usr/local/bin/install.sh 2>/dev/null; then
        rm -f /usr/local/bin/install.sh
    elif [ -f /usr/local/bin/install.sh ]; then
        warn "/usr/local/bin/install.sh 非本脚本副本，已保留"
    fi
    # 清理定时清理任务与导出文件
    if command -v crontab &>/dev/null; then
        (crontab -l 2>/dev/null | grep -vF '/usr/local/bin/cleanbak') | crontab - 2>/dev/null || true
    fi
    rm -f /usr/local/bin/cleanbak /root/anytls-ca.pem /root/anytls-client.json 2>/dev/null || true
    rm -rf /root/certs-export 2>/dev/null || true
    _clear_node_state
    success "全部卸载完成。脚本即将退出。"; sleep 1; exit 0
}

# ============================================================================
# 所有节点链接（纯链接，遵循 LINK_IP_MODE）
# ============================================================================
show_all_node_links() {
    if [ ${#NODE_HY2_PASSWORD[@]} -eq 0 ] && [ ${#NODE_REALITY_UUID[@]} -eq 0 ] \
        && [ ${#NODE_VLESS_TLS_UUID[@]} -eq 0 ] && [ ${#NODE_SOCKS5_USER[@]} -eq 0 ] \
        && [ ${#NODE_ANYTLS_PASSWORD[@]} -eq 0 ]; then
        warn "当前没有任何节点信息，请先安装节点。"; return
    fi
    echo "================================================"
    echo -e "${CYAN}${BOLD} 所有节点链接（可直接复制，IP 模式: ${LINK_IP_MODE}）${NC}"
    echo "================================================"
    local p ip sl_hop
    for p in "${!NODE_HY2_PASSWORD[@]}"; do
        echo ""; echo "[Hysteria2 - 端口 $p]"
        while IFS= read -r ip; do
            [ -n "$ip" ] || continue
            echo "$(gen_hy2_link "$p" "$ip")"
            sl_hop=$(gen_hy2_link_hop "$p" "$ip" 2>/dev/null) || sl_hop=""
            if [ -n "$sl_hop" ]; then echo "$sl_hop"; fi
        done < <(link_ip_list)
    done
    for p in "${!NODE_REALITY_UUID[@]}"; do
        echo ""; echo "[Reality (VLESS) - 端口 $p]"
        while IFS= read -r ip; do [ -n "$ip" ] && echo "$(gen_vless_link "$p" "$ip")"; done < <(link_ip_list)
    done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
        echo ""; echo "[VLESS+TLS (${NODE_VLESS_TLS_TYPE[$p]:-ws}) - 端口 $p]"
        local cdn="${NODE_VLESS_TLS_CDN[$p]:-}" sni="${NODE_VLESS_TLS_SNI[$p]:-}"
        [ -n "$cdn" ] && echo "CDN: $(gen_vless_tls_cdn_link "$p" "$cdn")"
        while IFS= read -r ip; do [ -n "$ip" ] && echo "直连: $(gen_vless_tls_link "$p" "$ip" "$p" "$sni" "direct" "VLESS-TLS-${p}")"; done < <(link_ip_list)
    done
    for p in "${!NODE_SOCKS5_USER[@]}"; do
        echo ""; echo "[SOCKS5 落地 - 端口 $p]"
        while IFS= read -r ip; do [ -n "$ip" ] && echo "$(gen_socks5_link "$p" "$ip")"; done < <(link_ip_list)
    done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
        echo ""; echo "[AnyTLS - 端口 $p]"
        while IFS= read -r ip; do [ -n "$ip" ] && echo "$(gen_anytls_link "$p" "$ip")"; done < <(link_ip_list)
        [ -f "$ANYTLS_CA_PEM" ] && { echo " [根 CA 路径] $ANYTLS_CA_PEM"; }
    done
    echo "================================================"
}

# ============================================================================
# 证书详情与复制（所有协议）
# ============================================================================
_cert_display_one() {
    local label="$1" cert="$2" key="$3"
    echo -e "${GREEN}${BOLD}[${label}]${NC}"
    echo "  证书: ${cert}"
    if [ -z "$cert" ] || [ ! -f "$cert" ]; then
        echo -e "  ${RED}❌ 文件不存在${NC}"; echo ""; return 0
    fi
    [ -n "$key" ] && echo "  私钥: ${key}（勿泄露）"
    local subj issuer serial nb na cn sans
    subj=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed 's/^subject=//') || subj=""
    issuer=$(openssl x509 -in "$cert" -noout -issuer 2>/dev/null | sed 's/^issuer=//') || issuer=""
    serial=$(openssl x509 -in "$cert" -noout -serial 2>/dev/null | sed 's/^serial=//') || serial=""
    nb=$(openssl x509 -in "$cert" -noout -startdate 2>/dev/null | sed 's/^notBefore=//') || nb=""
    na=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//') || na=""
    cn=$(echo "$subj" | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p') || cn=""
    sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | sed -n '2p' | sed 's/^[[:space:]]*//') || sans=""
    echo "  Subject: $subj"
    echo "  CN:      $cn"
    echo "  SAN:     ${sans:-无}"
    echo "  Issuer:  $issuer"
    echo "  Serial:  $serial"
    echo "  有效起:  $nb"
    echo "  有效止:  $na"
    if openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then
        local d_ok=0 d
        for d in 30 90 180 365 730 1825 3650; do
            if openssl x509 -in "$cert" -noout -checkend $((d*86400)) >/dev/null 2>&1; then
                d_ok=$d
            else
                break
            fi
        done
        echo -e "  状态:    ${GREEN}✅ 有效（剩余 ≥ ${d_ok} 天）${NC}"
    else
        echo -e "  状态:    ${RED}❌ 已过期${NC}"
    fi
    local der spki
    der=$(cert_fp_hex "$cert" 2>/dev/null) || der=""
    spki=$(cert_spki_b64 "$cert" 2>/dev/null) || spki=""
    echo ""
    echo -e "  ${YELLOW}【可复制到客户端配置】${NC}"
    if [ -n "$der" ]; then
        echo "  pinSHA256 (hex, hysteria2 官方客户端):"
        echo -e "  ${CYAN}${der}${NC}"
    fi
    if [ -n "$spki" ]; then
        echo "  certificate_public_key_sha256 (base64, sing-box 客户端):"
        echo -e "  ${CYAN}${spki}${NC}"
    fi
    return 0
}

_cert_display_pem() {
    local cert="$1"
    [ -f "$cert" ] || return 0
    echo ""
    echo "  ━━━━━ 证书 PEM 全文（可复制到客户端 certificate / certificate_path）━━━━━"
    cat "$cert"
    echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    return 0
}

_show_hy2_certs() {
    if [ ${#NODE_HY2_PASSWORD[@]} -eq 0 ]; then warn "当前没有 Hysteria2 节点"; return 0; fi
    local p cert key ask_pem="${_CERT_SHOW_PEM:-n}"
    for p in "${!NODE_HY2_PASSWORD[@]}"; do
        cert="${HY2_CERT_ROOT}/${p}/cert.pem"
        key="${HY2_CERT_ROOT}/${p}/private.key"
        echo ""
        echo -e "${MAGENTA}${BOLD}══════ Hysteria2 端口 ${p} ══════${NC}"
        _cert_display_one "Hy2-${p}" "$cert" "$key"
        if [[ "$ask_pem" =~ ^[Yy]$ ]]; then _cert_display_pem "$cert"; fi
    done
    return 0
}

_show_vless_tls_certs() {
    if [ ${#NODE_VLESS_TLS_UUID[@]} -eq 0 ]; then warn "当前没有 VLESS+TLS 节点"; return 0; fi
    local p cert key ask_pem="${_CERT_SHOW_PEM:-n}"
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
        cert="${VLESS_TLS_CERT_ROOT}/${p}/cert.pem"
        key="${VLESS_TLS_CERT_ROOT}/${p}/private.key"
        echo ""
        echo -e "${MAGENTA}${BOLD}══════ VLESS+TLS 端口 ${p} ══════${NC}"
        _cert_display_one "VLESS-TLS-${p}" "$cert" "$key"
        if [[ "$ask_pem" =~ ^[Yy]$ ]]; then _cert_display_pem "$cert"; fi
    done
    return 0
}

_show_anytls_certs() {
    if [ ${#NODE_ANYTLS_PASSWORD[@]} -eq 0 ]; then warn "当前没有 AnyTLS 节点"; return 0; fi
    local p cert key ask_pem="${_CERT_SHOW_PEM:-n}"
    echo ""
    echo -e "${MAGENTA}${BOLD}══════ AnyTLS 根 CA（客户端信任锚）══════${NC}"
    _cert_display_one "AnyTLS-RootCA" "$ANYTLS_CA_PEM" "$ANYTLS_CA_KEY"
    if [[ "$ask_pem" =~ ^[Yy]$ ]]; then _cert_display_pem "$ANYTLS_CA_PEM"; fi
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
        cert="${ANYTLS_CERT_ROOT}/${p}/cert.pem"
        key="${ANYTLS_CERT_ROOT}/${p}/private.key"
        echo ""
        echo -e "${MAGENTA}${BOLD}══════ AnyTLS 端口 ${p} ══════${NC}"
        _cert_display_one "AnyTLS-${p}" "$cert" "$key"
        if [[ "$ask_pem" =~ ^[Yy]$ ]]; then _cert_display_pem "$cert"; fi
    done
    return 0
}

_show_reality_info() {
    if [ ${#NODE_REALITY_UUID[@]} -eq 0 ]; then warn "当前没有 Reality 节点"; return 0; fi
    echo ""
    echo -e "${YELLOW}Reality 不使用证书文件，用 X25519 公私钥对 + SNI + ShortID 握手，无需 insecure / pin。${NC}"
    for p in "${!NODE_REALITY_UUID[@]}"; do
        echo ""
        echo -e "${MAGENTA}${BOLD}══════ Reality 端口 ${p} ══════${NC}"
        echo "  UUID:        ${NODE_REALITY_UUID[$p]}"
        echo "  公钥 (pbk):  ${NODE_REALITY_PUBLIC_KEY[$p]:-}"
        echo "  SNI:         ${NODE_REALITY_SNI[$p]:-}"
        echo "  ShortID:     ${NODE_REALITY_SHORT_ID[$p]:-}"
        echo "  Fingerprint: ${NODE_REALITY_FP[$p]:-chrome}"
        echo "  Flow:        xtls-rprx-vision"
        echo ""
        echo -e "${YELLOW}  客户端填写要点：${NC}"
        echo "    security=reality, publicKey=pbk, serverName=SNI, shortId=ShortID"
        echo "    不需要 allowInsecure / insecure，也不需要任何证书文件"
    done
    return 0
}

_export_all_certs() {
    local outdir="/root/certs-export"
    mkdir -p "$outdir"; chmod 700 "$outdir" 2>/dev/null || true
    local p n=0 src dest
    for p in "${!NODE_HY2_PASSWORD[@]}"; do
        src="${HY2_CERT_ROOT}/${p}/cert.pem"; dest="${outdir}/hy2-${p}-cert.pem"
        if [ -f "$src" ] && cp -f "$src" "$dest" 2>/dev/null; then n=$((n+1)); fi
    done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do
        src="${VLESS_TLS_CERT_ROOT}/${p}/cert.pem"; dest="${outdir}/vless-tls-${p}-cert.pem"
        if [ -f "$src" ] && cp -f "$src" "$dest" 2>/dev/null; then n=$((n+1)); fi
    done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
        src="${ANYTLS_CERT_ROOT}/${p}/cert.pem"; dest="${outdir}/anytls-${p}-cert.pem"
        if [ -f "$src" ] && cp -f "$src" "$dest" 2>/dev/null; then n=$((n+1)); fi
    done
    if [ -f "$ANYTLS_CA_PEM" ]; then
        if cp -f "$ANYTLS_CA_PEM" "${outdir}/anytls-ca.pem" 2>/dev/null; then n=$((n+1)); fi
    fi
    if [ "$n" -eq 0 ]; then warn "没有可导出的证书（节点证书文件不存在）。"; return 0; fi
    success "已导出 ${n} 个证书到 ${outdir}"
    echo ""
    echo "本地拉取命令（在你本机执行）："
    echo "  scp -r root@<VPS_IP>:${outdir} ./certs-export/"
    return 0
}

cert_info_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 证书详情与复制${NC}"
        echo "================================================"
        echo " 1. Hysteria2 证书（全部端口）"
        echo " 2. VLESS+TLS 证书（全部端口）"
        echo " 3. AnyTLS 证书 + 根 CA（全部端口）"
        echo " 4. Reality 公钥信息（无证书）"
        echo " 5. 全部一起显示"
        echo " 6. 导出全部证书 PEM 到 /root/certs-export/"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-6]: " c || return
        case "$c" in
            1) _CERT_SHOW_PEM="n"; read -rp "是否显示 PEM 全文? (y/N): " _CERT_SHOW_PEM || _CERT_SHOW_PEM="n"; _show_hy2_certs; pause ;;
            2) _CERT_SHOW_PEM="n"; read -rp "是否显示 PEM 全文? (y/N): " _CERT_SHOW_PEM || _CERT_SHOW_PEM="n"; _show_vless_tls_certs; pause ;;
            3) _CERT_SHOW_PEM="n"; read -rp "是否显示 PEM 全文? (y/N): " _CERT_SHOW_PEM || _CERT_SHOW_PEM="n"; _show_anytls_certs; pause ;;
            4) _show_reality_info; pause ;;
            5) _CERT_SHOW_PEM="n"; read -rp "是否显示 PEM 全文? (y/N): " _CERT_SHOW_PEM || _CERT_SHOW_PEM="n"
               _show_hy2_certs; _show_vless_tls_certs; _show_anytls_certs; _show_reality_info; pause ;;
            6) _export_all_certs; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
node_info_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 节点信息与导入链接${NC}"
        echo "================================================"
        echo " 1. 查看全部节点链接（纯链接，可复制）"
        echo " 2. 查看详细配置（含二维码）"
        echo " 3. 查看当前配置文件"
        echo " 4. 导出 AnyTLS 客户端 Pinning 配置"
            echo " 5. 证书详情与复制（全部协议）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-5]: " c || return
        case "$c" in
            1) show_all_node_links; pause ;;
            2) display_and_store_config_info "all"; pause ;;
            3) manage_singbox "view_config" || true; pause ;;
            4) _export_anytls_menu || true; pause ;;
            5) cert_info_menu ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
_export_anytls_menu() {
    if [ ${#NODE_ANYTLS_PASSWORD[@]} -eq 0 ]; then warn "当前没有 AnyTLS 节点"; return; fi
    local -a ports=(); local i=1 p
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do echo " [$i] 端口 $p"; ports+=("$p"); i=$((i+1)); done
    local sel; read -rp "选择要导出的节点序号: " sel || return
    if [[ "$sel" =~ ^[0-9]+$ ]] && (( 10#$sel >= 1 && 10#$sel <= ${#ports[@]} )); then
        export_anytls_client_config "${ports[$((10#$sel-1))]}" || true
    else error "无效序号"; fi
}

# ============================================================================
# 中转管理（按端口绑定）
# ============================================================================
# 中转服务器主机校验（允许合法域名、合法 IPv4 含私网、合法 IPv6）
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
relay_gen_tag() {
    local t i
    for ((i=0; i<20; i++)); do
        t="$1-$(openssl rand -hex 4)"
        [ -z "${RELAY_JSON[$t]:-}" ] && { echo "$t"; return 0; }
    done
    echo "$t"
}
relay_parse_server_port() {
    local input="$1"; input="${input%%/*}"; input="${input%%#*}"
    if [[ "$input" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[1]}"; echo "${BASH_REMATCH[2]}"
    elif [[ "$input" == "["* ]]; then
        echo ""; echo "" # 方括号形式畸形（如 [::1]:443junk）
    elif [[ "$input" != *"["* && "$input" == *:*:* ]]; then
        echo ""; echo "" # 裸 IPv6 必须加方括号 [IPv6]:port
    else
        echo "${input%:*}"; echo "${input##*:}"
    fi
}
save_relays_to_file() {
    mkdir -p "$(dirname "$RELAY_FILE")"
    local tmp; tmp=$(mktemp "${RELAY_FILE}.tmp.XXXXXX") || return 1
    (
        umask 077
        {
            echo "# Sing-box 中转配置（按端口绑定）"
            echo "# RELAY|<tag>|<desc>|<base64(json)>"
            echo "# BIND|<type>|<port>|<relay_tag>"
            for t in "${!RELAY_JSON[@]}"; do
                b64=$(printf '%s' "${RELAY_JSON[$t]}" | openssl base64 -A 2>/dev/null)
                d="${RELAY_DESC[$t]:-}"; d="${d//|/｜}"
                echo "RELAY|${t}|${d}|${b64}"
            done
            for p in "${!NODE_HY2_RELAY[@]}"; do [ -n "${NODE_HY2_PASSWORD[$p]:-}" ] && echo "BIND|hy2|${p}|${NODE_HY2_RELAY[$p]}"; done
            for p in "${!NODE_REALITY_RELAY[@]}"; do [ -n "${NODE_REALITY_UUID[$p]:-}" ] && echo "BIND|reality|${p}|${NODE_REALITY_RELAY[$p]}"; done
            for p in "${!NODE_VLESS_TLS_RELAY[@]}"; do [ -n "${NODE_VLESS_TLS_UUID[$p]:-}" ] && echo "BIND|vless-tls|${p}|${NODE_VLESS_TLS_RELAY[$p]}"; done
            for p in "${!NODE_SOCKS5_RELAY[@]}"; do [ -n "${NODE_SOCKS5_USER[$p]:-}" ] && echo "BIND|socks5|${p}|${NODE_SOCKS5_RELAY[$p]}"; done
            for p in "${!NODE_ANYTLS_RELAY[@]}"; do [ -n "${NODE_ANYTLS_PASSWORD[$p]:-}" ] && echo "BIND|anytls|${p}|${NODE_ANYTLS_RELAY[$p]}"; done
            local r
            for r in "${DOMAIN_ROUTES[@]}"; do echo "ROUTE|${r}"; done
            echo "# end"
        } > "$tmp"
    ) || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    if [ -s "$tmp" ]; then mv -f "$tmp" "$RELAY_FILE"; chmod 600 "$RELAY_FILE" 2>/dev/null || true; return 0; fi
    rm -f "$tmp" 2>/dev/null || true; return 1
}
load_relays_from_file() {
    RELAY_JSON=(); RELAY_DESC=()
    NODE_HY2_RELAY=(); NODE_REALITY_RELAY=(); NODE_VLESS_TLS_RELAY=(); NODE_SOCKS5_RELAY=(); NODE_ANYTLS_RELAY=()
    DOMAIN_ROUTES=()
    [ -f "$RELAY_FILE" ] || return 0
    local kind a b c d json
    while IFS='|' read -r kind a b c d || [ -n "$kind" ]; do
        [[ -z "$kind" || "$kind" == \#* ]] && continue
        case "$kind" in
            RELAY)
                [[ "$a" =~ ^(socks|hy2|vless|vmess)-[0-9a-f]{8}$ ]] || { warn "中转 tag 格式无效，已跳过: $a"; continue; }
                json=$(printf '%s' "$c" | base64 -d 2>/dev/null) || json=""
                [ -z "$json" ] && json=$(printf '%s' "$c" | openssl base64 -d -A 2>/dev/null) || true
                [ -z "$json" ] && { warn "中转 [$a] base64 解码失败，已跳过"; continue; }
                echo "$json" | jq -e --arg t "$a" 'type=="object" and .tag==$t and (.type=="socks" or .type=="hysteria2" or .type=="vless" or .type=="vmess") and (.server|type=="string") and (.server_port|type=="number")' >/dev/null 2>&1 \
                    || { warn "中转 [$a] JSON schema 无效（tag/type/server 不符），已跳过"; continue; }
                RELAY_JSON["$a"]="$json"; RELAY_DESC["$a"]="$b" ;;
            BIND)
                [[ "$b" =~ ^[0-9]+$ ]] || continue
                [[ "$c" =~ ^(socks|hy2|vless|vmess)-[0-9a-f]{8}$ ]] || continue
                case "$a" in
                    hy2) NODE_HY2_RELAY["$b"]="$c" ;;
                    reality) NODE_REALITY_RELAY["$b"]="$c" ;;
                    vless-tls) NODE_VLESS_TLS_RELAY["$b"]="$c" ;;
                    socks5) NODE_SOCKS5_RELAY["$b"]="$c" ;;
                    anytls) NODE_ANYTLS_RELAY["$b"]="$c" ;;
                esac ;;
            ROUTE)
                [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ] || continue
                [[ "$a" =~ ^(all|(hy2-in|vless-in|vless-tls-in|socks-in|anytls-in)-[0-9]+)$ ]] || continue
                case "$b" in domain|domain_suffix|domain_keyword|ip_cidr) ;; *) continue ;; esac
                [[ "$c" == *$'\x1f'* || "$c" == *$'\r'* ]] && continue
                [[ "$d" =~ ^(socks|hy2|vless|vmess)-[0-9a-f]{8}$ ]] || continue
                DOMAIN_ROUTES+=("$a|$b|$c|$d") ;;
        esac
    done < "$RELAY_FILE"
    return 0
}
parse_relay_socks5() {
    local link="$1" desc="$2" data userinfo="" hostport=""
    data="${link#*://}"; data="${data%%#*}"
    if [[ "$data" == *"@"* ]]; then
        # 按最后一个 @ 切分：密码中的裸 @ 不再导致 host 解析错位
        userinfo="${data%@*}"; hostport="${data##*@}"
    else
        hostport="$data"
    fi
    hostport="${hostport%%\?*}"
    local sp server port
    sp=$(relay_parse_server_port "$hostport"); server=$(echo "$sp" | sed -n 1p); port=$(echo "$sp" | sed -n 2p)
    is_valid_relay_host "$server" || { error "服务器地址无效（应为域名、IPv4 或 [IPv6]）: $server"; return 1; }
    is_valid_port "$port" || { error "端口无效（必须为 1-65535）: $port"; return 1; }
    local username="" password=""
    if [[ "$userinfo" == :* ]]; then error "SOCKS5 链接用户名为空但带密码，格式无效"; return 1; fi
    if [ -n "$userinfo" ]; then
        username=$(url_decode "${userinfo%%:*}")
        # 仅当存在冒号时解析密码，避免 socks5://user@host:port 把用户名误写为密码
        if [[ "$userinfo" == *:* ]]; then
            password=$(url_decode "${userinfo#*:}")
        fi
    fi
    local tag; tag=$(relay_gen_tag "socks")
    local json
    # 用 jq 构造，控制字符/引号/反斜杠全部正确转义
    if [ -n "$username" ]; then
        json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$port" \
            --arg u "$username" --arg p "$password" \
            '{type:"socks",tag:$tag,server:$server,server_port:$port,version:"5",username:$u,password:$p}') \
            || { error "构造 SOCKS5 JSON 失败"; return 1; }
    else
        json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$port" \
            '{type:"socks",tag:$tag,server:$server,server_port:$port,version:"5"}') \
            || { error "构造 SOCKS5 JSON 失败"; return 1; }
    fi
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="${desc:-SOCKS5 ${server}:${port}}"
    success "已添加 SOCKS5: ${RELAY_DESC[$tag]}"
}
parse_relay_hy2() {
    local link="$1" desc="$2" data userinfo rest hostport
    data="${link#*://}"
    # 必须含密码部分，否则会把 host:port 误当密码
    [[ "$data" == *"@"* ]] || { error "hy2 链接缺少密码部分（应为 hy2://密码@host:port）"; return 1; }
    userinfo="${data%@*}"; rest="${data##*@}"
    hostport="${rest%%\?*}"; hostport="${hostport%%#*}"
    local sp server port
    sp=$(relay_parse_server_port "$hostport"); server=$(echo "$sp" | sed -n 1p); port=$(echo "$sp" | sed -n 2p)
    is_valid_relay_host "$server" || { error "服务器地址无效（应为域名、IPv4 或 [IPv6]）: $server"; return 1; }
    is_valid_port "$port" || { error "端口无效（必须为 1-65535）: $port"; return 1; }
    local params="" sni="" insecure="false" obfs_type="" obfs_pw=""
    [[ "$rest" == *"?"* ]] && { params="${rest#*\?}"; params="${params%%#*}"; }
    if [ -n "$params" ]; then
        local pair k v; local -a _pairs=()
        # 命令级 IFS 只影响这条 read，不污染函数剩余作用域
        IFS='&' read -ra _pairs <<< "$params"
        for pair in "${_pairs[@]}"; do
            k="${pair%%=*}"; v=$(url_decode "${pair#*=}")
            case "$k" in
                sni) sni="$v" ;;
                insecure) [[ "$v" == "1" || "$v" == "true" ]] && insecure="true" ;;
                obfs) obfs_type="$v" ;;
                obfs-password) obfs_pw="$v" ;;
            esac
        done
    fi
    if [ -n "$sni" ] && ! is_valid_domain "$sni"; then error "Hysteria2 SNI 无效: $sni"; return 1; fi
    if [ -n "$obfs_type" ] && [ "$obfs_type" != "salamander" ]; then error "不支持的 Hysteria2 obfs 类型: $obfs_type（仅 salamander）"; return 1; fi
    if [ "$obfs_type" == "salamander" ] && [ -z "$obfs_pw" ]; then error "Hysteria2 obfs=salamander 缺少 obfs-password"; return 1; fi
    if [ -z "$obfs_type" ] && [ -n "$obfs_pw" ]; then error "Hysteria2 有 obfs-password 但未指定 obfs=salamander"; return 1; fi
    local tag; tag=$(relay_gen_tag "hy2")
    local json
    json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$port" \
        --arg pass "$(url_decode "$userinfo")" --arg sni "$sni" --argjson insecure "$insecure" \
        --arg obfs_type "$obfs_type" --arg obfs_pw "$obfs_pw" '
        {type:"hysteria2",tag:$tag,server:$server,server_port:$port,password:$pass,
         tls:{enabled:true,server_name:$sni,alpn:["h3"],insecure:$insecure}}
        + (if $obfs_type=="salamander" and $obfs_pw!="" then {obfs:{type:"salamander",password:$obfs_pw}} else {} end)') \
        || { error "构造 Hysteria2 JSON 失败"; return 1; }
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="${desc:-Hysteria2 ${server}:${port}}"
    success "已添加 Hysteria2: ${RELAY_DESC[$tag]}"
}
parse_relay_vless() {
    local link="$1" desc="$2" data uuid rest hostport
    data="${link#*://}"; uuid="${data%%@*}"; rest="${data#*@}"
    [[ "$data" == *"@"* ]] || { error "VLESS 链接缺少 UUID 部分（应为 vless://uuid@host:port）"; return 1; }
    hostport="${rest%%\?*}"; hostport="${hostport%%#*}"
    local sp server port
    sp=$(relay_parse_server_port "$hostport"); server=$(echo "$sp" | sed -n 1p); port=$(echo "$sp" | sed -n 2p)
    is_valid_relay_host "$server" || { error "服务器地址无效（应为域名、IPv4 或 [IPv6]）: $server"; return 1; }
    is_valid_port "$port" || { error "端口无效（必须为 1-65535）: $port"; return 1; }
    local params="" security="none" sni="" flow="" pbk="" sid="" fp="chrome" net="tcp" path="" host="" svc="" insecure="false"
    [[ "$rest" == *"?"* ]] && { params="${rest#*\?}"; params="${params%%#*}"; }
    if [ -n "$params" ]; then
        local pair k v; local -a _pairs=()
        # 命令级 IFS 只影响这条 read，不污染函数剩余作用域
        IFS='&' read -ra _pairs <<< "$params"
        for pair in "${_pairs[@]}"; do
            k="${pair%%=*}"; v=$(url_decode "${pair#*=}")
            case "$k" in
                security) security="$v" ;; sni) sni="$v" ;; flow) flow="$v" ;;
                pbk) pbk="$v" ;; sid) sid="$v" ;; fp) fp="$v" ;; type) net="$v" ;;
                path) path="$v" ;; host) host="$v" ;; serviceName) svc="$v" ;;
                insecure|allowInsecure) [[ "$v" == "1" || "$v" == "true" ]] && insecure="true" ;;
            esac
        done
    fi
    case "$security" in
        none|tls|reality) ;;
        *) error "不支持的 VLESS security: $security（仅 none/tls/reality，小写）"; return 1 ;;
    esac
    case "$net" in
        tcp|ws|grpc|httpupgrade) ;;
        *) error "不支持的 VLESS 传输类型 type: $net（仅 tcp/ws/grpc/httpupgrade）"; return 1 ;;
    esac
    [[ "$uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
        || { error "VLESS UUID 格式无效: $uuid"; return 1; }
    if [ -n "$flow" ] && [ "$flow" != "xtls-rprx-vision" ]; then error "不支持的 VLESS flow: $flow"; return 1; fi
    if [ -n "$sni" ] && ! is_valid_domain "$sni"; then error "VLESS SNI 无效: $sni"; return 1; fi
    if [ -n "$host" ] && ! is_valid_domain "$host"; then error "VLESS host 无效: $host"; return 1; fi
    case "$fp" in
        chrome|firefox|safari|ios|android|edge|360|qq|random|randomized) ;;
        *) error "不支持的 uTLS 指纹 fp: $fp"; return 1 ;;
    esac
    if [[ "$security" == "reality" ]]; then
        [ -z "$pbk" ] && { error "REALITY 缺少公钥(pbk)"; return 1; }
        [[ "$pbk" =~ ^[A-Za-z0-9_-]{43}$ ]] || { error "REALITY 公钥(pbk)格式无效（应为 43 位 base64url）"; return 1; }
        [ -z "$sni" ] && { error "REALITY 缺少 SNI"; return 1; }
        if [ -n "$sid" ] && ! [[ "$sid" =~ ^([0-9a-fA-F]{2}){1,8}$ ]]; then error "REALITY short_id(sid)格式无效（偶数位 hex，最长 16）: $sid"; return 1; fi
    elif [[ "$security" == "tls" ]]; then
        [ -z "$sni" ] && { error "TLS 缺少 SNI（sni 必填）"; return 1; }
    fi
    local tag; tag=$(relay_gen_tag "vless")
    local json
    json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$port" \
        --arg uuid "$uuid" --arg flow "$flow" --arg security "$security" --arg sni "$sni" \
        --arg fp "$fp" --arg pbk "$pbk" --arg sid "$sid" --arg net "$net" \
        --arg path "$path" --arg host "$host" --arg svc "$svc" --argjson insecure "$insecure" '
        {type:"vless",tag:$tag,server:$server,server_port:$port,uuid:$uuid}
        + (if $flow!="" then {flow:$flow} else {} end)
        + (if $security=="reality" then
             {tls:{enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp},
                   reality:{enabled:true,public_key:$pbk,short_id:$sid}}}
           elif $security=="tls" then
             {tls:{enabled:true,server_name:$sni,alpn:["h2","http/1.1"],insecure:$insecure,utls:{enabled:true,fingerprint:$fp}}}
           else {tls:{enabled:false}} end)
        + (if $net=="ws" or $net=="httpupgrade" then
             {transport:({type:$net,path:(if $path=="" then "/" else $path end)}
               + (if $host!="" then {headers:{Host:$host}} else {} end))}
           elif $net=="grpc" then
             {transport:{type:"grpc",service_name:(if $svc=="" then "grpc" else $svc end)}}
           else {} end)') \
        || { error "构造 VLESS JSON 失败"; return 1; }
    local d
    if [[ "$security" == "reality" ]]; then d="${desc:-VLESS+REALITY ${server}:${port} (SNI: ${sni})}";
    else d="${desc:-VLESS ${server}:${port}}"; fi
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="$d"
    success "已添加 VLESS: $d"
}
parse_relay_vmess() {
    local link="$1" desc="$2" b64 json_in
    b64="${link#vmess://}"
    b64="${b64//-/+}"; b64="${b64//_//}"
    local pad=$(( (4 - ${#b64} % 4) % 4 ))
    (( pad > 0 )) && b64="$b64$(printf '%*s' "$pad" '' | tr ' ' '=')"
    if ! json_in=$(printf '%s' "$b64" | base64 -d 2>/dev/null); then
        json_in=$(printf '%s' "$b64" | openssl base64 -d -A 2>/dev/null) || json_in=""
    fi
    # 失败必须返回非 0，否则上层误判"已添加"
    if [ -z "$json_in" ]; then error "VMess 解码失败"; return 1; fi
    command -v jq &>/dev/null || { error "需要 jq"; return 1; }
    local server port uuid aid security net path host tls_mode sni
    server=$(echo "$json_in" | jq -r '.add // .address // empty')
    port=$(echo "$json_in" | jq -r '.port // empty')
    uuid=$(echo "$json_in" | jq -r '.id // empty')
    aid=$(echo "$json_in" | jq -r '.aid // 0')
    security=$(echo "$json_in" | jq -r '.scy // "auto"')
    net=$(echo "$json_in" | jq -r '.net // "tcp"')
    path=$(echo "$json_in" | jq -r '.path // ""')
    host=$(echo "$json_in" | jq -r '.host // ""')
    tls_mode=$(echo "$json_in" | jq -r '.tls // ""')
    sni=$(echo "$json_in" | jq -r '.sni // ""')
    is_valid_relay_host "$server" || { error "VMess 服务器地址无效: $server"; return 1; }
    [ -z "$uuid" ] && { error "VMess 缺少 uuid(id)"; return 1; }
    [[ "$uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
        || { error "VMess UUID 格式无效: $uuid"; return 1; }
    is_valid_port "$port" || { error "VMess 端口无效（必须为 1-65535）: $port"; return 1; }
    case "$net" in
        tcp|ws|grpc|httpupgrade) ;;
        *) error "不支持的 VMess 传输类型 net: $net（仅 tcp/ws/grpc/httpupgrade）"; return 1 ;;
    esac
    case "$tls_mode" in
        ""|tls|none) ;;
        *) error "不支持的 VMess tls 值: $tls_mode"; return 1 ;;
    esac
    case "$security" in
        auto|none|zero|aes-128-gcm|chacha20-poly1305) ;;
        *) error "不支持的 VMess security(scy): $security"; return 1 ;;
    esac
    if [ -n "$sni" ] && ! is_valid_domain "$sni"; then error "VMess SNI 无效: $sni"; return 1; fi
    if [ -n "$host" ] && ! is_valid_domain "$host"; then error "VMess host 无效: $host"; return 1; fi
    [[ "$aid" =~ ^[0-9]+$ ]] || aid=0
    aid=$((10#$aid))
    local tag; tag=$(relay_gen_tag "vmess")
    local json
    json=$(jq -nc --arg tag "$tag" --arg server "$server" --argjson port "$port" \
        --arg uuid "$uuid" --argjson aid "$aid" --arg security "$security" \
        --arg net "$net" --arg path "$path" --arg host "$host" --arg tls_mode "$tls_mode" --arg sni "$sni" '
        {type:"vmess",tag:$tag,server:$server,server_port:$port,uuid:$uuid,alter_id:$aid,security:$security}
        + (if $net=="ws" or $net=="httpupgrade" then
             {transport:({type:$net,path:(if $path=="" then "/" else $path end)}
               + (if $host!="" then {headers:{Host:$host}} else {} end))}
           elif $net=="grpc" then
             {transport:{type:"grpc",service_name:(if $path=="" then "grpc" else $path end)}}
           else {} end)
        + (if $tls_mode=="tls" then {tls:{enabled:true,server_name:(if $sni!="" then $sni else $host end)}} else {} end)') \
        || { error "构造 VMess JSON 失败"; return 1; }
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="${desc:-VMess ${server}:${port}}"
    success "已添加 VMess: ${RELAY_DESC[$tag]}"
}
add_relay_from_link() {
    local link="$1" desc="$2"
    if [[ "$link" =~ ^(socks5|socks):// ]]; then parse_relay_socks5 "$link" "$desc"
    elif [[ "$link" =~ ^(hy2|hysteria2):// ]]; then parse_relay_hy2 "$link" "$desc"
    elif [[ "$link" =~ ^vless:// ]]; then parse_relay_vless "$link" "$desc"
    elif [[ "$link" =~ ^vmess:// ]]; then parse_relay_vmess "$link" "$desc"
    else error "仅支持: socks5:// hy2:// vless:// vmess://（不支持 socks4）"; return 1; fi
}
# 构建路由规则（域名规则在前，端口级在后；首条 sniff 提升域名命中率）
_relay_build_rules_json() {
    local existing="${1:-}" _tline
    # 一次性收集现存 inbound tag 到关联数组，避免每次判定都 fork jq
    local -A _inb_set=()
    if [ -n "$existing" ]; then
        while IFS= read -r _tline; do [ -n "$_tline" ] && _inb_set["$_tline"]=1; done < <(jq -r '.[]? | .tag // empty' <<< "$existing" 2>/dev/null)
    elif [ -f "$SINGBOX_CONFIG_FILE" ]; then
        while IFS= read -r _tline; do [ -n "$_tline" ] && _inb_set["$_tline"]=1; done < <(jq -r '.inbounds[]? | .tag // empty' "$SINGBOX_CONFIG_FILE" 2>/dev/null)
    fi
    _relay_check_inb() {
        [ -n "${_inb_set[$1]:-}" ]
    }
    local _rt _tag _p _m _v _inb _it _r
    local US=$'\x1f'
    local _rtf; _rtf=$(mktemp /tmp/.singbox-rules.XXXXXX) || { error "创建规则临时文件失败。"; unset -f _relay_check_inb; return 1; }
    for _r in "${DOMAIN_ROUTES[@]}"; do
        IFS='|' read -r _inb _m _v _rt <<< "$_r"
        [ -z "$_inb" ] || [ -z "$_m" ] || [ -z "$_v" ] || [ -z "$_rt" ] && continue
        [ -z "${RELAY_JSON[$_rt]:-}" ] && continue
        case "$_m" in
            domain|domain_suffix|domain_keyword|ip_cidr) ;;
            *) continue ;;
        esac
        local -a _inbounds=()
        if [ "$_inb" == "all" ]; then
            for _p in "${!NODE_HY2_PASSWORD[@]}"; do _inbounds+=("hy2-in-${_p}"); done
            for _p in "${!NODE_REALITY_UUID[@]}"; do _inbounds+=("vless-in-${_p}"); done
            for _p in "${!NODE_VLESS_TLS_UUID[@]}"; do _inbounds+=("vless-tls-in-${_p}"); done
            for _p in "${!NODE_SOCKS5_USER[@]}"; do _inbounds+=("socks-in-${_p}"); done
            for _p in "${!NODE_ANYTLS_PASSWORD[@]}"; do _inbounds+=("anytls-in-${_p}"); done
        else _inbounds=("$_inb"); fi
        for _it in "${_inbounds[@]}"; do
            _relay_check_inb "$_it" || continue
            printf 'D%s%s%s%s%s%s%s\n' "$US" "$_it" "$US" "$_m" "$US" "$_v" "$US$_rt" >> "$_rtf"
        done
    done
    local _arr_name _prefix
    for _arr_name in NODE_HY2_RELAY NODE_REALITY_RELAY NODE_VLESS_TLS_RELAY NODE_SOCKS5_RELAY NODE_ANYTLS_RELAY; do
        case "$_arr_name" in
            NODE_HY2_RELAY) _prefix="hy2-in-" ;;
            NODE_REALITY_RELAY) _prefix="vless-in-" ;;
            NODE_VLESS_TLS_RELAY) _prefix="vless-tls-in-" ;;
            NODE_SOCKS5_RELAY) _prefix="socks-in-" ;;
            NODE_ANYTLS_RELAY) _prefix="anytls-in-" ;;
        esac
        local -n _arr="$_arr_name"
        for _p in "${!_arr[@]}"; do
            _rt="${_arr[$_p]}"
            [ -z "$_rt" ] || [ "$_rt" == "direct" ] && continue
            [ -z "${RELAY_JSON[$_rt]:-}" ] && continue
            _tag="${_prefix}${_p}"
            _relay_check_inb "$_tag" || continue
            printf 'B%s%s%s%s\n' "$US" "$_tag" "$US" "$_rt" >> "$_rtf"
        done
    done
    # 单次 jq 从临时记录构建完整规则数组（sniff 置顶），避免逐条 fork
    local rules
    if ! rules=$(jq -R -n '
        [ {action:"sniff"} ] +
        [ inputs | split("\u001f") |
            if .[0] == "D" and (.[2] == "domain" or .[2] == "domain_suffix" or .[2] == "domain_keyword" or .[2] == "ip_cidr")
            then {inbound:[.[1]], (.[2]):[.[3]], outbound:.[4]}
            elif .[0] == "B" then {inbound:[.[1]], outbound:.[2]}
            else empty end ]
    ' "$_rtf" 2>/dev/null); then
        rm -f "$_rtf" 2>/dev/null || true
        unset -f _relay_check_inb
        error "构建路由规则失败。"
        return 1
    fi
    rm -f "$_rtf" 2>/dev/null || true
    unset -f _relay_check_inb
    [ -n "$rules" ] || rules='[{"action":"sniff"}]'
    printf '%s' "$rules"
}
rebuild_route_and_outbounds() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { warn "配置文件不存在，请先安装节点"; return 1; }
    [ -n "$SINGBOX_CMD" ] || { error "SINGBOX_CMD 未设置"; return 1; }
    local ob rules tmp
    ob=$(_build_script_outbounds) || return 1
    rules=$(_relay_build_rules_json "") || { error "构建路由规则失败。"; return 1; }
    tmp=$(_cfg_tmp) || return 1
    # 只改 dns.servers(确保 local)/outbounds(脚本部分)/route.rules；保留其余字段
    if ! jq --argjson ob "$ob" --argjson rules "$rules" '
        def is_script_rule:
          ((.action // "") == "sniff" and (has("outbound") | not) and (has("tag") | not) and (has("domain") | not) and (has("domain_suffix") | not) and (has("ip_cidr") | not) and (has("domain_keyword") | not))
          or ((.outbound // "") | test("^(socks|hy2|vless|vmess)-[0-9a-f]{8}$"));
        .dns = ((.dns // {}) | .servers = (if ((.servers // []) | map(select(.tag=="local")) | length) > 0 then .servers else ((.servers // []) + [{type:"local",tag:"local"}]) end))
        | .outbounds = ($ob + ((.outbounds // []) | map(select(((.tag // "") as $t | ($ob | map(.tag) | index($t)) | not) and ((.tag // "") | test("^(socks|hy2|vless|vmess)-[0-9a-f]{8}$") | not)))))
        | .outbounds as $obs
        | .route = ((.route // {}) | .rules = ([{action:"sniff"}] + ((.rules // []) | map(select(is_script_rule | not))) + ($rules | map(select(.action != "sniff")))) | .final = ((.final // "direct") as $f | if ($obs | map(.tag // "") | index($f)) then $f else "direct" end))
    ' "$SINGBOX_CONFIG_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true; error "路由重建失败，配置未被修改。"; return 1
    fi
    _cfg_commit_checked "$tmp" || return 1
    svc_restart || true; _wait_svc_active || true
    svc_is_active && { success "配置已更新，服务已重启"; return 0; }
    error "服务重启失败，请用「实时日志」排查"; return 1
}
relay_list_nodes_status() {
    local p rt desc any=false
    for p in "${!NODE_HY2_PASSWORD[@]}"; do desc="直连"; rt="${NODE_HY2_RELAY[$p]:-}"; [ -n "$rt" ] && [ "$rt" != "direct" ] && desc="中转: ${RELAY_DESC[$rt]:-$rt}"; echo " hy2 端口 $p → $desc"; any=true; done
    for p in "${!NODE_REALITY_UUID[@]}"; do desc="直连"; rt="${NODE_REALITY_RELAY[$p]:-}"; [ -n "$rt" ] && [ "$rt" != "direct" ] && desc="中转: ${RELAY_DESC[$rt]:-$rt}"; echo " reality 端口 $p → $desc"; any=true; done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do desc="直连"; rt="${NODE_VLESS_TLS_RELAY[$p]:-}"; [ -n "$rt" ] && [ "$rt" != "direct" ] && desc="中转: ${RELAY_DESC[$rt]:-$rt}"; echo " vless-tls 端口 $p → $desc"; any=true; done
    for p in "${!NODE_SOCKS5_USER[@]}"; do desc="直连"; rt="${NODE_SOCKS5_RELAY[$p]:-}"; [ -n "$rt" ] && [ "$rt" != "direct" ] && desc="中转: ${RELAY_DESC[$rt]:-$rt}"; echo " socks5 端口 $p → $desc"; any=true; done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do desc="直连"; rt="${NODE_ANYTLS_RELAY[$p]:-}"; [ -n "$rt" ] && [ "$rt" != "direct" ] && desc="中转: ${RELAY_DESC[$rt]:-$rt}"; echo " anytls 端口 $p → $desc"; any=true; done
    $any || echo " （无节点）"
}
_relay_add_ui() {
    echo ""; echo "支持格式:"
    echo " socks5://user:pass@host:port"
    echo " hy2://pass@host:port?sni=...&insecure=1&obfs=salamander&obfs-password=..."
    echo " vless://uuid@host:port?security=reality&sni=...&pbk=...&sid=...&flow=xtls-rprx-vision"
    echo " vless://uuid@host:port?security=tls&sni=...&type=tcp|ws|grpc"
    echo " vmess://base64(json)"
    local link desc
    read -rp "粘贴中转链接: " link || return
    [ -z "$link" ] && { info "已取消"; return; }
    read -rp "描述（可留空自动生成）: " desc || desc=""
    local -a _before_tags=("${!RELAY_JSON[@]}")
    if add_relay_from_link "$link" "$desc"; then
        save_relays_to_file && info "中转已保存到 ${RELAY_FILE}" || warn "中转保存失败，请检查磁盘空间/权限"
        if rebuild_route_and_outbounds; then
            success "路由已重建"
        else
            warn "路由重建失败，正在回滚刚添加的中转（避免坏中转污染 relays.conf）..."
            local _t _known
            for _t in "${!RELAY_JSON[@]}"; do
                _known=false
                local _b
                for _b in "${_before_tags[@]}"; do [ "$_b" == "$_t" ] && _known=true; done
                if ! $_known; then unset 'RELAY_JSON[$_t]' 'RELAY_DESC[$_t]'; fi
            done
            save_relays_to_file >/dev/null 2>&1 || true
            warn "已回滚。请修正中转链接后重试，并用「实时日志」排查。"
        fi
        info "提示：中转添加后需「为节点端口绑定中转」才会生效（只添加不绑定 = 出站里有但无入站走它）"
    fi
    pause
}
_relay_bind_ui() {
    if [ ${#RELAY_JSON[@]} -eq 0 ]; then warn "请先添加中转"; pause; return; fi
    local -a ports=() types=(); local i=1 p
    echo ""; echo "选择要绑定的节点:"
    for p in "${!NODE_HY2_PASSWORD[@]}"; do echo " [$i] hy2 端口 $p"; ports+=("$p"); types+=("hy2"); i=$((i+1)); done
    for p in "${!NODE_REALITY_UUID[@]}"; do echo " [$i] reality 端口 $p"; ports+=("$p"); types+=("reality"); i=$((i+1)); done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do echo " [$i] vless-tls 端口 $p"; ports+=("$p"); types+=("vless-tls"); i=$((i+1)); done
    for p in "${!NODE_SOCKS5_USER[@]}"; do echo " [$i] socks5 端口 $p"; ports+=("$p"); types+=("socks5"); i=$((i+1)); done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do echo " [$i] anytls 端口 $p"; ports+=("$p"); types+=("anytls"); i=$((i+1)); done
    if [ ${#ports[@]} -eq 0 ]; then warn "没有节点"; pause; return; fi
    local idx; read -rp "节点序号: " idx || return
    if ! [[ "$idx" =~ ^[0-9]+$ ]] || (( 10#idx < 1 || 10#idx > ${#ports[@]} )); then error "无效序号"; pause; return; fi
    local sel_port="${ports[$((10#idx-1))]}" sel_type="${types[$((10#idx-1))]}"
    local -a tags=(); local j=1 t
    echo ""; echo "可用中转:"
    for t in "${!RELAY_JSON[@]}"; do echo " [$j] ${RELAY_DESC[$t]}"; tags+=("$t"); j=$((j+1)); done
    local ri; read -rp "中转序号: " ri || return
    if ! [[ "$ri" =~ ^[0-9]+$ ]] || (( 10#ri < 1 || 10#ri > ${#tags[@]} )); then error "无效序号"; pause; return; fi
    local sel_tag="${tags[$((10#ri-1))]}"
    case "$sel_type" in
        hy2) NODE_HY2_RELAY["$sel_port"]="$sel_tag" ;;
        reality) NODE_REALITY_RELAY["$sel_port"]="$sel_tag" ;;
        vless-tls) NODE_VLESS_TLS_RELAY["$sel_port"]="$sel_tag" ;;
        socks5) NODE_SOCKS5_RELAY["$sel_port"]="$sel_tag" ;;
        anytls) NODE_ANYTLS_RELAY["$sel_port"]="$sel_tag" ;;
    esac
    success "已绑定: $sel_type 端口 $sel_port → ${RELAY_DESC[$sel_tag]}"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "已保存但重建路由失败，请用「实时日志」排查"
    else error "保存 relays.conf 失败"; fi
    pause
}
_relay_unbind_ui() {
    local -a ports=() types=(); local i=1 p
    echo ""; relay_list_nodes_status
    echo ""
    echo "选择要取消中转的节点（按上方状态选择；序号对应下列节点）:"
    for p in "${!NODE_HY2_PASSWORD[@]}"; do echo " [$i] hy2 端口 $p"; ports+=("$p"); types+=(hy2); i=$((i+1)); done
    for p in "${!NODE_REALITY_UUID[@]}"; do echo " [$i] reality 端口 $p"; ports+=("$p"); types+=(reality); i=$((i+1)); done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do echo " [$i] vless-tls 端口 $p"; ports+=("$p"); types+=(vless-tls); i=$((i+1)); done
    for p in "${!NODE_SOCKS5_USER[@]}"; do echo " [$i] socks5 端口 $p"; ports+=("$p"); types+=(socks5); i=$((i+1)); done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do echo " [$i] anytls 端口 $p"; ports+=("$p"); types+=(anytls); i=$((i+1)); done
    if [ ${#ports[@]} -eq 0 ]; then warn "没有节点"; pause; return; fi
    local idx; read -rp "节点序号（回车取消）: " idx || return
    [ -z "$idx" ] && { info "已取消"; return; }
    if ! [[ "$idx" =~ ^[0-9]+$ ]] || (( 10#idx < 1 || 10#idx > i - 1 )); then error "无效序号"; pause; return; fi
    local off=$((10#idx - 1))
    local up="${ports[off]}" ut="${types[off]}"
    local bound=""
    case "$ut" in
        hy2) bound="${NODE_HY2_RELAY[$up]:-}" ;;
        reality) bound="${NODE_REALITY_RELAY[$up]:-}" ;;
        vless-tls) bound="${NODE_VLESS_TLS_RELAY[$up]:-}" ;;
        socks5) bound="${NODE_SOCKS5_RELAY[$up]:-}" ;;
        anytls) bound="${NODE_ANYTLS_RELAY[$up]:-}" ;;
    esac
    if [ -z "$bound" ]; then warn "该节点（${ut} 端口 ${up}）未绑定中转"; pause; return; fi
    case "$ut" in
        hy2) unset 'NODE_HY2_RELAY[$up]' ;;
        reality) unset 'NODE_REALITY_RELAY[$up]' ;;
        vless-tls) unset 'NODE_VLESS_TLS_RELAY[$up]' ;;
        socks5) unset 'NODE_SOCKS5_RELAY[$up]' ;;
        anytls) unset 'NODE_ANYTLS_RELAY[$up]' ;;
    esac
    success "已取消 ${ut} 端口 ${up} 的中转（原: ${RELAY_DESC[$bound]:-$bound}）"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "已保存但重建路由失败"
    else error "保存 relays.conf 失败"; fi
    pause
}
_relay_delete_ui() {
    if [ ${#RELAY_JSON[@]} -eq 0 ]; then warn "没有中转"; pause; return; fi
    local -a tags=(); local j=1 t
    echo ""
    for t in "${!RELAY_JSON[@]}"; do echo " [$j] ${RELAY_DESC[$t]} (tag: $t)"; tags+=("$t"); j=$((j+1)); done
    local di; read -rp "要删除的中转序号: " di || return
    if ! [[ "$di" =~ ^[0-9]+$ ]] || (( 10#di < 1 || 10#di > ${#tags[@]} )); then error "无效序号"; pause; return; fi
    local dt="${tags[$((10#di-1))]}" yn
    read -rp "确认删除 ${RELAY_DESC[$dt]}? (y/N): " yn || return
    [[ "$yn" =~ ^[Yy]$ ]] || { info "已取消"; return; }
    unset 'RELAY_JSON[$dt]' 'RELAY_DESC[$dt]'
    for p in "${!NODE_HY2_RELAY[@]}";       do if [ "${NODE_HY2_RELAY[$p]}" == "$dt" ]; then unset 'NODE_HY2_RELAY[$p]'; fi; done
    for p in "${!NODE_REALITY_RELAY[@]}";   do if [ "${NODE_REALITY_RELAY[$p]}" == "$dt" ]; then unset 'NODE_REALITY_RELAY[$p]'; fi; done
    for p in "${!NODE_VLESS_TLS_RELAY[@]}"; do if [ "${NODE_VLESS_TLS_RELAY[$p]}" == "$dt" ]; then unset 'NODE_VLESS_TLS_RELAY[$p]'; fi; done
    for p in "${!NODE_SOCKS5_RELAY[@]}";    do if [ "${NODE_SOCKS5_RELAY[$p]}" == "$dt" ]; then unset 'NODE_SOCKS5_RELAY[$p]'; fi; done
    for p in "${!NODE_ANYTLS_RELAY[@]}";    do if [ "${NODE_ANYTLS_RELAY[$p]}" == "$dt" ]; then unset 'NODE_ANYTLS_RELAY[$p]'; fi; done
    local -a _nd=(); local _r _inb _m _v _rt2
    for _r in "${DOMAIN_ROUTES[@]}"; do
        IFS='|' read -r _inb _m _v _rt2 <<< "$_r"
        if [ "$_rt2" != "$dt" ]; then _nd+=("$_r"); fi
    done
    DOMAIN_ROUTES=("${_nd[@]}")
    success "已删除中转 $dt"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "已保存但重建路由失败"
    else error "保存 relays.conf 失败"; fi
    pause
}
domain_route_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 域名分流规则配置${NC}"
        echo "================================================"
        if [ ${#DOMAIN_ROUTES[@]} -eq 0 ]; then echo " （暂无规则）"
        else
            local i=1 _r _inb _m _v _rt _ind
            for _r in "${DOMAIN_ROUTES[@]}"; do
                IFS='|' read -r _inb _m _v _rt <<< "$_r"
                [ "$_inb" == "all" ] && _ind="全部节点" || _ind="$_inb"
                echo " [$i] ${_ind} → ${_m}: ${_v} → ${RELAY_DESC[$_rt]:-$_rt}"; i=$((i+1))
            done
        fi
        echo "------------------------------------------------"
        echo " 1. 添加规则  2. 删除规则  3. 清空所有规则  0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) _domain_route_add_ui ;; 2) _domain_route_del_ui ;; 3) _domain_route_clear_ui ;;
            0) return ;; *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
_domain_route_add_ui() {
    if [ ${#RELAY_JSON[@]} -eq 0 ]; then warn "请先添加中转"; pause; return; fi
    local -a inb_list=() inb_show=(); local p
    inb_list+=("all"); inb_show+=("全部节点 (所有 inbound)")
    for p in "${!NODE_HY2_PASSWORD[@]}"; do inb_list+=("hy2-in-${p}"); inb_show+=("hy2 端口 $p"); done
    for p in "${!NODE_REALITY_UUID[@]}"; do inb_list+=("vless-in-${p}"); inb_show+=("reality 端口 $p"); done
    for p in "${!NODE_VLESS_TLS_UUID[@]}"; do inb_list+=("vless-tls-in-${p}"); inb_show+=("vless-tls 端口 $p"); done
    for p in "${!NODE_SOCKS5_USER[@]}"; do inb_list+=("socks-in-${p}"); inb_show+=("socks5 端口 $p"); done
    for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do inb_list+=("anytls-in-${p}"); inb_show+=("anytls 端口 $p"); done
    echo ""; echo "选择应用的节点:"
    local j=1 s
    for s in "${inb_show[@]}"; do echo " [$j] $s"; j=$((j+1)); done
    local idx; read -rp "节点序号: " idx || return
    if ! [[ "$idx" =~ ^[0-9]+$ ]] || (( 10#idx < 1 || 10#idx > ${#inb_list[@]} )); then error "无效序号"; pause; return; fi
    local sel_inb="${inb_list[$((10#idx-1))]}"
    echo ""; echo "匹配类型:"
    echo " [1] domain_suffix 域名后缀  [2] domain 完整域名  [3] domain_keyword 关键词  [4] ip_cidr IP/CIDR"
    local mt m; read -rp "选择 [1-4]: " mt || return
    case "$mt" in 1) m="domain_suffix" ;; 2) m="domain" ;; 3) m="domain_keyword" ;; 4) m="ip_cidr" ;; *) error "无效选项"; pause; return ;; esac
    local val; read -rp "输入匹配值: " val || return
    [ -z "$val" ] && { info "已取消"; return; }
    if [[ "$val" == *"|"* || "$val" == *$'\x1f'* || "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then error "值不能包含 | 或控制字符"; pause; return; fi
    # 按匹配类型校验值，防止畸形规则落盘后阻断后续内核 check 与路由重建
    local kw_re='^[^[:space:]"\\]+$'
    case "$m" in
        domain|domain_suffix)
            is_valid_domain "${val#.}" || { error "域名格式无效: $val"; pause; return; } ;;
        domain_keyword)
            [[ "$val" =~ $kw_re ]] || { error "关键词不能包含空格、引号或反斜杠: $val"; pause; return; } ;;
        ip_cidr)
            is_valid_ip_cidr "$val" || { error "IP/CIDR 无效: $val（v4 八位组≤255、掩码 0-32；v6 掩码 0-128）"; pause; return; } ;;
    esac
    local -a tags=(); local k=1 t
    echo ""; echo "选择目标中转:"
    for t in "${!RELAY_JSON[@]}"; do echo " [$k] ${RELAY_DESC[$t]}"; tags+=("$t"); k=$((k+1)); done
    local ri; read -rp "中转序号: " ri || return
    if ! [[ "$ri" =~ ^[0-9]+$ ]] || (( 10#ri < 1 || 10#ri > ${#tags[@]} )); then error "无效序号"; pause; return; fi
    local sel_tag="${tags[$((10#ri-1))]}"
    DOMAIN_ROUTES+=("${sel_inb}|${m}|${val}|${sel_tag}")
    success "已添加: ${sel_inb} → ${m}:${val} → ${RELAY_DESC[$sel_tag]}"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "已保存但重建路由失败"
    else error "保存 relays.conf 失败"; fi
    pause
}
_domain_route_del_ui() {
    if [ ${#DOMAIN_ROUTES[@]} -eq 0 ]; then warn "暂无规则"; pause; return; fi
    local di; read -rp "要删除的规则序号: " di || return
    if ! [[ "$di" =~ ^[0-9]+$ ]] || (( 10#di < 1 || 10#di > ${#DOMAIN_ROUTES[@]} )); then error "无效序号"; pause; return; fi
    local -a new=(); local i=1 r
    for r in "${DOMAIN_ROUTES[@]}"; do [ "$i" -ne "$di" ] && new+=("$r"); i=$((i+1)); done
    DOMAIN_ROUTES=("${new[@]}")
    success "已删除规则 #$di"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "已保存但重建路由失败"
    else error "保存 relays.conf 失败"; fi
    pause
}
_domain_route_clear_ui() {
    if [ ${#DOMAIN_ROUTES[@]} -eq 0 ]; then warn "暂无规则"; pause; return; fi
    local yn; read -rp "确认清空所有域名分流规则? (y/N): " yn || return
    [[ "$yn" =~ ^[Yy]$ ]] || { info "已取消"; return; }
    DOMAIN_ROUTES=()
    success "已清空所有规则"
    if save_relays_to_file; then
        rebuild_route_and_outbounds && success "配置已同步" || error "已保存但重建路由失败"
    else error "保存 relays.conf 失败"; fi
    pause
}
relay_menu() {
    load_relays_from_file
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 中转管理（按端口绑定落地）${NC}"
        echo "================================================"
        echo "当前中转列表:"
        if [ ${#RELAY_JSON[@]} -eq 0 ]; then echo " （空，请先添加中转）"
        else local i=1 t; for t in "${!RELAY_JSON[@]}"; do echo " [$i] ${RELAY_DESC[$t]}"; i=$((i+1)); done; fi
        echo "------------------------------------------------"
        echo "节点端口绑定状态:"; relay_list_nodes_status
        local bc=$(( ${#NODE_HY2_RELAY[@]} + ${#NODE_REALITY_RELAY[@]} + ${#NODE_VLESS_TLS_RELAY[@]} + ${#NODE_SOCKS5_RELAY[@]} + ${#NODE_ANYTLS_RELAY[@]} ))
        echo "------------------------------------------------"
        echo "统计: 中转 ${#RELAY_JSON[@]} 个 | 已绑定端口 ${bc} 个 | 域名规则 ${#DOMAIN_ROUTES[@]} 条"
        if [ "${#RELAY_JSON[@]}" -gt 0 ] && [ "$bc" -eq 0 ]; then
            echo -e "${YELLOW}注意: 有中转但没绑定端口，所有节点仍走直连；进 [2] 绑定后生效${NC}"
        fi
        echo "------------------------------------------------"
        echo " 1. 添加中转（粘贴链接）"
        echo " 2. 为节点端口绑定中转"
        echo " 3. 取消端口的中转（改为直连）"
        echo " 4. 删除中转"
        echo " 5. 域名分流规则配置"
        echo " 0. 返回主菜单"
        echo "================================================"
        local c; read -rp "请选择 [0-5]: " c || return
        case "$c" in
            1) _relay_add_ui ;; 2) _relay_bind_ui ;; 3) _relay_unbind_ui ;;
            4) _relay_delete_ui ;; 5) domain_route_menu ;; 0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ============================================================================
# 出站 IP 模式
# ============================================================================
_io_mode_label() { case "$1" in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈 (v4+v6)" ;; esac; }
apply_outbound_mode() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { warn "配置文件不存在，请先安装节点"; return 1; }
    [ -n "$SINGBOX_CMD" ] || { error "SINGBOX_CMD 未设置"; return 1; }
    local nd tmp; nd=$(_direct_outbound_json)
    tmp=$(_cfg_tmp) || return 1
    if ! jq --argjson d "$nd" '
        .dns = ((.dns // {}) | .servers = ((.servers // []) | if any(.tag=="local") then . else . + [{type:"local",tag:"local"}] end))
        | .outbounds = ([$d] + ((.outbounds // []) | map(select(.tag != "direct"))))' \
        "$SINGBOX_CONFIG_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"; error "修改配置失败"; return 1
    fi
    _cfg_commit_checked "$tmp" || return 1
    svc_restart || true; _wait_svc_active || true
    if svc_is_active; then
        success "已应用: 出站=$(_io_mode_label "$OUTBOUND_MODE")"
        info "direct.domain_resolver.strategy=$(echo "$nd" | jq -r '.domain_resolver.strategy // "default"')"
    else
        error "服务重启失败，请查看实时日志"; return 1
    fi
    save_persistent_info || warn "出站模式已生效但持久化保存失败，重启脚本后可能恢复旧模式，请检查磁盘空间/权限。"
    return 0
}
io_mode_menu() {
    info "刷新服务器 IP 检测..."; get_server_ips || true
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 出站 IP 模式${NC}"
        echo "================================================"
        echo " 当前出站: $(_io_mode_label "$OUTBOUND_MODE")"
        echo " 服务器 IP: v4=${LAST_SERVER_IP4:-无} v6=${LAST_SERVER_IP6:-无}"
        echo ""
        echo " 说明: 入站固定双栈（listen ::），客户端按需选 v4/v6 链接。"
        echo " 这里只控制 VPS 访问外网时使用的 IP 版本（仅影响直连流量）。"
        echo "------------------------------------------------"
        echo " 1. 双栈出站（默认/还原）  2. 仅 IPv4 出站  3. 仅 IPv6 出站  0. 返回"
        echo "================================================"
        local c new_out=""
        read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) new_out="both" ;; 2) new_out="v4" ;; 3) new_out="v6" ;; 0) return ;;
            *) warn "无效选项"; sleep 1; continue ;;
        esac
        if [ "$new_out" = "v6" ] && [ -z "${LAST_SERVER_IP6:-}" ]; then
            error "服务器未检测到公网 IPv6，无法启用仅 v6 出站"; pause; continue
        fi
        if [ "$new_out" = "v4" ] && [ -z "${LAST_SERVER_IP4:-}" ]; then
            error "服务器未检测到公网 IPv4，无法启用仅 v4 出站"; pause; continue
        fi
        info "即将应用: 出站=$(_io_mode_label "$new_out")"
        local yn; read -rp "确认应用并重启 sing-box? (y/N): " yn || yn="n"
        if [[ "$yn" =~ ^[Yy]$ ]]; then
            local old_out="$OUTBOUND_MODE"
            OUTBOUND_MODE="$new_out"
            if ! apply_outbound_mode; then
                OUTBOUND_MODE="$old_out"
                warn "应用失败，已还原出站模式设置，请检查日志"
            fi
        else
            info "已取消"
        fi
        pause
    done
}

# ============================================================================
# 从配置文件重载节点（含 AnyTLS；Reality 公钥可由私钥推导恢复）
# ============================================================================
reload_nodes_from_config() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { warn "配置文件不存在"; return 1; }
    local total row tag port pass uuid user sni obfs sid priv ttype tpath tsvc
    # ★ 清理内存里已不在 config.json 的条目（防止改端口/删节点后出现幽灵节点）
    local _cfg_tags_src
    if ! _cfg_tags_src=$(jq -r '.inbounds[]?.tag // empty' "$SINGBOX_CONFIG_FILE" 2>/dev/null); then
        warn "解析配置文件失败，跳过内存清理（防止误清空）"
    else
        local -A _cfg_tags=()
        local _t _p
        while IFS= read -r _t; do
            if [ -n "$_t" ]; then _cfg_tags["$_t"]=1; fi
        done <<< "$_cfg_tags_src"
        for _p in "${!NODE_HY2_PASSWORD[@]}"; do
            if [ -z "${_cfg_tags["hy2-in-${_p}"]:-}" ]; then
                unset 'NODE_HY2_PASSWORD[$_p]' 'NODE_HY2_OBFS[$_p]' 'NODE_HY2_SNI[$_p]' 'NODE_HY2_HOP[$_p]' 'NODE_HY2_RELAY[$_p]'
            fi
        done
        for _p in "${!NODE_REALITY_UUID[@]}"; do
            if [ -z "${_cfg_tags["vless-in-${_p}"]:-}" ]; then
                unset 'NODE_REALITY_UUID[$_p]' 'NODE_REALITY_PUBLIC_KEY[$_p]' 'NODE_REALITY_SNI[$_p]' 'NODE_REALITY_SHORT_ID[$_p]' 'NODE_REALITY_FP[$_p]' 'NODE_REALITY_RELAY[$_p]'
            fi
        done
        for _p in "${!NODE_VLESS_TLS_UUID[@]}"; do
            if [ -z "${_cfg_tags["vless-tls-in-${_p}"]:-}" ]; then
                unset 'NODE_VLESS_TLS_UUID[$_p]' 'NODE_VLESS_TLS_TYPE[$_p]' 'NODE_VLESS_TLS_SNI[$_p]' 'NODE_VLESS_TLS_PATH[$_p]' 'NODE_VLESS_TLS_SVC[$_p]' 'NODE_VLESS_TLS_CDN[$_p]' 'NODE_VLESS_TLS_RELAY[$_p]'
            fi
        done
        for _p in "${!NODE_SOCKS5_USER[@]}"; do
            if [ -z "${_cfg_tags["socks-in-${_p}"]:-}" ]; then
                unset 'NODE_SOCKS5_USER[$_p]' 'NODE_SOCKS5_PASS[$_p]' 'NODE_SOCKS5_RELAY[$_p]'
            fi
        done
        for _p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
            if [ -z "${_cfg_tags["anytls-in-${_p}"]:-}" ]; then
                unset 'NODE_ANYTLS_PASSWORD[$_p]' 'NODE_ANYTLS_SNI[$_p]' 'NODE_ANYTLS_RELAY[$_p]'
            fi
        done
    fi
    total=$(jq '.inbounds | length' "$SINGBOX_CONFIG_FILE" 2>/dev/null) || total=0
    [ "$total" -eq 0 ] && return 0
    # 单次 jq 输出全部 inbound 的 TSV，避免每行一次 fork
    while IFS= read -r row; do
        [ -z "$row" ] && continue
        # TAB 属于 IFS 空白字符，read 会折叠连续 TAB 导致空字段错位；换成非空白分隔符 \x1f
        row="${row//$'\t'/$'\x1f'}"
        IFS=$'\x1f' read -r tag port pass uuid user sni obfs sid priv ttype tpath tsvc <<< "$row"
        [ -z "$tag" ] && continue
        [ -z "$port" ] && continue
        # port 必须是合法端口且与 tag 后缀一致，否则内存键与真实 inbound 脱节
        #（删节点删不到、证书目录路径穿越等），跳过并提示
        if ! is_valid_port "$port"; then
            warn "跳过 listen_port 无效的入站 ${tag}（port=${port}）"; continue
        fi
        case "$tag" in
            hy2-in-*|vless-in-*|vless-tls-in-*|socks-in-*|anytls-in-*)
                if [ "${tag##*-}" != "$port" ]; then
                    warn "跳过 tag 与 listen_port 不一致的入站 ${tag}（port=${port}），请手工修正 config.json"
                    continue
                fi ;;
        esac
        case "$tag" in
            hy2-in-*)
                [ -n "$pass" ] && NODE_HY2_PASSWORD["$port"]="$pass"
                NODE_HY2_SNI["$port"]="$sni"
                NODE_HY2_OBFS["$port"]="$obfs"
                ;;
            vless-in-*)
                NODE_REALITY_UUID["$port"]="$uuid"
                NODE_REALITY_SNI["$port"]="$sni"
                [ -n "$sid" ] && NODE_REALITY_SHORT_ID["$port"]="$sid"
                if [ -z "${NODE_REALITY_PUBLIC_KEY[$port]:-}" ] && [ -n "$priv" ]; then
                    local pub
                    pub=$(reality_pubkey_from_private "$priv" 2>/dev/null) || pub=""
                    if [ -n "$pub" ]; then
                        NODE_REALITY_PUBLIC_KEY["$port"]="$pub"; info "Reality 端口 $port 公钥已由私钥推导恢复。"
                    else
                        warn "Reality 端口 $port 公钥推导失败，导入链接可能不完整。"
                    fi
                fi
                ;;
            vless-tls-in-*)
                NODE_VLESS_TLS_UUID["$port"]="$uuid"
                NODE_VLESS_TLS_SNI["$port"]="$sni"
                [ -z "$ttype" ] && ttype="tcp"
                NODE_VLESS_TLS_TYPE["$port"]="$ttype"
                NODE_VLESS_TLS_PATH["$port"]="$tpath"
                NODE_VLESS_TLS_SVC["$port"]="$tsvc"
                ;;
            socks-in-*)
                NODE_SOCKS5_USER["$port"]="$user"
                NODE_SOCKS5_PASS["$port"]="$pass"
                ;;
            anytls-in-*)
                NODE_ANYTLS_PASSWORD["$port"]="$pass"
                NODE_ANYTLS_SNI["$port"]="$sni"
                ;;
        esac
    done < <(jq -r '.inbounds // [] | .[] | [
            (.tag // ""), ((.listen_port // "") | tostring),
            (.users[0].password // ""), (.users[0].uuid // ""), (.users[0].username // ""),
            (.tls.server_name // ""), (.obfs.password // ""),
            (.tls.reality.short_id | if type=="array" then join(",") elif type=="string" then . else "" end),
            (.tls.reality.private_key // ""),
            (.transport.type // ""), (.transport.path // ""), (.transport.service_name // "")
        ] | @tsv' "$SINGBOX_CONFIG_FILE" 2>/dev/null)
    save_persistent_info >/dev/null 2>&1 || true
    success "已从配置文件重新加载节点信息到持久化。"
}
# 启动时把 config.json 的真实节点同步进内存/持久化，
# 消除「安装中途失败导致配置有节点而持久化没有」的幽灵节点
sync_nodes_on_startup() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || return 0
    command -v jq &>/dev/null || return 0
    reload_nodes_from_config >/dev/null 2>&1 || true
    # 验证 relay 绑定指向的 tag 仍存在（防止 relays.conf 中引用已删除/不存在的中转）
    # 仅当确有清理时才落盘：无条件 save 会按内存节点过滤 BIND，
    # 节点未被 reload 载入（非标准 tag 等）时启动一次就静默丢绑定
    local _rt _rp _cleaned=false
    for _rp in "${!NODE_HY2_RELAY[@]}"; do _rt="${NODE_HY2_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || { unset 'NODE_HY2_RELAY[$_rp]'; _cleaned=true; }; done
    for _rp in "${!NODE_REALITY_RELAY[@]}"; do _rt="${NODE_REALITY_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || { unset 'NODE_REALITY_RELAY[$_rp]'; _cleaned=true; }; done
    for _rp in "${!NODE_VLESS_TLS_RELAY[@]}"; do _rt="${NODE_VLESS_TLS_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || { unset 'NODE_VLESS_TLS_RELAY[$_rp]'; _cleaned=true; }; done
    for _rp in "${!NODE_SOCKS5_RELAY[@]}"; do _rt="${NODE_SOCKS5_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || { unset 'NODE_SOCKS5_RELAY[$_rp]'; _cleaned=true; }; done
    for _rp in "${!NODE_ANYTLS_RELAY[@]}"; do _rt="${NODE_ANYTLS_RELAY[$_rp]}"; [ -n "${RELAY_JSON[$_rt]:-}" ] || { unset 'NODE_ANYTLS_RELAY[$_rp]'; _cleaned=true; }; done
    if $_cleaned; then
        save_relays_to_file >/dev/null 2>&1 || true
    fi
}

# ============================================================================
# 清理备份与日志
# ============================================================================
cleanup_backups_and_logs() {
    echo "=================================================="
    echo -e "${CYAN}${BOLD} 清理备份与日志${NC}"
    echo "=================================================="
    warn "将清理: 旧备份（每类保留最新 1 份）、残留临时文件，并瘦身系统日志（journal 全系统 / OpenRC messages 中的 sing-box 行）。"
    local _confirm
    read -rp "确认执行清理? (y/N): " _confirm || return 0
    [[ "$_confirm" =~ ^[Yy]$ ]] || { info "已取消清理。"; return 0; }
    echo -e "${YELLOW}[1/4] 清理脚本备份（保留最新 1 份）${NC}"
    # 用 glob 数组计数/删除：避免 pipefail 下 ls 部分失败把计数清零，
    # 也避免 ls|xargs 对含空格文件名拆分误删
    local -a _files=()
    local _f
    # [legacy] 以下清理旧版 /root/install.sh 备份，当前脚本已改用 /usr/local/lib/sing-box-manager/
    _files=(/root/install.sh.bak*)
    [ -e "${_files[0]}" ] || _files=()
    if [ ${#_files[@]} -gt 0 ]; then
        info "当前共有 ${#_files[@]} 个 install.sh 备份"
        # 按 mtime 排序保留最新 1 份
        local _newest="${_files[0]}"
        for _f in "${_files[@]}"; do [ "$_f" -nt "$_newest" ] && _newest="$_f"; done
        for _f in "${_files[@]}"; do [ "$_f" != "$_newest" ] && rm -f -- "$_f"; done
        success "清理完成"
    else info "无 install.sh 备份"; fi
    local _pat
    for _pat in "/usr/local/etc/sing-box/config.json.edit.bak.*" "/usr/local/etc/sing-box/config.json.bak.*"; do
        # shellcheck disable=SC2206
        _files=($_pat)
        [ -e "${_files[0]}" ] || continue
        info "清理 ${#_files[@]} 个 ${_pat##*/} 备份（保留最新 1 份）"
        local _newest2="${_files[0]}"
        for _f in "${_files[@]}"; do [ "$_f" -nt "$_newest2" ] && _newest2="$_f"; done
        for _f in "${_files[@]}"; do [ "$_f" != "$_newest2" ] && rm -f -- "$_f"; done
    done
    _files=(/usr/local/etc/sing-box/config.json.tmp.* /usr/local/etc/sing-box/.last_singbox_script_info.tmp.*)
    local -a _tmps=()
    for _f in "${_files[@]}"; do [ -e "$_f" ] && _tmps+=("$_f"); done
    if [ ${#_tmps[@]} -gt 0 ]; then
        info "清理 ${#_tmps[@]} 个校验失败/写入中断残留的临时文件"
        rm -f -- "${_tmps[@]}" 2>/dev/null || true
    fi
    echo ""; echo -e "${YELLOW}[2/4] 清理系统日志（注意：journal 瘦身作用于全系统日志，不只 sing-box）${NC}"
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        if [ -f /var/log/messages ]; then
            local b a
            b=$(du -sh /var/log/messages 2>/dev/null | awk '{print $1}') || b="?"
            sed -i '/[[:space:]]sing-box\(\[[0-9]*\]\)\?:/d' /var/log/messages 2>/dev/null || true
            a=$(du -sh /var/log/messages 2>/dev/null | awk '{print $1}') || a="?"
            success "/var/log/messages: $b → $a"
        else info "/var/log/messages 不存在"; fi
    else
        local b a
        b=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[A-Za-z]+' | head -1) || b="?"
        journalctl --vacuum-size=100M >/dev/null 2>&1 || true
        a=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[A-Za-z]+' | head -1) || a="?"
        success "journal: $b → $a"
    fi
    echo ""; echo -e "${YELLOW}[3/4] 检查 sing-box 日志级别${NC}"
    if [ -f "$SINGBOX_CONFIG_FILE" ]; then
        local cur; cur=$(jq -r '.log.level // "info"' "$SINGBOX_CONFIG_FILE" 2>/dev/null) || cur=""
        if [ -z "$cur" ]; then warn "无法读取日志级别，跳过"
        elif [ "$cur" == "info" ] || [ "$cur" == "debug" ] || [ "$cur" == "trace" ]; then
            info "当前日志级别: $cur"
            local yn; read -rp "建议改为 warn 减少日志，是否修改? (y/N): " yn || yn="n"
            if [[ "$yn" =~ ^[Yy]$ ]]; then
                local t
                # 同目录临时文件 + rename 保证原子（与 cfg_commit/_cfg_commit_checked 约定一致；/tmp 跨文件系统 mv 非原子）
                if ! t=$(_cfg_tmp); then
                    error "创建临时文件失败，跳过日志级别修改。"
                elif jq '.log.level="warn"' "$SINGBOX_CONFIG_FILE" > "$t" 2>/dev/null; then
                    if [ -n "$SINGBOX_CMD" ] && "$SINGBOX_CMD" check -c "$t" >/dev/null 2>&1; then
                        mv -f "$t" "$SINGBOX_CONFIG_FILE"; chmod 600 "$SINGBOX_CONFIG_FILE"
                        svc_restart || true; _wait_svc_active || true
                        svc_is_active && success "已改为 warn 并重启。" || error "重启失败，请查看实时日志。"
                    else rm -f "$t"; error "配置校验失败，未修改"; fi
                else rm -f "$t"; error "修改配置失败"; fi
            fi
        else success "日志级别已是最优 ($cur)"; fi
    else warn "配置文件不存在，跳过"; fi
    echo ""; echo -e "${YELLOW}[4/4] 定时清理设置${NC}"
    if ! command -v crontab &>/dev/null; then
        if [ "$OS_TYPE" == "alpine" ]; then
            warn "未安装 crontab（Alpine 需 dcron），跳过。"
            info "启用: apk add --no-cache dcron && rc-update add dcron default && rc-service dcron start"
        else warn "系统无 crontab，跳过定时清理"; fi
    else
        local line; line=$(crontab -l 2>/dev/null | grep -F '/usr/local/bin/cleanbak' | head -1) || line=""
        if [ -n "$line" ]; then
            success "已存在定时清理任务:"; echo " $line"
            local rm_cron; read -rp "是否移除定时清理? (y/N): " rm_cron || rm_cron="n"
            if [[ "$rm_cron" =~ ^[Yy]$ ]]; then
                (crontab -l 2>/dev/null | grep -vF '/usr/local/bin/cleanbak') | crontab - 2>/dev/null || true
                success "已移除定时清理任务"
            else info "保留现有定时清理任务"; fi
        else
            info "当前未设置定时清理"
            local add_cron; read -rp "是否设置每周日凌晨 3 点自动清理? (y/N): " add_cron || add_cron="n"
            if [[ "$add_cron" =~ ^[Yy]$ ]]; then
                if [ -x /usr/local/bin/cleanbak ] && ! grep -q "sing-box-manager cleanbak" /usr/local/bin/cleanbak 2>/dev/null; then
                    error "/usr/local/bin/cleanbak 已存在且非本脚本生成，拒绝挂载为 root 定时任务。请先确认其来源。"
                    return 0
                fi
                if [ ! -x /usr/local/bin/cleanbak ]; then
                    info "生成 /usr/local/bin/cleanbak ..."
                    rm -f /usr/local/bin/cleanbak
                    cat > /usr/local/bin/cleanbak <<'CLEANEOF'
#!/bin/bash
# sing-box-manager cleanbak（由 install.sh 生成，勿手动编辑）
_clean_keep_newest() {
    local -a files=()
    local f newest
    # shellcheck disable=SC2206
    files=($1)
    [ -e "${files[0]}" ] || return 0
    newest="${files[0]}"
    for f in "${files[@]}"; do [ "$f" -nt "$newest" ] && newest="$f"; done
    for f in "${files[@]}"; do [ "$f" != "$newest" ] && rm -f -- "$f"; done
}
_clean_keep_newest '/root/install.sh.bak*'
_clean_keep_newest '/usr/local/etc/sing-box/config.json.edit.bak.*'
_clean_keep_newest '/usr/local/etc/sing-box/config.json.bak.*'
rm -f /usr/local/etc/sing-box/config.json.tmp.* /usr/local/etc/sing-box/.last_singbox_script_info.tmp.* 2>/dev/null
if [ -f /etc/alpine-release ]; then
    [ -f /var/log/messages ] && sed -i '/[[:space:]]sing-box\(\[[0-9]*\]\)\?:/d' /var/log/messages
else
    journalctl --vacuum-size=100M >/dev/null 2>&1 || true
fi
CLEANEOF
                    chmod 755 /usr/local/bin/cleanbak
                fi
                local existing; existing=$(crontab -l 2>/dev/null | grep -vF '/usr/local/bin/cleanbak') || existing=""
                # 用 if 包裹管道，避免 set -e/pipefail 下写入失败直接退出脚本
                if { [ -n "$existing" ] && echo "$existing"; echo "0 3 * * 0 /usr/local/bin/cleanbak >/dev/null 2>&1"; } | crontab - 2>/dev/null; then
                    success "已设置: 每周日 03:00 自动清理（查看: crontab -l）"
                else
                    error "写入 crontab 失败"
                fi
            fi
        fi
    fi
    echo ""; echo -e "${GREEN}${BOLD}清理完成${NC}"
    return 0
}

# ============================================================================
# 导出 AnyTLS 客户端 Pinning 配置（sing-box 原生）
# ============================================================================
export_anytls_client_config() {
    local port="$1"
    local password="${NODE_ANYTLS_PASSWORD[$port]:-}" sni="${NODE_ANYTLS_SNI[$port]:-}"
    local ca_path="/root/anytls-ca.pem" cfg_path="/root/anytls-client.json"
    local srv_cert="${ANYTLS_CERT_ROOT}/${port}/cert.pem"
    local srv_key="${ANYTLS_CERT_ROOT}/${port}/private.key"

    [ -z "$password" ] && { error "端口 ${port} 没有 AnyTLS 节点"; return 1; }
    [ -f "$ANYTLS_CA_PEM" ] || { warn "未找到根 CA: $ANYTLS_CA_PEM"; return 1; }
    [ -f "$srv_cert" ] || { warn "未找到服务器证书: $srv_cert"; return 1; }
    local server_ip
    server_ip=$(link_ip_list | sed -n '1p')
    [ -n "$server_ip" ] || server_ip="${LAST_SERVER_IP4:-$LAST_SERVER_IP6}"
    [ -z "$server_ip" ] && { error "未检测到服务器 IP"; return 1; }

    _dump_cert_summary() {
        local label="$1" f="$2"
        if [ ! -f "$f" ]; then
            echo -e "  ${label}: ${RED}文件不存在 (${f})${NC}"
            return 0
        fi
        local subj issuer serial nb na cn sans spki der check_days approx d
        subj=$(openssl x509 -in "$f" -noout -subject 2>/dev/null | sed 's/^subject=//') || subj=""
        issuer=$(openssl x509 -in "$f" -noout -issuer 2>/dev/null | sed 's/^issuer=//') || issuer=""
        serial=$(openssl x509 -in "$f" -noout -serial 2>/dev/null | sed 's/^serial=//') || serial=""
        nb=$(openssl x509 -in "$f" -noout -startdate 2>/dev/null | sed 's/^notBefore=//') || nb=""
        na=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null | sed 's/^notAfter=//') || na=""
        cn=$(echo "$subj" | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,]*\).*/\1/p') || cn=""
        sans=$(openssl x509 -in "$f" -noout -ext subjectAltName 2>/dev/null | sed -n '2p' | sed 's/^[[:space:]]*//') || sans=""
        spki=$(cert_spki_b64 "$f" 2>/dev/null) || spki=""
        der=$(cert_fp_hex "$f" 2>/dev/null) || der=""
        check_days="0"
        for d in 30 90 180 365 730 1825 3650; do
            if openssl x509 -in "$f" -noout -checkend $((d*86400)) >/dev/null 2>&1; then
                check_days="$d"
            else
                break
            fi
        done
        if openssl x509 -in "$f" -noout -checkend 0 >/dev/null 2>&1; then
            approx="✅ 有效（剩余 ≥ ${check_days} 天）"
        else
            approx="❌ 已过期"
        fi
        echo -e "  ${CYAN}${BOLD}[${label}]${NC}"
        echo -e "    文件:    ${GREEN}${f}${NC}"
        echo -e "    Subject: ${GREEN}${subj}${NC}"
        echo -e "    CN:      ${GREEN}${cn}${NC}"
        echo -e "    SAN:     ${GREEN}${sans:-无}${NC}"
        echo -e "    Issuer:  ${GREEN}${issuer}${NC}"
        echo -e "    Serial:  ${GREEN}${serial}${NC}"
        echo -e "    有效起:  ${GREEN}${nb}${NC}"
        echo -e "    有效止:  ${GREEN}${na}${NC}"
        echo -e "    状态:    ${GREEN}${approx}${NC}"
        [ -n "$spki" ] && echo -e "    SPKI SHA256 (base64): ${GREEN}${spki}${NC}"
        [ -n "$der" ]  && echo -e "    DER  SHA256 (hex):    ${GREEN}${der}${NC}"
        return 0
    }

    echo ""
    echo -e "${GREEN}${BOLD}══════ AnyTLS 端口 ${port} 证书详情 ══════${NC}"
    _dump_cert_summary "服务器证书" "$srv_cert"
    echo ""
    _dump_cert_summary "根 CA" "$ANYTLS_CA_PEM"
    unset -f _dump_cert_summary 2>/dev/null || true
    echo ""
    echo -e "${YELLOW}私钥文件: ${srv_key}（绝不可泄露）${NC}"
    echo ""

    cp -f "$ANYTLS_CA_PEM" "$ca_path"; chmod 644 "$ca_path"
    info "根 CA 已导出: $ca_path"
    rm -f "$cfg_path"
    if ! ( umask 077; jq -n --arg server "$server_ip" --argjson port "$port" --arg password "$password" --arg sni "$sni" '
        {outbounds:[{type:"anytls",tag:"anytls-pinning",server:$server,server_port:$port,password:$password,
            tls:{enabled:true,server_name:$sni,certificate_path:"/path/to/anytls-ca.pem"}}]}' > "$cfg_path" ); then
        error "生成客户端配置失败"; rm -f "$cfg_path"; return 1
    fi
    chmod 600 "$cfg_path"
    info "sing-box 客户端配置已导出: $cfg_path"
    echo ""; echo -e "${GREEN}${BOLD}===== 客户端 Pinning 操作步骤 =====${NC}"
    echo "第 1 步：下载文件到本地（替换 VPS_IP）"
    echo " scp root@${server_ip}:/root/anytls-ca.pem ./anytls-ca.pem"
    echo " scp root@${server_ip}:/root/anytls-client.json ./anytls-client.json"
    echo ""
    echo "【sing-box 客户端】打开 anytls-client.json，把 certificate_path 改成本地 anytls-ca.pem 绝对路径，导入即可（无需 insecure）"
    echo "【v2rayN / 小火箭】编辑节点 → 指定证书/导入根证书 → 选本地 anytls-ca.pem → 关闭「允许不安全」→ sni=${sni}"
    echo ""
    echo -e "${YELLOW}重要: sni 必须填写（=${sni}），不要留空。${NC}"
    echo "提示: 根 CA 10 年、服务器证书 3650 天；到期用「系统维护 → 续期 AnyTLS 证书」，客户端无需重配。"
    return 0
}

# ============================================================================
# 服务管理（所有 svc 调用加 || 兜底，避免 set -e 退出脚本）
# ============================================================================
manage_singbox() {
    local action="$1"
    if [ "$action" == "view_config" ]; then
        if [ -f "$SINGBOX_CONFIG_FILE" ]; then info "当前配置文件:"; cat "$SINGBOX_CONFIG_FILE"
        else error "配置文件不存在: $SINGBOX_CONFIG_FILE"; fi
        return 0
    fi
    if [ -z "$SINGBOX_CMD" ]; then
        find_and_set_singbox_cmd
        if [ -z "$SINGBOX_CMD" ]; then
            error "无法找到 Sing-box 命令，操作中止。"
            return 0
        fi
    fi
    case "$action" in
        start)
            if [ -f "$SINGBOX_CONFIG_FILE" ] && ! "$SINGBOX_CMD" check -c "$SINGBOX_CONFIG_FILE"; then
                error "配置检查失败，无法启动，请先修复。"; return 0
            fi
            svc_start || true
            if svc_is_active; then success "Sing-box 服务已启动。"
            else error "启动失败。"; svc_log_tail 20 || true; fi ;;
        stop)
            svc_stop || true
            if svc_is_active; then error "停止失败。"
            else success "Sing-box 服务已停止。"; fi ;;
        restart)
            if [ -f "$SINGBOX_CONFIG_FILE" ]; then
                info "重启前检查配置..."
                if ! "$SINGBOX_CMD" check -c "$SINGBOX_CONFIG_FILE"; then
                    error "配置检查失败，无法重启，请先修复。"; return 0
                fi
            fi
            svc_restart || true; _wait_svc_active || true
            if svc_is_active; then success "Sing-box 服务已重启。"
            else error "重启失败。"; svc_log_tail 20 || true; fi ;;
        status) svc_status || true ;;
        log) svc_log_follow 50 || true ;;
        view_config)
            if [ -f "$SINGBOX_CONFIG_FILE" ]; then info "当前配置文件:"; cat "$SINGBOX_CONFIG_FILE"
            else error "配置文件不存在: $SINGBOX_CONFIG_FILE"; fi ;;
        edit_config)
            if [ ! -f "$SINGBOX_CONFIG_FILE" ]; then error "配置文件不存在"; return 0; fi
            local bak
        bak="${SINGBOX_CONFIG_FILE}.edit.bak.$(date +%s).$$"
            cp -f "$SINGBOX_CONFIG_FILE" "$bak"; chmod 600 "$bak" 2>/dev/null || true
            if command -v nano &>/dev/null; then nano "$SINGBOX_CONFIG_FILE"
            elif command -v vim &>/dev/null; then vim "$SINGBOX_CONFIG_FILE"
            else error "nano/vim 未安装，请手动编辑: $SINGBOX_CONFIG_FILE"; rm -f "$bak"; return 0; fi
            if cmp -s "$SINGBOX_CONFIG_FILE" "$bak"; then info "配置未修改。"; rm -f "$bak"; return 0; fi
            info "校验修改..."
            if ! "$SINGBOX_CMD" check -c "$SINGBOX_CONFIG_FILE"; then
                error "配置语法错误，修改已保留。回滚命令: cp ${bak} ${SINGBOX_CONFIG_FILE}"; return 0
            fi
            success "配置语法正确。"
            local rc; read -rp "是否立即重启并重载节点信息? (y/N): " rc || rc="n"
            if [[ ! "$rc" =~ ^[Yy]$ ]]; then info "已保留修改，未重启。备份: ${bak}"; return 0; fi
            svc_restart || true; _wait_svc_active || true
            if svc_is_active; then
                success "已重启，新配置生效。"; reload_nodes_from_config || true
                # 手动删除 inbound 后，relays.conf 里指向已删端口的 BIND 记录会在下次启动被重新加载，重写并按现存节点过滤
                save_relays_to_file >/dev/null 2>&1 || true
                rm -f "$bak"
            else
                error "启动失败！新配置可能有语义错误。"; svc_log_tail 20 || true
                local rb; read -rp "是否回滚到修改前配置? (Y/n): " rb || rb="y"
                if [[ ! "$rb" =~ ^[Nn]$ ]]; then
                    cp -f "$bak" "$SINGBOX_CONFIG_FILE"; svc_restart || true; _wait_svc_active || true
                    if svc_is_active; then success "已回滚并恢复。"; rm -f "$bak"
                    else error "回滚后仍失败，请查看实时日志。"; fi
                fi
            fi ;;
        *) error "无效的管理操作: $action" ;;
    esac
    return 0
}
service_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 服务控制${NC}"
        echo "================================================"
        echo " 1. 启动服务  2. 停止服务  3. 重启服务"
        echo " 4. 查看状态  5. 查看实时日志  0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-5]: " c || return
        case "$c" in
            1) manage_singbox start || true; pause ;;
            2) manage_singbox stop || true; pause ;;
            3) manage_singbox restart || true; pause ;;
            4) manage_singbox status || true; pause ;;
            5) manage_singbox log || true ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
network_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 网络设置${NC}"
        echo "================================================"
        echo " 当前: 链接 IP 模式=${LINK_IP_MODE}  出站模式=$(_io_mode_label "$OUTBOUND_MODE")"
        echo "------------------------------------------------"
        echo " 1. 切换导入链接 IP（v4/v6/both）"
        echo " 2. 切换出站 IP 模式（v4/v6/both）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-2]: " c || return
        case "$c" in
            1) if get_server_ips; then choose_link_ip_mode; save_persistent_info || warn "网络设置保存失败（请检查磁盘空间/权限）"; fi; pause ;;
            2) io_mode_menu ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
maintenance_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 系统维护${NC}"
        echo "================================================"
        echo " 1. 更新 Sing-box 内核"
        echo " 2. 清理备份与日志（磁盘瘦身）"
        echo " 3. 续期 AnyTLS 证书"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) if install_singbox_core "force"; then manage_singbox restart || true; fi; pause ;;
            2) cleanup_backups_and_logs; pause ;;
            3) renew_anytls_certs; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
uninstall_menu() {
    while true; do
        clear 2>/dev/null || true
        echo "================================================"
        echo -e "${CYAN}${BOLD} 卸载${NC}"
        echo "================================================"
        echo " 1. 卸载 Sing-box（可选保留配置/证书）"
        echo " 2. 一键完全卸载（删除全部数据）"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-2]: " c || return
        case "$c" in
            1) uninstall_singbox; pause ;;
            2) uninstall_all ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

# ============================================================================
# 主菜单（重构：10 个顶层项 + 子菜单，分组清晰）
# ============================================================================
show_menu() {
    clear 2>/dev/null || true; print_header
    local ver="未安装"
    if [ -n "$SINGBOX_CMD" ] && [ -x "$SINGBOX_CMD" ]; then
        ver=$("$SINGBOX_CMD" version 2>/dev/null | awk '{print $3}' | head -1 || echo "未知")
    fi
    local node_cnt=$(( ${#NODE_HY2_PASSWORD[@]} + ${#NODE_REALITY_UUID[@]} + ${#NODE_VLESS_TLS_UUID[@]} + ${#NODE_SOCKS5_USER[@]} + ${#NODE_ANYTLS_PASSWORD[@]} ))
    echo -e "${BLUE}系统:${NC} ${OS_TYPE:-未检测}  ${BLUE}内核:${NC} ${ver}  ${BLUE}出站:${NC} $(_io_mode_label "$OUTBOUND_MODE")  ${BLUE}节点数:${NC} ${node_cnt}"
    echo ""
    echo -e "${GREEN}${BOLD}━━━ 节点 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 1. 安装节点（Reality / VLESS-TLS / Hy2 / AnyTLS / SOCKS5）"
    echo " 2. 节点信息与导入链接"
    echo " 3. 节点管理（删除 / 修改配置 / Hy2跳跃 / Reality回落）"
    echo -e "${YELLOW}${BOLD}━━━ 中转与网络 ━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 4. 中转管理（按端口绑定落地 + 域名分流）"
    echo " 5. 网络设置（链接 IP / 出站 IP 模式）"
    echo -e "${CYAN}${BOLD}━━━ 服务与配置 ━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 6. 服务控制（启动/停止/重启/状态/日志）"
    echo " 7. 编辑配置文件（校验+重启+重载，失败可回滚）"
    echo -e "${MAGENTA}${BOLD}━━━ 系统 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo " 8. 系统维护（更新内核 / 清理 / 证书续期）"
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
        7) manage_singbox "edit_config" || true; echo ""; pause ;;
        8) maintenance_menu ;;
        9) uninstall_menu ;;
        0) exit 0 ;;
        *) error "无效选项，请输入 0 到 9。"; sleep 1 ;;
    esac
}

# ============================================================================
# 入口（支持 CLI: renew-anytls 用于 cron 自动续期）
# ============================================================================
main_entry() {
    case "${1:-}" in
        -h|--help|help)
            echo "用法: bash install.sh [renew-anytls]"
            echo "  无参数        进入交互式菜单（需 root）"
            echo "  renew-anytls  非交互续期 AnyTLS 证书（供 cron 调用）"
            echo "  --help        显示本帮助"
            return 0 ;;
        ""|renew-anytls) ;;
        *)
            echo "[ERROR] 未知参数: $1（仅支持 renew-anytls / --help）" >&2
            return 2 ;;
    esac
    check_root
    # 非交互 CLI 分支提前：只做续期所需的最小初始化，
    # 避免 cron 环境下触发交互式依赖安装/无关加载导致续期静默失败
    if [ "${1:-}" == "renew-anytls" ]; then
        detect_system
        # cron 非交互：最小依赖检查，缺失时明确报错退出（避免静默空转）
        command -v jq &>/dev/null || { echo "[ERROR] jq 缺失，无法续期 AnyTLS 证书。请手动安装 jq。" >&2; exit 1; }
        command -v openssl &>/dev/null || { echo "[ERROR] openssl 缺失，无法续期 AnyTLS 证书。" >&2; exit 1; }
        find_and_set_singbox_cmd
        load_persistent_info
        renew_anytls_certs || { echo "[ERROR] AnyTLS 证书续期失败。" >&2; exit 1; }
        exit 0
    fi
    detect_system
    check_dependencies
    find_and_set_singbox_cmd
    load_persistent_info
    load_relays_from_file
    sync_nodes_on_startup
    ensure_sb_shortcut
    while true; do
        show_menu
    done
}
# source 时只定义函数不执行（便于测试/复用）；直接运行或 pipe 运行时执行入口
if [ -z "${BASH_SOURCE[0]:-}" ] || [ "${BASH_SOURCE[0]}" == "$0" ]; then
    main_entry "$@"
    exit $?
fi
