#!/usr/bin/env bash
# shellcheck disable=SC2016
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/peers.sh"

pin_contract() {
    local profile spec link pin uri
    t_seed
    printf -v pin '%064d' 0
    t_run 1 sbd_outbound_parse_batch 'anytls://pass@example.com?pcs=invalid'
    t_run 1 sbd_outbound_parse_batch "anytls://pass@example.com?security=reality&sni=example.com&pcs=$pin"
    for profile in anytls hysteria2; do
        spec=$(jq '.tls_source.trust="cert_pin"' "$ROOT/tests/fixtures/entry-$profile.json") || exit 1
        if [[ "$SBD_TEST_VERSION" = 1.14.* ]]; then
            link="anytls://pass@example.com:443?pcs=$pin"
            [[ "$profile" != hysteria2 ]] || link="hy2://pass@example.com:443?pinSHA256=$pin&insecure=1"
            t_run 1 sbd_outbound_parse_batch "$link"
            t_contains "$CASE_TMP/output" '不能无损导入'
            t_run 1 sbd_apply sbd_entry_create "$spec"
            t_unchanged
            continue
        fi
        t_run 0 sbd_apply sbd_entry_create "$spec"
        NODE_ID=$(jq -er '.nodes[-1].id' "$SBD_REGISTRY") || exit 1
        t_run 0 t_entry_uri "$profile"
        uri=$(cat "$SBD_EXPORTS/$NODE_ID.txt") || exit 1
        t_run 0 sbd_outbound_parse_batch "$uri"
        t_assert '整证书指纹往返一致，不降级到 insecure 或公钥 pin' jq -e --slurpfile reg "$SBD_REGISTRY" '
            .[0].outbound.tls | (.certificate_sha256|length)==1 and
            .certificate_sha256==$reg[0].nodes[-1].client.tls.certificate_sha256 and
            (has("insecure")|not) and (has("certificate_public_key_sha256")|not)' <<< "$SBD_OUTBOUND_BATCH"
        t_run 0 sbd_apply sbd_outbound_add "$(jq -c '.[0].outbound+{tag:"import-"+.[0].protocol}' <<< "$SBD_OUTBOUND_BATCH")"
    done
}

route_only_contract() {
    t_policy_seed
    if [[ "$SBD_TEST_VERSION" = 1.14.* ]]; then
        t_run 0 sbd_resolver_menu <<< '0'
        t_absent "$CASE_TMP/output" '代理目标解析方式'
        t_run 1 sbd_apply sbd_resolver_change route-only true
        t_unchanged
        return
    fi
    t_patch_config '.route.rules=[{action:"sniff"},{protocol:"dns",action:"hijack-dns"},
        {action:"resolve",domain_suffix:"example.org"},{action:"resolve",strategy:"ipv4_only"}]'
    t_run 0 sbd_resolver_menu <<< $'9\n2\ny\n0'
    t_contains "$CASE_TMP/output" '仅用于路由'
    t_run 0 sbd_apply sbd_resolver_switch 'https://8.8.8.8/dns-query,https://1.1.1.1/dns-query'
    t_assert '保留条件规则与全局策略，DNS 竞速不重复插入' jq -e '.route.rules | length==4 and
        (.[2]|has("route_only")|not) and .[3].route_only and .[3].strategy=="ipv4_only"' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_resolver_change route-only false
    t_assert '关闭时移除字段' jq -e '.route.rules[3] | has("route_only")|not' "$SBD_CONFIG"
    t_patch_config '.route.rules |= .[:2]'
    t_run 0 sbd_apply sbd_resolver_change route-only true
    t_assert '新增解析位于嗅探和 DNS 劫持之后' jq -e '.route.rules[2].route_only' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_route_defaults
    t_assert '补齐默认规则时保留单条全局解析' jq -e '[.route.rules[]|select(.action=="resolve")]|length==1 and .[0].route_only' "$SBD_CONFIG"
}

on_demand_contract() {
    t_policy_seed
    t_peer_add wireguard
    t_entry_save
    if [[ "$SBD_TEST_VERSION" = 1.14.* ]]; then
        t_run 0 sbd_peers_menu <<< '0'
        t_absent "$CASE_TMP/output" '按需连接'
        t_run 1 sbd_apply sbd_peer_change endpoints on_demand wg-fixture true
        t_entry_unchanged
        return
    fi
    t_run 0 sbd_peers_menu <<< $'7\n1\n1\ny\n0'
    t_assert '只改目标端点按需连接' jq -e --slurpfile old "$ENTRY_SAVED/config" '
        .endpoints[0].on_demand and del(.endpoints[0].on_demand)==$old[0]' "$SBD_CONFIG" >/dev/null
    t_run 0 sbd_apply sbd_peer_change endpoints on_demand wg-fixture false
    t_assert '关闭后恢复原端点' cmp -s "$SBD_CONFIG" "$ENTRY_SAVED/config"
}

pin_handshake() {
    cd "$CASE_TMP" || exit 1
    t_run 0 python3 -I "$ROOT/tests/support/pin_handshake.py" "$SBD_TEST_BIN"
}

if [[ "$SBD_TEST_VERSION" = 1.15.* ]]; then
    t_case '本地 TLS 握手接受匹配证书、拒绝错误指纹' pin_handshake
fi
t_case '整证书指纹的版本限制和分享往返' pin_contract
t_case '全局 route_only 的版本限制、规则顺序与 DNS 竞速' route_only_contract
t_case 'WireGuard 按需连接的版本限制和无损切换' on_demand_contract
t_finish
