#!/usr/bin/env bash
# 仅服务生命周期用窄桩，其余操作执行真实节点函数、OpenSSL、Schema、format/check。
# shellcheck disable=SC2329
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/entries.sh"

edit_identity() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID"
    t_run 0 sbd_apply sbd_entry_change "$id" name '新名字 /#'
    t_run 0 sbd_apply sbd_entry_change "$id" password 'new@:/?# &+密码'
    t_run 0 sbd_apply sbd_entry_change "$id" external '{"server":"198.51.100.10"}'
    t_assert '改名/密码/对外地址不改变稳定 ID' test "$(jq -r '.nodes[0].id' "$SBD_REGISTRY")" = "$id"
    t_assert '修改对外地址不改变跟随监听的分享端口' jq -e '.nodes[0].client.server=="198.51.100.10" and .nodes[0].client.server_port==19501' "$SBD_REGISTRY"
    t_run 0 sbd_apply sbd_entry_change "$id" listen '{"listen":"127.0.0.1","listen_port":19607}'
    t_assert '改本地监听同步分享端口' jq -e '.nodes[0].client.server_port==19607' "$SBD_REGISTRY"
    t_assert '密码同步原生用户' jq -e '.inbounds[0].users[0].password=="new@:/?# &+密码" and .inbounds[0].listen_port==19607' "$SBD_CONFIG"
    t_run 0 t_entry_uri anytls
}
edit_after_manual_change() {
    t_seed
    t_entry_add anytls
    t_patch_config '.inbounds[0].users[0].password="external-change" | .inbounds[0].padding_scheme=["stop=8"]'
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" password replace
    t_assert '手工改配置后仍可编辑节点' jq -e '.inbounds[0].users[0].password=="replace"' "$SBD_CONFIG"
    t_assert '编辑后登记同步新凭据' jq -e '.nodes[0].client.password=="replace"' "$SBD_REGISTRY"
    t_assert '编辑不丢失其他自定义字段' jq -e '.inbounds[0].padding_scheme=="stop=8"' "$SBD_CONFIG"
    t_run 0 t_entry_uri anytls
}
preserve_custom() {
    t_seed
    t_entry_add anytls
    t_patch_config '.inbounds[0].padding_scheme=["stop=8"] | .outbounds += [{type:"direct",tag:"custom-direct"}]'
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" password replace
    # 官方 format 将单元素 Listable 数组压成字符串；内容和自定义出口必须仍保留。
    t_assert '定点改凭据不覆盖合法自定义' jq -e '.inbounds[0].padding_scheme=="stop=8" and any(.outbounds[]; .tag=="custom-direct")' "$SBD_CONFIG"
}
delete_referenced() {
    t_seed
    t_entry_add anytls
    local tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.route.rules=[{inbound:[$tag],action:"route",outbound:"direct"}]'
    t_entry_save
    t_run 1 sbd_apply sbd_entry_change "$NODE_ID" delete ''
    t_contains "$CASE_TMP/output" '仍被路由'
    t_entry_unchanged
}
delete_vmess_ws() {
    t_seed
    t_entry_add vmess_ws
    local id="$NODE_ID" tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_entry_save
    t_run 0 sbd_apply sbd_entry_change "$id" delete ''
    t_assert '节点登记已移除' jq -e '.nodes|length==0' "$SBD_REGISTRY"
    t_assert 'CDN WS inbound 已移除' jq -e --arg tag "$tag" '([(.inbounds // [])[]|select(.tag==$tag)]|length)==0' "$SBD_CONFIG"
    t_assert '删除后分享清单为空' test ! -s "$SBD_EXPORTS/links.txt"
    t_assert '删除后节点链接文件已移除' test ! -e "$SBD_EXPORTS/$id.txt"
}
delete_with_unrelated_drift() {
    t_seed
    t_entry_add vmess_ws
    local delete_id="$NODE_ID" drift_id drift_tag
    t_entry_add anytls
    drift_id="$NODE_ID"
    drift_tag=$(jq -r --arg id "$drift_id" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_entry_save
    # 模拟手工编辑：改掉无关 AnyTLS 的凭据，使其登记事实与服务端 inbound 漂移。
    t_patch_config '.inbounds |= map(if .tag==$tag then .users[0].password="manual-change" else . end)' --arg tag "$drift_tag"
    t_run 0 sbd_apply sbd_entry_change "$delete_id" delete ''
    t_assert '被删节点已移除' jq -e --arg id "$delete_id" 'all(.nodes[];.id!=$id)' "$SBD_REGISTRY"
    t_assert '漂移节点保留登记' jq -e --arg id "$drift_id" 'any(.nodes[];.id==$id)' "$SBD_REGISTRY"
    t_assert '漂移节点旧导出仍保留' test -f "$SBD_EXPORTS/$drift_id.txt"
    t_assert '删除不重验无关节点导出' cmp -s "$ENTRY_SAVED/exports/$drift_id.txt" "$SBD_EXPORTS/$drift_id.txt"
    t_assert '剩余节点分享清单原样保留' cmp -s "$ENTRY_SAVED/exports/$drift_id.txt" "$SBD_EXPORTS/links.txt"
}
delete_with_unrelated_tls_drift() {
    t_seed
    t_entry_add vmess_ws
    local delete_id="$NODE_ID" drift_id drift_tag
    t_entry_add anytls
    drift_id="$NODE_ID"
    drift_tag=$(jq -r --arg id "$drift_id" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_entry_save
    t_patch_config '.inbounds |= map(if .tag==$tag then .tls.server_name="drift.example.com" else . end)' --arg tag "$drift_tag"
    t_run 0 sbd_apply sbd_entry_change "$delete_id" delete ''
    t_absent "$CASE_TMP/output" '服务端 TLS 来源发生漂移'
    t_assert 'TLS 漂移不阻塞删除其他节点' jq -e --arg id "$delete_id" 'all(.nodes[];.id!=$id)' "$SBD_REGISTRY"
    t_assert 'TLS 漂移节点保留登记' jq -e --arg id "$drift_id" 'any(.nodes[];.id==$id)' "$SBD_REGISTRY"
    t_assert '删除不重验 TLS 漂移节点导出' cmp -s "$ENTRY_SAVED/exports/$drift_id.txt" "$SBD_EXPORTS/$drift_id.txt"
    t_assert 'TLS 漂移节点的旧链接继续列出' cmp -s "$ENTRY_SAVED/exports/$drift_id.txt" "$SBD_EXPORTS/links.txt"
}
delete_tls_drifted_target() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID" tag
    tag=$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config '.inbounds |= map(if .tag==$tag then .tls.server_name="drift.example.com" else . end)' --arg tag "$tag"
    t_run 0 sbd_apply sbd_entry_change "$id" delete ''
    t_absent "$CASE_TMP/output" '服务端 TLS 来源发生漂移'
    t_assert 'TLS 漂移的目标节点仍可删除' jq -e '.nodes|length==0' "$SBD_REGISTRY"
    t_assert 'TLS 漂移的目标 inbound 已移除' jq -e --arg tag "$tag" '[.inbounds // [] | .[] | select(.tag==$tag)]|length==0' "$SBD_CONFIG"
}
delete_missing_tag() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID" tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .tag=($tag+"-moved") else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_entry_change "$id" delete ''
    t_contains "$CASE_TMP/output" '登记 inbound 不存在或重复'
    t_entry_unchanged
}
rebuild_after_manual_change() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID" tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .users[0].password="manual-change" else . end)'
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重建不再写入漂移状态' jq -e '.nodes[0] | (has("stale") or has("stale_reason") or has("facts_stamp")) | not' "$SBD_REGISTRY"
    t_assert '重建同步手工配置' jq -e '.nodes[0].client.password=="manual-change"' "$SBD_REGISTRY"
    t_assert '分享链接使用同步后的凭据' grep -Fq 'manual-change' "$SBD_EXPORTS/$id.txt"
    t_assert '重建后导出可读' test -s "$SBD_EXPORTS/$id.txt"
}
rebuild_manual_port() {
    t_seed
    t_entry_add anytls
    t_patch_config '.inbounds[0].listen_port=22501'
    t_run 0 sbd_dispatch 16
    t_run 0 sbd_dispatch 2 <<< $'r\n0\n'
    t_contains "$CASE_TMP/output" '导出已重建'
    t_contains "$CASE_TMP/output" '2001:db8::10:22501'
    t_assert '重建后登记与客户端均使用当前监听端口' jq -e --slurpfile client "$SBD_EXPORTS/$NODE_ID.json" \
        '.nodes[0].client.server_port==22501 and $client[0].outbounds[0].server_port==22501' "$SBD_REGISTRY"
    t_contains "$SBD_EXPORTS/links.txt" '[2001:db8::10]:22501?'
    t_run 0 t_entry_uri anytls
}
rebuild_ws_keeps_utls() {
    t_seed
    t_entry_add vmess_ws
    local id="$NODE_ID" tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .transport.path="/drift" else . end)'
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重建同步手工 WS 路径' jq -e '.nodes[0].client.transport.path=="/drift"' "$SBD_REGISTRY"
    t_assert '重建保留 uTLS Chrome 指纹' jq -e '.nodes[0].client.tls.utls.enabled==true and .nodes[0].client.tls.utls.fingerprint=="chrome"' "$SBD_REGISTRY"
    t_assert '重建后客户端 JSON 同步路径并保留 uTLS' jq -e '.outbounds[0].transport.path=="/drift" and .outbounds[0].tls.utls.fingerprint=="chrome"' "$SBD_EXPORTS/$id.json"
}
rebuild_hy2_keeps_ports() {
    t_seed
    t_entry_add hysteria2
    local id="$NODE_ID" tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_run 0 sbd_apply sbd_entry_change "$id" hy2_hops '{"server_ports":["20000:20100"]}'
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .users[0].password="manual-change" else . end)'
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重建同步手工 Hysteria2 凭据' jq -e '.nodes[0].client.password=="manual-change"' "$SBD_REGISTRY"
    t_assert '重建保留端口跳跃' jq -e '.nodes[0].client.server_ports==["20000:20100"]' "$SBD_REGISTRY"
    t_assert '重建后客户端 JSON 保留端口跳跃' jq -e '.outbounds[0].server_ports==["20000:20100"] or .outbounds[0].server_ports=="20000:20100"' "$SBD_EXPORTS/$id.json"
    t_run 0 t_entry_uri hysteria2
}
delete_after_manual_change() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID" tag
    tag=$(jq -r '.nodes[0].inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(if .tag==$tag then .users[0].password="manual-change" else . end)'
    t_run 0 sbd_apply sbd_entry_change "$id" delete ''
    t_assert '手工改配置后仍可删除节点' jq -e '.nodes|length==0' "$SBD_REGISTRY"
    t_assert '删除后 inbound 已移除' jq -e --arg tag "$tag" '([(.inbounds // [])[]|select(.tag==$tag)]|length)==0' "$SBD_CONFIG"
}
edit_after_certificate_path_change() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID" tag cert key alt
    tag=$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    cert=$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.certificate_id' "$SBD_REGISTRY") || exit 1
    key=$(jq -r --arg id "$cert" '.tls.certificates[]|select(.id==$id)|.key_path' "$SBD_REGISTRY") || exit 1
    alt="$CASE_TMP/alt"
    mkdir -p "$alt" || exit 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 -days 30 \
        -subj '/CN=node.example.com' -addext 'subjectAltName=DNS:node.example.com' \
        -keyout "$alt/key.pem" -out "$alt/cert.pem" >/dev/null 2>&1 || exit 1
    # 模拟手工改证书路径：只改 config.json，登记仍指向旧证书。
    t_patch_config --arg tag "$tag" --arg cert "$alt/cert.pem" --arg key "$alt/key.pem" \
        '.inbounds |= map(if .tag==$tag then .tls.certificate_path=$cert | .tls.key_path=$key else . end)'
    t_run 0 sbd_apply sbd_entry_change "$id" name '证书漂移后的名字'
    t_assert '手工改证书路径后仍可编辑节点' jq -e --arg id "$id" '.nodes[]|select(.id==$id)|.name=="证书漂移后的名字"' "$SBD_REGISTRY"
    t_assert '编辑不覆盖手工证书路径' jq -e --arg tag "$tag" --arg cert "$alt/cert.pem" --arg key "$alt/key.pem" '.inbounds[]|select(.tag==$tag)|.tls.certificate_path==$cert and .tls.key_path==$key' "$SBD_CONFIG"
}
rebuild_repeatable() {
    t_seed
    t_entry_add anytls
    t_entry_add vmess_ws
    local id="$NODE_ID"
    t_run 0 sbd_apply sbd_export_rebuild
    t_entry_save
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重复重建导出稳定' sbd_tree_compare "$ENTRY_SAVED/exports" "$SBD_EXPORTS"
    t_assert '重建不产生漂移字段' jq -e --arg id "$id" '.nodes[]|select(.id==$id)|(has("stale") or has("stale_reason") or has("facts_stamp"))|not' "$SBD_REGISTRY"
}
rebuild_empty_sni() {
    t_seed
    t_entry_add anytls
    t_entry_save
    t_patch_config '.inbounds[0].tls.server_name=""'
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '空 SNI 沿用登记名称' sbd_tree_compare "$ENTRY_SAVED/exports" "$SBD_EXPORTS"
}
tls_after_protocol_change() {
    t_seed
    t_entry_add anytls
    t_run 0 sbd_apply sbd_tls_provider_add shared node.example.com ops@example.com \
        '{"provider":"cloudflare","api_token":"fixture-token"}'
    t_patch_config '.inbounds[0].type="hysteria2" | .certificate_providers[0].key_type="ed25519"'
    t_entry_save
    t_run 1 sbd_apply sbd_entry_change "$NODE_ID" tls '{"kind":"provider","server_name":"node.example.com","id":"shared"}'
    t_contains "$CASE_TMP/output" '不能搭配 Ed25519 ACME provider'
    t_entry_unchanged
    t_patch_config '.certificate_providers[0].key_type="p256"'
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" tls '{"kind":"provider","server_name":"node.example.com","id":"shared","extra":"unused"}'
    t_assert '同步当前协议且只登记来源字段' jq -e '.nodes[0] | .profile=="hysteria2" and
        .tls_source=={kind:"provider",server_name:"node.example.com",id:"shared"}' "$SBD_REGISTRY"
}
cert_registration() {
    t_seed
    t_entry_add anytls
    t_entry_add hysteria2
    local check='(.tls.certificates|length)==2 and all(.tls.certificates[]; .kind=="self_signed") and
        ([.tls.certificates[].id]|sort)==([.nodes[].certificate_id]|sort)'
    t_assert '每套自签材料只登记一次' jq -e "$check" "$SBD_REGISTRY"
    t_entry_save
    jq '.tls.certificates += [(.tls.certificates[0] + {id:"cert.old",kind:"import",directory:""})]' \
        "$SBD_REGISTRY" > "$CASE_TMP/legacy" && cp "$CASE_TMP/legacy" "$SBD_REGISTRY" || exit 1
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '重建清理旧版重复登记且保留原证书 ID' jq -e "$check" "$SBD_REGISTRY"
    t_assert '创建与重建的导出一致' sbd_tree_compare "$ENTRY_SAVED/exports" "$SBD_EXPORTS"
}

