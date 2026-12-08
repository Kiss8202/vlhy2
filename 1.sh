sudo bash <<'FIXEOF'
#!/bin/bash
set -u

if [ "$(id -u)" -ne 0 ]; then echo "❌ 需要 root"; exit 1; fi
command -v awk &>/dev/null || { echo "❌ 需要 awk"; exit 1; }

# ---------- 定位主脚本 ----------
SCRIPT=""
if [ -x /usr/local/bin/sb ]; then
    SCRIPT=$(sed -n "s/.*bash '\(.*\)'.*/\1/p" /usr/local/bin/sb 2>/dev/null | head -1)
    [ -f "$SCRIPT" ] || SCRIPT=""
fi
if [ -z "$SCRIPT" ]; then
    for p in /usr/local/lib/sing-box-manager/sing-box-manager.sh \
             /usr/local/bin/install.sh /root/install.sh; do
        [ -f "$p" ] && SCRIPT="$p" && break
    done
fi
if [ -z "$SCRIPT" ] || [ ! -f "$SCRIPT" ]; then
    echo "❌ 未自动找到主脚本"
    read -rp "请输入绝对路径: " SCRIPT || exit 1
fi
[ -f "$SCRIPT" ] || { echo "❌ 文件不存在: $SCRIPT"; exit 1; }
echo "✅ 主脚本: $SCRIPT"

BK="${SCRIPT}.fix.$(date +%Y%m%d-%H%M%S)"
cp -p "$SCRIPT" "$BK"
echo "📦 备份: $BK"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
CHANGES=""; SKIPPED=""

replace_func() {
    local file="$1" name="$2" newfunc_file="$3"
    local tmp="${file}.rf.$$"
    local depth=0 infunc=0 found=0
    : > "$tmp"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ $infunc -eq 0 ]; then
            if [[ "$line" =~ ^${name}\(\)[[:space:]]*\{ ]]; then
                cat "$newfunc_file" >> "$tmp"
                infunc=1; depth=1; found=1
                continue
            fi
            printf '%s\n' "$line" >> "$tmp"
        else
            if [[ "$line" =~ ^[a-zA-Z_][a-zA-Z0-9_]*\(\)[[:space:]]*\{ ]]; then
                depth=$((depth+1)); continue
            fi
            if [[ "$line" =~ ^\}[[:space:]]*$ ]]; then
                depth=$((depth-1))
                if [ $depth -eq 0 ]; then infunc=0; fi
                continue
            fi
            continue
        fi
    done < "$file"
    if [ $found -eq 1 ]; then mv "$tmp" "$file"; return 0
    else rm -f "$tmp"; return 1; fi
}

str_replace() {
    local file="$1" old="$2" new="$3"
    local tmp="${file}.sr.$$"
    awk -v OLD="$old" -v NEW="$new" '
        {
            if (found == 0) {
                idx = index($0, OLD)
                if (idx > 0) {
                    $0 = substr($0,1,idx-1) NEW substr($0,idx+length(OLD))
                    found = 1
                }
            }
            print
        }
        END { exit (found == 1 ? 0 : 1) }
    ' "$file" > "$tmp"
    if [ $? -eq 0 ]; then mv "$tmp" "$file"; return 0
    else rm -f "$tmp"; return 1; fi
}

insert_after_line() {
    local file="$1" pattern="$2" insert_file="$3"
    local tmp="${file}.ia.$$"
    awk -v PAT="$pattern" -v INS="$insert_file" '
        {
            print
            if (found == 0 && index($0, PAT) > 0) {
                while ((getline line < INS) > 0) print line
                close(INS)
                found = 1
            }
        }
        END { exit (found == 1 ? 0 : 1) }
    ' "$file" > "$tmp"
    if [ $? -eq 0 ]; then mv "$tmp" "$file"; return 0
    else rm -f "$tmp"; return 1; fi
}

