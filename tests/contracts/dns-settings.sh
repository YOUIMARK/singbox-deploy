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
    t_assert '旧域名预设原地迁移为 IP DoH' jq -e '.dns.servers|map(.tag)==["cloudflare"] and (.[0]|.server=="1.1.1.1" and (.domain_resolver|not))' "$SBD_CONFIG"
}
custom_types() {
    t_policy_seed
    local address
    for address in 1.1.1.1 'udp://[2001:db8::53]:5353' tcp://1.1.1.1:5353 tls://cloudflare-dns.com quic://dns.example.com https://dns.example.com:8443/resolve; do
        t_run 0 sbd_apply sbd_resolver_switch "$address"
    done
    t_assert 'DoH 自定义端口与路径保留' jq -e '.dns.final as $tag|.dns.servers[]|select(.tag==$tag)|.server_port==8443 and .path=="/resolve"' "$SBD_CONFIG"
}
preserve_config() {
    t_policy_seed
    t_policy_udp
    t_run 0 sbd_apply sbd_policy_rule dns_rules add '' '{"domain_suffix":["example.com"],"action":"route","server":"upstream"}'
    t_run 0 sbd_apply sbd_resolver_default strategy prefer_ipv6
    jq '.route.default_domain_resolver={server:"system",strategy:"ipv4_only"} | .dns.reverse_mapping=true' "$SBD_CONFIG" > "$CASE_TMP/extra.json" || exit 1
    cp "$CASE_TMP/extra.json" "$SBD_CONFIG" || exit 1
    t_entry_save
    t_run 0 sbd_apply sbd_resolver_switch https://8.8.8.8/dns-query
    t_assert '旧服务器、DNS/route 规则和高级字段不丢失' python3 - "$ENTRY_SAVED/config" "$SBD_CONFIG" <<'PY'
import json, sys
old, new = [json.load(open(path)) for path in sys.argv[1:]]
for server in old['dns']['servers']:
    if server['tag'] == 'system':
        assert all(item['tag'] != 'system' for item in new['dns']['servers'])
        continue
    assert server in new['dns']['servers']
assert new['dns']['rules'] == old['dns']['rules']
assert new['dns']['strategy'] == 'prefer_ipv6' and new['dns']['reverse_mapping']
assert new['route']['default_domain_resolver'] == {'server': new['dns']['final'], 'strategy': 'ipv4_only'}
old_ntp, new_ntp = dict(old['ntp']), dict(new['ntp'])
assert old_ntp.pop('domain_resolver') == 'system'
assert new_ntp.pop('domain_resolver') == new['dns']['final']
assert old_ntp == new_ntp
for key in ('inbounds', 'outbounds', 'experimental'):
    assert old.get(key) == new.get(key), key
PY
    t_assert '旧托管规则和上游登记不变' python3 - "$ENTRY_SAVED/registry" "$SBD_REGISTRY" <<'PY'
import json, sys
old, new = [json.load(open(path)) for path in sys.argv[1:]]
for area, records in old['policy'].items():
    for record in records:
        if area == 'dns_servers' and record['id'] == 'system':
            continue
        assert record in new['policy'][area]
PY
    t_assert '切换 DNS 不修改客户端导出' sbd_tree_compare "$ENTRY_SAVED/exports" "$SBD_EXPORTS"
}
fixed_tag_collision() {
    t_policy_seed
    t_run 0 sbd_apply sbd_resolver_server add alidns '{"type":"udp","tag":"alidns","server":"192.0.2.53","server_port":53}'
    t_entry_save
    t_run 1 sbd_apply sbd_resolver_switch https://223.5.5.5/dns-query
    t_contains "$CASE_TMP/output" '预设 tag alidns 已被不同配置占用'
    t_entry_unchanged
    t_run 0 sbd_apply sbd_resolver_server delete alidns
    jq '.dns.servers += [{type:"udp",tag:"google",server:"192.0.2.54",server_port:53}]' "$SBD_CONFIG" > "$CASE_TMP/config" || exit 1
    cp "$CASE_TMP/config" "$SBD_CONFIG" || exit 1
    t_entry_save
    t_run 1 sbd_apply sbd_resolver_switch https://8.8.8.8/dns-query
    t_contains "$CASE_TMP/output" '预设 tag google 已被不同配置占用'
    t_entry_unchanged
    jq '(.dns.servers[]|select(.tag=="system"))={type:"udp",tag:"system",server:"192.0.2.55",server_port:53}' "$SBD_CONFIG" > "$CASE_TMP/config" || exit 1
    cp "$CASE_TMP/config" "$SBD_CONFIG" || exit 1
    t_entry_save
    t_run 1 sbd_apply sbd_resolver_switch local
    t_contains "$CASE_TMP/output" '预设 tag system 已被不同配置占用'
    t_entry_unchanged
}
no_implicit_race() {
    t_policy_seed
    t_assert '初始配置仅为系统 DNS，没有竞速规则' jq -e '.dns.final=="system" and (.dns.servers|length==1) and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_resolver_switch https://1.1.1.1/dns-query
    t_run 0 sbd_apply sbd_resolver_switch https://8.8.8.8/dns-query
    t_assert '添加多个预设只切换默认 DNS，不自动生成 evaluate/respond 竞速' jq -e '.dns.final=="google" and ((.dns.rules // [])|length==0)' "$SBD_CONFIG"
    local cloudflare
    cloudflare='{"type":"https","tag":"cloudflare","server":"1.1.1.1","server_port":443,"path":"/dns-query","tls":{"enabled":true,"server_name":"1.1.1.1"}}'
    t_run 0 sbd_apply sbd_resolver_server add cloudflare "$cloudflare"
    # 用户手工维护的竞速组：直接按 evaluate/respond 写入，不由切换生成。
    local index value request
    local -a rules
    mapfile -t rules < <(jq -cn '
        ["cloudflare","google"] as $servers |
        ($servers | to_entries | map({domain_suffix:["example.com"],action:"evaluate",server:.value,tag:("keep.race."+(.key|tostring))}))
        + ($servers | to_entries | map({domain_suffix:["example.com"],action:"respond",match_response:("keep.race."+(.key|tostring)),response_rcode:"NOERROR",race:true}))
        | .[]') || exit 1
    index=0
    for value in "${rules[@]}"; do
        request=$(jq -n --arg id "keep.race.rule.$index" --arg group keep.race --argjson value "$value" \
            '{area:"dns_rules",action:"add",id:$id,group:$group,value:$value}') || exit 1
        t_run 0 sbd_apply sbd_policy_edit "$request"
        index=$((index + 1))
    done
    t_run 0 sbd_apply sbd_resolver_switch https://1.12.12.12/dns-query
    t_assert '用户手工创建的竞速仍保留且不改写 tag' jq -e '.dns.final=="dnspod" and (.dns.rules|length==4) and .dns.rules[0].server=="cloudflare" and .dns.rules[1].server=="google" and .dns.rules[2].match_response=="keep.race.0" and .dns.rules[3].match_response=="keep.race.1" and .dns.rules[2].response_rcode=="NOERROR" and .dns.rules[2].race and .dns.rules[3].race' "$SBD_CONFIG"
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
    t_assert '被规则引用的上游保留，未选中的已登记上游清理' jq -e '(.dns.servers|map(.tag)==["quad9","cloudflare"]) and .dns.rules[0].server=="quad9"' "$SBD_CONFIG"
    t_assert '清理的已登记上游同步移除托管登记' jq -e 'all(.policy.dns_servers[]; .id!="alidns")' "$SBD_REGISTRY"
}
menu_flow() {
    t_policy_seed
    t_run 0 sbd_resolver_menu <<< $'6\n1.1.1.1；8.8.8.8\n\n0'
    t_contains "$CASE_TMP/output" '只支持单个 DNS 地址'
    t_assert '自定义 DNS 拒绝中文分号分隔的多地址' jq -e '.dns.servers|map(.tag)==["system"]' "$SBD_CONFIG"
    t_run 0 sbd_resolver_menu <<< $'4\ny\n0'
    t_contains "$CASE_TMP/output" '当前 DNS: https://1.1.1.1/dns-query'
    t_absent "$CASE_TMP/output" '恢复默认 DoH 竞速'
    t_absent "$CASE_TMP/output" 'DNS 上游 tag'
    t_absent "$CASE_TMP/output" 'TLS SNI'
    t_absent "$CASE_TMP/output" '上游连接方式'
    t_run 0 sbd_resolver_menu <<< $'6\nbad/path\nhttps://dns.google:8443/custom\ny\n7\n3\ny\n0'
    t_contains "$CASE_TMP/output" '当前 DNS: https://dns.google:8443/custom'
    t_contains "$CASE_TMP/output" '解析策略: IPv6 优先'
    t_assert '首页简易入口实际提交解析策略' jq -e '.dns.strategy=="prefer_ipv6"' "$SBD_CONFIG"
    t_run 0 sbd_resolver_menu <<< $'8\n0'
    t_absent "$CASE_TMP/output" 'DNS 高级设置'
    t_contains "$CASE_TMP/output" '"default_domain_resolver"'
}
state_failure() {
    t_policy_seed
    t_entry_save
    mv() {
        if [[ "${!#}" = "$SBD_STATE" && ! -e "$CASE_TMP/failed" ]]; then : > "$CASE_TMP/failed"; return 1; fi
        command mv "$@"
    }
    t_run 1 sbd_resolver_menu <<< $'2\ny\n0'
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
    t_run 1 sbd_resolver_menu <<< $'4\ny\n0'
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
manual_unused_server() {
    t_seed
    t_patch_config '.dns.servers += [{type:"tcp",tag:"manual-unused",server:"192.0.2.53"}]'
    t_run 0 sbd_apply sbd_resolver_switch https://1.1.1.1/dns-query
    t_assert '自动检测手工上游后切换预设不清理用户备用上游' jq -e 'any(.dns.servers[]; .tag=="manual-unused" and .server=="192.0.2.53")' "$SBD_CONFIG"
}
t_case '自动同步不扩大手工 DNS 上游清理范围' manual_unused_server
t_case 'DNS 完整地址解析、IPv6/自定义端口/path 与错误拒绝' address_parser
t_case '四种 IP DoH 预设原生校验、替代 local 与反复切换复用' presets_and_reuse
t_case '六种自定义协议可真正提交并保留端口和 path' custom_types
t_case '切换保留规则/上游/策略/拨号解析器选项/导出与托管事实' preserve_config
t_case '固定 tag 被托管或自定义不同配置占用时失败并保留旧事实' fixed_tag_collision
t_case '默认与预设切换不启用竞速，显式竞速组仍保留' no_implicit_race
t_case '条件性 resolve 规则不当作全局规则，summary 口径一致' conditional_resolve_rule
t_case '全局 resolve 必须排在无条件的最终动作之前' resolve_order_contract
t_case '内置预设按 tag 清理并保留被引用上游' preset_cleanup
t_case '首页预设、自定义/策略/查看配置实际导航提交' menu_flow
t_case 'state 提交失败整组回滚且不假报成功' state_failure
t_case '运行中服务激活失败恢复旧配置与管理事实' activation_failure
t_finish
