#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/policy.sh"

address_parser() {
    t_fresh
    local address
    for address in local 1.1.1.1 2001:db8::53 udp://1.1.1.1 tcp://dns.example.com:5353 tls://dns.example.com quic://dns.example.com https://cloudflare-dns.com 'https://[2001:db8::53]:8443/custom-path'; do
        t_run 0 python3 "$SBD_APP/support/dns_settings.py" parse "$address"
    done
    t_run 0 python3 "$SBD_APP/support/dns_settings.py" parse 'https://[2001:db8::53]:08443/custom-path'
    t_assert 'IPv6 URL、前导零端口与自定义 path 正确拆分' jq -e '.server=="2001:db8::53" and .server_port==8443 and .path=="/custom-path" and .tls=={enabled:true,server_name:"2001:db8::53"}' "$CASE_TMP/output"
    t_run 0 python3 "$SBD_APP/support/dns_settings.py" parse '1.1.1.1，tls://dns.example.com、9.9.9.9'
    t_assert '多地址兼容中文逗号/顿号/分号' jq -e 'length==3 and .[0].server=="1.1.1.1" and .[1].server=="dns.example.com" and .[2].server=="9.9.9.9"' "$CASE_TMP/output"
    t_run 0 python3 "$SBD_APP/support/dns_settings.py" custom-parse 'https://1.1.1.1/dns-query，https://[2001:db8::53]:8443/custom-path'
    t_assert '自定义模式接受多个 IP DoH' jq -e 'length==2 and .[0].type=="https" and .[0].server=="1.1.1.1" and .[1].server=="2001:db8::53"' "$CASE_TMP/output"
    for address in local 1.1.1.1 'https://dns.example.com/dns-query' 'tls://1.1.1.1'; do
        t_run 1 python3 "$SBD_APP/support/dns_settings.py" custom-parse "$address"
        t_contains "$CASE_TMP/output" '只支持 IP DoH'
    done
    for address in '' 'bad/path' 'https://user:pass@dns.example.com' 'https://dns.example.com:' 'https://dns.example.com:0' 'https://dns.example.com:65536' 'https://dns.example.com?a=b' 'https://dns.example.com#fragment' 'tls://dns.example.com/wrong-path' 'http://dns.example.com' 'https://2001:db8::1' 'https://dns.example.com bad' $'dns.example.com\033[2J'; do
        t_run 1 python3 "$SBD_APP/support/dns_settings.py" parse "$address"
        t_contains "$CASE_TMP/output" '[错误]'
    done
}
presets_and_reuse() {
    t_policy_seed
    local address tag
    while read -r address tag; do
        t_run 0 sbd_apply sbd_resolver_switch "$address"
        t_run 0 sbd_check_config
        t_assert '查询与拨号 DNS 默认指向同一个实际对象' jq -e '.dns.final==.route.default_domain_resolver and (.dns.final as $tag|any(.dns.servers[];.tag==$tag))' "$SBD_CONFIG"
        t_assert '预设默认 tag 固定且可读' test "$(jq -r '.dns.final' "$SBD_CONFIG")" = "$tag"
        t_assert 'NTP 拨号解析器跟随默认 DNS' jq -e '.ntp.domain_resolver==.dns.final' "$SBD_CONFIG"
        if [[ "$tag" != system ]]; then
            t_assert 'IP DoH 切换后仅保留所选上游' jq -e --arg tag "$tag" '.dns.servers|map(.tag)==[$tag]' "$SBD_CONFIG"
        fi
    done <<'PRESETS'
https://223.5.5.5/dns-query alidns
https://1.12.12.12/dns-query dnspod
https://1.1.1.1/dns-query cloudflare
https://8.8.8.8/dns-query google
local system
PRESETS
    t_assert '切回系统 DNS 后仅保留 system' jq -e '.dns.servers|map(.tag)==["system"]' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_resolver_switch https://223.5.5.5/dns-query
    t_assert 'IP DoH 无 bootstrap 且使用系统 CA' jq -e '.dns.servers|length==1 and (.[0]|.server=="223.5.5.5" and (.domain_resolver|not) and .tls=={enabled:true,server_name:"223.5.5.5"})' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_resolver_switch https://223.5.5.5/dns-query
    t_assert '反复切换不重复增加相同上游' jq -e '.dns.servers|map(.tag)==["alidns"]' "$SBD_CONFIG"
    jq '.dns.servers += [{"type":"https","tag":"cloudflare","server":"cloudflare-dns.com","server_port":443,"path":"/dns-query","tls":{"enabled":true,"server_name":"cloudflare-dns.com"},"domain_resolver":"system"}] | .dns.final="cloudflare" | .route.default_domain_resolver="cloudflare"' "$SBD_CONFIG" > "$CASE_TMP/legacy.json" || exit 1
    cp "$CASE_TMP/legacy.json" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_apply sbd_resolver_switch https://1.1.1.1/dns-query
    t_assert '旧域名预设被 IP DoH 整体替换' jq -e '.dns.servers|map(.tag)==["cloudflare"] and (.[0]|.server=="1.1.1.1" and (.domain_resolver|not))' "$SBD_CONFIG"
}
custom_validation() {
    t_policy_seed
    t_entry_save
    local address
    for address in local 1.1.1.1 'https://dns.google/dns-query' 'tls://1.1.1.1'; do
        t_run 1 sbd_apply sbd_resolver_switch_custom "$address"
        t_contains "$CASE_TMP/output" '只支持 IP DoH'
        t_contains "$CASE_TMP/output" '域名 DoH 无法解析自身域名'
        t_entry_unchanged
    done
}
custom_mode() {
    t_policy_seed
    t_policy_udp
    t_run 0 sbd_apply sbd_policy_rule dns_rules add '' '{"domain_suffix":["example.com"],"action":"route","server":"upstream"}'
    t_patch_config '.route.rules=[{action:"resolve",server:"system"}] | .dns.servers += [{type:"udp",tag:"manual",server:"192.0.2.54",server_port:53}]'
    t_run 0 sbd_apply sbd_resolver_switch_custom 'https://1.1.1.1/dns-query，https://8.8.8.8/dns-query'
    t_run 0 sbd_check_config
    t_assert '自定义模式只保留 custom_dnsNN' jq -e '.dns.servers|map(.tag)==["custom_dns01","custom_dns02"] and all(.[]; .type=="https" and (.domain_resolver|not))' "$SBD_CONFIG"
    t_assert '默认解析器全部指向 custom_dns01' jq -e '.dns.final=="custom_dns01" and .route.default_domain_resolver=="custom_dns01" and .ntp.domain_resolver=="custom_dns01"' "$SBD_CONFIG"
    t_assert 'route resolve 引用被重定向到 custom_dns01' jq -e 'any(.route.rules[]; .action=="resolve" and .server=="custom_dns01")' "$SBD_CONFIG"
    t_assert '自动生成并行查询和 custom_dns01 兜底预请求' jq -e '
        (.dns.rules|length)==7
        and .dns.rules[0]=={action:"evaluate",server:"custom_dns01",tag:"sd.dns.custom_dns01"}
        and .dns.rules[1]=={action:"evaluate",server:"custom_dns02",tag:"sd.dns.custom_dns02"}
        and .dns.rules[2]=={action:"respond",match_response:"sd.dns.custom_dns01",response_rcode:"NOERROR",race:true}
        and .dns.rules[3]=={action:"respond",match_response:"sd.dns.custom_dns02",response_rcode:"NOERROR",race:true}
        and .dns.rules[4]=={action:"respond",match_response:"sd.dns.custom_dns01",response_rcode:"NXDOMAIN",race:true}
        and .dns.rules[5]=={action:"respond",match_response:"sd.dns.custom_dns02",response_rcode:"NXDOMAIN",race:true}
        and .dns.rules[6]=={server:"custom_dns01",speculative:true}' "$SBD_CONFIG"
    t_assert '旧 DNS 规则和上游登记全部清除' jq -e 'all(.policy.dns_servers[]; .id|startswith("custom_dns")) and all(.policy.dns_rules[]; .group=="dns.default.race")' "$SBD_REGISTRY"
}
preserve_config() {
    t_policy_seed
    t_policy_udp
    t_run 0 sbd_apply sbd_policy_rule dns_rules add '' '{"domain_suffix":["example.com"],"action":"route","server":"upstream"}'
    t_run 0 sbd_apply sbd_resolver_default strategy prefer_ipv6
    jq '.route.default_domain_resolver={server:"system",strategy:"ipv4_only"} | .dns.reverse_mapping=true | .route.rules=[{domain_suffix:["keep.example"],action:"route",outbound:"direct"}]' "$SBD_CONFIG" > "$CASE_TMP/extra.json" || exit 1
    cp "$CASE_TMP/extra.json" "$SBD_CONFIG" || exit 1
    t_entry_save
    t_run 0 sbd_apply sbd_resolver_switch https://8.8.8.8/dns-query
    t_assert '只保留所选上游并保留非 DNS 配置' python3 - "$ENTRY_SAVED/config" "$SBD_CONFIG" <<'PY'
import json, sys
old, new = [json.load(open(path)) for path in sys.argv[1:]]
assert [server['tag'] for server in new['dns']['servers']] == ['google']
assert new['dns']['servers'][0]['server'] == '8.8.8.8'
assert new['dns'].get('rules', []) == []
assert new['dns']['strategy'] == 'prefer_ipv6' and new['dns']['reverse_mapping']
assert new['route']['default_domain_resolver'] == {'server': new['dns']['final'], 'strategy': 'ipv4_only'}
def normalized(rules):
    result = []
    for rule in rules:
        item = {k: v for k, v in rule.items() if not (k == 'action' and v == 'route')}
        for key in ('domain', 'domain_suffix', 'domain_keyword'):
            if isinstance(item.get(key), list) and len(item[key]) == 1:
                item[key] = item[key][0]
        result.append(item)
    return result
assert normalized(new['route'].get('rules', [])) == normalized(old['route'].get('rules', []))
old_ntp, new_ntp = dict(old['ntp']), dict(new['ntp'])
assert old_ntp.pop('domain_resolver') == 'system'
assert new_ntp.pop('domain_resolver') == new['dns']['final']
assert old_ntp == new_ntp
for key in ('inbounds', 'outbounds', 'experimental'):
    assert old.get(key) == new.get(key), key
PY
    t_assert 'DNS 托管登记只保留所选上游' python3 - "$SBD_REGISTRY" <<'PY'
import json, sys
new = json.load(open(sys.argv[1]))
assert [record['id'] for record in new['policy'].get('dns_servers', [])] == ['google']
assert new['policy'].get('dns_rules', []) == []
PY
    t_assert '切换 DNS 不修改客户端导出' sbd_tree_compare "$ENTRY_SAVED/exports" "$SBD_EXPORTS"
}
fixed_tag_collision() {
    t_policy_seed
    t_run 0 sbd_apply sbd_resolver_server add alidns '{"type":"udp","tag":"alidns","server":"192.0.2.53","server_port":53}'
    t_run 0 sbd_apply sbd_resolver_switch https://223.5.5.5/dns-query
    t_assert '固定 tag 冲突时预设直接替换' jq -e '.dns.servers|length==1 and (.[0]|.tag=="alidns" and .type=="https" and .server=="223.5.5.5")' "$SBD_CONFIG"
    t_assert '托管登记同步为预设' jq -e '(.policy.dns_servers|map(.id))==["alidns"] and (.policy.dns_servers[0].expected.type=="https")' "$SBD_REGISTRY"
    jq '(.dns.servers[]|select(.tag=="system"))={type:"udp",tag:"system",server:"192.0.2.55",server_port:53}' "$SBD_CONFIG" > "$CASE_TMP/config" || exit 1
    cp "$CASE_TMP/config" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_apply sbd_resolver_switch local
    t_assert 'system tag 冲突时恢复 local' jq -e '.dns.servers==[{"type":"local","tag":"system"}]' "$SBD_CONFIG"
}
no_implicit_race() {
    t_policy_seed
    t_assert '初始配置仅为系统 DNS，没有竞速规则' jq -e '.dns.final=="system" and (.dns.servers|length==1) and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_resolver_switch https://1.1.1.1/dns-query
    t_assert '预设切换只保留所选且不生成竞速' jq -e '.dns.final=="cloudflare" and (.dns.servers|map(.tag)==["cloudflare"]) and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_resolver_switch https://8.8.8.8/dns-query
    t_assert '反复切换仍只保留所选且无竞速' jq -e '.dns.final=="google" and (.dns.servers|map(.tag)==["google"]) and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_policy_rule dns_rules add '' '{"domain_suffix":["example.com"],"action":"route","server":"google"}'
    t_run 0 sbd_apply sbd_resolver_switch https://1.12.12.12/dns-query
    t_assert '预设切换清空旧 DNS 规则' jq -e '.dns.final=="dnspod" and (.dns.servers|map(.tag)==["dnspod"]) and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
}
preset_cleanup() {
    t_policy_seed
    t_run 0 sbd_apply sbd_resolver_server add manual '{"type":"udp","tag":"manual","server":"192.0.2.53","server_port":53}'
    t_run 0 sbd_apply sbd_resolver_switch https://223.5.5.5/dns-query
    t_assert '手动新增但未引用的 DNS 同样按 tag 清理' jq -e '.dns.servers|map(.tag)==["alidns"]' "$SBD_CONFIG"
    t_assert '手动 DNS 的托管登记同步清理' jq -e 'all(.policy.dns_servers[]; .id!="manual")' "$SBD_REGISTRY"
    t_run 0 sbd_apply sbd_resolver_server add quad9 '{"type":"udp","tag":"quad9","server":"192.0.2.54","server_port":53}'
    t_run 0 sbd_apply sbd_policy_rule dns_rules add '' '{"domain":"keep.example","action":"route","server":"quad9"}'
    t_run 0 sbd_apply sbd_resolver_switch https://1.1.1.1/dns-query
    t_assert '被规则引用的上游也清空，只保留所选' jq -e '(.dns.servers|map(.tag)==["cloudflare"]) and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
    t_assert '托管登记只保留所选上游和空 DNS 规则' jq -e '(.policy.dns_servers|map(.id))==["cloudflare"] and ((.policy.dns_rules // [])|length==0)' "$SBD_REGISTRY"
}
menu_flow() {
    t_policy_seed
    t_run 0 sbd_resolver_menu <<< $'4\n0'
    t_contains "$CASE_TMP/output" '当前 DNS: https://1.1.1.1/dns-query'
    t_absent "$CASE_TMP/output" '[y/N]'
    t_entry_save
    t_run 0 sbd_resolver_menu <<< $'4\n0'
    t_contains "$CASE_TMP/output" '无需修改'
    t_entry_unchanged
    t_absent "$CASE_TMP/output" '恢复默认 DoH 竞速'
    t_absent "$CASE_TMP/output" 'DNS 上游 tag'
    t_absent "$CASE_TMP/output" 'TLS SNI'
    t_absent "$CASE_TMP/output" '上游连接方式'
    t_run 0 sbd_resolver_menu <<< $'6\nbad/path\nhttps://dns.google/dns-query\nhttps://223.5.5.5/dns-query，https://8.8.8.8/dns-query\n7\n3\n0'
    t_absent "$CASE_TMP/output" '[y/N]'
    t_contains "$CASE_TMP/output" '域名 DoH 无法解析自身域名'
    t_contains "$CASE_TMP/output" '当前 DNS: https://223.5.5.5/dns-query, https://8.8.8.8/dns-query'
    t_assert '自定义菜单只保留 custom_dnsNN' jq -e '.dns.servers|map(.tag)==["custom_dns01","custom_dns02"]' "$SBD_CONFIG"
    t_contains "$CASE_TMP/output" '解析策略: IPv6 优先'
    t_assert '首页简易入口实际提交解析策略' jq -e '.dns.strategy=="prefer_ipv6"' "$SBD_CONFIG"
    t_run 0 sbd_resolver_menu <<< $'8\n0'
    t_absent "$CASE_TMP/output" 'DNS 高级设置'
    t_contains "$CASE_TMP/output" '"default_domain_resolver"'
    t_entry_save
    t_run 0 sbd_resolver_menu <<< $'2\n\n0'
    t_contains "$CASE_TMP/output" '清除原有自定义 DNS 上游和规则？ [y/N]'
    t_entry_unchanged
    t_run 0 sbd_resolver_menu <<< $'2\nY\n0'
    t_assert '确认后替换自定义上游' jq -e '.dns.final=="alidns"' "$SBD_CONFIG"
}
state_failure() {
    t_policy_seed
    t_entry_save
    mv() {
        if [[ "${!#}" = "$SBD_STATE" && ! -e "$CASE_TMP/failed" ]]; then : > "$CASE_TMP/failed"; return 1; fi
        command mv "$@"
    }
    t_run 1 sbd_resolver_menu <<< $'2\n0'
    t_assert '到达 state 提交失败边界' test -e "$CASE_TMP/failed"
    t_absent "$CASE_TMP/output" '[成功]'
    t_entry_unchanged
}
activation_failure() {
    t_policy_seed
    t_entry_save
    sbd_service_state() { printf 'running\n'; }
    sbd_service_restore() {
        if [[ ! -e "$CASE_TMP/failed" ]]; then : > "$CASE_TMP/failed"; _error '模拟服务启动失败'; return 1; fi
    }
    t_run 1 sbd_resolver_menu <<< $'4\n0'
    t_assert '到达服务激活失败边界' test -e "$CASE_TMP/failed"
    t_absent "$CASE_TMP/output" '[成功]'
    t_entry_unchanged
}
conditional_resolve_rule() {
    t_policy_seed
    jq '.route.rules=[{domain_suffix:[".example.com"],action:"resolve"},{network:"udp",action:"resolve"}]' "$SBD_CONFIG" > "$CASE_TMP/config" || exit 1
    cp "$CASE_TMP/config" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_apply sbd_resolver_switch 'https://8.8.8.8/dns-query,https://1.1.1.1/dns-query'
    t_assert '条件性 resolve 不算全局规则，仍补默认 resolve' jq -e '[.route.rules[]|select(.action=="resolve" and (keys|length)==1)]|length==1' "$SBD_CONFIG"
    t_assert '条件性 resolve 规则全部保留' jq -e '[.route.rules[]|select(.action=="resolve")]|length==3' "$SBD_CONFIG"
    jq '.route.rules=[.route.rules[]|select(.action!="resolve" or (keys|length)>1)]' "$SBD_CONFIG" > "$CASE_TMP/no-global" || exit 1
    cp "$CASE_TMP/no-global" "$SBD_CONFIG" || exit 1
    summary=$(python3 "$SBD_APP/support/dns_settings.py" summary "$SBD_CONFIG") || exit 1
    case "$summary" in
        *'仅 DNS 查询'*) ;;
        *) printf 'summary 把条件性 resolve 当成全局规则: %s\n' "$summary"; exit 1 ;;
    esac
}
resolve_order_contract() {
    t_seed
    t_assert '起始没有路由规则' jq -e '(.route.rules // [])|length==0' "$SBD_CONFIG"
    t_patch_config '.route.rules=[{action:"route",outbound:"direct"},{action:"resolve"}]'
    t_run 0 sbd_apply sbd_resolver_switch 'https://8.8.8.8/dns-query,https://1.1.1.1/dns-query'
    t_assert '全局 resolve 被插到最终动作之前' jq -e '.route.rules[0]|.action=="resolve" and (keys|length)==1' "$SBD_CONFIG"
    t_assert '原有最终动作被保留在 resolve 之后' jq -e '.route.rules[1]|(.action // "route")=="route" and .outbound=="direct"' "$SBD_CONFIG"
    t_assert '原有的无条件 resolve 仍在末尾' jq -e '.route.rules[2].action=="resolve"' "$SBD_CONFIG"
    summary=$(python3 "$SBD_APP/support/dns_settings.py" summary "$SBD_CONFIG") || exit 1
    case "$summary" in
        *'开启'*) ;;
        *) printf 'summary 未识别插到最前的全局 resolve: %s\n' "$summary"; exit 1 ;;
    esac
    # 再让无条件的最终动作跑到最前面，被它挡住的 resolve 不算有效
    t_patch_config '.route.rules = [{action:"route",outbound:"direct"}] + .route.rules'
    summary=$(python3 "$SBD_APP/support/dns_settings.py" summary "$SBD_CONFIG") || exit 1
    case "$summary" in
        *'仅 DNS 查询'*) ;;
        *) printf 'summary 忽略了最终动作对 resolve 的阻断: %s\n' "$summary"; exit 1 ;;
    esac
}
t_case 'DNS 完整地址解析、IPv6/自定义端口/path 与错误拒绝' address_parser
t_case '四种 IP DoH 预设原生校验、只保留所选与反复切换复用' presets_and_reuse
t_case '自定义模式只接受 IP DoH 并拒绝域名 DoH' custom_validation
t_case '自定义模式仅保留 custom_dnsNN 并生成竞速与兜底预请求' custom_mode
t_case '切换只保留所选上游并保留非 DNS 配置' preserve_config
t_case '固定 tag 冲突时预设直接替换' fixed_tag_collision
t_case '预设切换不生成竞速并清空旧 DNS 规则' no_implicit_race
t_case '条件性 resolve 规则不当作全局规则，summary 口径一致' conditional_resolve_rule
t_case '全局 resolve 必须排在无条件的最终动作之前' resolve_order_contract
t_case '内置预设清空所有其他上游和 DNS 规则' preset_cleanup
t_case '首页预设、自定义/策略/查看配置实际导航提交' menu_flow
t_case 'state 提交失败整组回滚且不假报成功' state_failure
t_case '运行中服务激活失败恢复旧配置与管理事实' activation_failure
t_finish
