#!/usr/bin/env bash

sbd_policy_begin() {
    python3 -I "$SBD_APP/support/policy_records.py" align "$1" || { _error '策略登记与配置不一致，取消变更'; return 1; }
}

# 只重建暂存登记；提交和失败恢复仍交给现有事务。
sbd_policy_reconcile() {
    local stage="$1" content
    content=$(python3 -I "$SBD_APP/support/policy_records.py" reconcile "$stage") || return 1
    content=$(jq -c .registry <<< "$content") || return 1
    sbd_record_write "$stage/registry.json" "$content"
}

sbd_policy_sync_current() {
    [[ -f "$SBD_CONFIG" ]] || return 0
    sbd_check_config_tidy
}

sbd_policy_bundle() {
    local stage="$1" command="$2" request="${3:-}" content
    content=$(printf '%s' "$request" | python3 -I "$SBD_APP/support/policy_records.py" "$command" "$stage") || return 1
    sbd_record_write "$stage/policy-bundle.json" "$content" || return 1
    content=$(jq -c '.config' "$stage/policy-bundle.json") || return 1
    sbd_record_write "$stage/config.json" "$content" || return 1
    content=$(jq -c '.registry' "$stage/policy-bundle.json") || return 1
    sbd_record_write "$stage/registry.json" "$content"
}

sbd_policy_finish() {
    sbd_prepare_config "$1" || return 1
    python3 -I "$SBD_APP/support/policy_records.py" refs "$1" || return 1
    sbd_policy_bundle "$1" sync
}

sbd_policy_edit() {
    local stage="$1" request="$2"
    sbd_policy_begin "$stage" || return 1
    sbd_policy_bundle "$stage" edit "$request" || return 1
    sbd_policy_finish "$stage"
}

sbd_policy_rule() {
    local stage="$1" area="$2" action="$3" id="$4" value="${5:-}" position="${6:--1}" request
    [[ -n "$value" ]] || value='{}'
    case "$area" in route_rules|dns_rules) ;; *) _error '未知规则区域'; return 1 ;; esac
    if [[ "$area" = route_rules && "$action" != add ]] &&
        jq -e --arg id "$id" 'any(.policy.route_rules[]?; .id==$id and (.group // "" | startswith("reality-tunnel.")))' "$stage/registry.json" >/dev/null; then
        _error 'Tunnel 托管规则不能单独修改或删除；请删除对应节点'
        return 1
    fi
    if [[ "$action" = add ]]; then
        id=$(openssl rand -hex 8) || { _error '生成规则 ID 失败'; return 1; }; id="rule.$id"
    fi
    request=$(jq -n --arg area "$area" --arg action "$action" --arg id "$id" --argjson value "$value" --argjson position "$position" '
        {area:$area,action:$action,id:$id,value:$value} + (if $position>=0 then {position:$position} else {} end)') || { _error '规则请求不是有效 JSON'; return 1; }
    sbd_policy_edit "$stage" "$request"
}

sbd_rule_url() {
    printf '%s' "$1" | sbd_https_urls single || { _error '规则集 URL 必须使用 HTTPS'; return 1; }
}

sbd_rule_extension() {
    local base="${1%%\?*}"
    base="${base%%#*}"
    case "${base##*/}" in
        *.srs) printf 'binary\n' ;;
        *.json) printf 'source\n' ;;
        *) return 1 ;;
    esac
}

