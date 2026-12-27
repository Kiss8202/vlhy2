sudo bash <<'INSTALL_FULL_NODE_MODIFY'
#!/bin/bash
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "❌ 需要 root"; exit 1; }

PROTECTED="/usr/local/lib/sing-box-manager/sing-box-manager.sh"
SRC="/root/install.sh"
targets=()
for f in "$PROTECTED" "$SRC"; do [ -f "$f" ] && targets+=("$f"); done
[ ${#targets[@]} -eq 0 ] && { echo "❌ 未找到脚本"; exit 1; }

echo "=== 1. 基础依赖预检 ==="
for f in "${targets[@]}"; do
    echo "  $(basename "$f"):"
    for fn in node_manage_menu manage_hy2_port_hop hy2_hop_iptables_apply_one hy2_hop_iptables_remove_one hy2_hop_install_helper; do
        cnt=$(grep -c "^${fn}() {" "$f" || true)
        if [ "$cnt" -ge 1 ]; then
            echo "    ✅ ${fn}"
        else
            echo "    ❌ ${fn} 缺失！已中止，请先确认菜单 3 的 Hy2 跳跃补丁已执行。"
            exit 1
        fi
    done
done

ts="$(date +%Y%m%d-%H%M%S)"
declare -A BKS=()
for f in "${targets[@]}"; do
    bk="${f}.fullmod.${ts}"; cp -p "$f" "$bk"; BKS["$f"]="$bk"
    echo "📦 备份: $(basename "$f") → $(basename "$bk")"
done

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/full_modify_and_menu" <<'MODFUNC'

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
        if [ "$target_proto" == "hy2" ]; then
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
        save_persistent_info || true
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
    tmp=$(mktemp "${SINGBOX_CONFIG_FILE}.tmp.XXXXXX") || { error "创建临时文件失败。"; return 1; }
    if ! jq --arg old_tag "$old_tag" --arg new_tag "$new_tag" \
            --argjson new_port "$new_port" --arg new_sni "$new_sni" \
            --arg proto "$target_proto" --arg new_cert "$new_cert" --arg new_key "$new_key" \
            --arg vless_tp "$vless_tp" --arg new_path "$new_path" --arg new_svc "$new_svc" '
        .inbounds |= map(
            if .tag == $old_tag then
                .tag = $new_tag
                | .listen_port = $new_port
                | if $proto == "reality" then
                    .tls.server_name = $new_sni
                    | .tls.reality.handshake.server = $new_sni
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
                [ -n "${NODE_HY2_RELAY[$old_port]:-}" ] && NODE_HY2_RELAY["$new_port"]="${NODE_HY2_RELAY[$old_port]}"
                unset "NODE_HY2_PASSWORD[$old_port]" "NODE_HY2_OBFS[$old_port]" "NODE_HY2_SNI[$old_port]" "NODE_HY2_RELAY[$old_port]"
                if [ -n "${NODE_HY2_HOP[$old_port]:-}" ]; then
                    local hop_val="${NODE_HY2_HOP[$old_port]}" _hs _he
                    IFS=':' read -r _hs _he <<< "$hop_val"
                    hy2_hop_iptables_remove_one "$old_port" "$_hs" "$_he" || true
                    NODE_HY2_HOP["$new_port"]="$hop_val"
                    unset "NODE_HY2_HOP[$old_port]"
                    save_persistent_info || true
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
                [ -n "${NODE_REALITY_RELAY[$old_port]:-}" ] && NODE_REALITY_RELAY["$new_port"]="${NODE_REALITY_RELAY[$old_port]}"
                unset "NODE_REALITY_UUID[$old_port]" "NODE_REALITY_PUBLIC_KEY[$old_port]" "NODE_REALITY_SNI[$old_port]" "NODE_REALITY_SHORT_ID[$old_port]" "NODE_REALITY_FP[$old_port]" "NODE_REALITY_RELAY[$old_port]"
                ;;
            vless-tls)
                NODE_VLESS_TLS_UUID["$new_port"]="${NODE_VLESS_TLS_UUID[$old_port]}"
                NODE_VLESS_TLS_TYPE["$new_port"]="$vless_tp"
                NODE_VLESS_TLS_SNI["$new_port"]="$new_sni"
                NODE_VLESS_TLS_PATH["$new_port"]="$new_path"
                NODE_VLESS_TLS_SVC["$new_port"]="$new_svc"
                NODE_VLESS_TLS_CDN["$new_port"]="$new_cdn"
                [ -n "${NODE_VLESS_TLS_RELAY[$old_port]:-}" ] && NODE_VLESS_TLS_RELAY["$new_port"]="${NODE_VLESS_TLS_RELAY[$old_port]}"
                unset "NODE_VLESS_TLS_UUID[$old_port]" "NODE_VLESS_TLS_TYPE[$old_port]" "NODE_VLESS_TLS_SNI[$old_port]" "NODE_VLESS_TLS_PATH[$old_port]" "NODE_VLESS_TLS_SVC[$old_port]" "NODE_VLESS_TLS_CDN[$old_port]" "NODE_VLESS_TLS_RELAY[$old_port]"
                ;;
            anytls)
                NODE_ANYTLS_PASSWORD["$new_port"]="${NODE_ANYTLS_PASSWORD[$old_port]}"
                NODE_ANYTLS_SNI["$new_port"]="$new_sni"
                [ -n "${NODE_ANYTLS_RELAY[$old_port]:-}" ] && NODE_ANYTLS_RELAY["$new_port"]="${NODE_ANYTLS_RELAY[$old_port]}"
                unset "NODE_ANYTLS_PASSWORD[$old_port]" "NODE_ANYTLS_SNI[$old_port]" "NODE_ANYTLS_RELAY[$old_port]"
                ;;
            socks5)
                NODE_SOCKS5_USER["$new_port"]="${NODE_SOCKS5_USER[$old_port]}"
                NODE_SOCKS5_PASS["$new_port"]="${NODE_SOCKS5_PASS[$old_port]:-}"
                [ -n "${NODE_SOCKS5_RELAY[$old_port]:-}" ] && NODE_SOCKS5_RELAY["$new_port"]="${NODE_SOCKS5_RELAY[$old_port]}"
                unset "NODE_SOCKS5_USER[$old_port]" "NODE_SOCKS5_PASS[$old_port]" "NODE_SOCKS5_RELAY[$old_port]"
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

        save_persistent_info || true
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
        save_persistent_info || true
        info "正在重启 Sing-box 服务使新配置生效..."
        svc_restart || true; sleep 1
        if svc_is_active; then
            success "Sing-box 服务已重启。"
        else
            error "服务重启失败，请用「实时日志」排查。"; return 1
        fi
    fi

    success "节点修改完成！新配置信息如下："
    display_and_store_config_info "$disp_mode" "$new_port"
}

