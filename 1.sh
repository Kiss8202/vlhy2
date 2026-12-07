sudo bash <<'FIXEOF'
#!/bin/bash
set -u

# ============================================================
# Sing-box 管理脚本 一键修复补丁
# 修复: 菜单2退出 / 菜单7退出 / Hy2 不通 / 日志崩溃 / 删中转崩溃
#       / VMess URL-safe base64 / 菜单兜底
# ============================================================

if [ "$(id -u)" -ne 0 ]; then echo "❌ 请用 root 运行"; exit 1; fi
if ! command -v python3 &>/dev/null; then echo "❌ 需要 python3"; exit 1; fi

SCRIPT="${1:-}"
if [ -z "$SCRIPT" ] && [ -x /usr/local/bin/sb ]; then
    SCRIPT=$(sed -n "s/.*bash '\(.*\)'.*/\1/p" /usr/local/bin/sb 2>/dev/null | head -1)
fi
if [ -z "$SCRIPT" ] || [ ! -f "$SCRIPT" ]; then
    for p in /usr/local/bin/install.sh /root/install.sh /usr/local/bin/sing-box.sh; do
        [ -f "$p" ] && SCRIPT="$p" && break
    done
fi
if [ -z "$SCRIPT" ] || [ ! -f "$SCRIPT" ]; then
    echo "❌ 未找到主脚本。请指定路径：sudo bash $0 /path/to/script.sh"; exit 1
fi
echo "✅ 主脚本: $SCRIPT"

BK="${SCRIPT}.fixbak.$(date +%Y%m%d-%H%M%S)"
cp -p "$SCRIPT" "$BK"
echo "📦 备份: $BK"

python3 - "$SCRIPT" <<'PYEOF'
import sys, re, os
path = sys.argv[1]
src = open(path, 'r', encoding='utf-8').read()
changes, skipped = [], []

def replace_func(src, name, new_body):
    pat = re.compile(r'^' + re.escape(name) + r'\(\)\s*\{', re.MULTILINE)
    m = pat.search(src)
    if not m:
        skipped.append(name + ' (not found)'); return src, False
    start = m.start(); i = m.end()
    while True:
        j = src.find('\n}', i)
        if j == -1:
            skipped.append(name + ' (no end)'); return src, False
        k = j + 2
        if k >= len(src) or src[k] == '\n':
            end = k if k >= len(src) else k + 1
            return src[:start] + new_body.rstrip('\n') + '\n' + src[end:], True
        i = j + 1

def replace_text(src, old, new, label):
    if old not in src:
        skipped.append(label + ' (not found)'); return src, False
    return src.replace(old, new, 1), True

# 1) svc_log_tail —— systemd 无日志不再崩
src, ok = replace_func(src, 'svc_log_tail', r'''svc_log_tail() {
    local n="${1:-20}"
    if [ "$INIT_SYSTEM" == "openrc" ]; then
        logread 2>/dev/null | grep -i sing-box | tail -n "$n" || tail -n "$n" /var/log/messages 2>/dev/null || true
    else
        $SVC_JOURNALCTL -u sing-box -n "$n" --no-pager 2>/dev/null || true
    fi
    return 0
}''')
if ok: changes.append('svc_log_tail')

# 2) check_singbox_version —— version 命令失败兜底
src, ok = replace_func(src, 'check_singbox_version', r'''check_singbox_version() {
    [ -n "$SINGBOX_CMD" ] || return 0
    local v major minor
    v=$($SINGBOX_CMD version 2>/dev/null | awk '{print $3}' | head -1) || v=""
    [ -n "$v" ] || return 0
    major="${v%%.*}"; minor="${v#*.}"; minor="${minor%%.*}"
    if [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]]; then
        if (( major < 1 || (major == 1 && minor < 12) )); then
            warn "检测到 sing-box $v，低于 1.12。AnyTLS 与新版 DNS 格式需要 >= 1.12，建议用「更新内核」升级。"
        fi
    fi
    return 0
}''')
if ok: changes.append('check_singbox_version')