sbd_rule_set_list() {
    local config="$1" count
    count=$(jq '(.route.rule_set // []) | length' "$config") || return 1
    if [[ "$count" = 0 ]]; then
        printf '  （暂无规则集；可用 [6] 添加）\n'
        return 0
    fi
    jq -r '(.route.rule_set // [])[] |
        ((.tag // "?") | if type=="array" then join(",") else . end) as $tag |
        (.type // "inline") as $type |
        if $type == "local" then "  \($tag)  local \(.format // "binary")  \(.path // "")"
        elif $type == "remote" then "  \($tag)  remote \(.format // "binary")  \(.url // "")  更新间隔 \(.update_interval // "1d")"
        else "  \($tag)  inline" end' "$config" || return 1
}

# 把文件/URL 规则集落到独立目录，并用核心编译/反编译校验；目录登记为待提交材料。
sbd_rule_material() {
    local stage="$1" origin="$2" kind input format directory id raw
    if ! kind=$(jq -er '.kind' <<< "$origin") || ! input=$(jq -er '.value' <<< "$origin") || ! format=$(jq -er '.format' <<< "$origin"); then
        _error '规则集来源事实不完整'; return 1
    fi
    case "$format" in source|binary) ;; *) _error '规则集格式只能是 source/binary'; return 1 ;; esac
    directory=$(mktemp -d "$stage/set.XXXXXXXX") || { _error '创建规则集候选失败'; return 1; }
    id="${directory##*/}"; directory="$SBD_ASSET_DIR/rule-sets/$id"
    sbd_material_note created_materials "$directory" || return 1
    if ! mkdir -p -- "$SBD_ASSET_DIR/rule-sets" || ! chmod 700 -- "$SBD_ASSET_DIR/rule-sets" || ! mkdir -m 700 -- "$directory"; then
        _error '创建独立规则集路径失败'; return 1
    fi
    raw="$directory/source.json"; [[ "$format" != binary ]] || raw="$directory/rules.srs"
    case "$kind" in
        file)
            [[ "$input" = /* && -f "$input" && -r "$input" ]] || { _error '源规则集须为可读文件的绝对路径'; return 1; }
            cp -- "$input" "$raw" || { _error '复制源规则集失败'; return 1; } ;;
        url)
            sbd_rule_url "$input" || return 1
            sbd_download "$input" "$raw" || return 1 ;;
        *) _error '未知规则集来源'; return 1 ;;
    esac
    if [[ "$format" = source ]]; then
        "$SBD_BINARY" rule-set compile --output "$directory/rules.srs" "$directory/source.json" || { _error '核心编译规则集失败'; return 1; }
    else
        "$SBD_BINARY" rule-set decompile --output "$directory/source.json" "$directory/rules.srs" || { _error '核心解析二进制规则集失败'; return 1; }
    fi
    chmod 600 -- "$directory"/* || { _error '设置规则集文件权限失败'; return 1; }
    SBD_RULE_DIRECTORY="$directory"
}

# 仅本地规则集需要逐个编译材料，其他请求和登记一起批量处理。
sbd_rule_sets_change() {
    local stage="$1" action="$2" entries="$3" indexes i origin request
    indexes=$(jq -ser 'select(length==1) | .[0] | select(type=="array" and length>0) |
        select(all(.[]; (.value|type=="object") and (.value.tag==null or .value.tag==.tag))) |
        [to_entries[] | select(.value.value.type=="local") | .key] | join(" ")' <<< "$entries") ||
        { _error '规则集请求为空、定义无效或原生 tag 不一致'; return 1; }
    for i in $indexes; do
        sbd_rule_set_tag "$(jq -er --argjson i "$i" '.[$i].tag' <<< "$entries")" || return 1
        origin=$(jq -ce --argjson i "$i" '.[$i] | .origin // (.value |
            {kind:"file",value:.path,format:(.format // (if (.path|endswith(".srs")) then "binary" else "source" end))})' <<< "$entries") || return 1
        sbd_rule_material "$stage" "$origin" || return 1
        entries=$(jq -c --argjson i "$i" --argjson origin "$origin" --arg dir "$SBD_RULE_DIRECTORY" '
            .[$i] |= (.origin=$origin | .directory=$dir | .value += {format:"binary",path:($dir+"/rules.srs")})' <<< "$entries") || return 1
    done
    request=$(jq -ce --arg action "$action" --arg cache "$SBD_ASSET_DIR/cache.db" '
        {action:$action,cache:$cache,entries:.}' <<< "$entries") || return 1
    sbd_policy_bundle "$stage" rule-sets "$request"
}

sbd_rule_set_tag_valid() {
    [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_.@!-]{0,63}$ ]]
}

sbd_rule_set_tag() {
    sbd_rule_set_tag_valid "$1" || {
        _error '规则集标识须以字母开头，只含字母、数字、点、横线、下划线、@ 或感叹号，最长 64 字符'
        return 1
    }
}

sbd_rule_set() {
    local stage="$1" action="$2" tag="$3" value="${4:-}" origin="${5:-}" old='' entries
    sbd_rule_set_tag "$tag" || return 1
    sbd_policy_begin "$stage" || return 1
    if [[ "$action" != add ]]; then
        old=$(jq -er --arg tag "$tag" '.policy.rule_sets[]? | select(.id==$tag) | .directory // ""' "$stage/registry.json") || { _error '此规则集未托管'; return 1; }
    fi
    case "$action" in
        update)
            origin=$(jq -ce --arg tag "$tag" '.policy.rule_sets[] | select(.id==$tag) | .origin' "$stage/registry.json") || { _error '没有可重新读取的本地来源'; return 1; }
            value=$(jq -ce --arg tag "$tag" '.route.rule_set[] | select(.tag==$tag and .type=="local")' "$stage/config.json") || { _error 'remote 更新交核心 update_interval，不模拟立即刷新'; return 1; }
            action=replace ;;
        delete) value='{}'; origin=null ;;
        add|replace) ;;
        *) _error '未知规则集操作'; return 1 ;;
    esac
    entries=$(jq -cn --arg tag "$tag" --argjson value "$value" --argjson origin "${origin:-null}" '
        [{tag:$tag,value:$value,origin:$origin}]') || return 1
    sbd_rule_sets_change "$stage" "$action" "$entries" || return 1
    [[ -z "$old" ]] || sbd_material_note retired_materials "$old" || return 1
    sbd_policy_finish "$stage"
}

sbd_rule_sets_add() {
    sbd_policy_begin "$1" || return 1
    sbd_rule_sets_change "$1" add "$2" || return 1
    sbd_policy_finish "$1"
}

sbd_rule_catalog() {
    cat <<'JSON'
[
  {"tag":"geosite-ads","title":"广告拦截 geosite:category-ads-all","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/category-ads-all.srs"},
  {"tag":"geosite-private","title":"私有域名 geosite:private","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/private.srs"},
  {"tag":"geoip-private","title":"私有 IP geoip:private","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/private.srs"},
  {"tag":"geosite-cn","title":"中国域名 geosite:cn","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cn.srs"},
  {"tag":"geoip-cn","title":"中国 IP geoip:cn","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/cn.srs"},
  {"tag":"geosite-google","title":"Google geosite:google","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/google.srs"},
  {"tag":"geosite-youtube","title":"YouTube geosite:youtube","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/youtube.srs"},
  {"tag":"geosite-telegram","title":"Telegram geosite:telegram","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/telegram.srs"},
  {"tag":"geosite-netflix","title":"Netflix geosite:netflix","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/netflix.srs"},
  {"tag":"geosite-ai","title":"AI 服务 geosite:category-ai-!cn","url":"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/category-ai-!cn.srs"}
]
JSON
}

# 名称、目录别名和长名称摘要在一次遍历中处理，保留第一次出现的顺序。
sbd_rule_preset_entries() {
    local catalog entries
    catalog=$(sbd_rule_catalog) || return 1
    entries=$(python3 -I -S - "${2:-geosite}" "$catalog" "$1" <<'PY'
import hashlib
import json
import re
import sys

kind, catalog, raw = sys.argv[1:]
if kind not in ("geosite", "geoip"):
    sys.exit("未知规则集类型")
aliases = {item["tag"]: item["url"] for item in json.loads(catalog)}
entries = {}
for token in re.split(r"[\s,，、;；]+", raw):
    if not token:
        continue
    if not token.isascii():
        sys.exit("预设名称只能使用 ASCII 字符")
    name = token.lower()
    if name.startswith(kind + ":"):
        name = name[len(kind) + 1:]
    if not re.fullmatch(r"[a-z0-9_@.!-]+", name):
        sys.exit("无效的预设名称")
    tag = kind + "-" + name
    if kind == "geosite" and name in aliases:
        tag = name
    if kind == "geosite" and tag in aliases:
        url = aliases[tag]
    else:
        if len(name) > 55:
            tag = kind + "-" + name[:43] + "-" + hashlib.sha256(name.encode()).hexdigest()[:12]
        url = f"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/{kind}/{name}.srs"
    if tag in entries and entries[tag]["value"]["url"] != url:
        sys.exit("不同预设名称生成了相同标识")
    value = dict(type="remote", tag=tag, format="binary", url=url, update_interval="1d")
    entries[tag] = dict(tag=tag, value=value, origin={})
if not entries:
    sys.exit("没有输入预设名称")
print(json.dumps(list(entries.values()), separators=(",", ":")))
PY
    ) || return 1
    SBD_SET_ENTRIES="$entries"
}

# 解析多选编号：逗号/顿号/空白分隔，支持 3-5 区间；去重后按编号升序逐行输出。
sbd_rule_selection() {
    sbd_selection "$1" "$2" sorted
}

# 读取可多选的编号，非法输入重问；结果写入 SBD_REPLY（升序、去重、每行一个）。
sbd_read_selection() {
    local label="$1" count="$2" picked
    while true; do
        sbd_read_required "$label" || return $?
        if picked=$(sbd_rule_selection "$SBD_REPLY" "$count"); then
            SBD_REPLY="$picked"
            return 0
        fi
        _error "请输入 1 到 $count 的编号；可多选，用逗号或空格分隔，也支持 1-3 这样的范围"
    done
}

sbd_rule_set_prompt() {
    local pick source tag url path format base default origin value catalog count i
    sbd_ui_options '[1] 常用规则集（预设目录）' '[2] 自定义链接' '[3] 本地文件' '[4] geosite 预设名称' '[5] geoip 预设名称'
    sbd_read_integer '规则集来源' 1 5 || return $?
    pick="$SBD_REPLY"
    source=remote
    case "$pick" in
        1)
            catalog=$(sbd_rule_catalog) || return 1
            count=$(jq 'length' <<< "$catalog") || return 1
            for ((i=0; i<count; i++)); do
                sbd_ui_rows "[$((i+1))] $(jq -r --argjson i "$i" '.[$i].title' <<< "$catalog")" || return 1
            done
            sbd_read_selection '选择预设规则集（可多选：1,3 或 1-3）' "$count" || return $?
            # 编号已去重升序，按编号顺序展开为 entries，交给一次事务写入。
            SBD_SET_ENTRIES=$(jq -Rsc --argjson catalog "$catalog" '
                split("\n") | map(select(length>0) | tonumber - 1) |
                [ .[] as $i | $catalog[$i] | {tag:.tag,
                    value:{type:"remote",tag:.tag,format:"binary",url:.url,update_interval:"1d"},
                    origin:{}} ]' <<< "$SBD_REPLY") || { _error '构造预设规则集请求失败'; return 1; }
            return 0 ;;
        2)
            while true; do
                sbd_read_required '规则集链接（HTTPS）' || return $?
                url="$SBD_REPLY"
                sbd_rule_url "$url" && break
            done ;;
        3)
            source=local
            while true; do
                sbd_read_required '源文件绝对路径' || return $?
                path="$SBD_REPLY"
                [[ "$path" = /* && -f "$path" && -r "$path" ]] && break
                _error '请输入可读文件的绝对路径'
            done ;;
        4)
            sbd_info 'geosite 名称映射到 MetaCubeX/meta-rules-dat；可输入多个，如 openai,netflix,github'
            while true; do
                sbd_read_required '预设名称（逗号或空格分隔）' || return $?
                sbd_rule_preset_entries "$SBD_REPLY" && return 0
            done ;;
        5)
            sbd_info 'geoip 名称映射到 MetaCubeX/meta-rules-dat；可输入多个，如 cn,private'
            while true; do
                sbd_read_required 'geoip 预设名称（逗号或空格分隔）' || return $?
                sbd_rule_preset_entries "$SBD_REPLY" geoip && return 0
            done ;;
    esac
    if [[ "$source" = local ]]; then base="$path"; else base="$url"; fi
    if [[ -z "${format:-}" ]]; then
        if ! format=$(sbd_rule_extension "$base"); then
            sbd_ui_options '[1] source JSON' '[2] binary SRS'
            sbd_read_integer '文件格式' 1 2 || return $?
            format=source; [[ "$SBD_REPLY" != 2 ]] || format=binary
        fi
    fi
    if [[ "$pick" != 1 ]]; then
        default="${base%%\?*}"
        default="${default%%#*}"
        default="${default##*/}"
        default="${default%.*}"
        sbd_rule_set_tag_valid "$default" || default=''
        while true; do
            if [[ -n "$default" ]]; then sbd_entry_default '规则集名称' "$default" || return $?; else sbd_read_required '规则集名称' || return $?; fi
            tag="$SBD_REPLY"
            sbd_rule_set_tag "$tag" && break
        done
    fi
    if [[ "$source" = remote ]]; then
        value=$(jq -n --arg tag "$tag" --arg url "$url" --arg format "$format" \
            '{type:"remote",tag:$tag,format:$format,url:$url,update_interval:"1d"}') || return 1
        origin='{}'
        sbd_info "规则集 $tag 由核心按 1d 间隔下载并缓存；HTTPS 仅保护传输，核心会自动刷新源站内容"
    else
        value=$(jq -n --arg tag "$tag" '{type:"local",tag:$tag}') || return 1
        origin=$(jq -n --arg path "$path" --arg format "$format" '{kind:"file",value:$path,format:$format}') || return 1
        sbd_info '导入时复制并编译为 SRS；源文件不会被修改'
    fi
    SBD_SET_ENTRIES=$(jq -c -n --arg tag "$tag" --argjson value "$value" --argjson origin "$origin" \
        '[{tag:$tag,value:$value,origin:$origin}]') || { _error '构造规则集请求失败'; return 1; }
}

sbd_rule_add_flow() {
    local rc tags
    rc=0; sbd_rule_set_prompt || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    rc=0; sbd_policy_confirm || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    tags=$(jq -er 'map(.tag) | join(", ")' <<< "$SBD_SET_ENTRIES") || return 1
    sbd_apply sbd_rule_sets_add "$SBD_SET_ENTRIES" || return 1
    sbd_success "规则集 $tags 已添加；在 route.rules 中引用对应 tag 后生效"
}

sbd_rule_set_remove() {
    local values tag count
    values=$(jq -c '[.policy.rule_sets[]? | {id, area:"rule_sets"}]' "$SBD_REGISTRY") || return 1
    [[ "$(jq length <<< "$values")" != 0 ]] || { _error '当前没有可管理的规则集'; return 1; }
    sbd_policy_pick "$values" '选择要删除的规则集' || return $?
    tag="$SBD_REPLY"
    count=$(jq --arg tag "$tag" '[(.route.rules // [])[], (.dns.rules // [])[]] |
        [.. | objects | .rule_set? | select(.!=null) | if type=="array" then .[] else . end |
         select(.==$tag)] | length' "$SBD_CONFIG") || { _error '读取规则集引用失败'; return 1; }
    if [[ "$count" != 0 ]]; then
        _error "仍有 $count 条路由/DNS 规则引用 $tag；请先在 $SBD_CONFIG 删除这些规则"
        return 1
    fi
    sbd_policy_confirm || return $?
    sbd_apply sbd_rule_set delete "$tag" || return 1
    sbd_success "规则集 $tag 已删除"
}

# 列出可被路由规则引用的规则集；脚本托管与手工写入的都包括。
sbd_route_rule_set_values() {
    jq -c '[.route.rule_set[]? | .tag | if type=="array" then .[] else . end
        | select(type=="string" and length>0 and (startswith("sbd-quota-")|not))] | unique' "$1"
}

# 列出可用于 inbound 匹配的入站与 endpoint 标识。
sbd_route_inbound_values() {
    jq -c '[(.inbounds[]?),(.endpoints[]?)] | map(.tag)
        | map(select(type=="string" and length>0)) | unique' "$1"
}

# WARP 是 endpoints 中的 wireguard；兼容旧版 outbounds 与 warp-N 标识。
sbd_route_warp_tags() {
    jq -c '[(.outbounds[]?),(.endpoints[]?)]
        | map(select(.type=="wireguard") | .tag)
        | map(select(type=="string") | select(test("^warp(-[0-9]+)?$")))
        | unique' "$1"
}

sbd_route_custom_outbounds() {
    local config="$1" warp="$2"
    jq -c --argjson warp "$warp" '
        [(.outbounds[]?),(.endpoints[]?)]
        | map(select(.type != "cloudflared"))
        | map(.tag)
        | map(select(type=="string" and length>0 and .!="direct"))
        | map(select(. as $tag | ($warp | index($tag)) == null))
        | unique' "$config"
}

# 解析混输的域名与 IP/CIDR：域名转小写和 Punycode，裸 IP 补全前缀。
sbd_route_custom_parse() {
    python3 -I - "$1" <<'PY'
import ipaddress
import json
import re
import sys

tokens = [t for t in re.split(r"[\s,，、；;]+", sys.argv[1]) if t]
domains, networks = [], []
for raw in tokens:
    value = raw.strip().rstrip(".")
    if not value:
        continue
    try:
        network = ipaddress.ip_network(value, strict=False)
    except ValueError:
        if any(c in value for c in "*/:@?[]#"):
            raise SystemExit(1)
        try:
            name = value.encode("idna").decode("ascii").lower()
            if not value.isascii() and name.encode("ascii").decode("idna") != value.lower():
                raise SystemExit(1)
        except (UnicodeError, ValueError):
            raise SystemExit(1)
        if len(name) > 253 or not all(
            re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
            for label in name.split(".")
        ):
            raise SystemExit(1)
        if name not in domains:
            domains.append(name)
    else:
        text = str(network)
        if text not in networks:
            networks.append(text)
if not domains and not networks:
    raise SystemExit(1)
match = {}
if domains:
    match["domain_suffix"] = domains
if networks:
    match["ip_cidr"] = networks
print(json.dumps(match, separators=(",", ":")))
PY
}

sbd_route_rule_set_prompt() {
    local config="$1" values count raw i tags
    values=$(sbd_route_rule_set_values "$config") || return 1
    count=$(jq 'length' <<< "$values") || return 1
    (( count > 0 )) || { _error "当前没有规则集；请先用 [6] 添加规则集，或直接编辑 $SBD_CONFIG"; return 1; }
    for ((i=0; i<count; i++)); do
        sbd_ui_rows "[$((i+1))] $(jq -r --argjson i "$i" '.[$i]' <<< "$values")" || return 1
    done
    sbd_read_selection '选择规则集（可多选：1,3 或 1-3）' "$count" || return $?
    raw="$SBD_REPLY"
    tags=$(jq -Rsc --argjson values "$values" '
        split("\n") | map(select(length>0) | tonumber - 1)
        | [.[] as $i | $values[$i]]' <<< "$raw") || return 1
    if [[ "$(jq length <<< "$tags")" = 1 ]]; then
        SBD_ROUTE_MATCH=$(jq -c '{rule_set:.[0]}' <<< "$tags") || return 1
    else
        SBD_ROUTE_MATCH=$(jq -c '{rule_set:.}' <<< "$tags") || return 1
    fi
}

sbd_route_custom_prompt() {
    local value
    while true; do
        sbd_read_optional '自定义域名/IP（多个用逗号或空格分隔；域名按后缀匹配）' || return $?
        value="$SBD_REPLY"
        [[ -n "$value" ]] || { _error '请至少输入一个域名或 IP/CIDR'; continue; }
        if SBD_ROUTE_MATCH=$(sbd_route_custom_parse "$value"); then return 0; fi
        _error '请输入有效域名或 IP/CIDR；域名不能包含协议、端口、路径或通配符'
    done
}

sbd_route_match_type_prompt() {
    local pick
    # sbd_ui_prompt 在 lib/input.sh 读取此跨文件标记。
    # shellcheck disable=SC2034
    SBD_UI_AFTER_PROMPT=false
    printf '  '; sbd_ui_item '[1] 规则集'
    printf '   '; sbd_ui_item '[2] 自定义域名/IP'
    printf '   '; sbd_ui_item '[3] inbound'
    printf '\n'
    sbd_read_integer '选择匹配方式' 1 3 || return $?
    pick="$SBD_REPLY"
    SBD_ROUTE_MATCH_KIND="$pick"
}

sbd_route_match_value_prompt() {
    local config="$1"
    case "${SBD_ROUTE_MATCH_KIND:-}" in
        1) sbd_route_rule_set_prompt "$config" ;;
        2) sbd_route_custom_prompt ;;
        3)
            sbd_route_inbound_prompt "$config" || return $?
            SBD_ROUTE_MATCH=$(jq -cn --argjson inbound "$SBD_ROUTE_INBOUND" '
                {inbound:(if ($inbound|length)==1 then $inbound[0] else $inbound end)}') || return 1 ;;
        *) _error '匹配方式未选择'; return 1 ;;
    esac
}

