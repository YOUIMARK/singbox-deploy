#!/usr/bin/env bash

# WARP 注册来源按 warp-reg.sh → wgcf-cli → 第三方 API 回退；失败时不修改配置。
SBD_PEER_WARP_REG_URL='https://raw.githubusercontent.com/chise0713/warp-reg.sh/master/warp-reg.sh'
SBD_PEER_WARP_WGCF_URL='https://github.com/ArchiveNetwork/wgcf-cli/releases/download/v0.3.6'
SBD_PEER_WARP_API='https://warp.cloudflare.now.cc/?run=register&format=sing-box'

sbd_peer_cloudflared_route() {
    local stage="$1" tag="$2" action="$3" id="cloudflared.$2" request index owned
    if [[ "$action" = delete ]]; then
        if jq -e --arg id "$id" --arg tag "$tag" \
            'any(.policy.route_rules[]?; .id==$id and .group==$id and .expected.inbound==$tag and (.expected.action//"route")=="route" and .expected.outbound=="direct" and ((.expected|keys)-["action","inbound","outbound"]|length)==0)' \
            "$stage/registry.json" >/dev/null; then
            request=$(jq -n --arg id "$id" '{area:"route_rules",action:"delete",id:$id,value:{}}') || return 1
            sbd_policy_bundle "$stage" edit "$request" || return 1
        fi
        return 0
    fi

    index=$(jq -r '[.route.rules // [] | to_entries[] | select(.value.ip_is_private==true and .value.action=="reject") | .key][0] // -1' "$stage/config.json") || return 1
    [[ "$index" != -1 ]] || return 0
    if jq -e --arg tag "$tag" --argjson index "$index" \
        'any(.route.rules[:$index][]; (.inbound | if type=="array" then index($tag)!=null else .==$tag end) and (.action//"route")=="route" and .outbound=="direct" and ((keys)-["action","inbound","outbound"]|length)==0)' \
        "$stage/config.json" >/dev/null; then
        return 0
    fi
    if jq -e --arg id "$id" 'any(.policy.route_rules[]?; .id==$id)' "$stage/registry.json" >/dev/null; then
        owned=$(jq -er --arg id "$id" --arg tag "$tag" '
            .policy.route_rules[] | select(.id==$id and .group==$id and .expected.inbound==$tag
            and (.expected.action//"route")=="route" and .expected.outbound=="direct"
            and ((.expected|keys)-["action","inbound","outbound"]|length)==0) | .index' "$stage/registry.json") || {
            _error 'Cloudflare Tunnel 路由规则标识已被占用'; return 1;
        }
        # 恢复默认规则会把私网拒绝提前；移动原托管例外并保留规则 ID。
        if (( owned > index )); then
            request=$(jq -n --arg id "$id" --argjson position "$index" '{area:"route_rules",action:"move",id:$id,position:$position}') || return 1
            sbd_policy_bundle "$stage" edit "$request" || return 1
        fi
        return 0
    fi
    request=$(jq -n --arg id "$id" --arg tag "$tag" --argjson position "$index" \
        '{area:"route_rules",action:"add",id:$id,position:$position,value:{inbound:$tag,action:"route",outbound:"direct"},group:$id}') || return 1
    sbd_policy_bundle "$stage" edit "$request"
}

sbd_peer_change() {
    local stage="$1" area="$2" action="$3" tag="$4" value="${5:-}" kind old request port exclude=''
    case "$area" in endpoints|connectors) ;; *) _error '未知连接对象区域'; return 1 ;; esac
    sbd_tls_tag "$tag" || return 1
    sbd_policy_begin "$stage" || return 1
    if [[ "$action" != add ]]; then
        old=$(jq -ce --arg area "$area" --arg tag "$tag" '.policy[$area][]? | select(.id==$tag) | .expected' "$stage/registry.json") || { _error '此连接对象未托管，不自动接管'; return 1; }
        exclude="$tag"
        kind=$(jq -r '.type' <<< "$old") || return 1
    fi
    if [[ "$action" = on_demand ]]; then
        sbd_core_supports on_demand || { _error '当前核心不支持 WireGuard 按需连接'; return 1; }
        [[ "$area:$kind" = endpoints:wireguard && ( "$value" = true || "$value" = false ) ]] || { _error '按需连接参数无效'; return 1; }
        value=$(jq --argjson enable "$value" 'if $enable then .on_demand=true else del(.on_demand) end' <<< "$old") || return 1
        action=replace
    fi
    if [[ "$action" = delete ]]; then value='{}'
    elif [[ "$action" = add || "$action" = replace ]]; then
        kind=$(jq -er '.type' <<< "$value") || { _error '缺少原生连接对象类型'; return 1; }
        case "$area:$kind" in endpoints:wireguard|connectors:cloudflared) ;; *) _error '此面板只管理 WireGuard 与 Cloudflare Tunnel'; return 1 ;; esac
        jq -e --arg tag "$tag" '.tag==$tag' <<< "$value" >/dev/null || { _error '连接对象须使用选定的原生 tag'; return 1; }
        if [[ "$action" = replace && "$(jq -r '.type' <<< "$old")" != "$kind" ]]; then _error '更换类型请新建对象并迁移引用，不复用旧身份'; return 1; fi
        if [[ "$action" = add ]]; then
            jq -e --arg tag "$tag" 'all((.inbounds[]?,.outbounds[]?,.endpoints[]?);.tag!=$tag)' "$stage/config.json" >/dev/null || { _error '连接标识已被占用，不覆盖既有配置'; return 1; }
        fi
        if [[ "$kind" = wireguard ]]; then
            port=$(sbd_integer "$(jq -r '.listen_port // 0' <<< "$value")" 0 65535) || { _error 'UDP 监听端口无效'; return 1; }
            if [[ "$port" != 0 ]]; then sbd_entry_port "$stage" :: "$port" udp "$exclude" || return 1; fi
        fi
    else _error '未知连接对象操作'; return 1; fi
    request=$(jq -n --arg area "$area" --arg action "$action" --arg tag "$tag" --slurpfile value <(printf '%s' "$value") '{area:$area,action:$action,id:$tag,value:$value[0]}') || { _error '连接对象请求不是有效 JSON'; return 1; }
    if [[ "$area" = connectors && "$kind" = cloudflared && "$action" = delete ]]; then
        sbd_peer_cloudflared_route "$stage" "$tag" "$action" || return 1
    fi
    sbd_policy_bundle "$stage" edit "$request" || return 1
    if [[ "$area" = connectors && "$kind" = cloudflared && "$action" != delete ]]; then
        sbd_peer_cloudflared_route "$stage" "$tag" "$action" || return 1
    fi
    sbd_policy_finish "$stage"
}

