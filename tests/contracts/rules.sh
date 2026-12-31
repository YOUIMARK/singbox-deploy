#!/usr/bin/env bash
# shellcheck disable=SC2016
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/policy.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/peers.sh"

url_validation() {
    t_run 0 sbd_rule_url 'https://example.com/geosite-cn.srs'
    t_run 1 sbd_rule_url 'http://example.com/geosite-cn.srs'
    t_run 1 sbd_rule_url 'bad/path'
    export PYTHONOPTIMIZE=1
    t_run 1 sbd_rule_url 'https://example.com:0/geosite-cn.srs'
}
batch_rollback() {
    local entries bad
    t_policy_seed
    t_entry_save
    entries=$(jq -cn --arg file "$ROOT/tests/fixtures/rule-set-domains.json" '
        [{tag:"local-set",value:{type:"local",path:$file}},
         {tag:"remote-set",value:{type:"remote",url:"https://example.org/ok.srs",format:"binary"}}]') || exit 1
    for bad in '.[1].tag="local-set"' '.[1].value.tag="other"' '.[1].value.tag=false' \
        '.[1].value.url="https://a.invalid/\nhttps://b.invalid/"'; do
        t_run 1 sbd_apply sbd_rule_sets_add "$(jq -c "$bad" <<< "$entries")"
        t_entry_unchanged
        if [[ -d "$SBD_ASSET_DIR/rule-sets" ]]; then
            t_assert '批次失败回收已编译材料' test -z "$(find "$SBD_ASSET_DIR/rule-sets" -mindepth 1 -type d)"
        fi
    done
    t_run 0 sbd_apply sbd_rule_sets_add "$entries"
    t_assert '本地和远端规则集共用提交顺序' jq -e '
        [.policy.rule_sets[].id]==["local-set","remote-set"] and
        (.policy.rule_sets[0].directory | length>0) and .policy.rule_sets[1].directory==""' "$SBD_REGISTRY"
    t_run 0 sbd_apply sbd_policy_begin
}
remote_compat() {
    local value='{"type":"remote","tag":null,"url":"https://example.org/a.srs","format":"binary"}'
    t_policy_seed
    jq '.experimental=null' "$SBD_CONFIG" > "$CASE_TMP/input" && cp "$CASE_TMP/input" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_apply sbd_rule_set add custom "$value"
    t_assert '空 tag 沿用请求标识，空 experimental 补齐默认缓存' jq -e '
        .route.rule_set[0].tag=="custom" and .experimental.cache_file.enabled==true' "$SBD_CONFIG"
    jq '.experimental.cache_file={enabled:false,path:"manual.db"}' "$SBD_CONFIG" > "$CASE_TMP/input" &&
        cp "$CASE_TMP/input" "$SBD_CONFIG" || exit 1
    value=$(jq -c '.http_client={version:1} | .url="https://example.org/b.srs"' <<< "$value") || exit 1
    t_run 0 sbd_apply sbd_rule_set replace custom "$value"
    t_assert '替换保留显式 HTTP client 和停用的自定义缓存' jq -e '
        .route.rule_set[0].http_client.version==1 and .route.rule_set[0].url=="https://example.org/b.srs" and
        .experimental.cache_file.path=="manual.db" and .experimental.cache_file.enabled!=true' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_policy_begin
}
local_contract() {
    t_policy_seed
    t_policy_local
    local path
    path=$(jq -r '.route.rule_set[0].path' "$SBD_CONFIG") || exit 1
    # 官方 format 对 .srs 扩展名省略可推导的 format。
    t_assert '源文件编译为原生本地 SRS' jq -e '.route.rule_set[0]|.type=="local" and (.format // "binary")=="binary" and (.path|endswith(".srs"))' "$SBD_CONFIG"
    t_assert '源 JSON 保留原始版本' jq -e '.version==1' "${path%/*}/source.json"
    t_run 0 "$SBD_BINARY" rule-set decompile -o "$CASE_TMP/decoded.json" "$path"
    t_assert '实际规则集内容被核心解析' jq -e '.rules[0].domain_suffix|index("example.com")!=null' "$CASE_TMP/decoded.json"
    t_assert '外部源文件没有被改写' cmp -s "$ROOT/tests/fixtures/rule-set-domains.json" "${path%/*}/source.json"
    t_run 0 sbd_apply sbd_policy_begin
}
binary_contract() {
    t_policy_seed
    "$SBD_BINARY" rule-set compile -o "$CASE_TMP/input.srs" "$ROOT/tests/fixtures/rule-set-ips.json" || exit 1
    local value
    value=$(jq -n --arg path "$CASE_TMP/input.srs" '{type:"local",tag:"ips",format:"binary",path:$path}') || exit 1
    t_run 0 sbd_apply sbd_rule_set add ips "$value"
    t_assert '输入 SRS 通过真实解析后保留原字节' cmp -s "$CASE_TMP/input.srs" "$(jq -r '.route.rule_set[0].path' "$SBD_CONFIG")"
}
invalid_contract() {
    t_policy_seed
    cp "$SBD_CONFIG" "$CASE_TMP/old-config" || exit 1
    printf 'not a rule-set' > "$CASE_TMP/bad.srs" || exit 1
    local value
    value=$(jq -n --arg path "$CASE_TMP/bad.srs" '{type:"local",tag:"broken",format:"binary",path:$path}') || exit 1
    t_run 1 sbd_apply sbd_rule_set add broken "$value"
    t_assert '配置原字节保留' cmp -s "$SBD_CONFIG" "$CASE_TMP/old-config"
    t_assert '坏 SRS 候选材料已回收' test -z "$(find "$SBD_ASSET_DIR/rule-sets" -mindepth 1 -maxdepth 1 -type d)"
    value=$(jq -n --arg path "$CASE_TMP/bad.srs" '{type:"local",tag:"broken",format:"source",path:$path}') || exit 1
    t_run 1 sbd_apply sbd_rule_set add broken "$value"
    t_assert '源规则失败后配置原字节保留' cmp -s "$SBD_CONFIG" "$CASE_TMP/old-config"
}
route_contract() {
    t_policy_seed
    local rule id
    rule=$(cat "$ROOT/tests/fixtures/route-policy.json") || exit 1
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' "$rule" 0
    id=$(t_policy_id route_rules) || exit 1
    t_assert '管理 ID 不污染原生规则字段' jq -e '.route.rules[0]|(has("id") or has("managed") or has("tag"))|not' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_policy_rule route_rules replace "$id" '{"domain_suffix":["example.org"],"action":"reject"}'
    t_assert '替换后仍是同一管理 ID' test "$(t_policy_id route_rules)" = "$id"
    t_assert '动作写入实际配置' jq -e '.route.rules[0].action=="reject"' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_policy_rule route_rules delete "$id"
    t_assert '规则和关联一起删除' jq -e '(.route.rules // [])==[]' "$SBD_CONFIG"
}
inline_contract() {
    t_policy_seed
    t_run 0 sbd_apply sbd_rule_set add inline-domains '{"tag":"inline-domains","rules":[{"domain_suffix":"example.com"}]}'
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"rule_set":"inline-domains","action":"route","outbound":"direct"}'
    t_assert '官方可省略 type 的 inline 仍可管理' jq -e '.route.rule_set[0]|(.type // "inline")=="inline" and .rules[0].domain_suffix=="example.com"' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_policy_rule route_rules delete "$(t_policy_id route_rules)"
    t_run 0 sbd_apply sbd_rule_set delete inline-domains
    t_assert 'inline 不创建文件材料' test ! -e "$SBD_ASSET_DIR/rule-sets"
}
route_input_contract() {
    t_run 0 sbd_route_custom_parse 'Example.COM, 1.2.3.4, 2001:db8::/32, example.com'
    t_assert '域名归一化、裸 IP 补全前缀并去重' jq -e '
        .=={domain_suffix:["example.com"],ip_cidr:["1.2.3.4/32","2001:db8::/32"]}' "$CASE_TMP/output"
    t_run 1 sbd_route_custom_parse 'https://example.com/path'
    t_run 1 sbd_route_custom_parse '*.example.com'
    t_run 1 sbd_route_custom_parse '   '
}
menu_add_remote() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'6\n2\nhttps://example.com/geosite-cn.srs\n\n0'
    t_contains "$CASE_TMP/output" '规则集 geosite-cn 已添加'
    t_assert '菜单添加远端规则集并写显式 HTTP client' jq -e '.route.rule_set[0] | .type=="remote" and .tag=="geosite-cn" and (.format // "binary")=="binary" and .url=="https://example.com/geosite-cn.srs" and .update_interval=="24h0m0s" and .http_client=={version:2}' "$SBD_CONFIG"
    t_assert '远端规则集启用核心缓存' jq -e '.experimental.cache_file.enabled==true and (.experimental.cache_file.path|endswith("/cache.db"))' "$SBD_CONFIG"
    t_assert '规则集归属登记到 registry' jq -e '.policy.rule_sets[0].id=="geosite-cn"' "$SBD_REGISTRY"
    t_run 0 sbd_rules_menu <<< $'5\n0'
    t_contains "$CASE_TMP/output" 'geosite-cn  remote binary'
}
menu_add_remote_default_exclamation() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'6\n2\nhttps://example.com/geosite/category-ai-!cn.srs\n\n0'
    t_contains "$CASE_TMP/output" '规则集 category-ai-!cn 已添加'
    t_assert '自定义链接默认名称保留感叹号' jq -e '
        .route.rule_set[0] | .tag=="category-ai-!cn"
        and .url=="https://example.com/geosite/category-ai-!cn.srs"' "$SBD_CONFIG"
}
menu_add_preset() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'6\n1\n4\n0'
    t_contains "$CASE_TMP/output" '规则集 geosite-cn 已添加'
    t_assert '预设目录写入 MetaCubeX 规则集地址' jq -e '.route.rule_set[0] | .tag=="geosite-cn" and .url=="https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cn.srs" and (.format // "binary")=="binary" and .update_interval=="24h0m0s"' "$SBD_CONFIG"
    t_assert '目录中的规则统一来自 MetaCubeX' jq -e '
        all(.[]; .url | startswith("https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/"))' <<< "$(sbd_rule_catalog)"
}
menu_add_named_preset() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'6\n4\nGEOSITE:OpenAI, github, openai\n0'
    t_contains "$CASE_TMP/output" '规则集 geosite-openai, geosite-github 已添加'
    t_assert '预设名称映射到 MetaCubeX 并去重' jq -e '
        [.route.rule_set[] | {tag,url,format:(.format // "binary"),update_interval,http_client}] == [
          {tag:"geosite-openai",url:"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/openai.srs",format:"binary",update_interval:"24h0m0s",http_client:{version:2}},
          {tag:"geosite-github",url:"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/github.srs",format:"binary",update_interval:"24h0m0s",http_client:{version:2}}
        ]' "$SBD_CONFIG"
    t_assert '预设名称逐条登记归属' jq -e '[.policy.rule_sets[].id]==["geosite-openai","geosite-github"]' "$SBD_REGISTRY"
    t_assert '预设名称共用核心缓存' jq -e '.experimental.cache_file.enabled==true and (.route.rule_set|length)==2' "$SBD_CONFIG"
}
menu_add_named_preset_exclamation() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'6\n4\ncategory-ai-!cn\n0'
    t_contains "$CASE_TMP/output" '规则集 geosite-category-ai-!cn 已添加'
    t_assert '预设名称中的感叹号保留到 tag 与地址' jq -e '
        .route.rule_set[0] | .tag=="geosite-category-ai-!cn"
        and .url=="https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/category-ai-!cn.srs"' "$SBD_CONFIG"
    t_assert '感叹号规则集登记为同一标识' jq -e '.policy.rule_sets[0].id=="geosite-category-ai-!cn"' "$SBD_REGISTRY"
}
menu_add_geoip_preset() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'6\n5\nGEOIP:CN, private, cn\n0'
    t_contains "$CASE_TMP/output" '规则集 geoip-cn, geoip-private 已添加'
    t_assert 'GeoIP 预设映射到 MetaCubeX 并去重' jq -e '
        [.route.rule_set[] | {tag,url,format:(.format // "binary"),update_interval,http_client}] == [
          {tag:"geoip-cn",url:"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/cn.srs",format:"binary",update_interval:"24h0m0s",http_client:{version:2}},
          {tag:"geoip-private",url:"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/private.srs",format:"binary",update_interval:"24h0m0s",http_client:{version:2}}
        ]' "$SBD_CONFIG"
    t_assert 'GeoIP 预设名称逐条登记归属' jq -e '[.policy.rule_sets[].id]==["geoip-cn","geoip-private"]' "$SBD_REGISTRY"
}
menu_delete_referenced() {
    t_policy_seed
    t_run 0 sbd_apply sbd_rule_set add inline-domains '{"tag":"inline-domains","rules":[{"domain_suffix":"example.com"}]}'
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"rule_set":"inline-domains","action":"reject"}'
    t_entry_save
    t_run 0 sbd_rules_menu <<< $'7\n1\n0'
    t_contains "$CASE_TMP/output" '仍有 1 条路由/DNS 规则引用 inline-domains'
    t_entry_unchanged
    t_run 0 sbd_apply sbd_policy_rule route_rules delete "$(t_policy_id route_rules)"
    t_run 0 sbd_rules_menu <<< $'7\n1\n0'
    t_contains "$CASE_TMP/output" '规则集 inline-domains 已删除'
    t_assert '删除后不再保留原生规则集' jq -e '(.route.rule_set // [])==[]' "$SBD_CONFIG"
}
menu_add_route_rule_set() {
    t_policy_seed
    t_run 0 sbd_apply sbd_rule_set add inline-managed '{"tag":"inline-managed","rules":[{"domain_suffix":"managed.example"}]}'
    t_patch_config '.route.rule_set = ((.route.rule_set // []) + [{type:"inline",tag:"inline-manual",rules:[{domain_suffix:"manual.example"}]}])'
    t_run 0 sbd_rules_menu <<< $'2\n1\n1,2\n1\ny\n0'
    t_contains "$CASE_TMP/output" '[2] 添加路由规则'
    t_contains "$CASE_TMP/output" '路由规则已添加'
    t_assert '脚本与手工规则集都出现在选择列表并可多选引用' jq -e '
        .route.rules[-1] == {rule_set:["inline-managed","inline-manual"],outbound:"direct"}' "$SBD_CONFIG"
    t_assert '新路由规则登记为脚本托管' jq -e --slurpfile config "$SBD_CONFIG" '
        .policy.route_rules[-1].index == (($config[0].route.rules|length)-1)
        and .policy.route_rules[-1].expected.rule_set == ["inline-managed","inline-manual"]' "$SBD_REGISTRY"
}
menu_add_route_custom() {
    t_policy_seed
    t_run 0 sbd_rules_menu <<< $'2\n2\nExample.COM, 1.2.3.0/24\n2\ny\n0'
    t_contains "$CASE_TMP/output" '[3] 自定义出站'
    t_contains "$CASE_TMP/output" '路由规则已添加'
    t_assert '域名与 CIDR 用逻辑 OR，拒绝动作为 drop' jq -e '
        .route.rules[-1] == {
          type:"logical",mode:"or",
          rules:[
            {domain_suffix:"example.com"},
            {ip_cidr:"1.2.3.0/24"}
          ],
          action:"reject",method:"drop"
        }' "$SBD_CONFIG"
}
menu_add_route_inbound() {
    t_policy_seed
    t_patch_config '.inbounds=[
        {type:"mixed",tag:"mixed-in",listen:"127.0.0.1",listen_port:2080},
        {type:"mixed",tag:"mixed-in-2",listen:"127.0.0.1",listen_port:2081}
      ]'
    t_run 0 sbd_rules_menu <<< $'2\n3\n1,2\n1\ny\n0'
    t_contains "$CASE_TMP/output" '[1] 规则集   [2] 自定义域名/IP   [3] inbound'
    t_contains "$CASE_TMP/output" '路由规则已添加'
    t_assert '匹配方式 [3] 只按 inbound 多选匹配' jq -e '
        .route.rules[-1] == {inbound:["mixed-in","mixed-in-2"],outbound:"direct"}' "$SBD_CONFIG"
}
menu_add_route_warp_and_custom() {
    t_policy_seed
    t_patch_config '.outbounds += [{type:"socks",tag:"socks-out",server:"127.0.0.1",server_port:1080}]'
    local key value
    key=$(python3 -c 'import base64; print(base64.b64encode(b"\0"*32).decode())') || exit 1
    value=$(jq -n --arg key "$key" '
        {type:"wireguard",tag:"warp",system:false,address:["172.16.0.2/32"],private_key:$key,mtu:1408,listen_port:0,
         peers:[{address:"162.159.192.1",port:2408,public_key:$key,allowed_ips:["0.0.0.0/0","::/0"],reserved:[0,0,0]}]}') || exit 1
    t_run 0 sbd_apply sbd_peer_change endpoints add warp "$value"
    t_run 0 sbd_rules_menu <<< $'2\n2\nexample.org\n3\ny\n0'
    t_contains "$CASE_TMP/output" '[3] WARP（warp）'
    t_contains "$CASE_TMP/output" '[4] 自定义出站'
    t_assert '已添加 WARP 时可选 WARP 作为路由出口' jq -e '
        .route.rules[-1] == {domain_suffix:"example.org",outbound:"warp"}' "$SBD_CONFIG"
    t_run 0 sbd_rules_menu <<< $'2\n2\nexample.net\n4\ny\n0'
    t_contains "$CASE_TMP/output" '使用唯一自定义出口: socks-out'
    t_assert 'WARP 存在时仍可选 outbounds 中的自定义出口' jq -e '
        .route.rules[-1] == {domain_suffix:"example.net",outbound:"socks-out"}' "$SBD_CONFIG"
}
menu_custom_outbound_endpoints() {
    t_policy_seed
    t_patch_config '.outbounds += [{type:"socks",tag:"socks-out",server:"127.0.0.1",server_port:1080}]'
    t_peer_add wireguard
    t_peer_add cloudflared
    t_run 0 sbd_rules_menu <<< $'2\n2\nexample.io\n3\n2\ny\n0'
    t_contains "$CASE_TMP/output" '自定义出站（outbounds/endpoints，排除 direct、WARP、cloudflared）'
    t_contains "$CASE_TMP/output" '[1] socks-out'
    t_contains "$CASE_TMP/output" '[2] wg-fixture'
    t_absent "$CASE_TMP/output" 'cf-fixture'
    t_assert '自定义出口包含 WireGuard endpoint 且排除 cloudflared' jq -e '
        .route.rules[-1] == {domain_suffix:"example.io",outbound:"wg-fixture"}' "$SBD_CONFIG"
}
menu_delete_route_rule() {
    t_policy_seed
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"domain":"a.example","action":"route","outbound":"direct"}'
    local first
    first=$(t_policy_id route_rules) || exit 1
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"domain":"b.example","action":"route","outbound":"direct"}'
    t_patch_config '.route.rules += [{domain:"manual.example",action:"route",outbound:"direct"}]'
    t_entry_save
    t_run 0 sbd_dispatch 7 <<< $'3\n3\n\n0'
    t_contains "$CASE_TMP/output" 'manual.example'
    t_entry_unchanged
    t_run 1 sbd_apply sbd_route_rule_delete 0 '{"domain":"b.example","action":"route","outbound":"direct"}'
    t_contains "$CASE_TMP/output" '路由规则已变化'
    t_entry_unchanged
    t_run 0 sbd_dispatch 7 <<< $'3\n1\nY\n0'
    t_contains "$CASE_TMP/output" '[1] {"domain":"a.example"'
    t_absent "$CASE_TMP/output" '位置'
    t_contains "$CASE_TMP/output" '路由规则已删除'
    t_contains "$CASE_TMP/output" 'manual.example'
    t_assert '只删除托管规则并保留手工规则' jq -e '
        [.route.rules[].domain] == ["b.example","manual.example"]' "$SBD_CONFIG"
    t_assert '剩余托管登记索引同步下移' jq -e --arg first "$first" '
        (.policy.route_rules|length)==2
        and .policy.route_rules[0].id!=$first
        and .policy.route_rules[0].index==0
        and .policy.route_rules[0].expected.domain=="b.example"' "$SBD_REGISTRY"
}
defaults_restore() {
    t_policy_seed
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"domain":"custom.example","action":"route","outbound":"direct"}'
    local id
    id=$(t_policy_id route_rules) || exit 1
    t_run 0 sbd_rules_menu <<< $'8\ny\n0'
    t_contains "$CASE_TMP/output" '默认路由规则已补齐'
    t_assert '补齐默认规则且保留自定义规则' jq -e '.route.rules[0]=={action:"sniff"} and .route.rules[1]=={protocol:"dns",action:"hijack-dns"} and .route.rules[2]=={action:"resolve"} and .route.rules[3]=={ip_is_private:true,action:"reject",method:"drop"} and .route.rules[4].action=="reject" and .route.rules[5].domain=="custom.example" and (.route.rules|length==6)' "$SBD_CONFIG"
    t_assert '补齐默认规则集' jq -e '
        ([.route.rule_set[].tag]|sort)==["geoip-cn","geosite-ads"]' "$SBD_CONFIG"
    t_assert '默认规则集写入策略登记' jq -e '
        ([.policy.rule_sets[].id]|sort)==["geoip-cn","geosite-ads"]' "$SBD_REGISTRY"
    t_assert '恢复默认时为远端规则集启用缓存' jq -e '
        .experimental.cache_file.enabled==true
        and (.experimental.cache_file.path|endswith("/assets/cache.db"))' "$SBD_CONFIG"
    t_assert '补齐默认规则后保留托管登记并重算位置' jq -e --arg id "$id" '
        (.policy.route_rules|length)==1
        and .policy.route_rules[0].id==$id
        and .policy.route_rules[0].index==5
        and .policy.route_rules[0].expected.domain=="custom.example"' "$SBD_REGISTRY"
    t_run 0 sbd_rules_menu <<< $'8\ny\n0'
    t_assert '反复补齐不复制规则' jq -e '(.route.rules|length)==6 and (.route.rule_set|length)==2' "$SBD_CONFIG"
    t_assert '反复补齐保留托管登记' jq -e --arg id "$id" '
        any(.policy.route_rules[]; .id==$id and .index==5 and .expected.domain=="custom.example")' "$SBD_REGISTRY"
    t_run 0 sbd_apply sbd_policy_rule route_rules delete "$id"
    t_assert '补齐后仍可按登记删除自定义规则' jq -e '
        (.route.rules|length)==5 and ((.policy.route_rules // [])|length)==0' "$SBD_CONFIG"
}
t_case '混合规则集的末项冲突或非法 URL 必须回滚整批及材料' batch_rollback
t_case '远端规则集兼容空字段并保留显式设置' remote_compat
t_case '规则集 URL 校验不依赖 assert' url_validation
t_case '本地源版本 1 经核心编译和原生配置校验' local_contract
t_case '版本 5 IP 规则编译后作为 SRS 导入' binary_contract
t_case '坏 JSON/SRS 真实失败与材料回收' invalid_contract
t_case '路由规则 CRUD、稳定关联和无私有配置字段' route_contract
t_case '省略 type 的原生 inline 规则集引用与删除' inline_contract
t_case '自定义域名/IP 输入归一化与拒绝协议路径通配符' route_input_contract
t_case '菜单添加远端规则集、缓存与归属登记' menu_add_remote
t_case '菜单自定义链接默认名称保留感叹号' menu_add_remote_default_exclamation
t_case '菜单按预设目录添加规则集' menu_add_preset
t_case '菜单按预设名称添加 MetaCubeX 规则集' menu_add_named_preset
t_case '菜单保留预设名称中的感叹号' menu_add_named_preset_exclamation
t_case '菜单按 GeoIP 预设名称添加 MetaCubeX 规则集' menu_add_geoip_preset
t_case '被规则引用的规则集拒绝删除，解除后真实删除' menu_delete_referenced
t_case '菜单用脚本与手工规则集添加路由规则' menu_add_route_rule_set
t_case '菜单添加域名+CIDR 逻辑 OR 与 reject drop 规则' menu_add_route_custom
t_case '菜单按 inbound 匹配方式添加路由规则' menu_add_route_inbound
t_case '菜单添加 WARP 与自定义 outbound 出口规则' menu_add_route_warp_and_custom
t_case '菜单自定义出口包含 endpoint 且排除 cloudflared' menu_custom_outbound_endpoints
t_case '菜单删除托管路由规则并保留手工规则' menu_delete_route_rule
t_case '补齐默认路由规则并保留自定义规则' defaults_restore
t_finish
