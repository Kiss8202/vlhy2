sudo bash <<'HY2_HOP_FIX'
#!/bin/bash
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "❌ 需要 root"; exit 1; }

PROTECTED="/usr/local/lib/sing-box-manager/sing-box-manager.sh"
SRC="/root/install.sh"
targets=()
for f in "$PROTECTED" "$SRC"; do [ -f "$f" ] && targets+=("$f"); done
[ ${#targets[@]} -eq 0 ] && { echo "❌ 未找到脚本"; exit 1; }

echo "=== 预检 ==="
for f in "${targets[@]}"; do
    echo "  $(basename "$f"):"
    for fn in gen_hy2_link install_hysteria2_only create_systemd_service load_persistent_info save_persistent_info delete_node; do
        if grep -q "^${fn}() {" "$f"; then
            echo "    ✅ ${fn}"
        else
            echo "    ❌ ${fn} 缺失，中止"; exit 1
        fi
    done
done
command -v iptables &>/dev/null || echo "  ⚠ iptables 未安装（跳跃配置可保存但规则不生效，需手动装 iptables）"

ts="$(date +%Y%m%d-%H%M%S)"
declare -A BKS=()
for f in "${targets[@]}"; do
    bk="${f}.hy2hop.${ts}"; cp -p "$f" "$bk"; BKS["$f"]="$bk"
    echo "📦 $(basename "$f") → $(basename "$bk")"
done

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# 新辅助函数（已修正全部 10#$var 引用）
cat > "$WORK/new_funcs" <<'FUNC'

# ── HY2 端口跳跃辅助（支持 IPv4 + IPv6 双栈）─────────────────────────────

hy2_hop_iptables_apply_one() {
    local port="$1" hop_start="$2" hop_end="$3"
    if command -v iptables &>/dev/null; then
        if ! iptables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; then
            if ! iptables -t nat -A PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; then
                warn "iptables 规则添加失败（主端口 $port，跳跃 $hop_start:$hop_end）"
                return 1
            fi
        fi
    fi
    if command -v ip6tables &>/dev/null; then
        if ! ip6tables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; then
            ip6tables -t nat -A PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null || true
        fi
    fi
    return 0
}

hy2_hop_iptables_remove_one() {
    local port="$1" hop_start="$2" hop_end="$3"
    if command -v iptables &>/dev/null; then
        while iptables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; do
            iptables -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null || break
        done
    fi
    if command -v ip6tables &>/dev/null; then
        while ip6tables -t nat -C PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null; do
            ip6tables -t nat -D PREROUTING -p udp --dport "${hop_start}:${hop_end}" -j REDIRECT --to-ports "$port" 2>/dev/null || break
        done
    fi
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

prompt_hop_range() {
    local main_port="$1" var="$2" yn hop_start hop_end existing_p existing_range es ee
    read -rp "是否开启 HY2 端口跳跃（UDP 端口重定向，可对抗单端口限速）? (y/N): " yn || yn="n"
    if [[ ! "$yn" =~ ^[Yy]$ ]]; then
        printf -v "$var" '%s' ""
        return 0
    fi
    if ! command -v iptables &>/dev/null; then
        warn "iptables 未安装，跳跃规则不会生效，但配置仍会保存"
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
        for existing_p in "${!NODE_HY2_PASSWORD[@]}"; do
            if (( hop_start <= 10#$existing_p && 10#$existing_p <= hop_end )); then
                conflict="HY2 主端口 $existing_p"; break
            fi
        done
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
    cat > "$helper" <<HELPEOF
#!/bin/bash
# HY2 端口跳跃 iptables/ip6tables 规则管理（由主脚本生成，勿手动编辑）
set -u

CONF_FILE="$conf_file"

apply_rules() {
    [ -f "\$CONF_FILE" ] || return 0
    local key value port start end
    while IFS='=' read -r key value; do
        [[ "\$key" =~ ^NODE_HY2_([0-9]+)_HOP\$ ]] || continue
        port="\${BASH_REMATCH[1]}"
        value="\${value%\"}"; value="\${value#\"}"
        [[ "\$value" =~ ^([0-9]+):([0-9]+)\$ ]] || continue
        start="\${BASH_REMATCH[1]}"; end="\${BASH_REMATCH[2]}"
        if command -v iptables &>/dev/null; then
            iptables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null \\
                || iptables -t nat -A PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || true
        fi
        if command -v ip6tables &>/dev/null; then
            ip6tables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null \\
                || ip6tables -t nat -A PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || true
        fi
    done < "\$CONF_FILE"
}

flush_rules() {
    [ -f "\$CONF_FILE" ] || return 0
    local key value port start end
    while IFS='=' read -r key value; do
        [[ "\$key" =~ ^NODE_HY2_([0-9]+)_HOP\$ ]] || continue
        port="\${BASH_REMATCH[1]}"
        value="\${value%\"}"; value="\${value#\"}"
        [[ "\$value" =~ ^([0-9]+):([0-9]+)\$ ]] || continue
        start="\${BASH_REMATCH[1]}"; end="\${BASH_REMATCH[2]}"
        if command -v iptables &>/dev/null; then
            while iptables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null; do
                iptables -t nat -D PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || break
            done
        fi
        if command -v ip6tables &>/dev/null; then
            while ip6tables -t nat -C PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null; do
                ip6tables -t nat -D PREROUTING -p udp --dport "\${start}:\${end}" -j REDIRECT --to-ports "\$port" 2>/dev/null || break
            done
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
FUNC

for f in "${targets[@]}"; do

    # ── 改动 1：NODE_HY2_HOP 变量声明 ──
    if grep -q '^declare -A NODE_HY2_HOP=' "$f"; then
        echo "ℹ $(basename "$f"): NODE_HY2_HOP 变量已存在"
    elif grep -q '^declare -A NODE_HY2_PASSWORD=' "$f"; then
        _rc=0
        awk '
            /^declare -A NODE_HY2_PASSWORD=/ && !done {
                print
                print "declare -A NODE_HY2_HOP=()"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): 已加 NODE_HY2_HOP 变量"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): 加变量失败"; fi
    fi

    # ── 改动 2：load_persistent_info 加 HOP 分支 ──
    if grep -q 'HOP) NODE_HY2_HOP' "$f"; then
        echo "ℹ $(basename "$f"): load 已处理 HOP"
    elif grep -q 'OBFS) NODE_HY2_OBFS\["\$p"\]="\$value" ;;' "$f"; then
        sed -i 's/OBFS) NODE_HY2_OBFS\["\$p"\]="\$value" ;;/OBFS) NODE_HY2_OBFS["$p"]="$value" ;;\n                    HOP) NODE_HY2_HOP["$p"]="$value" ;;/' "$f"
        echo "✅ $(basename "$f"): load_persistent_info 已加 HOP 分支"
    fi

    # ── 改动 3：save_persistent_info 加 HOP 写入 ──
    if grep -q 'NODE_HY2_\${p}_HOP=' "$f"; then
        echo "ℹ $(basename "$f"): save 已处理 HOP"
    elif grep -qF 'echo "NODE_HY2_${p}_SNI=\"${NODE_HY2_SNI[$p]:-}\""' "$f"; then
        _rc=0
        awk '
            index($0, "echo \"NODE_HY2_${p}_SNI=\\\"${NODE_HY2_SNI[$p]:-}\\\"\"") > 0 && !done {
                print
                print "                if [ -n \"${NODE_HY2_HOP[$p]:-}\" ]; then"
                print "                    echo \"NODE_HY2_${p}_HOP=\\\"${NODE_HY2_HOP[$p]}\\\"\""
                print "                fi"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): save_persistent_info 已加 HOP 写入"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): save HOP 失败"; fi
    fi

    # ── 改动 4：_clear_node_state 加 HOP 清理 ──
    if grep -qF 'NODE_HY2_PASSWORD=(); NODE_HY2_OBFS=(); NODE_HY2_SNI=(); NODE_HY2_HOP=()' "$f"; then
        echo "ℹ $(basename "$f"): _clear_node_state 已处理 HOP"
    elif grep -qF 'NODE_HY2_PASSWORD=(); NODE_HY2_OBFS=(); NODE_HY2_SNI=()' "$f"; then
        sed -i 's/NODE_HY2_PASSWORD=(); NODE_HY2_OBFS=(); NODE_HY2_SNI=()/NODE_HY2_PASSWORD=(); NODE_HY2_OBFS=(); NODE_HY2_SNI=(); NODE_HY2_HOP=()/' "$f"
        echo "✅ $(basename "$f"): _clear_node_state 已加 HOP 清理"
    fi

    # ── 改动 5：插入 6 个辅助函数（若已存在则顺带修正可能存在的旧版 10#var） ──
    if grep -q '^gen_hy2_link_hop() {' "$f"; then
        sed -i \
            -e 's/10#main_port\b/10#$main_port/g' \
            -e 's/10#existing_p\b/10#$existing_p/g' \
            -e 's/10#ee\b/10#$ee/g' \
            -e 's/10#es\b/10#$es/g' \
            "$f"
        echo "ℹ $(basename "$f"): 跳跃辅助函数已存在（已确保 10#\$var 语法正确）"
    else
        _rc=0
        awk -v INS="$WORK/new_funcs" '
            /^gen_hy2_link\(\) \{/ { in_hy2 = 1 }
            in_hy2 && /^}$/ && !inserted {
                print
                while ((getline line < INS) > 0) print line
                close(INS)
                inserted = 1; in_hy2 = 0; next
            }
            in_hy2 && /^}$/ { in_hy2 = 0 }
            { print }
            END { exit (inserted == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): 已插入 6 个跳跃辅助函数"
        else rm -f "${f}.tmp.$$"; echo "❌ $(basename "$f"): 插入辅助函数失败"; cp -f "${BKS["$f"]}" "$f"; continue; fi
    fi

    # ── 改动 6：install_hysteria2_only 紧接主端口后加跳跃询问 ──
    if grep -q 'prompt_hop_range' "$f"; then
        echo "ℹ $(basename "$f"): install 已加跳跃询问"
    elif grep -qF 'prompt_port "请输入 Hysteria2 监听端口" "$DEFAULT_HYSTERIA_PORT" LAST_HY2_PORT udp || return 1' "$f"; then
        _rc=0
        awk '
            index($0, "prompt_port \"请输入 Hysteria2 监听端口\" \"$DEFAULT_HYSTERIA_PORT\" LAST_HY2_PORT udp || return 1") > 0 && !done {
                print
                print "    local _hop_range=\"\""
                print "    prompt_hop_range \"$LAST_HY2_PORT\" _hop_range || return 1"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): install 已加跳跃询问"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): 加跳跃询问失败"; fi
    fi

    # ── 改动 7：install_hysteria2_only 保存跳跃 + 应用 ──
    if grep -q 'hy2_hop_iptables_apply_one "\$LAST_HY2_PORT"' "$f"; then
        echo "ℹ $(basename "$f"): install 跳跃保存逻辑已存在"
    elif grep -qF 'NODE_HY2_SNI["$LAST_HY2_PORT"]="$LAST_HY2_MASQUERADE_CN"' "$f"; then
        _rc=0
        awk '
            index($0, "NODE_HY2_SNI[\"$LAST_HY2_PORT\"]=\"$LAST_HY2_MASQUERADE_CN\"") > 0 && !done {
                print
                print "    if [ -n \"${_hop_range:-}\" ]; then"
                print "        NODE_HY2_HOP[\"$LAST_HY2_PORT\"]=\"$_hop_range\""
                print "        hy2_hop_install_helper || warn \"helper 脚本生成失败\""
                print "        IFS=\x27:\x27 read -r _hs _he <<< \"$_hop_range\""
                print "        hy2_hop_iptables_apply_one \"$LAST_HY2_PORT\" \"$_hs\" \"$_he\" || warn \"iptables 规则应用失败\""
                print "        info \"跳跃已开启: 主端口 $LAST_HY2_PORT ← 跳跃范围 $_hop_range\""
                print "    fi"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): install 跳跃保存 + iptables 应用已加"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): install 跳跃保存逻辑失败"; fi
    fi

    # ── 改动 8：create_systemd_service 加 ExecStartPre ──
    if grep -q 'ExecStartPre=/usr/local/lib/sing-box-manager/hy2-hop.sh' "$f"; then
        echo "ℹ $(basename "$f"): ExecStartPre 已加"
    elif grep -qF 'ExecStart=${SINGBOX_CMD} run -c ${SINGBOX_CONFIG_FILE}' "$f"; then
        _rc=0
        awk '
            index($0, "ExecStart=${SINGBOX_CMD} run -c ${SINGBOX_CONFIG_FILE}") > 0 && !done {
                print "ExecStartPre=/usr/local/lib/sing-box-manager/hy2-hop.sh apply"
                print
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): create_systemd_service 已加 ExecStartPre"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): ExecStartPre 失败"; fi
    fi

    # ── 改动 9：display Hy2 段落加跳跃链接 ──
    if grep -q 'hop_link=$(gen_hy2_link_hop' "$f"; then
        echo "ℹ $(basename "$f"): display Hy2 已加跳跃链接"
    elif grep -qF 'link=$(gen_hy2_link "$p" "$ip")' "$f"; then
        _rc=0
        awk '
            index($0, "link=$(gen_hy2_link \"$p\" \"$ip\")") > 0 && !done {
                print
                print "                hop_link=$(gen_hy2_link_hop \"$p\" \"$ip\") || hop_link=\"\""
                print "                if [ -n \"$hop_link\" ]; then"
                print "                    echo -e \"${CYAN}跳跃模式(mport):${NC} ${GREEN}${hop_link}${NC}\""
                print "                    echo -e \"${YELLOW}  ↑ Hysteria2官方/sing-box 1.11+/NekoBox/Mihomo 认 mport 参数${NC}\""
                print "                fi"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): display Hy2 已加跳跃链接"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): display 跳跃链接失败"; fi
    fi

    # ── 改动 10：show_all Hy2 段落加跳跃链接 ──
    if grep -q 'sl_hop=$(gen_hy2_link_hop' "$f"; then
        echo "ℹ $(basename "$f"): show_all Hy2 已加跳跃链接"
    elif grep -qF 'echo "$(gen_hy2_link "$p" "$ip")"; done < <(link_ip_list)' "$f"; then
        _rc=0
        awk '
            index($0, "echo \"$(gen_hy2_link \"$p\" \"$ip\")\"; done < <(link_ip_list)") > 0 && !done {
                print "        while IFS= read -r ip; do"
                print "            [ -n \"$ip\" ] || continue"
                print "            echo \"$(gen_hy2_link \"$p\" \"$ip\")\""
                print "            sl_hop=$(gen_hy2_link_hop \"$p\" \"$ip\" 2>/dev/null) || sl_hop=\"\""
                print "            if [ -n \"$sl_hop\" ]; then echo \"$sl_hop\"; fi"
                print "        done < <(link_ip_list)"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): show_all Hy2 已加跳跃链接"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): show_all 跳跃链接失败"; fi
    fi

    # ── 改动 11：delete_node 清理 HOP + iptables ──
    if grep -q 'hy2_hop_iptables_remove_one' "$f"; then
        echo "ℹ $(basename "$f"): delete_node 已处理跳跃清理"
    elif grep -qF '"NODE_HY2_SNI[${_port}]" "NODE_HY2_RELAY[${_port}]"' "$f"; then
        _rc=0
        awk '
            index($0, "\"NODE_HY2_SNI[${_port}]\" \"NODE_HY2_RELAY[${_port}]\"") > 0 && !done {
                print
                print "            if [ -n \"${NODE_HY2_HOP[${_port}]:-}\" ]; then"
                print "                IFS=\x27:\x27 read -r _hs _he <<< \"${NODE_HY2_HOP[${_port}]}\""
                print "                hy2_hop_iptables_remove_one \"$_port\" \"$_hs\" \"$_he\" || true"
                print "                unset \"NODE_HY2_HOP[${_port}]\""
                print "            fi"
                done = 1; next
            }
            { print }
            END { exit (done == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): delete_node 已加 HOP + iptables 清理"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): delete_node 清理失败"; fi
    fi

    # ── 改动 12：uninstall 清理所有跳跃规则 ──
    if grep -q 'hy2_hop_rules_flush' "$f"; then
        echo "ℹ $(basename "$f"): uninstall 已处理"
    elif grep -qF 'svc_stop &>/dev/null || true' "$f"; then
        _rc=0
        awk '
            /^_remove_service_files\(\) \{/ { in_fn = 1 }
            in_fn && /svc_stop &>\/dev\/null \|\| true/ && !inserted {
                print
                print "    # 清理 HY2 跳跃 iptables 规则"
                print "    hy2_hop_rules_flush 2>/dev/null || true"
                inserted = 1; in_fn = 0; next
            }
            in_fn && /^}$/ { in_fn = 0 }
            { print }
            END { exit (inserted == 1 ? 0 : 2) }
        ' "$f" > "${f}.tmp.$$" || _rc=$?
        if [ $_rc -eq 0 ]; then mv -f "${f}.tmp.$$" "$f"; echo "✅ $(basename "$f"): uninstall 已加跳跃规则清理"
        else rm -f "${f}.tmp.$$"; echo "⚠ $(basename "$f"): uninstall 清理失败"; fi
    fi
done

echo ""
echo "=== 语法与 10#\$var 校验 ==="
ok=true
for f in "${targets[@]}"; do
    if bash -n "$f" 2>/dev/null; then
        echo "  ✅ $(basename "$f") bash -n OK"
    else
        echo "  ❌ $(basename "$f") 语法错，回滚"
        cp -f "${BKS["$f"]}" "$f"; ok=false
    fi
done
$ok || { echo "回滚完成"; exit 1; }

grep -oE '10#\$[a-z_]+' "$PROTECTED" | sort | uniq -c

echo ""
echo "══════════════════════════════════════════"
echo "  ✅ HY2 端口跳跃功能补丁（含 10#\$var 修复）完成"
echo "══════════════════════════════════════════"
HY2_HOP_FIX