sbd_peer_key() {
    python3 -I -c 'import base64, binascii, sys
try:
    if len(base64.b64decode(sys.stdin.read().strip(), validate=True)) != 32:
        raise ValueError()
except (ValueError, binascii.Error):
    raise SystemExit(1)' || { _error 'WireGuard 密钥须为标准 Base64 编码的 32 bytes'; return 1; }
}

sbd_peer_key_prompt() {
    local label="$1" optional="${2:-false}" value
    while true; do
        if [[ "$optional" = true ]]; then sbd_read_optional "$label（可不设置）" || return $?
        else sbd_read_required "$label" || return $?; fi
        value="$SBD_REPLY"
        if [[ "$optional" = true && -z "$value" ]]; then return 0; fi
        sbd_peer_key <<< "$value" && return 0
    done
}

sbd_peer_prefix_prompt() {
    local field="$1" value
    while true; do
        sbd_read_required "$field（多个用逗号分隔，中英文均可）" || return $?
        if value=$(python3 -I - "$field" "$SBD_REPLY" <<'PY'
import ipaddress, json, sys
try:
    parse = ipaddress.ip_interface if sys.argv[1] == "address" else lambda v: ipaddress.ip_network(v, strict=False)
    raw = sys.argv[2].replace("，", ",").replace("、", ",").replace("；", ",")
    print(json.dumps([str(parse(v.strip())) for v in raw.split(",")]))
except ValueError:
    raise SystemExit(1)
PY
        ); then SBD_REPLY="$value"; return 0; fi
        _error '请输入有效的接口地址/前缀或允许的 IP/CIDR'
    done
}

sbd_peer_tag_free() {
    local base="$1" config="$SBD_CONFIG" candidate index=2
    [[ -f "$config" ]] || config="$SBD_APP/presets/base.json"
    candidate="$base"
    while jq -e --arg tag "$candidate" 'any((.inbounds[]?,.outbounds[]?,.endpoints[]?);.tag==$tag)' "$config" >/dev/null 2>&1; do
        candidate="$base-$index"
        index=$((index+1))
        (( index <= 99 )) || break
    done
    printf '%s\n' "$candidate"
}