sbd_route_inbound_prompt() {
    local config="$1" values count raw i tags
    SBD_ROUTE_INBOUND='[]'
    values=$(sbd_route_inbound_values "$config") || return 1
    count=$(jq 'length' <<< "$values") || return 1
    if (( count == 0 )); then
        _error '当前没有 inbound/endpoint，无法添加仅 inbound 匹配'
        return 1
    fi
    for ((i=0; i<count; i++)); do
        sbd_ui_rows "[$((i+1))] $(jq -r --argjson i "$i" '.[$i]' <<< "$values")" || return 1
    done
    while true; do
        sbd_read_required '选择 inbound（可多选：1,3 或 1-3）' || return $?
        raw="$SBD_REPLY"
        if ! tags=$(sbd_rule_selection "$raw" "$count"); then
            _error "请输入 1 到 $count 的编号；可多选，用逗号或空格分隔，也支持 1-3 这样的范围"
            continue
        fi
        SBD_ROUTE_INBOUND=$(jq -Rsc --argjson values "$values" '
            split("\n") | map(select(length>0) | tonumber - 1)
            | [.[] as $i | $values[$i]]' <<< "$tags") || return 1
        return 0
    done
}

sbd_route_custom_outbound_prompt() {
    local values="$1" count tag
    count=$(jq 'length' <<< "$values") || return 1
    (( count > 0 )) || { _error '没有除 direct、WARP、cloudflared 外的自定义出口；请先添加出站，或直接编辑配置文件'; return 1; }
    if (( count == 1 )); then
        tag=$(jq -r '.[0]' <<< "$values") || return 1
        sbd_info "使用唯一自定义出口: $tag"
    else
        sbd_policy_pick "$values" '选择自定义出口' || return $?
        tag="$SBD_REPLY"
    fi
    SBD_ROUTE_ACTION=$(jq -cn --arg tag "$tag" '{action:"route",outbound:$tag}') || return 1
}

sbd_route_outbound_prompt() {
    local config="$1" warp custom count i index label tag pick
    warp=$(sbd_route_warp_tags "$config") || return 1
    custom=$(sbd_route_custom_outbounds "$config" "$warp") || return 1
    sbd_ui_options '[1] direct' '[2] 拒绝（reject，drop）'
    index=3
    count=$(jq 'length' <<< "$warp") || return 1
    for ((i=0; i<count; i++)); do
        tag=$(jq -r --argjson i "$i" '.[$i]' <<< "$warp") || return 1
        sbd_ui_rows "[$index] WARP（$tag）" || return 1
        index=$((index+1))
    done
    label='自定义出站（outbounds/endpoints，排除 direct、WARP、cloudflared）'
    sbd_ui_rows "[$index] $label" || return 1
    sbd_read_integer '选择出口' 1 "$index" || return $?
    pick="$SBD_REPLY"
    case "$pick" in
        1) SBD_ROUTE_ACTION='{"action":"route","outbound":"direct"}' ;;
        2) SBD_ROUTE_ACTION='{"action":"reject","method":"drop"}' ;;
        *)
            if (( pick < index )); then
                tag=$(jq -r --argjson i "$((pick-3))" '.[$i]' <<< "$warp") || return 1
                SBD_ROUTE_ACTION=$(jq -cn --arg tag "$tag" '{action:"route",outbound:$tag}') || return 1
            else
                sbd_route_custom_outbound_prompt "$custom" || return $?
            fi ;;
    esac
}

