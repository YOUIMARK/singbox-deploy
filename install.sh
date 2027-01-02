#!/usr/bin/env bash
set -u
umask 077
export PYTHONSAFEPATH=1

_error() { printf '[错误] %s\n' "$*" >&2; }

sbd_install_ensure_curl() {
    command -v curl >/dev/null 2>&1 && return 0
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update || { _error 'apt 索引更新失败'; return 1; }
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl ||
            { _error '安装 curl 失败'; return 1; }
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache curl || { _error '安装 curl 失败'; return 1; }
    else
        _error '缺少 curl，且未找到 apt-get/apk'
        return 1
    fi
    command -v curl >/dev/null 2>&1 || { _error 'curl 安装后仍不可用'; return 1; }
}

sbd_install_manifest() {
    local source="$1" rel
    local -A seen=()
    SBD_INSTALL_FILES=()
    [[ -s "$source/manifest.txt" ]] || { _error '发布清单缺失'; return 1; }
    while IFS= read -r rel || [[ -n "$rel" ]]; do
        [[ "$rel" =~ ^[A-Za-z0-9_./-]+$ && "$rel" != /* && ! "$rel" =~ (^|/)\.\.(/|$) ]] || { _error '发布清单路径无效'; return 1; }
        [[ -z "${seen[$rel]:-}" ]] || { _error "发布清单重复: $rel"; return 1; }
        seen["$rel"]=1
        SBD_INSTALL_FILES+=("$rel")
    done < "$source/manifest.txt"
    # 清单必须含入口加载与运行所需文件；缺一项安装后无法启动。
    for rel in install.sh singbox-deploy.sh VERSION manifest.txt SHA256SUMS lib/input.sh lib/host.sh lib/records.sh lib/apply.sh lib/console.sh lib/outbounds.sh lib/users.sh support/users.py support/traffic.py support/traffic_meter.py support/validate_schema.py support/policy_records.py support/dns_settings.py support/outbound_link.py support/warp.py support/uninstall_plan.py presets/base.json; do
        [[ -n "${seen[$rel]:-}" ]] || { _error "发布清单缺少入口依赖: $rel"; return 1; }
    done
}

sbd_install_validate() {
    local source="$1"
    local rel version hash sums
    sums="$source/SHA256SUMS"
    local -A seen=()
    local -A checksums=()
    sbd_install_manifest "$source" || return 1
    for rel in "${SBD_INSTALL_FILES[@]}"; do seen["$rel"]=1; done
    [[ -s "$sums" ]] || { _error '发布摘要清单缺失'; return 1; }
    while read -r hash rel; do
        [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { _error '发布摘要格式无效'; return 1; }
        [[ "$rel" =~ ^[A-Za-z0-9_./-]+$ && "$rel" != /* && ! "$rel" =~ (^|/)\.\.(/|$) && "$rel" != SHA256SUMS ]] || { _error '发布摘要路径无效'; return 1; }
        [[ -z "${checksums[$rel]:-}" ]] || { _error "发布摘要重复: $rel"; return 1; }
        checksums["$rel"]=1
    done < "$sums"
    for rel in "${SBD_INSTALL_FILES[@]}"; do
        [[ "$rel" = SHA256SUMS ]] || [[ -n "${checksums[$rel]:-}" ]] || { _error "发布摘要缺少文件: $rel"; return 1; }
    done
    for rel in "${!checksums[@]}"; do
        [[ -n "${seen[$rel]:-}" ]] || { _error "发布摘要包含清单外文件: $rel"; return 1; }
    done
    ( cd -- "$source" && sha256sum -c SHA256SUMS >/dev/null ) || { _error '发布文件 SHA-256 校验失败'; return 1; }
    for rel in "${SBD_INSTALL_FILES[@]}"; do
        [[ -f "$source/$rel" && -s "$source/$rel" ]] || { _error "发布文件缺失或为空: $rel"; return 1; }
        if [[ "$rel" = *.sh ]]; then
            bash -n "$source/$rel" || { _error "发布脚本语法错误: $rel"; return 1; }
        fi
    done
    version=$(cat "$source/VERSION") || { _error '读取发布版本失败'; return 1; }
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { _error '管理器 VERSION 必须是稳定版三段数字'; return 1; }
}

sbd_install_fetch() {
    local url="$1" target="$2"
    [[ "$url" = https://* ]] || { _error '安装下载地址必须使用 HTTPS'; return 1; }
    if command -v curl >/dev/null 2>&1; then
        curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 \
            -H "Accept: ${3:-*/*}" "$url" -o "$target" || { _error "下载失败: $url"; return 1; }
    else
        _error '需要 curl 才能安全下载发布文件'
        return 1
    fi
    [[ -s "$target" ]] || { _error "下载为空: $url"; return 1; }
}

sbd_install_commit() {
    local stage="$1" ref
    # 只请求提交号，避免从 JSON 中误取 tree 或 parent 的 SHA。
    if sbd_install_fetch 'https://api.github.com/repos/YOUIMARK/singbox-deploy/commits/main' "$stage/commit.sha" application/vnd.github.sha 2>/dev/null &&
        ref=$(<"$stage/commit.sha") && [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
        printf '%s\n' "$ref"
        return 0
    fi
    printf '%s\n' '[信息] GitHub API 未返回有效提交，改查 GitHub main 提交订阅' >&2
    sbd_install_fetch 'https://github.com/YOUIMARK/singbox-deploy/commits/main.atom' "$stage/commits.atom" || return 1
    # 安装前可能还没有 jq 和 Python。只取首条记录，避免误用更早的提交。
    ref=$(awk -v RS='<' -F'"' -v prefix='https://github.com/YOUIMARK/singbox-deploy/commit/' '
        /^entry>/ { if (entry++) exit }
        /^\/entry>/ { exit }
        entry && /^link[[:space:]]/ {
            for (i = 2; i <= NF; i += 2)
                if ($(i-1) ~ /[[:space:]]href=$/ && index($i, prefix) == 1) print substr($i, length(prefix)+1)
            exit
        }' "$stage/commits.atom") || return 1
    [[ "$ref" =~ ^[0-9a-f]{40}$ ]] || return 1
    printf '%s\n' "$ref"
}

sbd_install_download() {
    local stage="$1" rel ref="${SBD_INSTALL_REF:-}" base
    sbd_install_ensure_curl || return 1
    if [[ -z "$ref" ]]; then
        ref=$(sbd_install_commit "$stage") || { _error '无法解析安装提交'; return 1; }
    fi
    [[ "$ref" =~ ^[0-9a-f]{40}$ ]] || { _error '安装提交号无效'; return 1; }
    base="https://raw.githubusercontent.com/YOUIMARK/singbox-deploy/$ref"
    sbd_install_fetch "$base/manifest.txt" "$stage/manifest.txt" || return 1
    sbd_install_manifest "$stage" || return 1
    for rel in "${SBD_INSTALL_FILES[@]}"; do
        [[ "$rel" != manifest.txt ]] || continue
        mkdir -p -- "$(dirname -- "$stage/$rel")" || { _error '创建下载目录失败'; return 1; }
        sbd_install_fetch "$base/$rel" "$stage/$rel" || return 1
    done
}

sbd_install_command() {
    mkdir -p -- "$(dirname -- "$SBD_COMMAND")" || { _error '创建命令目录失败'; return 1; }
    if [[ -e "$SBD_COMMAND" || -L "$SBD_COMMAND" ]]; then
        [[ -L "$SBD_COMMAND" && "$(readlink -- "$SBD_COMMAND")" = "$SBD_APP/singbox-deploy.sh" ]] || {
            _error "命令 sd 已被其他文件占用: $SBD_COMMAND"; return 1;
        }
    fi
    ln -sfn -- "$SBD_APP/singbox-deploy.sh" "$SBD_COMMAND" || { _error '发布 sd 命令失败'; return 1; }
}

# 安装事务：暂存并复核发布文件 → 快照 → 替换 app/state/命令；失败按 journal 回滚。
# 已逐项核验过的摘要清单覆盖 manifest、VERSION 和全部脚本。副本只需核对字节。
sbd_install_verify_copy() (
    cd -- "$1" && [[ "$(sha256sum < SHA256SUMS)" = "$2" ]] &&
        sha256sum -c SHA256SUMS >/dev/null || { _error '安装副本与已校验的发布文件不一致'; return 1; }
)

sbd_install_publish_locked() {
    local source="$1" digest="$2" dir="$SBD_WORK/active" stage="$SBD_WORK/active/after" rel state version content
    sbd_directories || return 1
    sbd_recover_locked || return 1
    if [[ -e "$SBD_COMMAND" || -L "$SBD_COMMAND" ]]; then
        [[ -L "$SBD_COMMAND" && "$(readlink -- "$SBD_COMMAND")" = "$SBD_APP/singbox-deploy.sh" ]] || { _error '已有 sd 命令不属于本部署'; return 1; }
    fi
    mkdir -p -- "$stage/app" || { _error '无法创建安装候选目录'; return 1; }
    trap sbd_apply_signal INT TERM HUP
    for rel in "${SBD_INSTALL_FILES[@]}"; do
        if ! mkdir -p -- "$(dirname -- "$stage/app/$rel")" || ! cp -- "$source/$rel" "$stage/app/$rel"; then
            _error "暂存发布文件失败: $rel"; sbd_work_remove "$dir"; return 1
        fi
    done
    chmod 700 -- "$stage/app/singbox-deploy.sh" "$stage/app/install.sh" || { _error '设置入口执行权限失败'; sbd_work_remove "$dir"; return 1; }
    sbd_install_verify_copy "$stage/app" "$digest" || { sbd_work_remove "$dir"; return 1; }
    version=$(cat "$stage/app/VERSION") || { _error '读取管理器版本失败'; sbd_work_remove "$dir"; return 1; }
    if [[ -e "$SBD_STATE" ]]; then
        state=$(sbd_record_read "$SBD_STATE") || { sbd_work_remove "$dir"; return 1; }
    else
        state='{"format":1,"revision":0}'
    fi
    content=$(jq --arg version "$version" '. + {manager_version:$version,installed:true}' <<< "$state") || { _error '生成管理器 state 失败'; sbd_work_remove "$dir"; return 1; }
    sbd_record_write "$stage/state.json" "$content" || { sbd_work_remove "$dir"; return 1; }
    if [[ -e "$SBD_REGISTRY" ]]; then
        cp -- "$SBD_REGISTRY" "$stage/registry.json" || { _error '暂存 registry 失败'; sbd_work_remove "$dir"; return 1; }
    else
        sbd_record_write "$stage/registry.json" '{"format":1,"nodes":[]}' || { sbd_work_remove "$dir"; return 1; }
    fi
    sbd_records_check "$stage" || { sbd_work_remove "$dir"; return 1; }
    sbd_snapshot "$dir" unchanged install || { _error '安装快照失败，未发布新版本'; return 1; }
    if ! sbd_directory_replace "$stage/app" app ||
        ! sbd_install_verify_copy "$SBD_APP" "$digest" ||
        ! sbd_atomic_file "$stage/registry.json" "$SBD_REGISTRY" ||
        ! sbd_atomic_file "$stage/state.json" "$SBD_STATE" ||
        ! sbd_install_command; then
        sbd_apply_abort; return 1
    fi
    sbd_accept || return 1
    # Python 常驻进程不会自动加载替换后的代码。发布完成后只重启已启用的监控。
    if [[ -d "$SBD_STATE_DIR/users" ]] && jq -e '.sharing != null' "$SBD_REGISTRY" >/dev/null; then
        sbd_users_change_locked repair || _error '管理器已更新，监控未确认，请在用户管理中选择修复监控'
    fi
}

sbd_install_publish() {
    local source="$1" root command_path lock rel digest
    sbd_install_validate "$source" || return 1
    digest=$(sha256sum < "$source/SHA256SUMS") || return 1
    if (($# == 1)); then
        for rel in "${SBD_INSTALL_FILES[@]}"; do
            [[ "$rel" = lib/*.sh ]] || continue
            . "$source/$rel" || { _error "加载安装模块失败: $rel"; return 1; }
        done
        sbd_os >/dev/null && sbd_arch >/dev/null || return 1
        if ! sbd_dependencies; then sbd_packages || return 1; fi
        root=$(sbd_install_target root) && command_path=$(sbd_install_target command) &&
            lock=$(sbd_install_target lock) || { _error '无法解析安装路径'; return 1; }
        mkdir -p -- "$root" || { _error '无法创建部署根'; return 1; }
    else
        root="$2" command_path="$3" lock="$4"
    fi
    sbd_paths "$root" "$lock" "$command_path" || return 1
    sbd_write_lock sbd_install_publish_locked "$source" "$digest"
}

sbd_install_cleanup() {
    local stage="$1"
    case "$stage" in "${TMPDIR:-/tmp}"/singbox-install.*) ;; *) _error '安装暂存目录范围无效'; return 1 ;; esac
    [[ -d "$stage" && ! -L "$stage" ]] || { _error '安装暂存目录无效'; return 1; }
    rm -rf -- "$stage" || { _error "清理安装暂存失败: $stage"; return 1; }
}

sbd_install_target() {
    case "$1" in
        root) printf '/opt/singbox-deploy\n' ;;
        command) printf '/usr/local/bin/sd\n' ;;
        lock) printf '/opt/singbox-deploy/run/singbox-deploy.lock\n' ;;
        *) _error '未知安装路径类别'; return 1 ;;
    esac
}

sbd_install_require_root() {
    [[ "$EUID" = 0 ]] || { _error '请以 root 运行安装器'; return 1; }
}

sbd_install_main() (
    local_mode=0 update=0 no_menu=0
    for arg in "$@"; do
        case "$arg" in
            --local) local_mode=1 ;;
            --update) update=1 ;;
            --no-menu) no_menu=1 ;;
            --help) printf '用法: bash install.sh [--local | --update] [--no-menu]\n'; return 0 ;;
            *) _error "未知安装参数: $arg"; return 1 ;;
        esac
    done
    [[ "$local_mode" != 1 || "$update" != 1 ]] || { _error '--local 与 --update 不能同时使用'; return 1; }
    sbd_install_require_root || return 1
    (( BASH_VERSINFO[0] >= 5 )) || { _error '需要 Bash 5 或更新版本'; return 1; }
    command -v sha256sum >/dev/null 2>&1 || { _error '缺少依赖: sha256sum'; return 1; }
    SBD_INSTALL_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/singbox-install.XXXXXX") || { _error '无法创建安装暂存目录'; return 1; }
    trap 'sbd_install_cleanup "$SBD_INSTALL_STAGE" || exit 1' EXIT
    if [[ "$local_mode" = 1 ]]; then
        source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || { _error '无法定位本地源码'; return 1; }
        sbd_install_manifest "$source_dir" || return 1
        for rel in "${SBD_INSTALL_FILES[@]}"; do
            if ! mkdir -p -- "$(dirname -- "$SBD_INSTALL_STAGE/$rel")" || ! cp -- "$source_dir/$rel" "$SBD_INSTALL_STAGE/$rel"; then
                _error "本地源暂存失败: $rel"; return 1
            fi
        done
    else
        sbd_install_download "$SBD_INSTALL_STAGE" || return 1
    fi
    sbd_install_publish "$SBD_INSTALL_STAGE" || return 1
    sbd_install_cleanup "$SBD_INSTALL_STAGE" || return 1
    trap - EXIT
    sbd_success '管理器已安装；本次未安装或启动核心服务，请在核心管理菜单中安装核心'
    [[ "$no_menu" = 0 ]] || return 0
    exec "$SBD_COMMAND"
)

if [[ "${BASH_SOURCE[0]}" = "$0" ]]; then sbd_install_main "$@"; fi