sbd_peer_tag_prompt() {
    local default="${1:-}" area="${2:-connections}" config="$SBD_CONFIG" rc
    [[ -f "$config" ]] || config="$SBD_APP/presets/base.json"
    while true; do
        # 默认值只给一次：重问时不再提供，避免回车反复选中已被占用的 tag。
        if [[ -n "$default" ]]; then sbd_entry_default '原生 tag' "$default" || return $?; default=''
        else sbd_read_required '原生 tag' || return $?; fi
        sbd_tls_tag "$SBD_REPLY" || continue
        if jq -e --arg tag "$SBD_REPLY" --arg area "$area" 'if $area=="dns" then any(.dns.servers[]?;.tag==$tag) else any((.inbounds[]?,.outbounds[]?,.endpoints[]?);.tag==$tag) end' "$config" >/dev/null; then
            _error '此 tag 已占用，请重新填写该字段'
        else
            rc=$?; [[ "$rc" = 1 ]] || { _error '无法核对现有 tag'; return 1; }
            return 0
        fi
    done
}

sbd_peer_warp_http_get() {
    local url="$1" target="$2" code
    [[ -n "$url" && -n "$target" ]] || return 1
    case "$url" in https://*) ;; *) return 1 ;; esac
    SBD_PEER_WARP_HTTP_CODE=''
    : > "$target" || return 1
    if command -v curl >/dev/null 2>&1; then
        code=$(curl -sSL --proto '=https' --proto-redir '=https' --max-redirs 5 \
            --connect-timeout 8 --max-time 25 -o "$target" -w '%{http_code}' "$url" 2>/dev/null) || return 1
        SBD_PEER_WARP_HTTP_CODE="$code"
        [[ "$code" = 2* ]] || return 1
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 25 -O "$target" "$url" 2>/dev/null || return 1
        SBD_PEER_WARP_HTTP_CODE='000'
    else
        return 1
    fi
    [[ -s "$target" ]]
}

sbd_peer_warp_error_from_body() {
    local target="$1" message=''
    [[ -s "$target" ]] || return 1
    message=$(jq -r '(.error // .message // empty) | if type=="string" then . else tojson end' "$target" 2>/dev/null) || message=''
    if [[ -z "$message" ]]; then
        message=$(head -c 200 "$target" 2>/dev/null | tr '\n' ' ')
    fi
    [[ -n "$message" ]] || return 1
    if [[ -n "${SBD_PEER_WARP_HTTP_CODE:-}" && "$SBD_PEER_WARP_HTTP_CODE" != 000 ]]; then
        SBD_PEER_WARP_ERROR="HTTP $SBD_PEER_WARP_HTTP_CODE: $message"
    else
        SBD_PEER_WARP_ERROR="$message"
    fi
}

sbd_peer_warp_download() {
    local target="$1"
    [[ -n "$target" ]] || return 1
    SBD_PEER_WARP_ERROR=''
    if ! sbd_peer_warp_http_get "$SBD_PEER_WARP_API" "$target"; then
        sbd_peer_warp_error_from_body "$target" || SBD_PEER_WARP_ERROR='未取得注册 API 响应'
        return 1
    fi
    [[ -s "$target" ]]
}

sbd_peer_warp_run() {
    local timeout_s="${1:-30}" kind=''
    shift
    [[ "$#" -gt 0 ]] || return 1
    # 外部注册工具可能因网络半开阻塞；timeout 无法包裹 shell 函数，函数自身限时由调用方负责。
    kind=$(type -t "$1" 2>/dev/null) || kind=''
    case "$kind" in
        function|builtin) "$@" </dev/null; return $? ;;
    esac
    if command -v timeout >/dev/null 2>&1; then
        timeout "$timeout_s" "$@" </dev/null
    else
        "$@" </dev/null
    fi
}

# warp-reg.sh 在缺 xxd/python3 时会先向 stdout 打印安装提示；从首个 JSON 起点开始保留。
sbd_peer_warp_trim_reg() {   # <outfile>
    local target="${1:-}" tmp
    [[ -n "$target" && -f "$target" ]] || return 1
    tmp="$target.trim"
    awk 'seen || /^[[:space:]]*\{/ { seen=1; print }' "$target" > "$tmp" || {
        rm -f -- "$tmp"
        return 1
    }
    mv -- "$tmp" "$target" || {
        rm -f -- "$tmp"
        return 1
    }
}