# 3) gen_hy2_link —— 加 insecure=1（Hy2 兼容 NekoBox 等 sing-box 客户端）
src, ok = replace_func(src, 'gen_hy2_link', r'''gen_hy2_link() {
    local port="$1" ip="$2" h pass obfs sni fp link
    h=$(format_host_for_uri "$ip")
    pass="${NODE_HY2_PASSWORD[$port]}"; obfs="${NODE_HY2_OBFS[$port]:-}"; sni="${NODE_HY2_SNI[$port]:-}"
    fp=$(node_cert_fp_hex "hy2-in-${port}") || fp=""
    link="hy2://$(url_encode "$pass")@${h}:${port}?sni=${sni}&alpn=h3&insecure=1"
    [ -n "$fp" ] && link="${link}&pinSHA256=${fp}"
    [ -n "$obfs" ] && link="${link}&obfs=salamander&obfs-password=$(url_encode "$obfs")"
    echo "${link}#Hy2-${port}-${ip}"
}''')
if ok: changes.append('gen_hy2_link (加 insecure=1)')

# 4) display_and_store_config_info —— _show_qr 修（菜单2 退出）+ spki 赋值兜底
src, ok = replace_func(src, 'display_and_store_config_info', r'''display_and_store_config_info() {
    local mode="${1:-all}" qr_ready=false want_qr="n"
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
            echo -e "----------------------------------------------------"
            echo -e "${GREEN}${BOLD} Hysteria2 (端口 ${p})${NC}"
            echo -e "SNI: ${GREEN}${NODE_HY2_SNI[$p]:-}${NC}  端口: ${GREEN}${p}${NC}"
            echo -e "密码: ${GREEN}${NODE_HY2_PASSWORD[$p]}${NC}"
            echo -e "混淆密码: ${GREEN}${NODE_HY2_OBFS[$p]:-未启用}${NC}"
            while IFS= read -r ip; do
                [ -n "$ip" ] || continue
                link=$(gen_hy2_link "$p" "$ip") || continue
                echo -e "${CYAN}导入链接:${NC} ${GREEN}${link}${NC}"; _show_qr "$link"
            done < <(link_ip_list)
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "reality" ]]; then
        for p in "${!NODE_REALITY_UUID[@]}"; do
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
                    echo -e "${YELLOW}安全增强(可选): sing-box 客户端在出站 tls 里设 certificate_public_key_sha256=["${spki}"] 并去掉 insecure，即可固定证书公钥${NC}"
                fi
            fi
        done
    fi
    if [[ "$mode" == "all" || "$mode" == "anytls" ]]; then
        for p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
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
    save_persistent_info || true
}''')
if ok: changes.append('display_and_store_config_info (_show_qr 修复)')