# 域名与 IP 同时存在时改用 logical/or，否则同一规则内的字段会按 AND 处理。
sbd_route_rule_value() {
    local match="$1" action="$2"
    jq -cn --argjson match "$match" --argjson action "$action" '
        if (($match|has("domain_suffix")) and ($match|has("ip_cidr"))) then
            {type:"logical",mode:"or",
             rules:[{domain_suffix:$match.domain_suffix},
                    {ip_cidr:$match.ip_cidr}]} + $action
        else
            $match + $action
        end'
}

sbd_route_rule_add_flow() {
    local config="$1" rc rule
    [[ -f "$config" ]] || { _error '请先创建配置'; return 1; }
    sbd_info '向导支持规则集、域名/IP、inbound 和出口；其他匹配字段请直接编辑配置文件'
    rc=0; sbd_route_match_type_prompt || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    rc=0; sbd_route_match_value_prompt "$config" || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    rc=0; sbd_route_outbound_prompt "$config" || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    rule=$(sbd_route_rule_value "$SBD_ROUTE_MATCH" "$SBD_ROUTE_ACTION") || { _error '构造路由规则失败'; return 1; }
    sbd_info "新规则: $rule"
    sbd_info '规则会追加到 route.rules 末尾；如需调整匹配顺序请编辑配置文件'
    rc=0; sbd_policy_confirm || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    sbd_apply sbd_policy_rule route_rules add '' "$rule" || return 1
    sbd_success '路由规则已添加'
}

