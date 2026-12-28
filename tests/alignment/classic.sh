#!/usr/bin/env bash
# 服务边界和指定写失败用窄桩，其余执行真实生产函数与核心。
# shellcheck disable=SC2329,SC2016
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/entries.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/classic.sh"

ss_edit() {
    t_seed
    t_entry_add shadowsocks
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" ss '{"method":"2022-blake3-aes-256-gcm","network":"udp","password":"+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/s="}'
    t_assert 'SS 算法和 UDP 两侧更新' jq -e '.inbounds[0]|.method=="2022-blake3-aes-256-gcm" and .network=="udp"' "$SBD_CONFIG"
    t_run 0 t_classic_uri
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" password 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" listen '{"listen":"127.0.0.1","listen_port":19604}'
    t_assert '监听变更同步分享端口' jq -e '.nodes[0].client.server_port==19604' "$SBD_REGISTRY"
    t_run 0 t_classic_uri
    t_entry_save
    t_run 1 sbd_apply sbd_entry_change "$NODE_ID" password bad
    t_entry_unchanged
}
ss_rebuild_single_user_only() {
    local key user spec
    t_seed
    key=$(openssl rand -base64 32) && user=$(openssl rand -base64 32) || exit 1
    spec=$(jq --arg key "$key" '.method="2022-blake3-aes-256-gcm" | .password=$key' "$ROOT/tests/fixtures/entry-shadowsocks.json") || exit 1
    t_run 0 sbd_apply sbd_entry_create "$spec"
    t_patch_config --arg user "$user" '.inbounds[0].users=[{name:"extra",password:$user}]'
    t_run 0 sbd_check_config
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" 'Shadowsocks 多用户或中转'
    t_entry_unchanged
    t_patch_config --arg user "$user" '.inbounds[0] |= (del(.users) | .destinations=[{name:"relay",server:"192.0.2.1",server_port:443,password:$user}])'
    t_run 0 sbd_check_config
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" 'Shadowsocks 多用户或中转'
    t_entry_unchanged
}
listen_tag_follows() {
    t_seed
    t_entry_add vless_reality
    local old
    old=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_assert '创建时 tag 为协议-端口' test "$old" = vless-reality-19507
    t_patch_config --arg old "$old" '
        .inbounds += [{type:"direct",tag:"other",listen:"127.0.0.1",listen_port:19605}] |
        .route.rules = [
            {inbound:$old,action:"route",outbound:"direct"},
            {inbound:[$old,"other"],action:"route",outbound:"direct"},
            {type:"logical",mode:"or",rules:[{inbound:$old}],action:"route",outbound:"direct"}
        ] |
        .dns = {servers:[{type:"local",tag:"local"}],rules:[{inbound:$old,action:"reject"}]}
    '
    t_prepare_live || exit 1
    jq --slurpfile config "$SBD_CONFIG" '.policy={route_rules:[{id:"rule.route",index:0,expected:$config[0].route.rules[0]}],dns_rules:[{id:"rule.dns",index:0,expected:$config[0].dns.rules[0]}]}' "$SBD_REGISTRY" > "$CASE_TMP/registry-policy" || exit 1
    mv -- "$CASE_TMP/registry-policy" "$SBD_REGISTRY" || exit 1
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" listen '{"listen":"127.0.0.1","listen_port":19604}'
    t_assert 'inbound tag 跟随监听端口' jq -e '.inbounds[0].tag=="vless-reality-19604"' "$SBD_CONFIG"
    t_assert 'registry inbound_tag 跟随监听端口' jq -e '.nodes[0].inbound_tag=="vless-reality-19604"' "$SBD_REGISTRY"
    t_assert 'route 字符串引用同步' jq -e '.route.rules[0].inbound=="vless-reality-19604"' "$SBD_CONFIG"
    t_assert 'route 数组引用同步' jq -e '.route.rules[1].inbound==["vless-reality-19604","other"]' "$SBD_CONFIG"
    t_assert '逻辑规则引用同步' jq -e '.route.rules[2].rules[0].inbound=="vless-reality-19604"' "$SBD_CONFIG"
    t_assert 'dns 引用同步' jq -e '.dns.rules[0].inbound=="vless-reality-19604"' "$SBD_CONFIG"
    t_assert 'route 策略快照引用同步' jq -e '.policy.route_rules[0].expected.inbound=="vless-reality-19604"' "$SBD_REGISTRY"
    t_assert 'dns 策略快照引用同步' jq -e '.policy.dns_rules[0].expected.inbound=="vless-reality-19604"' "$SBD_REGISTRY"
    t_run 0 sbd_apply sbd_policy_rule route_rules replace rule.route '{"inbound":"vless-reality-19604","action":"route","outbound":"direct"}'
    t_run 0 t_classic_uri
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" listen '{"listen":"0.0.0.0","listen_port":19604}'
    t_assert '同端口改监听地址不重复加后缀' jq -e '.nodes[0].inbound_tag=="vless-reality-19604"' "$SBD_REGISTRY"
}
listen_tag_collision() {
    t_seed
    t_entry_add vless_reality
    t_patch_config '.outbounds += [{type:"direct",tag:"vless-reality-19604"}]'
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" listen '{"listen":"127.0.0.1","listen_port":19604}'
    t_assert '新 tag 冲突时追加序号' jq -e '.nodes[0].inbound_tag=="vless-reality-19604-2"' "$SBD_REGISTRY"
    t_assert '冲突序号写入原生 tag' jq -e 'any(.inbounds[];.tag=="vless-reality-19604-2")' "$SBD_CONFIG"
}
cdn_listen_keeps_frontend_port() {
    t_seed
    t_entry_add vmess_ws
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" listen '{"listen":"127.0.0.1","listen_port":19607}'
    t_assert 'CDN 改回源端口不动前端端口' jq -e '.nodes[0].client.server_port==443 and .nodes[0].ingress.origin_port==19607' "$SBD_REGISTRY"
    t_assert 'CDN 回源端口写入原生入站' jq -e '.inbounds[0].listen_port==19607' "$SBD_CONFIG"
    t_run 0 t_classic_uri
}
uuid_edits() {
    t_seed
    local profile id
    for profile in vmess_ws vless_ws vless_reality; do
        t_entry_add "$profile"; id="$NODE_ID"
        t_run 0 sbd_apply sbd_entry_change "$id" password 69e480fd-5918-468c-b730-7c7b8fa81b8b
        t_assert '认证修改服务端 UUID' jq -e --arg tag "$(jq -r '.nodes[-1].inbound_tag' "$SBD_REGISTRY")" 'any(.inbounds[]; .tag==$tag and .users[0].uuid=="69e480fd-5918-468c-b730-7c7b8fa81b8b")' "$SBD_CONFIG"
        t_run 0 t_classic_uri
        t_entry_save
        t_run 1 sbd_apply sbd_entry_change "$id" password invalid
        t_entry_unchanged
    done
}
vision_rotate() {
    t_seed
    t_entry_add vless_reality
    local old
    old=$(jq -r '.nodes[0].client.tls.reality.public_key' "$SBD_REGISTRY") || exit 1
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" tls '{"kind":"reality","server_name":"new.example.com","handshake":{"server":"new.example.com","server_port":443}}'
    t_assert '密钥重建但保留 Vision' jq -e --arg old "$old" '.nodes[0].client|.tls.reality.public_key!=$old and .flow=="xtls-rprx-vision"' "$SBD_REGISTRY"
    t_run 0 t_classic_uri
}
reality_short_id_rotation() {
    t_seed
    t_entry_add vless_reality
    local id="$NODE_ID" new_sid='ab12cd34'
    t_patch_config --arg sid "$new_sid" '.inbounds[0].tls.reality.short_id=[$sid]'
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重建同步 config 中新的 Reality short_id' jq -e --arg id "$id" --arg sid "$new_sid" '.nodes[]|select(.id==$id)|.client.tls.reality.short_id==$sid' "$SBD_REGISTRY"
    t_assert '分享链接使用新的 Reality short_id' grep -Fq "sid=$new_sid" "$SBD_EXPORTS/$id.txt"
    t_run 0 t_classic_uri
}
rebuild_syncs_manual_change() {
    t_seed
    t_entry_add vmess_ws
    local id="$NODE_ID"
    t_patch_config '.inbounds[0].users[0].uuid="69e480fd-5918-468c-b730-7c7b8fa81b8b" | .inbounds[0].transport.path="/changed" | .inbounds[0].listen_port=22505'
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重建同步手工 UUID' jq -e --arg id "$id" '.nodes[]|select(.id==$id)|.client.uuid=="69e480fd-5918-468c-b730-7c7b8fa81b8b"' "$SBD_REGISTRY"
    t_assert '重建同步手工 WS 路径' jq -e --arg id "$id" '.nodes[]|select(.id==$id)|.client.transport.path=="/changed"' "$SBD_REGISTRY"
    t_assert '手改监听端口后只同步 CDN 回源端口' jq -e '.nodes[0]|.ingress.origin_port==22505 and .client.server_port==443' "$SBD_REGISTRY"
    t_assert '导出的客户端 JSON 使用新路径' jq -e '.outbounds[0].transport.path=="/changed"' "$SBD_EXPORTS/$id.json"
    t_run 0 t_classic_uri
}
rebuild_rejects_vmess_alter_id() {
    t_seed
    t_entry_add vmess_ws
    local tag
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .users[0].alterId=1 else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" 'alterId 仅支持 0'
    t_entry_unchanged
}
rebuild_rejects_ws_early_data() {
    t_seed
    t_entry_add vmess_ws
    local tag
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .transport.max_early_data=1024 else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '早期数据头或传输参数'
    t_entry_unchanged
}
rebuild_rejects_ws_early_header() {
    t_seed
    t_entry_add vless_ws
    local tag
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .transport.early_data_header_name="X-Early-Data" else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '早期数据头或传输参数'
    t_entry_unchanged
}
preserve_ws() {
    t_seed
    t_entry_add vless_ws
    t_patch_config '.inbounds[0].transport.headers={"X-Origin":"custom"} | .outbounds += [{type:"direct",tag:"custom"}]'
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" password 69e480fd-5918-468c-b730-7c7b8fa81b8b
    t_assert '响应头和自定义出口不被覆盖' jq -e '.inbounds[0].transport.headers["X-Origin"]=="custom" and any(.outbounds[]; .tag=="custom")' "$SBD_CONFIG"
    t_run 0 t_classic_uri
}
t_case 'SS 算法/网络/密钥/监听事务和错误保留' ss_edit
t_case 'SS2022 多用户与中转拒绝单用户导出并保留原文件' ss_rebuild_single_user_only
t_case '监听端口变更同步 inbound tag 与存活引用' listen_tag_follows
t_case '监听端口新 tag 冲突追加序号' listen_tag_collision
t_case 'CDN 节点改回源端口保留前端分享端口' cdn_listen_keeps_frontend_port
t_case '三种 UUID 配置档真实认证更新' uuid_edits
t_case 'VLESS Reality 重新生成密钥并保留 Vision' vision_rotate
t_case 'Reality short_id 轮换后重建跟随 config' reality_short_id_rotation
t_case 'VMess 手工 UUID/路径通过重建同步到链接' rebuild_syncs_manual_change
t_case 'VMess 服务端 alterId 非零时重建失败' rebuild_rejects_vmess_alter_id
t_case 'WS 服务端 max_early_data 漂移时重建失败' rebuild_rejects_ws_early_data
t_case 'WS 服务端早期数据头漂移时重建失败' rebuild_rejects_ws_early_header
t_case '节点编辑保留合法 WS 响应头与自定义出口' preserve_ws
t_finish