# 5) manage_singbox —— 内部 return 1 → 0
src, ok = replace_func(src, 'manage_singbox', r'''manage_singbox() {
    local action="$1"
    if [ -z "$SINGBOX_CMD" ]; then
        find_and_set_singbox_cmd
        if [ -z "$SINGBOX_CMD" ]; then
            error "无法找到 Sing-box 命令，操作中止。"
            return 0
        fi
    fi
    case "$action" in
        start)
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
                if ! $SINGBOX_CMD check -c "$SINGBOX_CONFIG_FILE"; then
                    error "配置检查失败，无法重启，请先修复。"; return 0
                fi
            fi
            svc_restart || true; sleep 1
            if svc_is_active; then success "Sing-box 服务已重启。"
            else error "重启失败。"; svc_log_tail 20 || true; fi ;;
        status) svc_status || true ;;
        log) svc_log_follow 50 || true ;;
        view_config)
            if [ -f "$SINGBOX_CONFIG_FILE" ]; then info "当前配置文件:"; cat "$SINGBOX_CONFIG_FILE"
            else error "配置文件不存在: $SINGBOX_CONFIG_FILE"; fi ;;
        edit_config)
            if [ ! -f "$SINGBOX_CONFIG_FILE" ]; then error "配置文件不存在"; return 0; fi
            local bak="${SINGBOX_CONFIG_FILE}.edit.bak.$(date +%s)"
            cp -f "$SINGBOX_CONFIG_FILE" "$bak"
            if command -v nano &>/dev/null; then nano "$SINGBOX_CONFIG_FILE"
            elif command -v vim &>/dev/null; then vim "$SINGBOX_CONFIG_FILE"
            else error "nano/vim 未安装，请手动编辑: $SINGBOX_CONFIG_FILE"; rm -f "$bak"; return 0; fi
            if cmp -s "$SINGBOX_CONFIG_FILE" "$bak"; then info "配置未修改。"; rm -f "$bak"; return 0; fi
            info "校验修改..."
            if ! $SINGBOX_CMD check -c "$SINGBOX_CONFIG_FILE"; then
                error "配置语法错误，修改已保留。回滚命令: cp ${bak} ${SINGBOX_CONFIG_FILE}"; return 0
            fi
            success "配置语法正确。"
            local rc; read -rp "是否立即重启并重载节点信息? (y/N): " rc || rc="n"
            if [[ ! "$rc" =~ ^[Yy]$ ]]; then info "已保留修改，未重启。备份: ${bak}"; return 0; fi
            svc_restart || true; sleep 2
            if svc_is_active; then
                success "已重启，新配置生效。"; reload_nodes_from_config || true; rm -f "$bak"
            else
                error "启动失败！新配置可能有语义错误。"; svc_log_tail 20 || true
                local rb; read -rp "是否回滚到修改前配置? (Y/n): " rb || rb="y"
                if [[ ! "$rb" =~ ^[Nn]$ ]]; then
                    cp -f "$bak" "$SINGBOX_CONFIG_FILE"; svc_restart || true; sleep 1
                    if svc_is_active; then success "已回滚并恢复。"; rm -f "$bak"
                    else error "回滚后仍失败，请查看实时日志。"; fi
                fi
            fi ;;
        *) error "无效的管理操作: $action" ;;
    esac
    return 0
}''')
if ok: changes.append('manage_singbox (return 1 → 0)')

# 6) _relay_delete_ui —— for 循环体改 if（避免删中转崩溃）
src, ok = replace_func(src, '_relay_delete_ui', r'''_relay_delete_ui() {
    if [ ${#RELAY_JSON[@]} -eq 0 ]; then warn "没有中转"; pause; return; fi
    local -a tags=(); local j=1 t
    echo ""
    for t in "${!RELAY_JSON[@]}"; do echo " [$j] ${RELAY_DESC[$t]} (tag: $t)"; tags+=("$t"); j=$((j+1)); done
    local di; read -rp "要删除的中转序号: " di || return
    if ! [[ "$di" =~ ^[0-9]+$ ]] || (( di < 1 || di > ${#tags[@]} )); then error "无效序号"; pause; return; fi
    local dt="${tags[$((di-1))]}" yn
    read -rp "确认删除 ${RELAY_DESC[$dt]}? (y/N): " yn || return
    [[ "$yn" =~ ^[Yy]$ ]] || { info "已取消"; return; }
    unset "RELAY_JSON[$dt]" "RELAY_DESC[$dt]"
    local p
    for p in "${!NODE_HY2_RELAY[@]}";       do if [ "${NODE_HY2_RELAY[$p]}" == "$dt" ]; then unset "NODE_HY2_RELAY[$p]"; fi; done
    for p in "${!NODE_REALITY_RELAY[@]}";   do if [ "${NODE_REALITY_RELAY[$p]}" == "$dt" ]; then unset "NODE_REALITY_RELAY[$p]"; fi; done
    for p in "${!NODE_VLESS_TLS_RELAY[@]}"; do if [ "${NODE_VLESS_TLS_RELAY[$p]}" == "$dt" ]; then unset "NODE_VLESS_TLS_RELAY[$p]"; fi; done
    for p in "${!NODE_SOCKS5_RELAY[@]}";    do if [ "${NODE_SOCKS5_RELAY[$p]}" == "$dt" ]; then unset "NODE_SOCKS5_RELAY[$p]"; fi; done
    for p in "${!NODE_ANYTLS_RELAY[@]}";    do if [ "${NODE_ANYTLS_RELAY[$p]}" == "$dt" ]; then unset "NODE_ANYTLS_RELAY[$p]"; fi; done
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
}''')
if ok: changes.append('_relay_delete_ui')

