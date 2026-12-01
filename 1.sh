bash << 'ALL_FIX_EOF'
set -e
SCRIPT_PATH="/root/install.sh"
[ -f "$SCRIPT_PATH" ] || { echo "[ERROR] 脚本不存在"; exit 1; }
cp -a "$SCRIPT_PATH" "${SCRIPT_PATH}.bak.allfix.$(date +%s)"
echo "[INFO] 已备份"

python3 << 'PY_EOF'
import sys
path = "/root/install.sh"
with open(path, "r", encoding="utf-8") as f:
    content = f.read()

n = 0

def rep(old, new, tag, count=1):
    global content, n
    if old not in content:
        print(f"[SKIP] {tag}（未找到，可能已改）")
        return
    content = content.replace(old, new, count)
    n += count
    print(f"[OK] {tag}")

# ===== 2. ensure_sb_shortcut SC2081 + grep -oP =====
rep(
'''    if [ "$script_path" == "/dev/fd/"* ] || [ "$script_path" == "-" ] || [ ! -f "$script_path" ]; then
        return 0
    fi

    # sb 已存在且指向当前脚本 → 无需更新
    if [ -x "$sb_path" ]; then
        local sb_target=""
        sb_target=$(grep -oP 'exec\\s+(sudo\\s+)?bash\\s+\\K\\S+' "$sb_path" 2>/dev/null | head -1) || sb_target=""
        if [ "$sb_target" == "$script_path" ]; then
            return 0
        fi
    fi''',
'''    if [[ "$script_path" == "/dev/fd/"* || "$script_path" == "-" || ! -f "$script_path" ]]; then
        return 0
    fi

    # sb 已存在且指向当前脚本 → 无需更新
    if [ -x "$sb_path" ]; then
        local sb_target=""
        # 用 sed 替代 grep -oP，兼容 busybox grep
        sb_target=$(sed -n 's/^exec[[:space:]]\\+\\(sudo[[:space:]]\\+\\)\\?bash[[:space:]]\\+//p' "$sb_path" 2>/dev/null | head -1 | sed 's/[[:space:]].*$//')
        if [ "$sb_target" == "$script_path" ]; then
            return 0
        fi
    fi''',
'#2 ensure_sb_shortcut SC2081 + grep -oP')

# ===== 3. delete_node jq 失败处理 =====
rep(
'''        jq --arg ht "hy2-in-${del_port}" --arg vt "vless-in-${del_port}" --arg vtt "vless-tls-in-${del_port}" --arg st "socks-in-${del_port}" --arg at "anytls-in-${del_port}" \\
           '.inbounds |= map(select(.tag != $ht and .tag != $vt and .tag != $vtt and .tag != $st and .tag != $at))' \\
           "$SINGBOX_CONFIG_FILE" > "$SINGBOX_CONFIG_FILE.tmp" \\
           && mv "$SINGBOX_CONFIG_FILE.tmp" "$SINGBOX_CONFIG_FILE"
        chmod 600 "$SINGBOX_CONFIG_FILE"''',
'''        if ! jq --arg ht "hy2-in-${del_port}" --arg vt "vless-in-${del_port}" --arg vtt "vless-tls-in-${del_port}" --arg st "socks-in-${del_port}" --arg at "anytls-in-${del_port}" \\
           '.inbounds |= map(select(.tag != $ht and .tag != $vt and .tag != $vtt and .tag != $st and .tag != $at))' \\
           "$SINGBOX_CONFIG_FILE" > "$SINGBOX_CONFIG_FILE.tmp" 2>/dev/null; then
            rm -f "$SINGBOX_CONFIG_FILE.tmp" 2>/dev/null || true
            error "从 config.json 移除节点失败，配置未被修改"
            return 1
        fi
        mv -f "$SINGBOX_CONFIG_FILE.tmp" "$SINGBOX_CONFIG_FILE"
        chmod 600 "$SINGBOX_CONFIG_FILE"''',
'#3 delete_node jq 失败处理')

# ===== 4. node_info_menu 选项 4 序号→端口映射 =====
rep(
'''                else
                    echo ""
                    local _i=1 _p
                    for _p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
                        echo "  [$_i] 端口 $_p"
                        _i=$((_i+1))
                    done
                    local _sel
                    read -rp "选择要导出的端口: " _sel
                    if [[ "$_sel" =~ ^[0-9]+$ ]] && [ -n "${NODE_ANYTLS_PASSWORD[$_sel]:-}" ]; then
                        export_anytls_client_config "$_sel"
                    else
                        error "无效端口"
                    fi
                    read -n 1 -s -r -p "按任意键继续..."
                fi''',
'''                else
                    echo ""
                    local -a _ports=()
                    local _i=1 _p
                    for _p in "${!NODE_ANYTLS_PASSWORD[@]}"; do
                        _ports+=("$_p")
                        echo "  [$_i] 端口 $_p"
                        _i=$((_i+1))
                    done
                    local _sel
                    read -rp "选择要导出的序号: " _sel
                    if [[ "$_sel" =~ ^[0-9]+$ ]] && (( _sel >= 1 && _sel <= ${#_ports[@]} )); then
                        export_anytls_client_config "${_ports[$((_sel-1))]}"
                    else
                        error "无效序号"
                    fi
                    read -n 1 -s -r -p "按任意键继续..."
                fi''',
'#4 node_info_menu 选项 4 序号映射')

