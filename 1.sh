sudo bash <<'FIXEOF'
#!/bin/bash
set -u
[ "$(id -u)" -eq 0 ] || { echo "❌ 需要 root"; exit 1; }
command -v awk &>/dev/null || { echo "❌ 需要 awk"; exit 1; }

SCRIPT=""
if [ -x /usr/local/bin/sb ]; then
    SCRIPT=$(sed -n "s/.*bash '\(.*\)'.*/\1/p" /usr/local/bin/sb 2>/dev/null | head -1)
    [ -f "$SCRIPT" ] || SCRIPT=""
fi
[ -z "$SCRIPT" ] && for p in /usr/local/lib/sing-box-manager/sing-box-manager.sh /usr/local/bin/install.sh /root/install.sh; do
    [ -f "$p" ] && SCRIPT="$p" && break
done
if [ -z "$SCRIPT" ] || [ ! -f "$SCRIPT" ]; then read -rp "主脚本绝对路径: " SCRIPT || exit 1; fi
[ -f "$SCRIPT" ] || { echo "❌ 文件不存在: $SCRIPT"; exit 1; }
echo "✅ 主脚本: $SCRIPT"
echo "Bash 版本: $BASH_VERSION"

# 检查上次失败留下的备份，若主脚本与备份不一致则自动恢复
LAST_BK=$(ls -t "${SCRIPT}".fix.* 2>/dev/null | head -1 || true)
if [ -n "$LAST_BK" ] && [ -f "$LAST_BK" ]; then
    if ! cmp -s "$SCRIPT" "$LAST_BK"; then
        echo "⚠ 检测到上次修复中断，主脚本可能被部分修改"
        echo "  从备份恢复: $LAST_BK"
        cp -f "$LAST_BK" "$SCRIPT"
        echo "✅ 已恢复"
    else
        echo "ℹ 主脚本与上次备份一致（上次未做任何修改）"
    fi
fi

BK="${SCRIPT}.fix.$(date +%Y%m%d-%H%M%S)"
cp -p "$SCRIPT" "$BK"
echo "📦 本次备份: $BK"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
CHANGES=""
SKIPPED=""

# ============ 关键修复：分两行写 local，避免 set -u 下引用未定义变量 ============
replace_func() {
    local file="$1" name="$2" src="$3"
    local tmp d in f
    tmp="${file}.rf.$$"; d=0; in=0; f=0
    : > "$tmp"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ $in -eq 0 ]; then
            if [[ "$line" =~ ^${name}\(\)[[:space:]]*\{ ]]; then
                cat "$src" >> "$tmp"; in=1; d=1; f=1; continue
            fi
            printf '%s\n' "$line" >> "$tmp"
        else
            if [[ "$line" =~ ^[a-zA-Z_][a-zA-Z0-9_]*\(\)[[:space:]]*\{ ]]; then d=$((d+1)); continue; fi
            if [[ "$line" =~ ^\}[[:space:]]*$ ]]; then d=$((d-1)); [ $d -eq 0 ] && in=0; continue; fi
        fi
    done < "$file"
    if [ $f -eq 1 ]; then mv "$tmp" "$file"; return 0; else rm -f "$tmp"; return 1; fi
}

str_replace() {
    local file="$1" old="$2" new="$3"
    local tmp
    tmp="${file}.sr.$$"
    awk -v OLD="$old" -v NEW="$new" '
        { if (found==0) { i=index($0,OLD); if(i>0){$0=substr($0,1,i-1) NEW substr($0,i+length(OLD)); found=1} } print }
        END{exit(found==1?0:1)}' "$file" > "$tmp"
    if [ $? -eq 0 ]; then mv "$tmp" "$file"; return 0; else rm -f "$tmp"; return 1; fi
}

insert_after() {
    local file="$1" pat="$2" ins="$3"
    local tmp
    tmp="${file}.ia.$$"
    awk -v P="$pat" -v I="$ins" '
        { print; if(found==0 && index($0,P)>0){while((getline l<I)>0)print l; close(I); found=1} }
        END{exit(found==1?0:1)}' "$file" > "$tmp"
    if [ $? -eq 0 ]; then mv "$tmp" "$file"; return 0; else rm -f "$tmp"; return 1; fi
}

# ============ 16 项修复（与上一版内容一致，不再赘述）============