# 7) parse_relay_vmess —— URL-safe base64 + return 1 → 0
src, ok = replace_func(src, 'parse_relay_vmess', r'''parse_relay_vmess() {
    local link="$1" desc="$2" b64 json_in
    b64="${link#vmess://}"
    b64="${b64//-/+}"; b64="${b64//_//}"
    local pad=$(( (4 - ${#b64} % 4) % 4 ))
    (( pad > 0 )) && b64="$b64$(printf '%*s' "$pad" '' | tr ' ' '=')"
    if ! json_in=$(printf '%s' "$b64" | base64 -d 2>/dev/null); then
        json_in=$(printf '%s' "$b64" | openssl base64 -d -A 2>/dev/null) || json_in=""
    fi
    if [ -z "$json_in" ]; then error "VMess 解码失败"; return 0; fi
    command -v jq &>/dev/null || { error "需要 jq"; return 0; }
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
    [ -z "$server" ] && { error "VMess 缺少 server"; return 0; }
    [[ "$port" =~ ^[0-9]+$ ]] || { error "VMess 端口无效: $port"; return 0; }
    [[ "$aid" =~ ^[0-9]+$ ]] || aid=0
    local tag; tag=$(relay_gen_tag "vmess")
    local transport=""
    if [[ "$net" == "ws" ]]; then
        local hdr=""; [ -n "$host" ] && hdr=",\"headers\":{\"Host\":\"$(relay_json_escape "$host")\"}"
        transport=",\"transport\":{\"type\":\"ws\",\"path\":\"$(relay_json_escape "${path:-/}")\"$hdr}"
    elif [[ "$net" == "grpc" ]]; then
        transport=",\"transport\":{\"type\":\"grpc\",\"service_name\":\"$(relay_json_escape "${path:-grpc}")\"}"
    fi
    local tls_c=""
    if [[ "$tls_mode" == "tls" ]]; then
        local sn="$sni"; [ -z "$sn" ] && [ -n "$host" ] && sn="$host"
        tls_c=",\"tls\":{\"enabled\":true,\"server_name\":\"$(relay_json_escape "$sn")\"}"
    fi
    local json="{\"type\":\"vmess\",\"tag\":\"$tag\",\"server\":\"$(relay_json_escape "$server")\",\"server_port\":$port,\"uuid\":\"$(relay_json_escape "$uuid")\",\"alter_id\":$aid,\"security\":\"$(relay_json_escape "$security")\"$transport$tls_c}"
    RELAY_JSON["$tag"]="$json"; RELAY_DESC["$tag"]="${desc:-VMess ${server}:${port}}"
    success "已添加 VMess: ${RELAY_DESC[$tag]}"
}''')
if ok: changes.append('parse_relay_vmess')

# 8) _relay_build_rules_json —— 条件判断更清晰（原逻辑等价，纯可读性）
src, ok = replace_text(src,
    '[ -z "$_inb" ] || [ -z "$_m" ] || [ -z "$_v" ] || [ -z "$_rt" ] && continue',
    'if [ -z "$_inb" ] || [ -z "$_m" ] || [ -z "$_v" ] || [ -z "$_rt" ]; then continue; fi',
    '_relay_build_rules_json cond1')
if ok: changes.append('_relay_build_rules_json-1')