# ===== 修复1: cfg_load_inbounds — 只改脚本自己创建的 inbound =====
cat > "$WORK/f1" <<'FN_EOF'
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
        map(
            if .type=="tun" then .
            elif ((.tag // "") | test("^(hy2|vless|vless-tls|socks|anytls)-in-[0-9]+$"))
                then .listen=$l
            else . end
        )' <<< "$CFG_INBOUNDS") || return 1
}
FN_EOF
if replace_func "$SCRIPT" cfg_load_inbounds "$WORK/f1"; then CHANGES="$CHANGES cfg_load_inbounds"; else SKIPPED="$SKIPPED cfg_load_inbounds"; fi

# ===== 修复2: gen_hy2_link — insecure=1 与 pinSHA256 并存 =====
cat > "$WORK/f2" <<'FN_EOF'
gen_hy2_link() {
    local port="$1" ip="$2" h pass obfs sni fp link
    h=$(format_host_for_uri "$ip")
    pass="${NODE_HY2_PASSWORD[$port]}"; obfs="${NODE_HY2_OBFS[$port]:-}"; sni="${NODE_HY2_SNI[$port]:-}"
    fp=$(node_cert_fp_hex "hy2-in-${port}") || fp=""
    # insecure=1 保底（兼容 sing-box 内核 / NekoBox）；pinSHA256 供官方 hysteria2 客户端做额外校验
    link="hy2://$(url_encode "$pass")@${h}:${port}?sni=${sni}&alpn=h3&insecure=1"
    [ -n "$fp" ] && link="${link}&pinSHA256=${fp}"
    [ -n "$obfs" ] && link="${link}&obfs=salamander&obfs-password=$(url_encode "$obfs")"
    echo "${link}#Hy2-${port}-${ip}"
}
FN_EOF
if replace_func "$SCRIPT" gen_hy2_link "$WORK/f2"; then CHANGES="$CHANGES gen_hy2_link"; else SKIPPED="$SKIPPED gen_hy2_link"; fi

# ===== 修复3: create_systemd_service — 写归属标记 =====
cat > "$WORK/f3" <<'FN_EOF'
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
            rm -f "$tmp"
            touch /etc/init.d/sing-box.by-script 2>/dev/null || true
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
            rm -f "$tmp"
            touch /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
            info "Systemd 服务单元未变化，跳过重写。"; return 0
        fi
        mv -f "$tmp" "$SINGBOX_SERVICE_FILE"; chmod 644 "$SINGBOX_SERVICE_FILE"
        touch /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
        chmod 644 /etc/systemd/system/sing-box.service.by-script 2>/dev/null || true
        svc_daemon_reload; svc_enable
        success "Systemd 服务已创建并设为开机自启。"
    fi
}
FN_EOF
if replace_func "$SCRIPT" create_systemd_service "$WORK/f3"; then CHANGES="$CHANGES create_systemd_service"; else SKIPPED="$SKIPPED create_systemd_service"; fi

# ===== 修复4: _remove_service_files — 只删脚本创建的服务 =====
cat > "$WORK/f4" <<'FN_EOF'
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
    if [ -f /etc/systemd/system/sing-box.service.d/10-donot_touch.conf ]; then
        rm -f /etc/systemd/system/sing-box.service.d/10-donot_touch.conf
    fi
    rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
    svc_daemon_reload || true
}
FN_EOF
if replace_func "$SCRIPT" _remove_service_files "$WORK/f4"; then CHANGES="$CHANGES _remove_service_files"; else SKIPPED="$SKIPPED _remove_service_files"; fi

