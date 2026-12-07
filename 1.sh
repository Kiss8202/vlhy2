sudo bash <<'CERTFIX'
#!/bin/bash
set -u
[ "$(id -u)" -eq 0 ] || { echo "❌ 需要 root"; exit 1; }
command -v awk &>/dev/null || { echo "❌ 需要 awk"; exit 1; }

# ---- 定位主脚本 ----
SCRIPT=""
if [ -x /usr/local/bin/sb ]; then
    SCRIPT=$(sed -n "s/.*bash '\(.*\)'.*/\1/p" /usr/local/bin/sb 2>/dev/null | head -1)
    [ -f "$SCRIPT" ] || SCRIPT=""
fi
[ -z "$SCRIPT" ] && for p in /usr/local/bin/install.sh /root/install.sh; do
    [ -f "$p" ] && SCRIPT="$p" && break
done
[ -n "$SCRIPT" ] && [ -f "$SCRIPT" ] || { read -rp "主脚本路径: " SCRIPT; }
[ -f "$SCRIPT" ] || { echo "❌ 文件不存在"; exit 1; }

BK="${SCRIPT}.certbak.$(date +%Y%m%d-%H%M%S)"
cp -p "$SCRIPT" "$BK"
echo "✅ 主脚本: $SCRIPT"
echo "📦 备份:   $BK"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# ---- 新函数 ----
cat > "$WORK/newfunc" <<'FN_EOF'
export_anytls_client_config() {
    local port="$1"
    local password="${NODE_ANYTLS_PASSWORD[$port]:-}" sni="${NODE_ANYTLS_SNI[$port]:-}"
    local ca_path="/root/anytls-ca.pem" cfg_path="/root/anytls-client.json"
    local srv_cert="${ANYTLS_CERT_ROOT}/${port}/cert.pem"
    local srv_key="${ANYTLS_CERT_ROOT}/${port}/private.key"

    [ -z "$password" ] && { error "端口 ${port} 没有 AnyTLS 节点"; return 1; }
    [ -f "$ANYTLS_CA_PEM" ] || { warn "未找到根 CA: $ANYTLS_CA_PEM"; return 1; }
    [ -f "$srv_cert" ] || { warn "未找到服务器证书: $srv_cert"; return 1; }
    local server_ip="${LAST_SERVER_IP4:-$LAST_SERVER_IP6}"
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
    if ! jq -n --arg server "$server_ip" --argjson port "$port" --arg password "$password" --arg sni "$sni" '
        {outbounds:[{type:"anytls",tag:"anytls-pinning",server:$server,server_port:$port,password:$password,
            tls:{enabled:true,server_name:$sni,certificate_path:"/path/to/anytls-ca.pem"}}]}' > "$cfg_path"; then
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
FN_EOF

# ---- 替换函数 ----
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

if ! replace_func "$SCRIPT" export_anytls_client_config "$WORK/newfunc"; then
    echo "❌ 未找到 export_anytls_client_config 函数，已回滚"
    cp -f "$BK" "$SCRIPT"; exit 1
fi

if bash -n "$SCRIPT" 2>/dev/null; then
    echo ""
    echo "════════════════════════════════════════════"
    echo "  ✅ 已完成！"
    echo "════════════════════════════════════════════"
    echo ""
    echo "生效后：菜单2 → 4 → 选择 AnyTLS 节点"
    echo "  会先打印完整证书详情（Subject/CN/SAN/有效期/剩余天数/SPKI指纹/DER指纹）"
    echo "  再导出 CA + 客户端配置 + 操作步骤"
    echo ""
    echo "🔙 如需回滚: cp $BK $SCRIPT"
else
    echo "❌ 语法失败，回滚"
    cp -f "$BK" "$SCRIPT"
    bash -n "$SCRIPT" 2>&1 | head -5
    exit 1
fi
CERTFIX
