#!/usr/bin/env bash

sbd_release_version() {
    local version="${1#v}" major minor patch
    [[ "$version" =~ ^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})$ ]] || { _error '仅接受明确的稳定版三段版本号'; return 1; }
    major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
    major=$(sbd_integer "$major" 1 999999999) || return 1
    minor=$(sbd_integer "$minor" 0 999999999) || return 1
    patch=$(sbd_integer "$patch" 0 999999999) || return 1
    (( major > 1 || minor >= 14 )) || { _error '核心版本必须至少为 1.14.0'; return 1; }
    printf '%s.%s.%s\n' "$major" "$minor" "$patch"
}

sbd_binary_version() {
    local binary="$1"
    local output version
    [[ -x "$binary" ]] || { _error "核心未安装或不可执行: $binary"; return 1; }
    output=$("$binary" version) || { _error '读取核心版本失败'; return 1; }
    version="${output%%$'\n'*}"
    [[ "$version" = 'sing-box version '* ]] || { _error '无法识别核心版本输出'; return 1; }
    version="${version#sing-box version }"
    [[ "$version" != v* ]] || { _error '核心版本输出无效'; return 1; }
    sbd_release_version "$version"
}

sbd_version() { sbd_binary_version "$SBD_BINARY"; }

# 直接询问执行校验的核心，避免残留的 schema.json 在替换或恢复后误报能力。
sbd_core_supports() (
    [[ -x "${SBD_BINARY:-}" ]] || return 1
    set -o pipefail
    if [[ -n "${2:-}" ]]; then cat -- "$2"; else "$SBD_BINARY" schema; fi | jq -se --arg feature "$1" '
        length == 1 and (.[0]."$defs" | if $feature=="certificate_sha256" then
            any(.OutboundTLSOptions.properties.certificate_sha256.anyOf[]?;
                .type=="array" and any(.items.anyOf[]?; .type=="string"))
        elif $feature=="route_only" then
            any(.RuleAction.oneOf[]?.properties; .action.const=="resolve" and .route_only.type=="boolean")
        elif $feature=="on_demand" then
            any(.Endpoint.oneOf[]?.properties; .type.const=="wireguard" and .on_demand.type=="boolean")
        else false end)' >/dev/null
)

sbd_validate_schema() {
    python3 -I "$SBD_APP/support/validate_schema.py" "$@" || { _error '官方 JSON Schema 校验未通过'; return 1; }
}

sbd_config_stage_current() {
    local target="$1" source
    mkdir -p -- "$(dirname -- "$target")" || { _error '暂存配置目录创建失败'; return 1; }
    if [[ -f "$SBD_CONFIG" ]]; then
        source="$SBD_CONFIG"
    elif [[ -f "$SBD_LEGACY_CONFIG" ]]; then
        source="$SBD_LEGACY_CONFIG"
    elif [[ -f "$SBD_LEGACY_CONF_DIR/config.json" ]]; then
        source="$SBD_LEGACY_CONF_DIR/config.json"
    else
        source="$SBD_APP/presets/base.json"
    fi
    cp -- "$source" "$target" || { _error "暂存配置失败: $source"; return 1; }
}

# 单个输入保留原始字节；配置中的 URL 以 JSON 传递，不能按换行拆开。
sbd_https_urls() {
    python3 -I -c '
import json
import sys
from urllib.parse import urlsplit
try:
    urls = json.load(sys.stdin) if sys.argv[1] == "json" else [sys.stdin.read()]
    for value in urls:
        if not isinstance(value, str) or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value):
            sys.exit(1)
        u = urlsplit(value)
        if u.scheme != "https" or not u.hostname or u.port == 0 or u.username is not None or u.password is not None:
            sys.exit(1)
except ValueError:
    sys.exit(1)
' "$@"
}

sbd_config_url_contract() {
    local urls
    # 核心将已有 ACME-DNS 配置的空 server_url 格式化为省略。新建时仍要求填写。
    urls=$(jq -c '[(.route.rule_set[]? | select(.type=="remote") | .url),
        (.certificate_providers[]? | select(.type=="acme") | .dns01_challenge.server_url | select(.!=null and .!=""))]' "$1") ||
        { _error '读取远端规则集或 ACME-DNS 地址失败'; return 1; }
    [[ "$urls" = '[]' ]] || sbd_https_urls json <<< "$urls" ||
        { _error '远端规则集和 ACME-DNS 服务地址必须使用 HTTPS'; return 1; }
}

# 同一配置事务中的服务端、客户端和功能探测共用这一份核心输出。
sbd_prepare_schema() {
    local stage="$1"
    sbd_version > "$stage/core-version" || return 1
    "$SBD_BINARY" schema -o "$stage/schema.json" || { _error '核心生成 Schema 失败'; return 1; }
    [[ -s "$stage/schema.json" ]] || { _error '核心生成了空 Schema'; return 1; }
}

