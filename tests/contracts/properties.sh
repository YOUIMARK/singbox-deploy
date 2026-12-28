#!/usr/bin/env bash
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"

link_properties() {
    t_run 0 python3 -I "$ROOT/tests/properties/link_invariants.py"
    t_contains "$CASE_TMP/output" 'link-properties ok:'
}

policy_properties() {
    t_run 0 python3 -I "$ROOT/tests/properties/policy_invariants.py"
    t_contains "$CASE_TMP/output" 'policy-properties ok:'
}

selection_properties() {
    local a b c raw
    for a in 1 2 3; do
        for b in 1 2 3; do
            for c in 1 2 3; do
                raw="0$a，$b、$c"
                t_run 0 sbd_rule_selection "$raw" 3
                t_assert '多选等于升序集合' cmp "$CASE_TMP/output" <(printf '%s\n' "$a" "$b" "$c" | sort -u)
                if (( a == b || a == c || b == c )); then
                    t_run 1 sbd_entry_batch_choices "$raw" 3
                    t_assert '禁止输出合法前缀' test ! -s "$CASE_TMP/output"
                else
                    t_run 0 sbd_entry_batch_choices "$raw" 3
                    t_assert '节点按输入顺序创建' cmp "$CASE_TMP/output" <(printf '%s\n' "$a" "$b" "$c")
                fi
            done
        done
    done
    for raw in '0' '4' '2-1' '1-4' '1,xx' $'1\n2' '999999999999999999999'; do
        t_run 1 sbd_rule_selection "$raw" 3
        t_run 1 sbd_entry_batch_choices "$raw" 3
    done
    t_run 1 sbd_entry_batch_choices '2-3,01-2' 3
    t_run 0 sbd_rule_selection '2-3,01-2' 3
    t_assert '重叠区间合并' cmp "$CASE_TMP/output" <(printf '1\n2\n3\n')
}

preset_properties() {
    local kind n name slug digest
    for kind in geosite geoip; do
        for n in 4 42 43 54 55 56 57 128; do
            printf -v name '%0*d!cn' "$((n-3))" 0
            slug=$name
            if (( n > 55 )); then
                digest=$(printf '%s' "$name" | sha256sum) || exit 1
                slug="${name:0:43}-${digest:0:12}"
            fi
            t_run 0 sbd_rule_preset_entries "$kind:$name；CN,$name，cn" "$kind"
            # shellcheck disable=SC2016
            t_assert 'tag 长度有界，URL 不截断，大小写与重复项归一' jq -e \
                --arg tag "$kind-$slug" --arg kind "$kind" --arg name "$name" '
                map(.tag)==[$tag,($kind+"-cn")] and (.[0].tag|length)<=64 and
                (.[0].value.url|endswith("/"+$kind+"/"+$name+".srs"))' <<< "$SBD_SET_ENTRIES"
        done
    done
    t_run 0 sbd_rule_preset_entries 'ai,GEOSITE-AI,ads,geosite:ads'
    t_assert '目录别名保留真实文件名' jq -e '
        map(.value.url|split("/")[-1])==["category-ai-!cn.srs","category-ads-all.srs"]' <<< "$SBD_SET_ENTRIES"
}

url_properties() {
    local invalid valid
    for valid in 'https://[2001:db8::1]:8443/path' 'https://example.org/规则.srs?x=a%20b'; do
        t_run 0 sbd_rule_url "$valid"
        t_run 0 sbd_tls_acme_url "$valid"
    done
    printf '%s\n' '{"certificate_providers":[{"type":"acme"},{"type":"acme","dns01_challenge":{"server_url":""}}]}' > "$CASE_TMP/config.json"
    t_run 0 sbd_config_url_contract "$CASE_TMP/config.json"
    t_run 1 sbd_tls_acme_url ''
    for invalid in 'http://a.invalid' 'https://a.invalid:0' 'https://a.invalid:65536' \
        'https://a.invalid:abc' 'https://u@a.invalid' $'https://a.invalid/\nhttps://b.invalid/' $'https://a.invalid/\tx'; do
        t_run 1 sbd_rule_url "$invalid"
        t_run 1 sbd_tls_acme_url "$invalid"
        jq -n --arg bad "$invalid" '{route:{rule_set:[{type:"remote",url:"https://ok.invalid"},
            {type:"remote",url:$bad}]}}' > "$CASE_TMP/config.json" || exit 1
        t_run 1 sbd_config_url_contract "$CASE_TMP/config.json"
        jq -n --arg bad "$invalid" '{certificate_providers:[{type:"acme",dns01_challenge:{server_url:$bad}}]}' \
            > "$CASE_TMP/config.json" || exit 1
        t_run 1 sbd_config_url_contract "$CASE_TMP/config.json"
        t_absent "$CASE_TMP/output" 'a.invalid'
    done
}

export_properties() {
    local id other ids expected item
    printf 'test://one\n' > "$CASE_TMP/a.txt" || exit 1
    printf 'test://two\n' > "$CASE_TMP/b.txt" || exit 1
    printf 'test://bad\nextra\n' > "$CASE_TMP/multi.txt" || exit 1
    ln -s a.txt "$CASE_TMP/symlink.txt" || exit 1
    for id in b a missing multi symlink; do
        for other in b a missing multi symlink; do
            [[ "$id" != "$other" ]] || continue
            ids="$id"$'\n'"$other"
            expected=''
            for item in "$id" "$other"; do
                case "$item" in
                    a) expected+=$'test://one\n' ;;
                    b) expected+=$'test://two\n' ;;
                esac
            done
            t_run 0 sbd_export_collect "$CASE_TMP" "$ids" available
            t_assert '定点重建按登记顺序保留有效文件' cmp "$CASE_TMP/output" <(printf '%s' "$expected")
            if [[ "$id" = [ab] && "$other" = [ab] ]]; then
                t_run 0 sbd_export_collect "$CASE_TMP" "$ids" complete
                t_assert '完整清单顺序不变' cmp "$CASE_TMP/output" <(printf '%s' "$expected")
            else
                t_run 1 sbd_export_collect "$CASE_TMP" "$ids" complete
            fi
        done
    done
}

t_case '按登记顺序导出，区分定点重建和完整清单' export_properties
t_case '批量编号的顺序、重复、边界与非法后缀' selection_properties
t_case '规则集名称的归一化、感叹号、目录别名及摘要边界' preset_properties
t_case '单项与整批 HTTPS 校验均拒绝非法地址' url_properties
t_case '分享链接属性：拒绝静默丢字段且随机变异不泄漏内部异常' link_properties
t_case '策略登记属性：任意编辑后登记闭包、身份稳定且重排幂等' policy_properties
t_case '按用户累计快照丢帧、重放、重置、换核和异常整帧' python3 -IBS "$ROOT/tests/properties/user_totals.py"
t_finish
