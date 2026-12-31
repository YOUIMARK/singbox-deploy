#!/usr/bin/env bash

sbd_resolver_server() {
    local stage="$1" action="$2" tag="$3" value="${4:-}" request
    sbd_tls_tag "$tag" || return 1
    [[ -n "$value" ]] || value='{}'
    request=$(jq -n --arg action "$action" --arg tag "$tag" --argjson value "$value" '{area:"dns_servers",action:$action,id:$tag,value:$value}') || { _error 'DNS 上游请求无效'; return 1; }
    sbd_policy_edit "$stage" "$request"
}

sbd_resolver_default() {
    local stage="$1" field="$2" value="$3" content
    sbd_policy_begin "$stage" || return 1
    case "$field" in
        final) content=$(jq --arg value "$value" '.dns.final=$value' "$stage/config.json") ;;
        resolver) content=$(jq --arg value "$value" '.route.default_domain_resolver=$value' "$stage/config.json") ;;
        strategy)
            case "$value" in auto|prefer_ipv4|prefer_ipv6|ipv4_only|ipv6_only) ;; *) _error '未知解析策略'; return 1 ;; esac
            content=$(jq --arg value "$value" 'if $value=="auto" then del(.dns.strategy) else .dns.strategy=$value end' "$stage/config.json") ;;
        outbound) content=$(jq --arg value "$value" '.route.final=$value' "$stage/config.json") ;;
        *) _error '未知默认项'; return 1 ;;
    esac || { _error '构造默认项失败'; return 1; }
    sbd_record_write "$stage/config.json" "$content" || return 1
    sbd_policy_finish "$stage"
}

sbd_resolver_switch() {
    sbd_resolver_change "$1" switch "$2"
}

sbd_resolver_switch_custom() {
    sbd_resolver_change "$1" switch-custom "$2"
}

sbd_resolver_change() {
    local stage="$1" operation="$2" value="$3" content
    if [[ "$operation" = route-only ]]; then
        sbd_core_supports route_only || { _error '当前核心不支持 route_only'; return 1; }
    fi
    sbd_policy_begin "$stage" || return 1
    content=$(python3 -I "$SBD_APP/support/dns_settings.py" "$operation" "$stage" "$value") || return 1
    sbd_record_write "$stage/dns-bundle.json" "$content" || return 1
    content=$(jq -c .config "$stage/dns-bundle.json") || return 1
    sbd_record_write "$stage/config.json" "$content" || return 1
    content=$(jq -c .registry "$stage/dns-bundle.json") || return 1
    sbd_record_write "$stage/registry.json" "$content" || return 1
    sbd_policy_finish "$stage"
}

sbd_resolver_summary() {
    local config="$SBD_CONFIG" report address strategy
    if [[ ! -f "$config" ]]; then
        printf '  '; sbd_ui_status_field '当前 DNS: 未创建配置'; printf '\n'
        printf '  '; sbd_ui_status_field '解析策略: 未设置'; printf '\n'
        return 0
    fi
    report=$(python3 -I "$SBD_APP/support/dns_settings.py" summary "$config") || return 1
    address=$(jq -er .address <<< "$report") && strategy=$(jq -er .strategy <<< "$report") || return 1
    printf '  '; sbd_ui_status_field "当前 DNS: $address"; printf '\n'
    printf '  '; sbd_ui_status_field "解析策略: $strategy"; printf '\n'
    if [[ ${1:-false} = true ]]; then
        printf '  '; sbd_ui_status_field "代理目标: $(jq -r .resolve_mode <<< "$report")"; printf '\n'
    fi
}

