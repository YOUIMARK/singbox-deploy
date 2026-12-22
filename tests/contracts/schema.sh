#!/usr/bin/env bash
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"

prepare_valid() {
    t_fresh
    t_assert '默认模板启用相对路径规则集缓存' jq -e '
        .experimental.cache_file.enabled==true
        and .experimental.cache_file.path=="assets/cache.db"' "$ROOT/presets/base.json"
    mkdir "$CASE_TMP/stage" || exit 1
    cp "$ROOT/presets/base.json" "$CASE_TMP/stage/config.json" || exit 1
    t_run 0 sbd_prepare_config "$CASE_TMP/stage"
    t_absent "$CASE_TMP/output" 'merged.json.raw'
    t_absent "$CASE_TMP/output" "$SUITE_TMP"
    # $schema 是 JSON 属性名，不是 shell 变量。
    # shellcheck disable=SC2016
    t_assert '本地 schema 引用保留' jq -e '."$schema"=="./schema.json"' "$CASE_TMP/stage/config.json"
    t_run 0 sbd_validate_schema "$CASE_TMP/stage/schema.json" "$CASE_TMP/stage/config.json"
    t_assert '单配置文件保留官方 format 结果' jq -e 'has("log") and has("dns") and has("outbounds") and has("route")' "$CASE_TMP/stage/config.json"
    t_assert '不再生成配置分片目录' test ! -e "$CASE_TMP/stage/config"
}
certificate_paths_only() {
    t_fresh
    mkdir "$CASE_TMP/stage" || exit 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
        -subj /CN=node.example.com -addext subjectAltName=DNS:node.example.com \
        -keyout "$CASE_TMP/key.pem" -out "$CASE_TMP/cert.pem" >/dev/null 2>&1 || exit 1
    jq -n --arg cert "$CASE_TMP/cert.pem" --arg key "$CASE_TMP/key.pem" '{
        "$schema":"./schema.json",
        inbounds:[{type:"anytls",tag:"tls-path",listen:"127.0.0.1",listen_port:18443,
            users:[{name:"fixture",password:"fixture"}],
            tls:{enabled:true,certificate_path:$cert,key_path:$key}}],
        outbounds:[{type:"direct",tag:"direct"}],
        route:{final:"direct"}
    }' > "$CASE_TMP/stage/config.json" || exit 1
    t_run 0 sbd_prepare_config "$CASE_TMP/stage"
    t_assert '格式化后仍使用证书文件路径' jq -e '.inbounds[0].tls|has("certificate_path") and has("key_path")' "$CASE_TMP/stage/config.json"
    t_assert '格式化后不新增内嵌证书' jq -e '.inbounds[0].tls|(has("certificate") or has("key"))|not' "$CASE_TMP/stage/config.json"
}
wrong_type() {
    t_fresh
    "$SBD_BINARY" schema -o "$CASE_TMP/schema.json" || exit 1
    t_run 1 sbd_validate_schema "$CASE_TMP/schema.json" "$ROOT/tests/fixtures/invalid-type.json"
    t_contains "$CASE_TMP/output" 'Schema'
}
semantic_failure() {
    t_fresh
    mkdir "$CASE_TMP/stage" || exit 1
    cp "$ROOT/tests/fixtures/invalid-key.json" "$CASE_TMP/stage/config.json" || exit 1
    t_run 1 sbd_prepare_config "$CASE_TMP/stage"
    t_contains "$CASE_TMP/output" '核心语义检查失败'
}
missing_final_outbound() {
    t_fresh
    mkdir "$CASE_TMP/stage" || exit 1
    cp "$ROOT/tests/fixtures/invalid-reference.json" "$CASE_TMP/stage/config.json" || exit 1
    t_run 1 sbd_prepare_config "$CASE_TMP/stage"
    t_contains "$CASE_TMP/output" 'default outbound not found: missing-outbound'
    t_contains "$CASE_TMP/output" '核心语义检查失败'
    t_assert '坏引用未被手工改写' jq -e '.route.final=="missing-outbound"' "$CASE_TMP/stage/config.json"
}