src, ok = replace_text(src,
    '[ -z "$_rt" ] || [ "$_rt" == "direct" ] && continue',
    'if [ -z "$_rt" ] || [ "$_rt" == "direct" ]; then continue; fi',
    '_relay_build_rules_json cond2')
if ok: changes.append('_relay_build_rules_json-2')

# 9) 菜单调用兜底
menu_fixes = [
    ('2) node_info_menu ;;', '2) node_info_menu || true ;;', 'show_menu 2)'),
    ('7) manage_singbox "edit_config"; echo ""; pause ;;',
     '7) manage_singbox "edit_config" || true; echo ""; pause ;;', 'show_menu 7)'),
    ('3) manage_singbox "view_config"; pause ;;',
     '3) manage_singbox "view_config" || true; pause ;;', 'node_info_menu 3)'),
    ('1) manage_singbox start; pause ;;', '1) manage_singbox start || true; pause ;;', 'service_menu 1)'),
    ('2) manage_singbox stop; pause ;;', '2) manage_singbox stop || true; pause ;;', 'service_menu 2)'),
    ('3) manage_singbox restart; pause ;;', '3) manage_singbox restart || true; pause ;;', 'service_menu 3)'),
    ('4) manage_singbox status; pause ;;', '4) manage_singbox status || true; pause ;;', 'service_menu 4)'),
    ('5) manage_singbox log ;;', '5) manage_singbox log || true ;;', 'service_menu 5)'),
    ('1) if install_singbox_core "force"; then manage_singbox restart; fi; pause ;;',
     '1) if install_singbox_core "force"; then manage_singbox restart || true; fi; pause ;;', 'maintenance_menu 1)'),
    ('export_anytls_client_config "${ports[$((sel-1))]}"',
     'export_anytls_client_config "${ports[$((sel-1))]}" || true', '_export_anytls_menu 调用'),
]
for old, new, label in menu_fixes:
    src, ok = replace_text(src, old, new, label)
    if ok: changes.append(label)

# 写回（原子写）
tmp = path + '.tmp.fix'
with open(tmp, 'w', encoding='utf-8') as f:
    f.write(src)
os.replace(tmp, path)

print("\n=== 修复结果 ===")
if changes:
    print(f"✅ 已完成 {len(changes)} 项修复：")
    for c in changes: print("   - " + c)
else:
    print("⚠ 未做任何修改（可能已修复过）")
if skipped:
    print(f"\n⚠ 跳过 {len(skipped)} 项（未找到匹配）：")
    for s in skipped: print("   - " + s)
PYEOF

if bash -n "$SCRIPT" 2>/dev/null; then
    echo ""
    echo "════════════════════════════════════════════"
    echo "  ✅ 语法校验通过，全部修复完成！"
    echo "════════════════════════════════════════════"
    echo ""
    echo "修复后行为："
    echo "  1. 菜单2→2 看完节点回车 → 回到菜单，不再退出"
    echo "  2. 菜单7/6 无 sing-box → 报错后回到菜单，不再退出"
    echo "  3. Hy2 链接自动带 insecure=1 → NekoBox/sing-box 客户端可连"
    echo "  4. 服务无日志 / 删中转 / 调菜单不再偶发退出"
    echo ""
    echo "📦 备份: $BK"
    echo "🔙 如需回滚: cp $BK $SCRIPT"
    echo ""
    echo "💡 生效方式：直接 sudo sb 重新进菜单即可，无需重启服务"
    echo "💡 Hy2 已在用的客户端：删除旧节点，重新导入新链接（已含 insecure=1）"
else
    echo ""
    echo "❌ 语法校验失败，正在自动回滚..."
    cp -f "$BK" "$SCRIPT"
    echo "✅ 已恢复原文件 $SCRIPT"
    echo ""
    echo "请把以下错误信息反馈给作者："
    bash -n "$SCRIPT" 2>&1 | head -10
    exit 1
fi
FIXEOF