sbd_prepare_config() {
    sbd_prepare_schema "$1" && sbd_format_config "$1" "$1/schema.json" "${2:-}"
}

sbd_format_config() {
    local stage="$1" schema="$2"
    local -a options=()
    sbd_config_url_contract "$stage/config.json" || return 1
    jq '. + {"$schema":"./schema.json"}' "$stage/config.json" > "$stage/input.json" || { _error '候选配置构造失败'; return 1; }
    # 旧版会把单元素列表写成字符串。仅在切换核心时迁移暂存输入，普通编辑仍严格校验。
    if [[ ${3:-} = engine && "$(<"$stage/core-version")" = 1.15.* ]]; then
        options+=(--migrate-1.14-arrays)
    fi
    sbd_validate_schema "$schema" "$stage/input.json" "${options[@]}" || return 1
    "$SBD_BINARY" format -c "$stage/input.json" -D "$SBD_ROOT" > "$stage/formatted.json" || { _error '核心格式化失败'; return 1; }
    [[ -s "$stage/formatted.json" ]] || { _error '核心格式化输出为空'; return 1; }
    "$SBD_BINARY" check -c "$stage/formatted.json" -D "$SBD_ROOT" || { _error '核心语义检查失败'; return 1; }
    mv -f -- "$stage/formatted.json" "$stage/config.json" || { _error '暂存格式化配置失败'; return 1; }
    rm -f -- "$stage/input.json" || { _error '配置格式化临时文件清理失败'; return 1; }
}

sbd_check_config() {
    [[ -f "$SBD_CONFIG" && -f "$SBD_SCHEMA" ]] || { _error '配置或本地 Schema 不存在'; return 1; }
    sbd_config_url_contract "$SBD_CONFIG" || return 1
    sbd_version >/dev/null || return 1
    sbd_validate_schema "$SBD_SCHEMA" "$SBD_CONFIG" || return 1
    "$SBD_BINARY" check -c "$SBD_CONFIG" -D "$SBD_ROOT" || { _error '核心语义检查失败'; return 1; }
}

sbd_check_config_tidy_locked() {
    local stage rc=0
    [[ -n "${SBD_WORK:-}" ]] || { _error '整理暂存目录未初始化'; return 1; }
    sbd_recover_locked || return 1
    stage="$SBD_WORK/config-tidy"
    sbd_check_config || return 1
    sbd_directories || return 1
    rm -rf -- "$stage" || { _error '无法清理整理暂存目录'; return 1; }
    mkdir -p -- "$stage" || { _error '无法创建整理暂存目录'; return 1; }
    if ! cp -- "$SBD_CONFIG" "$stage/config.json"; then
        _error '配置暂存失败'
        rc=1
    elif ! cp -- "$SBD_REGISTRY" "$stage/registry.json"; then
        _error '策略登记暂存失败'
        rc=1
    elif ! "$SBD_BINARY" schema -o "$stage/schema.json" || ! sbd_format_config "$stage" "$stage/schema.json"; then
        _error '配置整理校验失败'
        rc=1
    elif ! sbd_policy "$stage" refs; then
        _error '当前配置的策略引用无效，未同步管理登记'
        rc=1
    # 整理只更新策略登记。剥离限额规则前保留已校验的核心输出，无须再次生成和校验配置。
    elif [[ -d "$SBD_STATE_DIR/users" ]] && ! cp -- "$stage/config.json" "$stage/full.json"; then
        rc=1
    elif ! sbd_users_stage strip "$stage" || ! sbd_policy "$stage" reconcile; then
        rc=1
    elif [[ -f "$stage/full.json" ]] && ! mv -- "$stage/full.json" "$stage/config.json"; then
        rc=1
    else
        # 登记先落盘：整理只改缩进不改语义，任一写入失败时登记与配置仍语义一致。
        if ! cmp -s -- "$stage/registry.json" "$SBD_REGISTRY"; then
            if sbd_atomic_file "$stage/registry.json" "$SBD_REGISTRY"; then
                sbd_info '已发现并同步手动修改的配置登记'
            else
                rc=1
            fi
        fi
        if [[ "$rc" = 0 ]]; then
            if ! cmp -s -- "$stage/config.json" "$SBD_CONFIG"; then
                if sbd_atomic_file "$stage/config.json" "$SBD_CONFIG"; then
                    sbd_info '配置缩进已整理；运行中的服务不会自动重载'
                else
                    rc=1
                fi
            else
                sbd_info '配置缩进已符合核心格式'
            fi
        fi
        [[ "$rc" != 0 ]] || sbd_info '配置已检查并整理；运行中的服务不会自动重载'
    fi
    rm -rf -- "$stage" || { _error "整理临时目录清理失败: $stage"; return 1; }
    return "$rc"
}

# 菜单检查通过后整理缩进、同步策略登记；不重载服务。
sbd_check_config_tidy() { sbd_write_lock sbd_check_config_tidy_locked; }