cert_content_rotation() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID" cert_id cert key alt new_sha
    cert_id=$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.certificate_id' "$SBD_REGISTRY") || exit 1
    cert=$(jq -r --arg id "$cert_id" '.tls.certificates[]|select(.id==$id)|.certificate_path' "$SBD_REGISTRY") || exit 1
    key=$(jq -r --arg id "$cert_id" '.tls.certificates[]|select(.id==$id)|.key_path' "$SBD_REGISTRY") || exit 1
    alt="$CASE_TMP/rotated"
    mkdir -p "$alt" || exit 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 -days 30 \
        -subj '/CN=node.example.com' -addext 'subjectAltName=DNS:node.example.com' \
        -keyout "$alt/key.pem" -out "$alt/cert.pem" >/dev/null 2>&1 || exit 1
    cp -- "$alt/cert.pem" "$cert" || exit 1
    cp -- "$alt/key.pem" "$key" || exit 1
    new_sha=$(sbd_entry_cert_sha "$cert") || exit 1
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '同路径证书轮换后重建跟随新指纹' jq -e --arg id "$id" --arg sha "$new_sha" '.nodes[]|select(.id==$id)|.share.certificate_sha256==$sha' "$SBD_REGISTRY"
    t_assert '新指纹继续发布到分享清单' test -s "$SBD_EXPORTS/links.txt"
    t_run 0 t_entry_uri anytls
}
rebuild_without_config_inbound() {
    t_seed
    t_entry_add anytls
    local id="$NODE_ID"
    t_patch_config '.inbounds=[]'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '找不到该节点唯一的 inbound'
    t_assert '同步失败时保留旧导出' test -s "$SBD_EXPORTS/$id.txt"
    t_entry_unchanged
}
edit_with_unrelated_missing_inbound() {
    t_seed
    t_entry_add anytls
    local first="$NODE_ID" second tag before
    t_entry_add vmess_ws
    second="$NODE_ID"
    tag=$(jq -r --arg id "$second" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    before=$(jq -r --arg id "$second" '.nodes[]|select(.id==$id)|.name' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" '.inbounds |= map(select(.tag!=$tag))'
    t_run 0 sbd_apply sbd_entry_change "$first" name '不相关漂移仍可改名'
    t_assert '无关节点缺 inbound 不阻塞本次编辑' jq -e --arg id "$first" '.nodes[]|select(.id==$id)|.name=="不相关漂移仍可改名"' "$SBD_REGISTRY"
    t_assert '无关节点登记不被本次编辑重写' jq -e --arg id "$second" --arg name "$before" '.nodes[]|select(.id==$id)|.name==$name' "$SBD_REGISTRY"
}
edit_with_unrelated_broken_pin() {
    t_seed
    t_entry_add anytls
    local first="$NODE_ID" second cert_id link
    t_entry_add vmess_ws
    second="$NODE_ID"
    cert_id=$(jq -r --arg id "$first" '.nodes[]|select(.id==$id)|.certificate_id' "$SBD_REGISTRY") || exit 1
    jq --arg id "$cert_id" '(.tls.certificates[]|select(.id==$id)).certificate_path="/tmp/missing-cert.pem"' \
        "$SBD_REGISTRY" > "$CASE_TMP/registry-broken.json" || exit 1
    cp -- "$CASE_TMP/registry-broken.json" "$SBD_REGISTRY" || exit 1
    link=$(cat "$SBD_EXPORTS/$first.txt") || exit 1
    t_entry_save
    t_run 0 sbd_apply sbd_entry_change "$second" name '无关证书漂移仍可改名'
    t_assert '无关证书指纹损坏不阻塞本次编辑' jq -e --arg id "$second" '.nodes[]|select(.id==$id)|.name=="无关证书漂移仍可改名"' "$SBD_REGISTRY"
    t_assert '无关节点旧导出不被定点重建覆盖' cmp -s "$ENTRY_SAVED/exports/$first.txt" "$SBD_EXPORTS/$first.txt"
    t_assert '无关节点旧链接继续出现在清单' grep -Fxq -- "$link" "$SBD_EXPORTS/links.txt"
}
rebuild_hy2_rejects_ed25519_certificate() {
    t_seed
    t_entry_add hysteria2
    local tag alt
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    alt="$CASE_TMP/ed25519"
    mkdir -p "$alt" || exit 1
    openssl genpkey -algorithm ED25519 -out "$alt/key.pem" >/dev/null 2>&1 || exit 1
    openssl req -x509 -new -key "$alt/key.pem" -days 30 \
        -subj '/CN=node.example.com' -addext 'subjectAltName=DNS:node.example.com' \
        -out "$alt/cert.pem" >/dev/null 2>&1 || exit 1
    t_patch_config --arg tag "$tag" --arg cert "$alt/cert.pem" --arg key "$alt/key.pem" \
        '.inbounds |= map(if .tag==$tag then .tls.certificate_path=$cert | .tls.key_path=$key else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '不能搭配 Ed25519 证书'
    t_entry_unchanged
}
rebuild_hy2_rejects_ed25519_provider() {
    t_seed
    t_entry_add hysteria2
    local tag provider
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    provider=hy2-ed25519
    t_run 0 sbd_apply sbd_tls_provider_add "$provider" node.example.com ops@example.com \
        '{"provider":"cloudflare","api_token":"fixture-token"}'
    t_patch_config --arg tag "$tag" --arg provider "$provider" \
        '.inbounds |= map(if .tag==$tag then .tls={enabled:true,certificate_provider:$provider,server_name:"node.example.com"} else . end) |
         .certificate_providers |= map(if .tag==$provider then .key_type="ed25519" else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '不能搭配 Ed25519 ACME provider'
    t_entry_unchanged
}
rebuild_rejects_provider_sni_mismatch() {
    t_seed
    t_entry_add anytls
    local tag provider
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    provider=sni-mismatch
    t_run 0 sbd_apply sbd_tls_provider_add "$provider" example.com ops@example.com \
        '{"provider":"cloudflare","api_token":"fixture-token"}'
    t_patch_config --arg tag "$tag" --arg provider "$provider" \
        '.inbounds |= map(if .tag==$tag then .tls={enabled:true,certificate_provider:$provider,server_name:"other.example.net"} else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" 'SNI 不在 provider 的签发域名内'
    t_entry_unchanged
}
rebuild_rejects_mtls() {
    t_seed
    t_entry_add anytls
    local tag
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" \
        '.inbounds |= map(if .tag==$tag then .tls.client_authentication="require" else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '未登记的 TLS 客户端认证或 ECH'
    t_entry_unchanged
}
rebuild_rejects_ech() {
    t_seed
    t_entry_add anytls
    local tag
    tag=$(jq -r --arg id "$NODE_ID" '.nodes[]|select(.id==$id)|.inbound_tag' "$SBD_REGISTRY") || exit 1
    t_patch_config --arg tag "$tag" \
        '.inbounds |= map(if .tag==$tag then .tls.ech={enabled:true} else . end)'
    t_entry_save
    t_run 1 sbd_apply sbd_export_rebuild
    t_contains "$CASE_TMP/output" '未登记的 TLS 客户端认证或 ECH'
    t_entry_unchanged
}
state_failure() {
    t_seed
    mv() {
        if [[ "${!#}" = "$SBD_STATE" && ! -e "$CASE_TMP/failed" ]]; then : > "$CASE_TMP/failed"; return 1; fi
        command mv "$@"
    }
    t_run 1 sbd_apply sbd_entry_create "$(cat "$ROOT/tests/fixtures/entry-anytls.json")"
    t_assert '到达真实提交末尾' test -f "$CASE_TMP/failed"
    t_unchanged
    t_assert '失败回收新证书' test -z "$(find "$SBD_CERT_DIR" -mindepth 1 -maxdepth 1 -type d)"
}
t_case '重建兼容手工留空的 SNI' rebuild_empty_sni
t_case '修改证书时按当前协议检查算法' tls_after_protocol_change
t_case '自签证书创建与重建不重复登记' cert_registration
t_case '改名/认证/对外地址统一重建且稳定 ID 不变' edit_identity
t_case '手工改配置后仍可编辑节点' edit_after_manual_change
t_case '定点节点编辑保留合法自定义配置' preserve_custom
t_case '引用中的 inbound 不能删除' delete_referenced
t_case '删除不带源站 TLS 的 CDN WS 节点' delete_vmess_ws
t_case '删除不重验无关节点且保留旧导出' delete_with_unrelated_drift
t_case '无关节点 TLS 漂移不阻塞删除' delete_with_unrelated_tls_drift
t_case '目标节点 TLS 漂移仍可直接删除' delete_tls_drifted_target
t_case '登记 inbound 缺失时拒绝删除' delete_missing_tag
t_case '重建同步手工配置并刷新分享链接' rebuild_after_manual_change
t_case '手改直连端口后菜单重建同步登记、列表、JSON 和分享链接' rebuild_manual_port
t_case '重建同步 CDN WS 路径并保留 uTLS' rebuild_ws_keeps_utls
t_case '重建同步 Hysteria2 凭据并保留端口跳跃' rebuild_hy2_keeps_ports
t_case '手工改配置后仍可删除节点' delete_after_manual_change
t_case '手工改证书路径后仍可编辑节点' edit_after_certificate_path_change
t_case '重复重建导出稳定' rebuild_repeatable
t_case '同路径证书轮换刷新分享指纹' cert_content_rotation
t_case '配置缺少 inbound 时重建明确失败并保留旧导出' rebuild_without_config_inbound
t_case '无关节点缺少 inbound 不阻塞本次编辑' edit_with_unrelated_missing_inbound
t_case '无关节点证书指纹损坏不阻塞本次编辑且保留旧导出' edit_with_unrelated_broken_pin
t_case 'Hysteria2 重建拒绝 Ed25519 文件证书' rebuild_hy2_rejects_ed25519_certificate
t_case 'Hysteria2 重建拒绝 Ed25519 ACME provider' rebuild_hy2_rejects_ed25519_provider
t_case 'ACME provider SNI 不匹配时重建失败' rebuild_rejects_provider_sni_mismatch
t_case '未登记的 mTLS 配置重建失败' rebuild_rejects_mtls
t_case '未登记的 ECH 配置重建失败' rebuild_rejects_ech
t_case '创建节点 state 失败整组回滚' state_failure
t_finish