sbd_route_rule_remove() {
    local values count i rule choice id
    values=$(jq -c '[.policy.route_rules[]? as $rec | {id:$rec.id, index:$rec.index, rule:$rec.expected}]
        | sort_by(.index)' "$SBD_REGISTRY") || return 1
    count=$(jq 'length' <<< "$values") || return 1
    if (( count == 0 )); then
        _error '当前没有路由规则'
        return 1
    fi
    sbd_info '选择当前配置中的路由规则'
    for ((i=0; i<count; i++)); do
        rule=$(jq -c --argjson i "$i" '.[$i].rule' <<< "$values") || return 1
        sbd_ui_rows "[$((i+1))] $rule" || return 1
    done
    sbd_read_integer '选择要删除的路由规则' 1 "$count" || return $?
    choice="$SBD_REPLY"
    id=$(jq -r --argjson i "$((choice-1))" '.[$i].id' <<< "$values") || return 1
    sbd_policy_confirm || return $?
    sbd_apply sbd_policy_rule route_rules delete "$id" || return 1
    sbd_success '路由规则已删除'
}

sbd_route_defaults() {
    local stage="$1" defaults sets content tags tag
    defaults=$(jq -c '.route.rules // []' "$SBD_APP/presets/base.json") || { _error '读取默认路由规则失败'; return 1; }
    sets=$(jq -c '.route.rule_set // []' "$SBD_APP/presets/base.json") || { _error '读取默认规则集失败'; return 1; }
    jq -e 'type=="array" and length>0' <<< "$defaults" >/dev/null || { _error '默认路由规则缺失'; return 1; }
    jq -e 'type=="array"' <<< "$sets" >/dev/null || { _error '默认规则集无效'; return 1; }
    sbd_policy_begin "$stage" || return 1
    if [[ "$(jq 'length' <<< "$sets")" != 0 ]]; then
        content=$(jq --argjson sets "$sets" '
            (.route.rule_set // []) as $old
            | .route.rule_set = (reduce $sets[] as $set ($old;
                if any(.[]; .tag == $set.tag) then . else . + [$set] end))
        ' "$stage/config.json") || { _error '补齐默认规则集失败'; return 1; }
        if jq -e 'any(.route.rule_set[]?; .type == "remote")' <<< "$content" >/dev/null \
            && jq -e '.experimental.cache_file == null' <<< "$content" >/dev/null; then
            content=$(jq --arg path "$SBD_ASSET_DIR/cache.db" \
                '.experimental.cache_file={enabled:true,path:$path}' <<< "$content") || { _error '启用规则集缓存失败'; return 1; }
        fi
        sbd_record_write "$stage/config.json" "$content" || return 1
        sbd_policy_reconcile "$stage" || return 1
    fi
    content=$(python3 -I "$SBD_APP/support/policy_records.py" defaults "$stage" "$defaults") || { _error '补齐默认路由规则失败'; return 1; }
    sbd_record_write "$stage/config.json" "$(jq -c '.config' <<< "$content")" || return 1
    sbd_record_write "$stage/registry.json" "$(jq -c '.registry' <<< "$content")" || return 1
    tags=$(jq -r '.policy.connectors[]? | select(.expected.type=="cloudflared") | .id' "$stage/registry.json") || return 1
    while IFS= read -r tag; do
        [[ -z "$tag" ]] || sbd_peer_cloudflared_route "$stage" "$tag" add || return 1
    done <<< "$tags"
    sbd_policy_finish "$stage"
}

sbd_rule_defaults_prompt() {
    local rc
    sbd_info '默认规则：sniff 嗅探、DNS 流量交给内置 DNS、resolve 域名解析、私网与规则集 reject drop'
    sbd_info '只补齐缺失的默认规则；已有自定义路由规则保留'
    rc=0; sbd_policy_confirm || rc=$?
    [[ "$rc" != 2 ]] || return 2
    [[ "$rc" = 0 ]] || return 1
    sbd_apply sbd_route_defaults || return 1
    sbd_success '默认路由规则已补齐'
}

sbd_policy_pick() {
    local values="$1" label="$2" count i text
    count=$(jq -er 'length' <<< "$values") || return 1
    (( count > 0 )) || { _error '暂无可选择对象'; return 1; }
    for ((i=0; i<count; i++)); do
        text=$(jq -r --argjson i "$i" '.[$i] | if type=="string" then . else (.id // .tag) end' <<< "$values") || return 1
        sbd_ui_rows "[$((i+1))] $text"
    done
    sbd_read_integer "$label" 1 "$count" || return $?
    SBD_REPLY=$(jq -r --argjson i "$((SBD_REPLY-1))" '.[$i] | if type=="string" then . else (.id // .tag) end' <<< "$values") || return 1
}

sbd_policy_target() {
    local kind="$1" mode="${2:-manual}" values config="$SBD_CONFIG"
    [[ -f "$config" ]] || config="$SBD_APP/presets/base.json"
    case "$kind" in
        dns) values=$(jq -c '[.dns.servers[]?.tag]' "$config") ;;
        outbound) values=$(jq -c '[(.outbounds[]?,.endpoints[]?)|.tag]' "$config") ;;
        rule_set) values=$(jq -c '[.route.rule_set[]?.tag|if type=="array" then .[] else . end]' "$config") ;;
        inbound) values=$(jq -c '[(.inbounds[]?,.endpoints[]?)|.tag]' "$config") ;;
        *) _error '未知目标类型'; return 1 ;;
    esac || { _error '读取原生目标失败'; return 1; }
    values=$(jq -c 'map(select(type=="string" and length>0))' <<< "$values") || return 1
    if [[ "$mode" = default && "$kind" = dns ]]; then
        SBD_REPLY=$(jq -er '(.route.default_domain_resolver | if type=="object" then .server else . end) // .dns.final // .dns.servers[0].tag | select(type=="string" and length>0)' "$config") || { _error '没有可用的默认 DNS'; return 1; }
        jq -e --arg tag "$SBD_REPLY" 'index($tag)!=null' <<< "$values" >/dev/null || { _error '默认 DNS 标识不存在'; return 1; }
        return 0
    fi
    if [[ "$mode" = auto ]] && [[ "$(jq length <<< "$values")" = 1 ]]; then
        [[ "${SBD_UI_EOF:-false}" != true ]] || return 2
        SBD_REPLY=$(jq -er '.[0]' <<< "$values") || return 1
        sbd_info "使用唯一目标: $SBD_REPLY"
        return 0
    fi
    sbd_policy_pick "$values" '选择目标标识'
}

