#!/usr/bin/env bash
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/entries.sh"

uri_contract() {
    local auth
    auth=$(sbd_uri_escape 'p@ss:/?# &+中文=') || exit 1
    sbd_uri_build anytls "$auth" 2001:db8::1 00443 '{"sni":"cdn.example.com","security":"reality","pbk":"a+b/c=","sid":"00"}' '中文 节点/#' > "$CASE_TMP/uri" || exit 1
    t_run 0 python3 - "$CASE_TMP/uri" <<'PY'
import sys
from urllib.parse import urlsplit, unquote, parse_qs
u = urlsplit(open(sys.argv[1]).read().strip())
assert u.scheme == "anytls" and u.hostname == "2001:db8::1" and u.port == 443
assert u.path == ""
assert unquote(u.username) == "p@ss:/?# &+中文="
assert unquote(u.fragment) == "中文 节点/#"
assert parse_qs(u.query) == {"sni":["cdn.example.com"],"security":["reality"],"pbk":["a+b/c="],"sid":["00"]}
PY
    t_run 1 sbd_uri_build anytls '' host 443 '{}' name
    t_run 1 sbd_uri_build anytls password host 0 '{}' name
    t_run 1 sbd_uri_build anytls password host 443 '{"sni":null}' name
    t_run 1 sbd_uri_build anytls password '[2001:db8::1]' 443 '{}' name
    t_run 1 sbd_uri_build anytls 'raw@password' host 443 '{}' name
    t_run 1 sbd_uri_build anytls 'bad%escape' host 443 '{}' name
}
metadata_contract() {
    printf '{"format":1,"nodes":[{"id":"node1","name":"fixture","profile":"anytls","inbound_tag":"in1","client":{"type":"anytls","server":"example.com","server_port":443,"password":"fixture-password"}}]}' > "$CASE_TMP/registry" || exit 1
    t_run 0 sbd_export_metadata_check "$CASE_TMP/registry"
    local expression
    for expression in 'del(.nodes[0].name)' 'del(.nodes[0].client.password)' '.nodes[0].client.server=null' '.nodes[0].id="../outside"' '.nodes[0].id="schema"' '.nodes[0].id="links"' '.nodes += .nodes' '.nodes[0].client.server_port=443.5'; do
        jq "$expression" "$CASE_TMP/registry" > "$CASE_TMP/bad" || exit 1
        t_run 1 sbd_export_metadata_check "$CASE_TMP/bad"
    done
    jq '.nodes[0].id="node1\n"' "$CASE_TMP/registry" > "$CASE_TMP/bad" || exit 1
    t_run 1 sbd_export_metadata_check "$CASE_TMP/bad"
}
empty_contract() {
    t_seed
    t_run 0 sbd_apply sbd_export_rebuild
    t_assert '空节点重建清除旧派生文件' test ! -e "$SBD_EXPORTS/node.txt"
    t_assert '空分享清单存在' test -f "$SBD_EXPORTS/links.txt"
    t_assert '空节点不伪造链接' test ! -s "$SBD_EXPORTS/links.txt"
    t_run 0 sbd_dispatch 2 <<< $'a\n0\n'
    t_contains "$CASE_TMP/output" '暂无节点链接'
    t_assert '重建参与状态提交' jq -e '.revision==1' "$SBD_STATE"
}
single_node_contract() {
    t_seed
    t_entry_add anytls
    local first="$NODE_ID" first_link second_link revision
    first_link=$(cat "$SBD_EXPORTS/$first.txt") || exit 1
    t_entry_add shadowsocks
    second_link=$(cat "$SBD_EXPORTS/$NODE_ID.txt") || exit 1
    t_entry_save
    revision=$(jq -r .revision "$SBD_STATE") || exit 1
    t_run 0 sbd_entries_list <<< $'1\n0\n'
    t_contains "$CASE_TMP/output" "[1] $first"
    t_contains "$CASE_TMP/output" "$first_link"
    t_contains "$CASE_TMP/output" "$SBD_EXPORTS/$first.json"
    t_contains "$CASE_TMP/output" '  客户端 JSON: '
    t_absent "$CASE_TMP/output" "$second_link"
    t_absent "$CASE_TMP/output" '本地 Schema'
    t_absent "$CASE_TMP/output" '客户端 JSON 含凭据'
    t_entry_unchanged
    t_run 0 sbd_dispatch 2 <<< $'a\n0\n'
    t_contains "$CASE_TMP/output" '[a] 查看全部节点链接'
    t_contains "$CASE_TMP/output" "$first_link"
    t_contains "$CASE_TMP/output" "$second_link"
    t_entry_unchanged
    t_run 0 sbd_entries_list <<< $'re\nn\n0\n'
    t_absent "$CASE_TMP/output" '导出已重建'
    t_entry_unchanged
    t_run 0 sbd_entries_list <<< $'RE\ny\n0\n'
    t_contains "$CASE_TMP/output" '导出已重建'
    t_assert '列表内重建参与状态提交' jq -e --argjson before "$revision" '.revision==($before+1)' "$SBD_STATE"
}
ordered_exports() {
    t_seed
    t_entry_add anytls
    local first="$NODE_ID" all="$SBD_EXPORTS/links.txt"
    t_entry_add shadowsocks
    t_run 0 sbd_apply sbd_entry_change "$first" name '改名'
    t_assert '编辑不改变节点编号' jq -e --arg first "$first" '.nodes[0].id==$first' "$SBD_REGISTRY"
    cat "$SBD_EXPORTS/$first.txt" "$SBD_EXPORTS/$NODE_ID.txt" > "$CASE_TMP/expected" || exit 1
    t_assert '清单顺序与登记一致' cmp -s "$all" "$CASE_TMP/expected"
    t_run 0 sbd_dispatch 2 <<< $'A\n0\n'
    sed '2c stale://unrelated' "$CASE_TMP/expected" > "$all" || exit 1
    t_entry_save
    t_run 1 sbd_dispatch 2 <<< a
    t_contains "$CASE_TMP/output" '请输入 r 重建'
    t_absent "$CASE_TMP/output" 'stale://'
    t_absent "$CASE_TMP/output" 'anytls://'
    t_entry_unchanged

    mv "$SBD_EXPORTS/$NODE_ID.txt" "$CASE_TMP/other" || exit 1
    t_run 0 sbd_apply sbd_entry_change "$first" name '再次改名'
    t_assert '其他节点缺文件仍可定点更新' cmp -s "$all" "$SBD_EXPORTS/$first.txt"
    t_entry_save
    t_run 1 sbd_dispatch 2 <<< a
    t_contains "$CASE_TMP/output" '分享清单不完整'
    t_absent "$CASE_TMP/output" 'anytls://'
    t_entry_unchanged
}
invalid_exports() {
    t_seed
    t_entry_add shadowsocks
    local file="$SBD_EXPORTS/$NODE_ID"
    mv "$file.json" "$CASE_TMP/json" && mkdir "$file.json" || exit 1
    t_run 1 sbd_dispatch 2 <<< 1
    t_absent "$CASE_TMP/output" '客户端 JSON: '
    t_contains "$CASE_TMP/output" 'ss://'
    mv "$file.txt" "$CASE_TMP/link" && ln -s "$CASE_TMP/link" "$file.txt" || exit 1
    t_run 1 sbd_export_node "$NODE_ID" link
    t_absent "$CASE_TMP/output" 'ss://'
    t_run 1 sbd_export_links
    t_absent "$CASE_TMP/output" 'ss://'
    mv "$SBD_EXPORTS/links.txt" "$CASE_TMP/all" && ln -s "$CASE_TMP/all" "$SBD_EXPORTS/links.txt" || exit 1
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" name '修复导出'
    t_assert '重建不改写链接目标' cmp -s "$CASE_TMP/all" "$CASE_TMP/link"
    t_assert '重建仅发布普通文件' test ! -L "$SBD_EXPORTS/links.txt"
    t_run 0 sbd_export_links
}
partial_exports() {
    t_seed
    t_entry_add shadowsocks
    local file="$SBD_EXPORTS/$NODE_ID"
    mv "$file.json" "$CASE_TMP/saved-json" || exit 1
    t_entry_save
    t_run 1 sbd_dispatch 2 <<< 1
    t_contains "$CASE_TMP/output" "尚无可读取的已提交导出: $file.json"
    t_contains "$CASE_TMP/output" "$(cat "$file.txt")"
    t_entry_unchanged
    mv "$CASE_TMP/saved-json" "$file.json" || exit 1
    mv "$file.txt" "$CASE_TMP/saved-link" || exit 1
    mv "$SBD_EXPORTS/links.txt" "$CASE_TMP/saved-all" || exit 1
    t_entry_save
    t_run 1 sbd_dispatch 2 <<< 1
    t_contains "$CASE_TMP/output" "客户端 JSON: $file.json"
    t_contains "$CASE_TMP/output" "尚无可读取的已提交导出: $file.txt"
    t_run 1 sbd_dispatch 2 <<< A
    t_contains "$CASE_TMP/output" '分享清单缺失或为空'
    t_entry_unchanged
}
single_node_failure() {
    t_seed
    t_entry_add shadowsocks
    t_entry_save
    t_run 1 sbd_export_node ../outside link
    t_run 1 sbd_export_node node.missing link
    t_entry_unchanged
    mv "$SBD_EXPORTS/$NODE_ID.txt" "$CASE_TMP/saved-link" || exit 1
    t_run 1 sbd_export_node "$NODE_ID" link
    t_absent "$CASE_TMP/output" 'ss://'
    t_assert '缺文件不隐式重建或写 state' jq -e '.revision==1' "$SBD_STATE"
    mv "$CASE_TMP/saved-link" "$SBD_EXPORTS/$NODE_ID.txt" || exit 1
    jq '.nodes[0].client.password=null' "$SBD_REGISTRY" > "$CASE_TMP/bad" || exit 1
    cp "$CASE_TMP/bad" "$SBD_REGISTRY" || exit 1
    t_run 1 sbd_export_node "$NODE_ID" link
    t_absent "$CASE_TMP/output" 'ss://'
    t_run 1 sbd_export_links
    t_absent "$CASE_TMP/output" 'ss://'
    t_assert '坏登记不修改已提交的链接' cmp -s "$SBD_EXPORTS/$NODE_ID.txt" "$ENTRY_SAVED/exports/$NODE_ID.txt"
}
t_case '统一 URI 编码、IPv6、端口规范化和扩展参数回读' uri_contract
t_case '节点元数据缺值与重复明确失败' metadata_contract
t_case '空登记经过真实事务清空派生输出' empty_contract
t_case '列表内选节点看链接/JSON，re/RE 重建，查看不写状态' single_node_contract
t_case '编辑保持编号，清单错配或缺项不展示凭据' ordered_exports
t_case '拒绝目录和软链接，定点重建不写入链接目标' invalid_exports
t_case 'JSON 和链接独立查看，缺少分享清单不触发重建' partial_exports
t_case '单节点资料 ID/缺文件/坏元数据明确失败，不隐式重建' single_node_failure
t_finish