sbd_peer_warp_fetch_reg() {
    local target="$1" script='' rc=0 local_failed=0
    [[ -n "$target" ]] || return 1
    SBD_PEER_WARP_ERROR=''
    : > "$target" || return 1
    if command -v warp-reg >/dev/null 2>&1; then
        sbd_peer_warp_run 30 warp-reg >"$target" 2>/dev/null || { rc=$?; local_failed=1; }
    elif command -v warp-reg.sh >/dev/null 2>&1; then
        sbd_peer_warp_run 30 warp-reg.sh >"$target" 2>/dev/null || { rc=$?; local_failed=1; }
    fi
    if [[ "$rc" = 0 && -s "$target" ]]; then
        sbd_peer_warp_trim_reg "$target" || { SBD_PEER_WARP_ERROR='warp-reg 输出无法读取'; return 1; }
        [[ -s "$target" ]] && return 0
    fi
    if ((local_failed)); then SBD_PEER_WARP_ERROR='本机 warp-reg 执行失败'; fi

    # 远程脚本按 Debian 包管理器编写；Alpine 上直接回退到 wgcf/API，避免无效执行。
    if command -v apk >/dev/null 2>&1; then
        SBD_PEER_WARP_ERROR='远程 warp-reg.sh 不支持 Alpine'
        return 1
    fi

    rc=0
    script=$(mktemp "${TMPDIR:-/tmp}/sbd-warp-reg.XXXXXX") || {
        SBD_PEER_WARP_ERROR='无法创建临时文件'
        return 1
    }
    if ! sbd_peer_warp_http_get "$SBD_PEER_WARP_REG_URL" "$script"; then
        rm -f -- "$script"
        SBD_PEER_WARP_ERROR='下载 warp-reg 脚本失败'
        return 1
    fi
    : > "$target" || { rm -f -- "$script"; return 1; }
    sbd_peer_warp_run 30 bash "$script" >"$target" 2>/dev/null || rc=$?
    rm -f -- "$script"
    if [[ "$rc" != 0 ]]; then
        SBD_PEER_WARP_ERROR='warp-reg 脚本执行失败'
        ((local_failed == 0)) || SBD_PEER_WARP_ERROR="本机 warp-reg 执行失败, $SBD_PEER_WARP_ERROR"
        return 1
    fi
    if [[ ! -s "$target" ]]; then
        SBD_PEER_WARP_ERROR='warp-reg 未返回注册结果'
        return 1
    fi
    sbd_peer_warp_trim_reg "$target" || { SBD_PEER_WARP_ERROR='warp-reg 输出无法读取'; return 1; }
    if [[ ! -s "$target" ]]; then
        SBD_PEER_WARP_ERROR='warp-reg 未返回注册结果'
        return 1
    fi
}

sbd_peer_warp_wgcf_install() {
    local dir="$1" machine archive tarball candidate url
    SBD_PEER_WARP_ERROR=''
    SBD_PEER_WARP_TOOL=''
    [[ -n "$dir" && -d "$dir" ]] || { SBD_PEER_WARP_ERROR='wgcf-cli 临时目录不可用'; return 1; }
    case "$(uname -m)" in
        x86_64|amd64) machine='64' ;;
        i386|i686) machine='32' ;;
        aarch64|arm64) machine='arm64-v8a' ;;
        armv7l|armv7) machine='arm32-v7a' ;;
        *) SBD_PEER_WARP_ERROR='当前架构没有可用的 wgcf-cli'; return 1 ;;
    esac
    archive="$dir/wgcf-cli.tar.zstd"
    tarball="$dir/wgcf-cli.tar"
    url="$SBD_PEER_WARP_WGCF_URL/wgcf-cli-linux-$machine.tar.zstd"
    if ! sbd_peer_warp_http_get "$url" "$archive"; then
        SBD_PEER_WARP_ERROR='下载 wgcf-cli 失败'
        return 1
    fi
    # busybox tar 不认 --zstd；先解压再按普通 tar 展开，兼容 Alpine。
    if ! command -v zstd >/dev/null 2>&1 ||
        ! zstd -d -q -f -o "$tarball" "$archive" >/dev/null 2>&1 ||
        ! tar -xf "$tarball" -C "$dir" >/dev/null 2>&1; then
        SBD_PEER_WARP_ERROR='解压 wgcf-cli 失败'
        return 1
    fi
    rm -f -- "$tarball"
    candidate="$dir/wgcf-cli"
    if [[ ! -f "$candidate" ]] || ! chmod +x -- "$candidate"; then
        SBD_PEER_WARP_ERROR='wgcf-cli 安装后未找到可执行文件'
        return 1
    fi
    SBD_PEER_WARP_TOOL="$candidate"
}

