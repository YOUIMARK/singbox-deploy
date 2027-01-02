#!/usr/bin/env bash

sbd_object() {
    jq -es 'length == 1 and (.[0] | type == "object")' "$1" >/dev/null 2>&1
}

# 同目录临时文件写入并复核字节后 rename，避免中断或并发读取看到半写文件。
sbd_atomic_file() {
    local source="$1" target="$2" mode="${3:-600}" tmp
    [[ -f "$source" && ! -d "$target" ]] || { _error "文件提交源或目标无效: $target"; return 1; }
    tmp=$(mktemp "${target}.XXXXXX") || { _error "无法创建提交临时文件: $target"; return 1; }
    if ! cp -- "$source" "$tmp" || ! cmp -s -- "$source" "$tmp" || ! chmod "$mode" -- "$tmp" || ! mv -f -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        _error "文件提交失败: $target"
        return 1
    fi
}

sbd_record_write() {
    local target="$1" content="$2" tmp
    tmp=$(mktemp "${target}.record.XXXXXX") || { _error "无法暂存记录: $target"; return 1; }
    if ! printf '%s\n' "$content" > "$tmp" || ! sbd_object "$tmp"; then
        rm -f -- "$tmp"
        _error "记录必须是单个 JSON 对象: $target"
        return 1
    fi
    # mktemp 已在目标目录生成 0600 文件，直接发布校验过的同一份记录。
    if [[ -d "$target" ]] || ! mv -f -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        _error "记录提交失败: $target"
        return 1
    fi
}

sbd_record_read() {
    local path="$1"
    [[ -e "$path" ]] || { _error "记录不存在: $path"; return 1; }
    sbd_object "$path" || { _error "记录不可读或损坏: $path"; return 1; }
    cat -- "$path" || { _error "读取记录失败: $path"; return 1; }
}

sbd_records_check() {
    jq -es 'length==1 and (.[0] | type=="object" and .format==1 and
        (.revision | type=="number" and .>=0 and .==floor))' "$1/state.json" >/dev/null 2>&1 ||
        { _error 'state 格式或修订号无效'; return 1; }
    jq -es '
        def tls_ok: if has("tls") then
            (.tls|type=="object") and ((.tls.providers // [])|type=="array" and all(.[];type=="string" and length>0) and length==(unique|length)) and
            ((.tls.certificates // [])|type=="array" and all(.[];
                (.id|type=="string" and length>0) and (.kind=="import" or .kind=="self_signed") and
                (.server_name|type=="string" and length>0) and (.certificate_path|type=="string" and startswith("/")) and
                (.key_path|type=="string" and startswith("/")) and (.directory|type=="string")) and
                ([.[].id]|length==(unique|length)))
        else true end;
        def policy_ok: if has("policy") then
            .policy|type=="object" and all(to_entries[]; .key as $key | .value|type=="array" and all(.[];
                (.id|type=="string" and length>0) and (.expected|type=="object") and
                (if $key=="route_rules" or $key=="dns_rules" then (.index|type=="number" and floor==. and .>=0) else true end)))
        else true end;
        if length!=1 or (.[0]|type)!="object" or .[0].format!=1 or (.[0].nodes|type)!="array"
        then error("registry 格式无效")
        elif (.[0]|tls_ok|not) then error("TLS 元数据无效")
        elif (.[0]|policy_ok|not) then error("策略登记元数据无效")
        else true end' "$1/registry.json" >/dev/null || { _error '登记校验失败'; return 1; }
}