# ===== 5a. uninstall_singbox 加 OpenRC 删除 =====
rep(
'''    if [ -f "$SINGBOX_SERVICE_FILE" ]; then
        info "正在删除 systemd 服务文件: ${SINGBOX_SERVICE_FILE}"
        rm -f "$SINGBOX_SERVICE_FILE"
        svc_daemon_reload
    fi

    local singbox_exe_to_remove=""''',
'''    if [ -f "$SINGBOX_SERVICE_FILE" ]; then
        info "正在删除 systemd 服务文件: ${SINGBOX_SERVICE_FILE}"
        rm -f "$SINGBOX_SERVICE_FILE"
        svc_daemon_reload
    fi
    # OpenRC 服务文件（Alpine）：先取消注册，再删文件，避免 runlevel 软链残留
    if [ -f /etc/init.d/sing-box ]; then
        info "正在删除 OpenRC 服务文件: /etc/init.d/sing-box"
        rc-update del sing-box default 2>/dev/null || true
        rm -f /etc/init.d/sing-box 2>/dev/null || true
    fi

    local singbox_exe_to_remove=""''',
'#5a uninstall_singbox OpenRC 清理')

# ===== 5b. uninstall_all 加 OpenRC 删除 =====
rep(
'''    if [ -f "$SINGBOX_SERVICE_FILE" ]; then
        rm -f "$SINGBOX_SERVICE_FILE"
    fi
    # 同时删除官方 install.sh 留下的 drop-in，避免下次装时 203/EXEC''',
'''    if [ -f "$SINGBOX_SERVICE_FILE" ]; then
        rm -f "$SINGBOX_SERVICE_FILE"
    fi
    # OpenRC 服务文件（Alpine）
    if [ -f /etc/init.d/sing-box ]; then
        rc-update del sing-box default 2>/dev/null || true
        rm -f /etc/init.d/sing-box 2>/dev/null || true
    fi
    # 同时删除官方 install.sh 留下的 drop-in，避免下次装时 203/EXEC''',
'#5b uninstall_all OpenRC 清理')

# ===== 6. 所有 `|| true` 调用点统一改为明确成功/失败 =====
old_block = '''    save_relays_to_file
    rebuild_route_and_outbounds || true
    read -n 1 -s -r -p "按任意键继续..."'''
new_block = '''    if save_relays_to_file; then
        if rebuild_route_and_outbounds; then
            success "配置已同步"
        else
            error "配置已保存但重建路由失败，请用菜单 8 排查或菜单 11→6 重置"
        fi
    else
        error "保存 relays.conf 失败，请检查磁盘空间和权限"
    fi
    read -n 1 -s -r -p "按任意键继续..."'''
cnt = content.count(old_block)
if cnt > 0:
    content = content.replace(old_block, new_block)
    n += cnt
    print(f"[OK] #6 {cnt} 处 || true 调用点已修")
else:
    print("[SKIP] #6 未找到 || true 调用点")

# _relay_add_ui 里 warn → error 统一（已有正确逻辑，仅改严重级别）
rep(
'''        if rebuild_route_and_outbounds; then
            success "路由已重建（outbounds 已包含新中转）"
        else
            warn "路由重建失败，请用菜单 8 查看实时日志排查"
        fi''',
'''        if rebuild_route_and_outbounds; then
            success "路由已重建（outbounds 已包含新中转）"
        else
            error "路由重建失败，请用菜单 8 查看实时日志排查"
        fi''',
'#6 _relay_add_ui warn→error')

# ===== 7. show_all_node_links 空节点判断 5 类 =====
rep(
'''    if [ ${#NODE_HY2_PASSWORD[@]} -eq 0 ] && [ ${#NODE_REALITY_UUID[@]} -eq 0 ]; then
        warn "当前没有任何节点信息。请先安装节点。"
        return
    fi''',
'''    if [ ${#NODE_HY2_PASSWORD[@]} -eq 0 ] && [ ${#NODE_REALITY_UUID[@]} -eq 0 ] \\
       && [ ${#NODE_VLESS_TLS_UUID[@]} -eq 0 ] && [ ${#NODE_SOCKS5_USER[@]} -eq 0 ] \\
       && [ ${#NODE_ANYTLS_PASSWORD[@]} -eq 0 ]; then
        warn "当前没有任何节点信息。请先安装节点。"
        return
    fi''',
'#7 show_all_node_links 空判断覆盖 5 类')