sbd_resolver_menu() {
    local choice page address value config mode report route_only
    local -a options
    while true; do
        mode=normal
        sbd_ui_begin 'DNS 设置'
        route_only=false
        sbd_core_supports route_only && route_only=true
        sbd_resolver_summary "$route_only" || _error 'DNS 摘要读取失败，请检查完整配置'
        printf '\n'
        options=('[1] 系统 DNS（local）' '[2] 阿里 DoH（223.5.5.5）' '[3] 腾讯 DNSPod DoH（1.12.12.12）'
            '[4] Cloudflare DoH（1.1.1.1）' '[5] Google DoH（8.8.8.8）' '[6] 自定义 DNS'
            '[7] 修改解析策略' '[8] 查看完整配置')
        [[ $route_only = true ]] && options+=('[9] 代理目标解析方式')
        sbd_ui_options "${options[@]}" '[0] 返回'
        sbd_config_hint
        page="$SBD_UI_PAGE"
        sbd_read_integer '请选择' 0 "${#options[@]}" || return 0; choice="$SBD_REPLY"
        case "$choice" in
            0) return 0 ;;
            1) address=local ;;
            2) address=https://223.5.5.5/dns-query ;;
            3) address=https://1.12.12.12/dns-query ;;
            4) address=https://1.1.1.1/dns-query ;;
            5) address=https://8.8.8.8/dns-query ;;
            6)
                sbd_info '格式 https://IP/dns-query，域名 DoH 无法解析自身域名'
                while true; do
                    sbd_read_optional 'IP DoH 地址（多个用逗号分隔，留空取消）' || return 0; address="$SBD_REPLY"
                    [[ -n "$address" ]] || break
                    if python3 -I "$SBD_APP/support/dns_settings.py" custom-parse "$address" >/dev/null; then break; fi
                done
                [[ -n "$address" ]] || continue
                mode=custom ;;
            7)
                sbd_ui_options '[1] 自动' '[2] IPv4 优先' '[3] IPv6 优先' '[4] 仅 IPv4' '[5] 仅 IPv6' '[0] 返回'
                sbd_read_integer '解析策略' 0 5 || return 0
                case "$SBD_REPLY" in 0) continue ;; 1) value=auto ;; 2) value=prefer_ipv4 ;; 3) value=prefer_ipv6 ;; 4) value=ipv4_only ;; 5) value=ipv6_only ;; esac
                sbd_apply sbd_resolver_default strategy "$value" || return 1
                sbd_success '解析策略已更新'; sbd_ui_pause "$page"; continue ;;
            8)
                config="$SBD_CONFIG"
                if [[ ! -f "$config" ]]; then sbd_info '尚未创建配置，以下为新配置默认值'; config="$SBD_APP/presets/base.json"; fi
                jq '{dns,default_domain_resolver:.route.default_domain_resolver}' "$config" || { _error '读取 DNS 配置失败'; return 1; }
                sbd_ui_pause "$page"; continue ;;
            9)
                sbd_info '修改全局 resolve，缺少时新增。仅用于路由时，远端解析结果可能与本地分流 IP 不同。'
                sbd_ui_options '[1] 使用本地解析结果' '[2] 仅用于路由，向支持的代理保留域名' '[0] 返回'
                sbd_read_integer '解析方式' 0 2 || return 0
                case "$SBD_REPLY" in 0) continue ;; 1) value=false ;; 2) value=true ;; esac
                sbd_apply sbd_resolver_change route-only "$value" || return 1
                sbd_success '代理目标解析方式已更新'; sbd_ui_pause "$page"; continue ;;
        esac
        if [[ -f "$SBD_CONFIG" ]]; then
            report=$(python3 -I "$SBD_APP/support/dns_settings.py" preview "$SBD_CONFIG" "$SBD_REGISTRY" "$mode" "$address") || return 1
            if jq -e '.unchanged' <<< "$report" >/dev/null; then
                sbd_info '当前已使用此 DNS，无需修改'
                sbd_ui_pause "$page"
                continue
            fi
            if jq -e '.custom' <<< "$report" >/dev/null; then
                sbd_confirm "切换到 $address 并清除原有自定义 DNS 上游和规则？" || continue
            fi
        fi
        if [[ "$mode" = custom ]]; then
            sbd_apply sbd_resolver_switch_custom "$address" || return 1
        else
            sbd_apply sbd_resolver_switch "$address" || return 1
        fi
        sbd_success 'DNS 设置已更新'
        sbd_ui_pause "$page"
    done
}