node_manage_menu() {
    while true; do
        clear
        echo "================================================"
        echo -e "${CYAN}${BOLD} 节点管理（删除 / 修改端口与SNI / Hy2跳跃）${NC}"
        echo "================================================"
        echo " 1. 删除指定端口节点"
        echo " 2. 修改节点配置（端口 / SNI / VLESS-TLS）"
        echo " 3. 修改 / 开关 Hysteria2 端口跳跃"
        echo " 0. 返回"
        echo "================================================"
        local c; read -rp "请选择 [0-3]: " c || return
        case "$c" in
            1) delete_node || warn "删除未完成。"; echo ""; pause ;;
            2) modify_node_config || warn "修改未完成。"; echo ""; pause ;;
            3) manage_hy2_port_hop || true; echo ""; pause ;;
            0) return ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}
MODFUNC

for f in "${targets[@]}"; do
    _rc=0
    awk -v INS="$WORK/full_modify_and_menu" '
        /^modify_node_config\(\) \{/ { in_mod = 1; next }
        in_mod && /^}$/ { in_mod = 0; next }
        in_mod { next }

        /^node_manage_menu\(\) \{/ {
            while ((getline line < INS) > 0) print line
            close(INS)
            in_menu = 1
            replaced = 1
            next
        }
        in_menu && /^}$/ { in_menu = 0; next }
        in_menu { next }

        index($0, "节点管理（删除节点 / 修改 Hy2 端口跳跃）") > 0 {
            sub(/节点管理（删除节点 \/ 修改 Hy2 端口跳跃）/, "节点管理（删除 / 修改端口与SNI / Hy2跳跃）")
        }
        { print }
        END { exit (replaced == 1 ? 0 : 2) }
    ' "$f" > "${f}.tmp.$$" || _rc=$?

    if [ $_rc -eq 0 ] && [ -s "${f}.tmp.$$" ]; then
        mv -f "${f}.tmp.$$" "$f"
        echo "✅ $(basename "$f"): 已成功植入全协议修改与 VLESS+TLS 参数修改功能"
    else
        rm -f "${f}.tmp.$$"
        echo "❌ $(basename "$f"): 修改失败，已自动回滚"
        cp -f "${BKS["$f"]}" "$f"; exit 1
    fi
done

echo ""
echo "=== 2. 语法与结果校验 ==="
for f in "${targets[@]}"; do
    if bash -n "$f" 2>/dev/null; then
        echo "  ✅ $(basename "$f") 语法 OK"
    else
        echo "  ❌ $(basename "$f") 语法错，已自动回滚"
        cp -f "${BKS["$f"]}" "$f"; exit 1
    fi
done
echo "✅ 全部完成！现在执行 sudo sb → 3 → 2 即可体验修改功能。"
INSTALL_FULL_NODE_MODIFY