# ===== 8. install_node_menu 提示 [0-4] → [0-5] =====
rep(
'''        echo "  5. AnyTLS（TLS 伪装，补充协议）"
        echo "  0. 返回"
        echo "================================================"
        local c
        read -rp "请选择 [0-4]: " c''',
'''        echo "  5. AnyTLS（TLS 伪装，补充协议）"
        echo "  0. 返回"
        echo "================================================"
        local c
        read -rp "请选择 [0-5]: " c''',
'#8 install_node_menu 提示 [0-5]')

# ===== 9. SAN 检查 grep -q → $() =====
rep(
'''            if openssl x509 -in "$HYSTERIA_CERT_PEM" -noout -text 2>/dev/null | grep -q "Subject Alternative Name"; then
                info "证书 CN ($existing_cn) 与目标 ($domain_cn) 匹配，跳过重新生成。"
                return 0
            fi''',
'''            local _cert_text
            _cert_text=$(openssl x509 -in "$HYSTERIA_CERT_PEM" -noout -text 2>/dev/null || true)
            if [[ "$_cert_text" == *"Subject Alternative Name"* ]]; then
                info "证书 CN ($existing_cn) 与目标 ($domain_cn) 匹配，跳过重新生成。"
                return 0
            fi''',
'#9 SAN 检查 SIGPIPE')

# ===== 11. install_singbox_core EXIT trap =====
rep(
'''    # 函数返回或脚本退出（含 Ctrl+C）时清理临时文件
    trap 'rm -f "$tmp_script"; trap - RETURN' RETURN''',
'''    # RETURN 覆盖函数正常返回；EXIT 覆盖 Ctrl+C 中断，避免 /tmp 残留
    trap 'rm -f "$tmp_script"' EXIT
    trap 'rm -f "$tmp_script"; trap - RETURN EXIT' RETURN''',
'#11 install_singbox_core EXIT trap')

# ===== 12. 删重复 LAST_HY2_OBFS_PASSWORD =====
# 第 2 次出现的（declare 块之后那个）
old_dup = '''declare -A NODE_REALITY_FP=()
LAST_HY2_OBFS_PASSWORD=""

# 入站/出站 IP 模式'''
new_dup = '''declare -A NODE_REALITY_FP=()

# 入站/出站 IP 模式'''
if old_dup in content:
    content = content.replace(old_dup, new_dup, 1)
    n += 1
    print("[OK] #12 删除重复 LAST_HY2_OBFS_PASSWORD 声明")
else:
    print("[SKIP] #12 未找到重复声明")

with open(path, "w", encoding="utf-8") as f:
    f.write(content)
print(f"\n[DONE] 共 {n} 处修改")
PY_EOF

bash -n "$SCRIPT_PATH" || { echo "[ERROR] 语法检查失败"; exit 1; }
echo "[SUCCESS] 语法检查通过"

if command -v shellcheck &>/dev/null; then
    echo ""
    echo "=== shellcheck error 级 ==="
    shellcheck -S error "$SCRIPT_PATH" || true
fi

echo ""
echo "=== 关键点复查 ==="
echo -n "残留 '|| true' 调用: "; grep -c 'rebuild_route_and_outbounds || true' "$SCRIPT_PATH" || true
echo -n "残留 'grep -oP':    "; grep -c 'grep -oP' "$SCRIPT_PATH" || true
echo -n "残留 POSIX 管道检测: "; grep -c '\[ "$script_path" == "/dev/fd/"\* \]' "$SCRIPT_PATH" || true
echo -n "OpenRC 清理 (应≥2): "; grep -c 'rc-update del sing-box default' "$SCRIPT_PATH" || true
echo -n "EXIT trap (应≥1):   "; grep -c "trap 'rm -f \"\\$tmp_script\"' EXIT" "$SCRIPT_PATH" || true
echo -n "重复 LAST_HY2_OBFS: "; grep -c '^LAST_HY2_OBFS_PASSWORD=""' "$SCRIPT_PATH" || true
echo -n "菜单 [0-4] 提示:    "; grep -c 'read -rp "请选择 \[0-4\]: " c' "$SCRIPT_PATH" || true

if [ -f /usr/local/bin/install.sh ]; then
    cp -f "$SCRIPT_PATH" /usr/local/bin/install.sh
    chmod 755 /usr/local/bin/install.sh
    echo "[INFO] 已同步到 /usr/local/bin/install.sh"
fi
ALL_FIX_EOF