sbd_peer_warp_fetch_wgcf() {
    local target="$1" dir='' tool='' rc=0 candidate=''
    [[ -n "$target" ]] || return 1
    SBD_PEER_WARP_ERROR=''
    SBD_PEER_WARP_TOOL=''
    tool=$(command -v wgcf-cli 2>/dev/null) || tool=''
    dir=$(mktemp -d "${TMPDIR:-/tmp}/sbd-wgcf.XXXXXX") || {
        SBD_PEER_WARP_ERROR='无法创建临时目录'
        return 1
    }
    if [[ -z "$tool" ]]; then
        sbd_info 'wgcf-cli 未安装，正在下载临时副本'
        sbd_peer_warp_wgcf_install "$dir" || {
            rm -rf -- "$dir"
            return 1
        }
        tool="$SBD_PEER_WARP_TOOL"
    fi
    : > "$target" || { rm -rf -- "$dir"; return 1; }
    (
        cd "$dir" || exit 1
        sbd_peer_warp_run 60 "$tool" register >"$dir/reg.json" 2>/dev/null || exit 1
    ) || rc=$?
    if [[ "$rc" = 0 ]]; then
        # 命令成功不代表产出可用；非 JSON 输出不能让 generate 回退被跳过。
        for candidate in "$dir/reg.json" "$dir/wgcf.json"; do
            if [[ -s "$candidate" ]] && jq -e . "$candidate" >/dev/null 2>&1; then
                cp -- "$candidate" "$target" || rc=1
                break
            fi
        done
    fi
    if [[ "$rc" != 0 || ! -s "$target" ]]; then
        rc=0
        : > "$target" || { rm -rf -- "$dir"; return 1; }
        (
            cd "$dir" || exit 1
            sbd_peer_warp_run 60 "$tool" generate --xray >"$dir/generate.log" 2>/dev/null || exit 1
        ) || rc=$?
        if [[ "$rc" = 0 ]]; then
            for candidate in "$dir"/*.xray.json "$dir/wgcf.json" "$dir/generate.log"; do
                [[ -e "$candidate" && -s "$candidate" ]] || continue
                if jq -e . "$candidate" >/dev/null 2>&1; then
                    cp -- "$candidate" "$target" || rc=1
                    break
                fi
            done
        fi
    fi
    rm -rf -- "$dir"
    if [[ "$rc" != 0 || ! -s "$target" ]]; then
        SBD_PEER_WARP_ERROR='wgcf-cli 未返回注册结果'
        return 1
    fi
}

sbd_peer_warp_obtain() {
    local raw value source label reason
    raw=$(mktemp "${TMPDIR:-/tmp}/sbd-warp.XXXXXX") || { _error '无法创建 WARP 临时文件'; return 1; }
    for source in reg wgcf api; do
        case "$source" in
            reg) label='warp-reg' ;;
            wgcf) label='wgcf-cli' ;;
            api) label='注册 API' ;;
        esac
        : > "$raw" || { rm -f -- "$raw"; _error '无法写入 WARP 临时文件'; return 1; }
        SBD_PEER_WARP_ERROR=''
        reason=''
        case "$source" in
            reg) sbd_peer_warp_fetch_reg "$raw" || reason="${SBD_PEER_WARP_ERROR:-未取得响应}" ;;
            wgcf) sbd_peer_warp_fetch_wgcf "$raw" || reason="${SBD_PEER_WARP_ERROR:-未取得响应}" ;;
            api) sbd_peer_warp_download "$raw" || reason="${SBD_PEER_WARP_ERROR:-未取得响应}" ;;
        esac
        if [[ -n "$reason" ]]; then
            sbd_info "WARP $label 不可用：$reason"
            continue
        fi
        if ! value=$(python3 -I "$SBD_APP/support/warp.py" normalize "$raw" 2>/dev/null); then
            sbd_info "WARP $label 不可用：响应格式无效"
            continue
        fi
        rm -f -- "$raw"
        SBD_PEER_VALUE="$value"
        sbd_info "WARP 注册成功：$label"
        return 0
    done
    rm -f -- "$raw"
    _error '三种 WARP 注册方式均失败，配置未修改'
    return 1
}

sbd_peer_warp_prompt() {
    local host value resolver='' config="$SBD_CONFIG"
    sbd_info '正在向 Cloudflare WARP 自动注册（warp-reg → wgcf-cli → API）'
    sbd_peer_warp_obtain || return $?
    value="$SBD_PEER_VALUE"
    host=$(jq -er '.peers[0].address' <<< "$value") || { _error 'WARP peer 地址缺失'; return 1; }
    if [[ "$(sbd_tls_identity "$host")" = DNS:* ]]; then
        sbd_policy_target dns default || { _error 'WARP peer 使用域名，但当前没有可用的默认 DNS'; return 1; }
        resolver="$SBD_REPLY"
        [[ -f "$config" ]] || config="$SBD_APP/presets/base.json"
        if ! jq -e '
            (.route.default_domain_resolver // null) as $resolver
            | if ($resolver|type)=="object" then ($resolver.server // null) else $resolver end
            | type=="string" and length>0' "$config" >/dev/null; then
            value=$(jq --arg resolver "$resolver" '.domain_resolver=$resolver' <<< "$value") || {
                _error '写入 WARP 域名解析器失败'
                return 1
            }
        fi
    fi
    SBD_PEER_VALUE="$value"
}

sbd_peer_wireguard_prompt() {
    local address private mtu listen=0 peers='[]' count=1 i host port public psk allowed reserved keepalive peer value resolver
    sbd_peer_prefix_prompt address || return $?; address="$SBD_REPLY"
    sbd_peer_key_prompt '已有 WireGuard 私钥' || return $?; private="$SBD_REPLY"
    sbd_entry_number_prompt 'mtu' 1280 1500 1408 || return $?; mtu="$SBD_REPLY"
    resolver=''
    for ((i=0; i<count; i++)); do
        sbd_entry_host_prompt 'peer endpoint（域名/IP，不带端口）' || return $?; host="$SBD_REPLY"
        sbd_entry_number_prompt 'peer port' 1 65535 || return $?; port="$SBD_REPLY"
        sbd_peer_key_prompt 'peer public_key' || return $?; public="$SBD_REPLY"
        sbd_peer_key_prompt 'peer pre_shared_key' true || return $?; psk="$SBD_REPLY"
        sbd_peer_prefix_prompt allowed_ips || return $?; allowed="$SBD_REPLY"
        sbd_entry_number_prompt 'peer PersistentKeepalive（秒，0 关闭）' 0 65535 0 || return $?; keepalive="$SBD_REPLY"
        reserved='[0,0,0]'
        if [[ "$(sbd_tls_identity "$host")" = DNS:* && -z "$resolver" ]]; then
            sbd_policy_target dns default || return $?
            resolver="$SBD_REPLY"
        fi
        peer=$(jq -n --arg address "$host" --argjson port "$port" --arg public "$public" --rawfile psk <(printf '%s' "$psk") --argjson allowed "$allowed" --argjson reserved "$reserved" --argjson keepalive "$keepalive" \
            '{address:$address,port:$port,public_key:$public,allowed_ips:$allowed,reserved:$reserved,persistent_keepalive_interval:$keepalive} + (if $psk!="" then {pre_shared_key:$psk} else {} end)') || return 1
        peers=$(jq --slurpfile peer <(printf '%s' "$peer") '. + $peer' <<< "$peers") || return 1
    done
    value=$(jq -n --argjson address "$address" --rawfile private <(printf '%s' "$private") --argjson mtu "$mtu" --argjson listen "$listen" --slurpfile peers <(printf '%s' "$peers") --arg resolver "$resolver" \
        '{type:"wireguard",address:$address,private_key:$private,mtu:$mtu,listen_port:$listen,system:false,peers:$peers[0]} + (if $resolver!="" then {domain_resolver:$resolver} else {} end)') || return 1
    SBD_PEER_VALUE="$value"
}

sbd_peer_cloudflare_token_from_input() {
    local input="$1" word previous='' seen_cloudflared=0 i candidate=''
    local -a words=()
    input=${input//$'\r'/ }
    input=${input//\&\&/ }
    input=${input//;/ }
    read -r -a words <<< "$input" || true
    for ((i=0; i<${#words[@]}; i++)); do
        word="${words[i]}"
        word=${word#\"}; word=${word%\"}; word=${word#\'}; word=${word%\'}
        if [[ "$word" == *cloudflared* ]]; then seen_cloudflared=1; fi
        if [[ "$word" = --token ]]; then
            (( i + 1 < ${#words[@]} )) || return 1
            candidate="${words[i+1]}"
            candidate=${candidate#\"}; candidate=${candidate%\"}; candidate=${candidate#\'}; candidate=${candidate%\'}
            break
        elif [[ "$word" = --token=* ]]; then
            candidate=${word#--token=}
            candidate=${candidate#\"}; candidate=${candidate%\"}; candidate=${candidate#\'}; candidate=${candidate%\'}
            break
        elif [[ "$seen_cloudflared" = 1 && "$word" = install && "$previous" = service ]]; then
            (( i + 1 < ${#words[@]} )) || return 1
            candidate="${words[i+1]}"
            candidate=${candidate#\"}; candidate=${candidate%\"}; candidate=${candidate#\'}; candidate=${candidate%\'}
            break
        fi
        previous="$word"
    done
    if [[ -z "$candidate" && ${#words[@]} -eq 1 ]]; then
        candidate="${words[0]}"
        candidate=${candidate#\"}; candidate=${candidate%\"}; candidate=${candidate#\'}; candidate=${candidate%\'}
    fi
    [[ -n "$candidate" ]] || return 1
    SBD_REPLY="$candidate"
}

sbd_peer_token_prompt() {
    local value config input
    while true; do
        sbd_read_required 'Cloudflare Tunnel token 或 cloudflared 命令（0 返回）' || return $?
        [[ "$SBD_REPLY" != 0 ]] || return 2
        input="$SBD_REPLY"
        if ! sbd_peer_cloudflare_token_from_input "$input"; then
            _error '未识别到 token；请粘贴裸 token，或包含 --token / service install token 的命令'
            continue
        fi
        value="$SBD_REPLY"
        config=$(jq -n --rawfile token <(printf '%s' "$value") '{inbounds:[{type:"cloudflared",tag:"token-probe",token:$token,protocol:"quic"}],outbounds:[{type:"direct",tag:"direct"}],route:{final:"direct"}}') || return 1
        if "$SBD_BINARY" check -c /dev/stdin -D "$SBD_ROOT" <<< "$config" >/dev/null 2>&1; then SBD_REPLY="$value"; return 0; fi
        _error '核心拒绝此 token，请重新填写；未连接 Cloudflare 验证凭据'
    done
}

sbd_peer_cloudflare_prompt() {
    local token protocol edge=0
    sbd_peer_token_prompt || return $?; token="$SBD_REPLY"
    sbd_ui_options '[1] QUIC（默认）' '[2] HTTP/2（仅 TCP）'
    sbd_entry_number_prompt '连接协议' 1 2 1 || return $?; protocol=quic; [[ "$SBD_REPLY" != 2 ]] || protocol=http2
    sbd_ui_options '[1] 自动（默认）' '[2] 仅 IPv4' '[3] 仅 IPv6'
    sbd_entry_number_prompt 'Cloudflare 边缘 IP 协议栈' 1 3 1 || return $?
    if [[ "$SBD_REPLY" = 2 ]]; then edge=4; elif [[ "$SBD_REPLY" = 3 ]]; then edge=6; fi
    SBD_PEER_VALUE=$(jq -n --rawfile token <(printf '%s' "$token") --arg protocol "$protocol" --argjson edge "$edge" \
        '{type:"cloudflared",token:$token,protocol:$protocol} + (if $edge!=0 then {edge_ip_version:$edge} else {} end)') || return 1
    sbd_info '域名与回源目标请在 Cloudflare 控制台设置'
}

sbd_peer_cloudflare_edit() {
    local tag="$1" token value
    sbd_peer_token_prompt || return $?
    token="$SBD_REPLY"
    value=$(jq -c --arg tag "$tag" --rawfile token <(printf '%s' "$token") \
        '.inbounds[]? | select(.tag==$tag and .type=="cloudflared") | .token=$token' "$SBD_CONFIG") || { _error '读取现有隧道失败'; return 1; }
    [[ -n "$value" ]] || { _error '未找到该 Cloudflare Tunnel'; return 1; }
    sbd_apply sbd_peer_change connectors replace "$tag" "$value" || return 1
    sbd_success 'Cloudflare Tunnel token 已更新'
}

sbd_peer_list() {
    local wireguard cloudflared
    [[ -f "$SBD_CONFIG" ]] || { _error '配置尚未创建'; return 1; }
    wireguard=$(jq -r '.endpoints[]? | select(.type=="wireguard") |
        "  \(.tag)\n    address: \(.address // "" | if type=="array" then join(",") else . end)\n    mtu: \(.mtu // 1408)\n    peers: \(.peers|length)\n    listen_port: \(.listen_port // 0)" +
        (if .on_demand then "\n    按需连接: 开启" else "" end)' "$SBD_CONFIG") || { _error '读取连接对象失败'; return 1; }
    cloudflared=$(jq -r '.inbounds[]? | select(.type=="cloudflared") |
        "  \(.tag)\n    protocol: \(.protocol // "quic")\n    edge_ip_version: \(if (.edge_ip_version // 0)==0 then "auto" else (.edge_ip_version|tostring) end)\n    grace_period: \(.grace_period // "默认")\n    control_dialer.detour: \(.control_dialer.detour // "无")\n    tunnel_dialer.detour: \(.tunnel_dialer.detour // "无")\n    token: \(if (.token|length)>12 then (.token[0:6]+"…"+.token[-4:]) else "…" end)"' "$SBD_CONFIG") || { _error '读取连接对象失败'; return 1; }
    printf 'WireGuard / WARP endpoints:\n%s\n' "${wireguard:-  （无）}"
    printf 'Cloudflare Tunnel:\n%s\n' "${cloudflared:-  （无）}"
    sbd_info '仅显示 WireGuard 与 Cloudflare Tunnel 配置，不显示密钥或完整 token'
}

sbd_peers_menu() {
    local choice area base tag value rc page values
    local -a options
    while true; do
        options=('[1] 查看隧道' '[2] 添加 WARP' '[3] 添加 WireGuard'
            '[4] 添加 Cloudflare Tunnel' '[5] 修改 Cloudflare Tunnel（切换 token）' '[6] 删除隧道')
        sbd_core_supports on_demand && options+=('[7] WireGuard / WARP 按需连接')
        sbd_ui_menu '隧道管理' "${options[@]}" '[0] 返回'
        sbd_config_hint
        page="$SBD_UI_PAGE"
        sbd_read_integer '请选择' 0 "${#options[@]}" || return 0; choice="$SBD_REPLY"
        case "$choice" in
            0) return 0 ;;
            1) sbd_peer_list || return 1; sbd_ui_pause "$page"; continue ;;
            2|3|4)
                sbd_version >/dev/null || return 1
                area=endpoints
                case "$choice" in
                    2) sbd_peer_warp_prompt ;;
                    3) base=wireguard; sbd_peer_wireguard_prompt ;;
                    4) base=cloudflared; area=connectors; sbd_peer_cloudflare_prompt ;;
                esac
                rc=$?
                [[ "$rc" != 2 ]] || continue
                [[ "$rc" = 0 ]] || return "$rc"
                value="$SBD_PEER_VALUE"
                if [[ "$choice" = 2 ]]; then
                    tag=$(sbd_peer_tag_free warp) || return 1
                else
                    # 连接参数填完后再定 tag。
                    sbd_peer_tag_prompt "$(sbd_peer_tag_free "$base")" || return $?
                    tag="$SBD_REPLY"
                fi
                value=$(jq --arg tag "$tag" '. + {tag:$tag}' <<< "$value") || return 1 ;;
            5)
                values=$(jq -c '[.inbounds[]?|select(.type=="cloudflared" and .tag)|.tag]' "$SBD_CONFIG") || return 1
                sbd_policy_pick "$values" '选择 Cloudflare Tunnel' || { [[ $? = 2 ]] && continue; return 1; }
                tag="$SBD_REPLY"
                sbd_peer_cloudflare_edit "$tag" || { [[ $? = 2 ]] && continue; return 1; }
                sbd_ui_pause "$page"; continue ;;
            6)
                values=$(jq -c '[.endpoints[]?|select(.type=="wireguard" and .tag)|{id:.tag,area:"endpoints"}] + [.inbounds[]?|select(.type=="cloudflared" and .tag)|{id:.tag,area:"connectors"}]' "$SBD_CONFIG") || return 1
                sbd_policy_pick "$values" '选择隧道' || { [[ $? = 2 ]] && continue; return 1; }
                tag="$SBD_REPLY"
                area=$(jq -er --arg tag "$tag" '.[]|select(.id==$tag)|.area' <<< "$values") || return 1
                sbd_confirm "确认删除隧道 $tag？" || continue
                sbd_apply sbd_peer_change "$area" delete "$tag" || return 1
                sbd_success '隧道已删除'; sbd_ui_pause "$page"; continue ;;
            7)
                values=$(jq -c '[.endpoints[]?|select(.type=="wireguard" and .tag)|.tag]' "$SBD_CONFIG") || return 1
                sbd_policy_pick "$values" '选择 WireGuard / WARP' || { [[ $? = 2 ]] && continue; return 1; }
                tag="$SBD_REPLY"
                sbd_ui_options '[1] 开启按需连接' '[2] 关闭按需连接' '[0] 返回'
                sbd_read_integer '连接方式' 0 2 || return 0
                case "$SBD_REPLY" in 0) continue ;; 1) value=true ;; 2) value=false ;; esac
                sbd_apply sbd_peer_change endpoints on_demand "$tag" "$value" || return 1
                sbd_success '按需连接已更新'; sbd_ui_pause "$page"; continue ;;
        esac
        sbd_apply sbd_peer_change "$area" add "$tag" "$value" || return 1
        sbd_success '隧道配置已保存'
        [[ "$choice" != 2 ]] || sbd_info "WARP tag: $tag；不会自动创建分流规则"
        sbd_ui_pause "$page"
    done
}
