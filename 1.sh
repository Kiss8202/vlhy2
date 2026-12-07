sudo bash <<'CERTMENUFIX'
#!/bin/bash
set -u
[ "$(id -u)" -eq 0 ] || { echo "❌ 需要 root"; exit 1; }

# ---------- 定位主脚本 ----------
SCRIPT=""
if [ -x /usr/local/bin/sb ]; then
    SCRIPT=$(sed -n "s/.*bash '\(.*\)'.*/\1/p" /usr/local/bin/sb 2>/dev/null | head -1)
    [ -f "$SCRIPT" ] || SCRIPT=""
fi
[ -z "$SCRIPT" ] && for p in /usr/local/bin/install.sh /root/install.sh; do
    [ -f "$p" ] && SCRIPT="$p" && break
done
if [ -z "$SCRIPT" ] || [ ! -f "$SCRIPT" ]; then
    read -rp "主脚本绝对路径: " SCRIPT || exit 1
fi
[ -f "$SCRIPT" ] || { echo "❌ 文件不存在"; exit 1; }

BK="${SCRIPT}.certmenu.$(date +%Y%m%d-%H%M%S)"
cp -p "$SCRIPT" "$BK"
echo "✅ 主脚本: $SCRIPT"
echo "📦 备份:   $BK"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# ---------- 要插入的函数块 ----------
cat > "$WORK/cert_funcs.sh" <<'FUNC_EOF'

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
    local p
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
    success "已导出 ${n} 个证书到 ${outdir}"
    echo ""
    echo "本地拉取命令（在你本机执行）："
    echo "  scp -r root@<VPS_IP>:${outdir} ./certs-export/"
    return 0
}

cert_info_menu() {
    while true; do
        clear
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
FUNC_EOF

# ---------- 1) 插入函数（在 node_info_menu 之前）----------
if grep -q '^cert_info_menu()' "$SCRIPT"; then
    echo "⚠ 已存在 cert_info_menu()，跳过函数插入"
else
    TMP="${SCRIPT}.in.$$"
    : > "$TMP"
    inserted=0
    while IFS= read -r line || [ -n "$line" ]; do
        if [ $inserted -eq 0 ] && [[ "$line" =~ ^node_info_menu\(\)[[:space:]]*\{ ]]; then
            cat "$WORK/cert_funcs.sh" >> "$TMP"
            inserted=1
        fi
        printf '%s\n' "$line" >> "$TMP"
    done < "$SCRIPT"
    if [ $inserted -eq 1 ]; then
        mv "$TMP" "$SCRIPT"
        echo "✅ 已插入 cert_info_menu 及子函数"
    else
        rm -f "$TMP"
        echo "❌ 未找到 node_info_menu()，无法定位插入点"
        cp -f "$BK" "$SCRIPT"
        exit 1
    fi
fi

# ---------- 2) 更新 node_info_menu 菜单项 ----------
TMP="${SCRIPT}.mi.$$"
: > "$TMP"
updated_menu=0
updated_case=0
updated_prompt=0
while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == *'echo " 4. 导出 AnyTLS 客户端 Pinning 配置"'* ]]; then
        printf '%s\n' "$line" >> "$TMP"
        if ! grep -q '证书详情与复制（全部协议）' "$SCRIPT"; then
            printf '            echo " 5. 证书详情与复制（全部协议）"\n' >> "$TMP"
            updated_menu=1
        fi
        continue
    fi
    if [[ "$line" == *'4) _export_anytls_menu; pause ;;'* ]]; then
        printf '            4) _export_anytls_menu || true; pause ;;\n' >> "$TMP"
        if ! grep -q '5) cert_info_menu ;;' "$SCRIPT"; then
            printf '            5) cert_info_menu ;;\n' >> "$TMP"
            updated_case=1
        fi
        continue
    fi
    if [[ "$line" == *'4) _export_anytls_menu || true; pause ;;'* ]] && ! grep -q '5) cert_info_menu ;;' "$SCRIPT"; then
        printf '%s\n' "$line" >> "$TMP"
        printf '            5) cert_info_menu ;;\n' >> "$TMP"
        updated_case=1
        continue
    fi
    if [[ "$line" == *'read -rp "请选择 [0-4]: " c || return'* ]]; then
        printf '%s\n' "${line//\[0-4\]/[0-5]}" >> "$TMP"
        updated_prompt=1
        continue
    fi
    printf '%s\n' "$line" >> "$TMP"
done < "$SCRIPT"
mv "$TMP" "$SCRIPT"
[ $updated_menu -eq 1 ] && echo "✅ 已添加菜单项 5. 证书详情与复制"
[ $updated_case -eq 1 ] && echo "✅ 已添加 case 分支 5) cert_info_menu"
[ $updated_prompt -eq 1 ] && echo "✅ 已更新提示 [0-4] → [0-5]"

# ---------- 3) 语法校验 ----------
if bash -n "$SCRIPT" 2>/dev/null; then
    echo ""
    echo "════════════════════════════════════════════"
    echo "  ✅ 完成"
    echo "════════════════════════════════════════════"
    echo ""
    echo "生效方式：sudo sb → 2. 节点信息与导入链接 → 5. 证书详情与复制"
    echo ""
    echo "可查看内容："
    echo "  • Hysteria2：pinSHA256(hex) + SPKI(base64) + PEM 全文"
    echo "  • VLESS+TLS：同上"
    echo "  • AnyTLS ：根 CA + 每端口服务器证书"
    echo "  • Reality ：pbk / sid / sni / fingerprint"
    echo "  • 选项 6：一键导出全部 PEM 到 /root/certs-export/"
    echo ""
    echo "🔙 回滚: cp $BK $SCRIPT"
else
    echo ""
    echo "❌ 语法校验失败，自动回滚"
    cp -f "$BK" "$SCRIPT"
    bash -n "$SCRIPT" 2>&1 | head -10
    exit 1
fi
CERTMENUFIX