sbd_policy_confirm() {
    sbd_read_required '确认提交并按需重启？输入 y 确认，其他输入取消' || return $?
    [[ "$SBD_REPLY" = y ]] || return 2
}

sbd_rules_menu() {
    local choice rc page config
    while true; do
        sbd_ui_menu '分流设置' '[1] 查看路由规则' '[2] 添加路由规则' '[3] 删除路由规则' \
            '[4] 查看 DNS 规则' '[5] 查看规则集' '[6] 添加规则集' \
            '[7] 删除规则集' '[8] 恢复默认路由规则' '[0] 返回'
        sbd_config_hint
        page="$SBD_UI_PAGE"
        sbd_read_integer '请选择' 0 8 || return 0; choice="$SBD_REPLY"
        [[ "$choice" != 0 ]] || return 0
        config="$SBD_CONFIG"; [[ -f "$config" ]] || config="$SBD_APP/presets/base.json"
        case "$choice" in
            1) jq '.route.rules // []' "$config" || { _error '读取路由规则失败'; return 1; } ;;
            2)
                [[ -f "$SBD_CONFIG" ]] || { _error '请先创建配置'; continue; }
                rc=0; sbd_route_rule_add_flow "$SBD_CONFIG" || rc=$?
                [[ "$rc" = 2 ]] || sbd_ui_pause "$page"; continue ;;
            3)
                [[ -f "$SBD_CONFIG" ]] || { _error '请先创建配置'; continue; }
                rc=0; sbd_route_rule_remove || rc=$?
                [[ "$rc" = 2 ]] || sbd_ui_pause "$page"; continue ;;
            4) jq '.dns.rules // []' "$config" || { _error '读取 DNS 规则失败'; return 1; } ;;
            5) sbd_rule_set_list "$config" || return 1 ;;
            6)
                [[ -f "$SBD_CONFIG" ]] || { _error '请先创建配置'; continue; }
                rc=0; sbd_rule_add_flow || rc=$?
                [[ "$rc" = 2 ]] || sbd_ui_pause "$page"; continue ;;
            7)
                [[ -f "$SBD_CONFIG" ]] || { _error '请先创建配置'; continue; }
                rc=0; sbd_rule_set_remove || rc=$?
                [[ "$rc" = 2 ]] || sbd_ui_pause "$page"; continue ;;
            8)
                [[ -f "$SBD_CONFIG" ]] || { _error '请先创建配置'; continue; }
                rc=0; sbd_rule_defaults_prompt || rc=$?
                [[ "$rc" = 2 ]] || sbd_ui_pause "$page"; continue ;;
        esac
        sbd_ui_pause "$page"
    done
}