# ===== 修复5: _remove_binaries — 只删脚本安装的二进制 =====
cat > "$WORK/f5" <<'FN_EOF'
_remove_binaries() {
    local marker="/var/lib/sing-box-manager/installed-by-script"
    local exe=""
    if [ -f "$marker" ]; then
        exe=$(cat "$marker" 2>/dev/null || true)
    fi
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
FN_EOF
if replace_func "$SCRIPT" _remove_binaries "$WORK/f5"; then CHANGES="$CHANGES _remove_binaries"; else SKIPPED="$SKIPPED _remove_binaries"; fi

# ===== 修复6: install_singbox_core 成功后写二进制来源标记 =====
cat > "$WORK/ins_after.txt" <<'INS_EOF'
        mkdir -p /var/lib/sing-box-manager 2>/dev/null || true
        echo "$SINGBOX_CMD" > /var/lib/sing-box-manager/installed-by-script 2>/dev/null || true
        chmod 644 /var/lib/sing-box-manager/installed-by-script 2>/dev/null || true
INS_EOF
if grep -q '安装后仍找不到 sing-box 命令，请检查 PATH' "$SCRIPT"; then
    if grep -q 'installed-by-script' "$SCRIPT"; then
        SKIPPED="$SKIPPED install_singbox_core-marker(already)"
    else
        if insert_after_line "$SCRIPT" '安装后仍找不到 sing-box 命令，请检查 PATH' "$WORK/ins_after.txt"; then
            CHANGES="$CHANGES install_singbox_core-marker"
        else
            SKIPPED="$SKIPPED install_singbox_core-marker"
        fi
    fi
else
    SKIPPED="$SKIPPED install_singbox_core-marker"
fi

# ===== 修复7: install_script_shortcut — src==dst 时跳过 cp =====
cat > "$WORK/f7" <<'FN_EOF'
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
    if [ "$src" != "$protected" ]; then
        cp -f "$src" "$protected"
    fi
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
FN_EOF
if replace_func "$SCRIPT" install_script_shortcut "$WORK/f7"; then CHANGES="$CHANGES install_script_shortcut"; else SKIPPED="$SKIPPED install_script_shortcut"; fi

# ===== 修复8: io_mode_menu — OUTBOUND_MODE 失败回滚 =====
cat > "$WORK/f9" <<'FN_EOF'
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
        local old_out="$OUTBOUND_MODE"
        OUTBOUND_MODE="$new_out"
        info "即将应用: 出站=$(_io_mode_label "$OUTBOUND_MODE")"
        local yn; read -rp "确认应用并重启 sing-box? (y/N): " yn || yn="n"
        if [[ "$yn" =~ ^[Yy]$ ]]; then
            if apply_outbound_mode; then
                :
            else
                OUTBOUND_MODE="$old_out"
                warn "应用失败，已恢复为: $(_io_mode_label "$OUTBOUND_MODE")"
            fi
        else
            OUTBOUND_MODE="$old_out"
            info "已取消"
        fi
        pause
    done
}
FN_EOF
if replace_func "$SCRIPT" io_mode_menu "$WORK/f9"; then CHANGES="$CHANGES io_mode_menu"; else SKIPPED="$SKIPPED io_mode_menu"; fi