schema_cache_failure() {
    t_fresh
    printf '%s\n' '{"$schema":"https://json-schema.org/draft/2020-12/schema","type":42}' > "$CASE_TMP/schema.json" || exit 1
    printf '%s\n' '{}' > "$CASE_TMP/config.json" || exit 1
    t_run 1 sbd_validate_schema "$CASE_TMP/schema.json" "$CASE_TMP/config.json"
    t_run 1 sbd_validate_schema "$CASE_TMP/schema.json" "$CASE_TMP/config.json"
    t_contains "$CASE_TMP/output" 'Schema 校验无法完成'
}
cleartext_persisted_urls() {
    t_seed
    mkdir "$CASE_TMP/stage" || exit 1
    t_patch_config '.route.rule_set=[{type:"remote",tag:"cleartext",url:"http://example.com/rules.srs"}]'
    t_run 1 sbd_check_config
    t_contains "$CASE_TMP/output" 'HTTPS'
    cp -- "$SBD_CONFIG" "$CASE_TMP/stage/config.json" || exit 1
    t_run 1 sbd_prepare_config "$CASE_TMP/stage"
    t_contains "$CASE_TMP/output" 'HTTPS'
    t_patch_config '.route.rule_set=[] | .certificate_providers=[{type:"acme",tag:"cleartext",dns01_challenge:{provider:"acmedns",server_url:"http://acme.example.com"}}]'
    t_run 1 sbd_check_config
    t_contains "$CASE_TMP/output" 'HTTPS'
    cp -- "$SBD_CONFIG" "$CASE_TMP/stage/config.json" || exit 1
    t_run 1 sbd_prepare_config "$CASE_TMP/stage"
    t_contains "$CASE_TMP/output" 'HTTPS'
}
python_cwd_isolation() {
    t_seed
    mkdir "$CASE_TMP/py" || exit 1
    printf 'raise RuntimeError("cwd import must not run")\n' > "$CASE_TMP/py/jsonschema.py" || exit 1
    t_run 0 bash -c 'cd "$1" && python3 -I "$2" "$3" "$4"' _ "$CASE_TMP/py" "$SBD_APP/support/validate_schema.py" "$SBD_SCHEMA" "$SBD_CONFIG"
    t_run 0 bash -c 'cd "$1" && _error(){ printf "%s\n" "$*" >&2; } && source "$2/lib/host.sh" && sbd_dependencies' _ "$CASE_TMP/py" "$SBD_APP"
}
version_gate() {
    t_fresh
    printf '#!/usr/bin/env bash\nprintf "sing-box version 1.13.9\\n"\n' > "$CASE_TMP/old-core" || exit 1
    chmod +x "$CASE_TMP/old-core" || exit 1
    SBD_BINARY="$CASE_TMP/old-core"
    t_run 1 sbd_version
    t_contains "$CASE_TMP/output" '至少为 1.14.0'
    printf '#!/usr/bin/env bash\nprintf "1.14.10\\n"\n' > "$CASE_TMP/old-core" || exit 1
    t_run 1 sbd_version
    t_contains "$CASE_TMP/output" '无法识别'
    SBD_BINARY="$CASE_TMP/missing"
    t_run 1 sbd_version
}
array_paths() {
    t_fresh
    t_run 0 "$SBD_TEST_BIN" schema -o "$CASE_TMP/schema.json"
    t_run 0 python3 -I "$ROOT/tests/properties/array_migration.py" "$CASE_TMP/schema.json" "$SBD_TEST_VERSION"
}
t_case '按目标 Schema 迁移单元素数组，限定路径且重复执行结果一致' array_paths
t_case '目标核心生成、校验和 format/check' prepare_valid
t_case '格式化后仍保留证书路径事实' certificate_paths_only
t_case '真实 Schema 拒绝非法枚举值' wrong_type
t_case 'Python 不从当前目录导入模块' python_cwd_isolation
t_case '真实 check 拒绝非法 SS2022 密钥' semantic_failure
t_case '真实 check 拒绝 route.final 引用不存在的出站' missing_final_outbound
t_case '已有 HTTP 规则集和 ACME-DNS 配置被拒绝' cleartext_persisted_urls
t_case 'Schema 元校验缓存不吞掉非法 Schema' schema_cache_failure
t_case '旧核心与缺核心明确拒绝' version_gate
t_finish