# 1. cfg_load_inbounds
cat > "$WORK/f1" <<'FN'
cfg_load_inbounds() {
    CFG_INBOUNDS="[]"
    if [ -f "$SINGBOX_CONFIG_FILE" ]; then
        if ! CFG_INBOUNDS=$(jq '.inbounds // []' "$SINGBOX_CONFIG_FILE" 2>/dev/null); then
            error "现有配置文件 ${SINGBOX_CONFIG_FILE} 损坏（JSON 解析失败）。"
            error "为防止丢失其他节点，已中止。请先修复或从备份恢复配置。"
            return 1
        fi
    fi
    local listen; listen=$(get_listen_address)
    CFG_INBOUNDS=$(jq --arg l "$listen" '
        map(if .type=="tun" then .
            elif ((.tag // "") | test("^(hy2|vless|vless-tls|socks|anytls)-in-[0-9]+$")) then .listen=$l
            else . end)' <<< "$CFG_INBOUNDS") || return 1
}
FN
if replace_func "$SCRIPT" cfg_load_inbounds "$WORK/f1"; then CHANGES="$CHANGES load_inbounds"; else SKIPPED="$SKIPPED load_inbounds"; fi

# 2. gen_hy2_link
cat > "$WORK/f2" <<'FN'
gen_hy2_link() {
    local port="$1" ip="$2" h pass obfs sni fp link
    h=$(format_host_for_uri "$ip")
    pass="${NODE_HY2_PASSWORD[$port]}"; obfs="${NODE_HY2_OBFS[$port]:-}"; sni="${NODE_HY2_SNI[$port]:-}"
    fp=$(node_cert_fp_hex "hy2-in-${port}") || fp=""
    link="hy2://$(url_encode "$pass")@${h}:${port}?sni=${sni}&alpn=h3&insecure=1"
    [ -n "$fp" ] && link="${link}&pinSHA256=${fp}"
    [ -n "$obfs" ] && link="${link}&obfs=salamander&obfs-password=$(url_encode "$obfs")"
    echo "${link}#Hy2-${port}-${ip}"
}
FN
if replace_func "$SCRIPT" gen_hy2_link "$WORK/f2"; then CHANGES="$CHANGES hy2_link"; else SKIPPED="$SKIPPED hy2_link"; fi

# 3. create_systemd_service
cat > "$WORK/f3" <<'FN'
create_systemd_service() {
    [ -n "$SINGBOX_CMD" ] || { error "SINGBOX_CMD 未设置，无法创建服务。"; return 1; }
    local tmp; tmp=$(mktemp)
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        cat > "$tmp" <<EOF
#!/sbin/openrc-run
description="Sing-Box Service"
command="${SINGBOX_CMD}"
command_args="run -c ${SINGBOX_CONFIG_FILE}"
command_background=true
pidfile="/var/run/sing-box.pid"
respawn_delay=10
respawn_max=0
depend() {
    need net
    after firewall
}
EOF
        if [ -f /etc/init.d/sing-box ] && cmp -s "$tmp" /etc/init.d/sing-box; then
            rm -f "$tmp"; touch /etc/init.d/sing-box.by-script 2>/dev/null || true
            info "OpenRC 服务未变化，跳过重写。"; return 0
        fi
        mv -f "$tmp" /etc/init.d/sing-box; chmod +x /etc/init.d/sing-box
        touch /etc/init.d/sing-box.by-script 2>/dev/null || true
        svc_enable
        success "OpenRC 服务已创建并设为开机自启。"
    else
        cat > "$tmp" <<EOF
[Unit]
Description=Sing-Box Service
After=network.target nss-lookup.target

[Service]
User=root
WorkingDirectory=${SINGBOX_CONFIG_DIR}
ExecStart=${SINGBOX_CMD} run -c ${SINGBOX_CONFIG_FILE}
Restart=on-failure
RestartSec=10
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
        if [ -f "$SINGBOX_SERVICE_FILE" ] && cmp -s "$tmp" "$SINGBOX_SERVICE_FILE"; then
            rm -f "$tmp"; touch /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
            info "Systemd 服务单元未变化，跳过重写。"; return 0
        fi
        mv -f "$tmp" "$SINGBOX_SERVICE_FILE"; chmod 644 "$SINGBOX_SERVICE_FILE"
        touch /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
        chmod 644 /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
        svc_daemon_reload; svc_enable
        success "Systemd 服务已创建并设为开机自启。"
    fi
}
FN
if replace_func "$SCRIPT" create_systemd_service "$WORK/f3"; then CHANGES="$CHANGES create_service"; else SKIPPED="$SKIPPED create_service"; fi

# 4. _remove_service_files
cat > "$WORK/f4" <<'FN'
_remove_service_files() {
    svc_stop &>/dev/null || true
    svc_disable &>/dev/null || true
    if [ -f /etc/systemd/system/sing-box.service.by-script ]; then
        rm -f "$SINGBOX_SERVICE_FILE" /etc/systemd/system/sing-box.service.by-script
    elif [ -f "$SINGBOX_SERVICE_FILE" ]; then
        warn "检测到 ${SINGBOX_SERVICE_FILE} 非脚本创建（缺归属标记），保留用户自定义配置。"
    fi
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        if [ -f /etc/init.d/sing-box.by-script ]; then
            rc-update del sing-box default 2>/dev/null || true
            rm -f /etc/init.d/sing-box /etc/init.d/sing-box.by-script
        elif [ -f /etc/init.d/sing-box ]; then
            warn "检测到 /etc/init.d/sing-box 非脚本创建，保留。"
        fi
    fi
    [ -f /etc/systemd/system/sing-box.service.d/10-donot_touch.conf ] && rm -f /etc/systemd/system/sing-box.service.d/10-donot_touch.conf
    rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
    svc_daemon_reload || true
}
FN
if replace_func "$SCRIPT" _remove_service_files "$WORK/f4"; then CHANGES="$CHANGES rm_service"; else SKIPPED="$SKIPPED rm_service"; fi

# 5. _remove_binaries
cat > "$WORK/f5" <<'FN'
_remove_binaries() {
    local marker="/var/lib/sing-box-manager/installed-by-script"
    local exe=""
    [ -f "$marker" ] && exe=$(cat "$marker" 2>/dev/null || true)
    if [ -n "$exe" ] && [ -f "$exe" ]; then
        rm -f "$exe" 2>/dev/null || true
        info "已删除脚本安装的二进制: $exe"
    else
        if [ -x "$SINGBOX_INSTALL_PATH_EXPECTED" ] || [ -x /usr/local/bin/sing-box ]; then
            warn "未检测到脚本安装标记（可能为旧版安装或包管理器安装）。"
            info "已保留二进制；如确认要删，手动执行: rm -f $SINGBOX_INSTALL_PATH_EXPECTED /usr/local/bin/sing-box"
        else
            info "未检测到脚本安装的二进制，跳过。"
        fi
    fi
    rm -f "$marker" 2>/dev/null || true
    rm -rf /var/lib/sing-box-manager 2>/dev/null || true
}
FN
if replace_func "$SCRIPT" _remove_binaries "$WORK/f5"; then CHANGES="$CHANGES rm_bin"; else SKIPPED="$SKIPPED rm_bin"; fi

# 6. install_singbox_core 二进制来源标记
cat > "$WORK/ins_mark.txt" <<'INS'
        mkdir -p /var/lib/sing-box-manager 2>/dev/null || true
        echo "$SINGBOX_CMD" > /var/lib/sing-box-manager/installed-by-script 2>/dev/null || true
        chmod 644 /var/lib/sing-box-manager/installed-by-script 2>/dev/null || true
INS
if grep -q 'installed-by-script' "$SCRIPT"; then
    SKIPPED="$SKIPPED bin_marker(already)"
elif insert_after "$SCRIPT" '安装后仍找不到 sing-box 命令，请检查 PATH' "$WORK/ins_mark.txt"; then
    CHANGES="$CHANGES bin_marker"
else
    SKIPPED="$SKIPPED bin_marker"
fi

# 7. install_script_shortcut
cat > "$WORK/f7" <<'FN'
install_script_shortcut() {
    local dir name src shortcut="/usr/local/bin/sb" legacy="/usr/local/bin/install.sh"
    dir=$(cd "$(dirname "$0")" && pwd); name=$(basename "$0"); src="${dir}/${name}"
    if [[ "$name" == "bash" || "$src" == "/dev/fd/"* || ! -f "$src" ]]; then
        warn "检测到脚本通过 pipe 或临时方式运行，无法创建 sb 快捷命令。"
        info "如需 sb 快捷命令，请先下载脚本文件到本地再执行。"
        return 1
    fi
    if [ -f "$legacy" ] && [ "$legacy" != "$src" ] && grep -q "Sing-Box 多协议管理脚本" "$legacy" 2>/dev/null; then
        info "清理历史副本 ${legacy}"; rm -f "$legacy" 2>/dev/null || true
    fi
    local pdir="/usr/local/lib/sing-box-manager"
    local protected="${pdir}/sing-box-manager.sh"
    mkdir -p "$pdir"; chmod 755 "$pdir"
    if [ "$src" != "$protected" ]; then cp -f "$src" "$protected"; fi
    chown root:root "$pdir" "$protected" 2>/dev/null || true
    chmod 755 "$protected"
    local quoted="'${protected//\'/\'\\\'\'}'"
    info "安装快捷命令 sb，指向受保护副本: ${protected}"
    if command -v sudo &>/dev/null; then
        printf '#!/bin/bash\nexec sudo bash %s "$@"\n' "$quoted" > "$shortcut"
    else
        warn "未检测到 sudo，sb 将直接以 root 运行"
        printf '#!/bin/bash\nexec bash %s "$@"\n' "$quoted" > "$shortcut"
    fi
    chmod 755 "$shortcut"
    success "快捷命令 sb 安装完成，之后可直接输入 sb 进入菜单。"
}
FN
if replace_func "$SCRIPT" install_script_shortcut "$WORK/f7"; then CHANGES="$CHANGES shortcut"; else SKIPPED="$SKIPPED shortcut"; fi

# 8. io_mode_menu
cat > "$WORK/f8" <<'FN'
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
        local old_out="$OUTBOUND_MODE"; OUTBOUND_MODE="$new_out"
        info "即将应用: 出站=$(_io_mode_label "$OUTBOUND_MODE")"
        local yn; read -rp "确认应用并重启 sing-box? (y/N): " yn || yn="n"
        if [[ "$yn" =~ ^[Yy]$ ]]; then
            if apply_outbound_mode; then :; else
                OUTBOUND_MODE="$old_out"
                warn "应用失败，已恢复为: $(_io_mode_label "$OUTBOUND_MODE")"
            fi
        else
            OUTBOUND_MODE="$old_out"; info "已取消"
        fi
        pause
    done
}
FN
if replace_func "$SCRIPT" io_mode_menu "$WORK/f8"; then CHANGES="$CHANGES io_mode"; else SKIPPED="$SKIPPED io_mode"; fi

# 9. _relay_build_rules_json
cat > "$WORK/f9" <<'FN'
_relay_build_rules_json() {
    local existing="${1:-}" _tline _inb_src
    local -A _inb_set=()
    if [ -n "$existing" ]; then
        if ! _inb_src=$(jq -r '.[]? | .tag // empty' <<< "$existing" 2>/dev/null); then
            error "解析现有 inbounds 失败（JSON 损坏）。"; return 1
        fi
        while IFS= read -r _tline; do [ -n "$_tline" ] && _inb_set["$_tline"]=1; done <<< "$_inb_src"
    elif [ -f "$SINGBOX_CONFIG_FILE" ]; then
        if ! _inb_src=$(jq -r '.inbounds[]? | .tag // empty' "$SINGBOX_CONFIG_FILE" 2>/dev/null); then
            error "配置文件损坏，无法读取 inbound 列表，已中止（避免规则被静默清空）。"; return 1
        fi
        while IFS= read -r _tline; do [ -n "$_tline" ] && _inb_set["$_tline"]=1; done <<< "$_inb_src"
    fi
    _relay_check_inb() { [ -n "${_inb_set[$1]:-}" ]; }
    local _rt _tag _p _m _v _inb _it _r; local US=$'\x1f'
    local _rtf; _rtf=$(mktemp) || { error "创建规则临时文件失败。"; unset -f _relay_check_inb; return 1; }
    for _r in "${DOMAIN_ROUTES[@]}"; do
        IFS='|' read -r _inb _m _v _rt <<< "$_r"
        [ -z "$_inb" ] || [ -z "$_m" ] || [ -z "$_v" ] || [ -z "$_rt" ] && continue
        [ -z "${RELAY_JSON[$_rt]:-}" ] && continue
        case "$_m" in domain|domain_suffix|domain_keyword|ip_cidr) ;; *) continue ;; esac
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
    local rules
    if ! rules=$(jq -R -n '
        [ {action:"sniff"} ] +
        [ inputs | split("\u001f") |
            if .[0] == "D" and (.[2] == "domain" or .[2] == "domain_suffix" or .[2] == "domain_keyword" or .[2] == "ip_cidr")
            then {inbound:[.[1]], (.[2]):[.[3]], outbound:.[4]}
            elif .[0] == "B" then {inbound:[.[1]], outbound:.[2]}
            else empty end ]' "$_rtf" 2>/dev/null); then
        rm -f "$_rtf" 2>/dev/null || true; unset -f _relay_check_inb
        error "构建路由规则失败。"; return 1
    fi
    rm -f "$_rtf" 2>/dev/null || true; unset -f _relay_check_inb
    [ -n "$rules" ] || rules='[{"action":"sniff"}]'
    printf '%s' "$rules"
}
FN
if replace_func "$SCRIPT" _relay_build_rules_json "$WORK/f9"; then CHANGES="$CHANGES rules_build"; else SKIPPED="$SKIPPED rules_build"; fi

# 10. timestamp
str_replace "$SCRIPT" '.timestamp = (.timestamp // true)' '.timestamp = (if has("timestamp") then .timestamp else true end)' \
    && CHANGES="$CHANGES timestamp" || SKIPPED="$SKIPPED timestamp"

# 11. route.final x2
if str_replace "$SCRIPT" '.final = (.final // "direct")' '.final = "direct"'; then
    CHANGES="$CHANGES final1"
    str_replace "$SCRIPT" '.final = (.final // "direct")' '.final = "direct"' && CHANGES="$CHANGES final2"
else
    SKIPPED="$SKIPPED final"
fi

# 12. 删除 walk(del(.domain_strategy))
if grep -q 'walk(if type=="object" then del(.domain_strategy) else . end)' "$SCRIPT"; then
    str_replace "$SCRIPT" '| walk(if type=="object" then del(.domain_strategy) else . end)' ''
    str_replace "$SCRIPT" 'walk(if type=="object" then del(.domain_strategy) else . end) | ' ''
    str_replace "$SCRIPT" 'walk(if type=="object" then del(.domain_strategy) else . end)' ''
    CHANGES="$CHANGES walk-removed"
else
    SKIPPED="$SKIPPED walk-removed"
fi

# 13. /var/log/messages sed
if str_replace "$SCRIPT" "sed -i '/sing-box/d' /var/log/messages 2>/dev/null || true" \
    "sed -i -E '/^[A-Z][a-z]{2} [ 0-9]{2} [0-9:]{8} [^ ]+ sing-box(\\[[0-9]+\\])?:/d' /var/log/messages 2>/dev/null || true"; then
    CHANGES="$CHANGES log_sed"
else
    SKIPPED="$SKIPPED log_sed"
fi

# 14. reload_nodes_from_config (multi short_id)
cat > "$WORK/f14" <<'FN'
reload_nodes_from_config() {
    [ -f "$SINGBOX_CONFIG_FILE" ] || { warn "配置文件不存在"; return 1; }
    local total row tag port pass uuid user sni obfs sid priv ttype tpath tsvc
    total=$(jq '.inbounds | length' "$SINGBOX_CONFIG_FILE" 2>/dev/null) || total=0
    [ "$total" -eq 0 ] && return 0
    while IFS= read -r row; do
        [ -z "$row" ] && continue
        row="${row//$'\t'/$'\x1f'}"
        IFS=$'\x1f' read -r tag port pass uuid user sni obfs sid priv ttype tpath tsvc <<< "$row"
        [ -z "$tag" ] && continue; [ -z "$port" ] && continue
        case "$tag" in
            hy2-in-*)
                [ -n "$pass" ] && NODE_HY2_PASSWORD["$port"]="$pass"
                NODE_HY2_SNI["$port"]="$sni"; NODE_HY2_OBFS["$port"]="$obfs" ;;
            vless-in-*)
                NODE_REALITY_UUID["$port"]="$uuid"; NODE_REALITY_SNI["$port"]="$sni"
                [ -n "$sid" ] && NODE_REALITY_SHORT_ID["$port"]="$sid"
                if [ -z "${NODE_REALITY_PUBLIC_KEY[$port]:-}" ] && [ -n "$priv" ]; then
                    local pub; pub=$(reality_pubkey_from_private "$priv" 2>/dev/null) || pub=""
                    if [ -n "$pub" ]; then NODE_REALITY_PUBLIC_KEY["$port"]="$pub"; info "Reality 端口 $port 公钥已由私钥推导恢复。"
                    else warn "Reality 端口 $port 公钥推导失败，导入链接可能不完整。"; fi
                fi ;;
            vless-tls-in-*)
                NODE_VLESS_TLS_UUID["$port"]="$uuid"; NODE_VLESS_TLS_SNI["$port"]="$sni"
                [ -z "$ttype" ] && ttype="tcp"
                NODE_VLESS_TLS_TYPE["$port"]="$ttype"
                NODE_VLESS_TLS_PATH["$port"]="$tpath"; NODE_VLESS_TLS_SVC["$port"]="$tsvc" ;;
            socks-in-*)
                NODE_SOCKS5_USER["$port"]="$user"; NODE_SOCKS5_PASS["$port"]="$pass" ;;
            anytls-in-*)
                NODE_ANYTLS_PASSWORD["$port"]="$pass"; NODE_ANYTLS_SNI["$port"]="$sni" ;;
        esac
    done < <(jq -r '.inbounds // [] | .[] | [
            (.tag // ""), ((.listen_port // "") | tostring),
            (.users[0].password // ""), (.users[0].uuid // ""), (.users[0].username // ""),
            (.tls.server_name // ""), (.obfs.password // ""),
            (.tls.reality.short_id | if type=="array" then (join(",")) elif type=="string" then . else "" end),
            (.tls.reality.private_key // ""),
            (.transport.type // ""), (.transport.path // ""), (.transport.service_name // "")
        ] | @tsv' "$SINGBOX_CONFIG_FILE" 2>/dev/null)
    save_persistent_info >/dev/null 2>&1 || true
    success "已从配置文件重新加载节点信息到持久化。"
}
FN
if replace_func "$SCRIPT" reload_nodes_from_config "$WORK/f14"; then CHANGES="$CHANGES reload"; else SKIPPED="$SKIPPED reload"; fi

# 15. save_relays_to_file desc 清洗
str_replace "$SCRIPT" 'd="${RELAY_DESC[$t]:-}"; d="${d//|/｜}"' \
    'd="${RELAY_DESC[$t]:-}"; d="${d//|/｜}"; d="${d//$'"'"'\x1f'"'"'/}"; d="${d//$'"'"'\n'"'"'/}"; d="${d//$'"'"'\r'"'"'/}"' \
    && CHANGES="$CHANGES desc_clean" || SKIPPED="$SKIPPED desc_clean"

# 16. main_entry
cat > "$WORK/f16" <<'FN'
main_entry() {
    check_root
    detect_system
    if [ "${1:-}" == "renew-anytls" ]; then
        find_and_set_singbox_cmd
        load_persistent_info
        renew_anytls_certs
        exit 0
    fi
    check_dependencies
    find_and_set_singbox_cmd
    load_persistent_info
    load_relays_from_file
    ensure_sb_shortcut
    while true; do
        show_menu
    done
}
FN
if replace_func "$SCRIPT" main_entry "$WORK/f16"; then CHANGES="$CHANGES main_entry"; else SKIPPED="$SKIPPED main_entry"; fi

# 结果
echo ""
echo "=== 修复结果 ==="
[ -n "$CHANGES" ] && { echo "✅ 已完成:"; for x in $CHANGES; do echo "   - $x"; done; } || echo "⚠ 未做任何修改"
[ -n "$SKIPPED" ] && { echo ""; echo "⚠ 跳过（未匹配到原代码）:"; for x in $SKIPPED; do echo "   - $x"; done; }

if bash -n "$SCRIPT" 2>/dev/null; then
    echo ""
    echo "════════════════════════════════════════════"
    echo "  ✅ 语法校验通过，全部修复完成！"
    echo "════════════════════════════════════════════"
    echo ""
    echo "📦 备份: $BK"
    echo "🔙 回滚: cp $BK $SCRIPT"
    echo ""
    echo "💡 生效: sudo sb 重新进菜单"
else
    echo ""
    echo "❌ 语法校验失败，正在回滚..."
    cp -f "$BK" "$SCRIPT"
    bash -n "$SCRIPT" 2>&1 | head -10
    exit 1
fi
FIXEOF