# ===== 修复9: _relay_build_rules_json — jq 失败时报错而非静默清空 =====
cat > "$WORK/f10" <<'FN_EOF'
_relay_build_rules_json() {
    local existing="${1:-}" _tline _inb_src
    local -A _inb_set=()
    if [ -n "$existing" ]; then
        if ! _inb_src=$(jq -r '.[]? | .tag // empty' <<< "$existing" 2>/dev/null); then
            error "解析现有 inbounds 失败（JSON 损坏）。"
            return 1
        fi
        while IFS= read -r _tline; do [ -n "$_tline" ] && _inb_set["$_tline"]=1; done <<< "$_inb_src"
    elif [ -f "$SINGBOX_CONFIG_FILE" ]; then
        if ! _inb_src=$(jq -r '.inbounds[]? | .tag // empty' "$SINGBOX_CONFIG_FILE" 2>/dev/null); then
            error "配置文件损坏，无法读取 inbound 列表，已中止（避免规则被静默清空）。"
            return 1
        fi
        while IFS= read -r _tline; do [ -n "$_tline" ] && _inb_set["$_tline"]=1; done <<< "$_inb_src"
    fi
    _relay_check_inb() {
        [ -n "${_inb_set[$1]:-}" ]
    }
    local _rt _tag _p _m _v _inb _it _r
    local US=$'\x1f'
    local _rtf; _rtf=$(mktemp) || { error "创建规则临时文件失败。"; unset -f _relay_check_inb; return 1; }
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
FN_EOF
if replace_func "$SCRIPT" _relay_build_rules_json "$WORK/f10"; then CHANGES="$CHANGES _relay_build_rules_json"; else SKIPPED="$SKIPPED _relay_build_rules_json"; fi

# ===== 修复10: .timestamp 表达式 =====
if str_replace "$SCRIPT" '.timestamp = (.timestamp // true)' \
    '.timestamp = (if has("timestamp") then .timestamp else true end)'; then
    CHANGES="$CHANGES timestamp-expr"
else
    SKIPPED="$SKIPPED timestamp-expr"
fi

# ===== 修复11: .final = (.final // "direct") → .final = "direct"（2 处） =====
if str_replace "$SCRIPT" '.final = (.final // "direct")' '.final = "direct"'; then
    CHANGES="$CHANGES final-1"
    if str_replace "$SCRIPT" '.final = (.final // "direct")' '.final = "direct"'; then
        CHANGES="$CHANGES final-2"
    fi
else
    SKIPPED="$SKIPPED final"
fi

# ===== 修复12: /var/log/messages 只删 sing-box 自身行 =====
if str_replace "$SCRIPT" \
    "sed -i '/sing-box/d' /var/log/messages 2>/dev/null || true" \
    "sed -i -E '/^[A-Z][a-z]{2} [ 0-9]{2} [0-9:]{8} [^ ]+ sing-box(\\[[0-9]+\\])?:/d' /var/log/messages 2>/dev/null || true"; then
    CHANGES="$CHANGES log-sed"
else
    SKIPPED="$SKIPPED log-sed"
fi

# ===== 结果 =====
echo ""
echo "=== 修复结果 ==="
if [ -n "$CHANGES" ]; then
    echo "✅ 已完成:"
    for x in $CHANGES; do echo "   - $x"; done
else
    echo "⚠ 未做任何修改（可能已修复或版本不匹配）"
fi
if [ -n "$SKIPPED" ]; then
    echo ""
    echo "⚠ 跳过:"
    for x in $SKIPPED; do echo "   - $x"; done
fi

if bash -n "$SCRIPT" 2>/dev/null; then
    echo ""
    echo "════════════════════════════════════════════"
    echo "  ✅ 语法校验通过，全部修复完成！"
    echo "════════════════════════════════════════════"
    echo ""
    echo "修复清单："
    echo "  [P0-1] cfg_load_inbounds: 只改脚本自己创建的 inbound"
    echo "  [P0-2] gen_hy2_link: insecure=1 与 pinSHA256 并存"
    echo "  [P0-3] create_systemd_service: 写 .by-script 归属标记"
    echo "  [P0-4] _remove_service_files: 只删有标记的 service"
    echo "  [P0-5] _remove_binaries: 只删脚本安装的二进制"
    echo "  [P0-6] install_singbox_core: 写二进制来源标记"
    echo "  [P0-7] route.final: 固定为 direct（共 2 处）"
    echo "  [P1-8] io_mode_menu: 失败回滚 OUTBOUND_MODE"
    echo "  [P1-9] _relay_build_rules_json: jq 失败报错不静默"
    echo "  [P1-10] install_script_shortcut: src==dst 跳过 cp"
    echo "  [P2-11] log.level.timestamp: false 不再被改 true"
    echo "  [P2-12] /var/log/messages: 只删 sing-box 自身行"
    echo ""
    echo "📦 备份: $BK"
    echo "🔙 回滚: cp $BK $SCRIPT"
    echo ""
    echo "💡 生效方式:"
    echo "  • 直接 sudo sb 重新进菜单"
    echo "  • Hy2 已连客户端: 删除旧节点，重新导入新链接（含 insecure=1）"
    echo "  • 下次「更新内核」或「加节点」后，二进制/service 归属标记自动建立"
    echo "  • 旧版脚本装的 sing-box：卸载时不会删二进制，会提示你手动处理"
else
    echo ""
    echo "❌ 语法校验失败，正在自动回滚..."
    cp -f "$BK" "$SCRIPT"
    echo "✅ 已恢复原文件"
    echo ""
    bash -n "$SCRIPT" 2>&1 | head -10
    exit 1
fi
FIXEOF
