#!/usr/bin/env bash

# 只支持 systemd/OpenRC；状态、自启与失败恢复都依赖真实服务管理器，不提供 direct 后端。
sbd_backend() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        printf 'systemd\n'
    elif command -v rc-service >/dev/null 2>&1 && [[ -d /run/openrc ]]; then
        printf 'openrc\n'
    else
        _error '未检测到支持的 systemd/OpenRC，不提供 direct 后端'
        return 1
    fi
}

sbd_service_file() {
    case "$1" in
        systemd) printf '/etc/systemd/system/%s.service\n' "$SBD_SERVICE" ;;
        openrc) printf '/etc/init.d/%s\n' "$SBD_SERVICE" ;;
        *) return 1 ;;
    esac
}

# 服务名与路径都是本脚本专用的（/etc/systemd/system/singbox-deploy.service、/etc/init.d/singbox-deploy），
# 所以只按路径认领，不比对单元内容，避免内容差异阻断状态读取、核心安装或卸载。
sbd_service_claim() {
    local backend="$1" file
    file=$(sbd_service_file "$backend") || { _error '无法确定服务文件'; return 1; }
    [[ -e "$file" || -L "$file" ]] || { _error '服务尚未创建'; return 1; }
    [[ ! -L "$file" ]] || { _error '服务路径是外部链接，拒绝操作'; return 1; }
}

# 以 /proc/<pid>/exe 指向本部署二进制作为运行事实；核心包被替换后路径可能带 " (deleted)" 后缀。
sbd_service_process_running() {
    local path target
    if [[ "$SBD_SERVICE" = *-users ]]; then
        sbd_users_running
        return
    fi
    [[ -n "${SBD_BINARY:-}" ]] || return 1
    for path in /proc/[0-9]*/exe; do
        target=$(readlink "$path" 2>/dev/null) || continue
        if [[ "$target" = "$SBD_BINARY" || "$target" = "$SBD_BINARY (deleted)" ]]; then
            return 0
        fi
    done
    return 1
}

sbd_service_state() {
    local backend file output active='' sub='' pid='' line
    backend=$(sbd_backend) || return 1
    file=$(sbd_service_file "$backend") || return 1
    [[ -e "$file" || -L "$file" ]] || { printf 'stopped\n'; return 0; }
    sbd_service_claim "$backend" || return 1
    case "$backend" in
        systemd)
            output=$(systemctl show "$SBD_SERVICE" -p ActiveState -p SubState -p MainPID) || { _error '读取服务状态失败'; return 1; }
            while IFS= read -r line; do
                case "$line" in
                    ActiveState=*) active="${line#*=}" ;;
                    SubState=*) sub="${line#*=}" ;;
                    MainPID=*) pid="${line#*=}" ;;
                esac
            done <<< "$output"
            if [[ "$active" = active && "$sub" = running ]] && sbd_integer "$pid" 1 999999999 >/dev/null; then
                printf 'running\n'
            elif [[ "$active" = inactive || "$active" = failed ]] && [[ "$pid" = 0 ]]; then
                printf 'stopped\n'
            else
                _error '服务处于过渡或未知状态'
                return 1
            fi
            ;;
        openrc)
            # OpenRC 在 respawn 耗尽后报 crashed，且不同版本的 status 文本/返回码并不稳定。
            # 以本部署二进制的真实进程为运行事实，未知文本不再阻断状态读取。
            if sbd_service_process_running; then
                printf 'running\n'
            else
                printf 'stopped\n'
            fi
            ;;
    esac
}

sbd_service_action() (
    local action="$1" backend
    case "$action" in restart|start|stop) ;; *) _error '不支持的服务动作'; return 1 ;; esac
    backend=$(sbd_backend) || return 1
    sbd_service_claim "$backend" || return 1
    if [[ "$SBD_SERVICE" != *-users && "$action" != start && -f "$SBD_ROOT/run/users.online" ]]; then
        if [[ "$action" = stop || "$(sbd_service_state 2>/dev/null)" = running ]]; then
            sbd_users_flush || _error '停机前流量补采超时，最后一段用量可能有误差'
        fi
    fi
    # OpenRC 启动的守护进程不能继承管理器写锁。
    if [[ -n "${SBD_WRITE_FD:-}" ]]; then exec {SBD_WRITE_FD}>&-; fi
    case "$backend" in
        systemd) systemctl "$action" "$SBD_SERVICE" || { _error "服务 $action 失败"; return 1; } ;;
        openrc)
            # supervise-daemon respawn 耗尽后 service 处于 crashed，直接 start/restart 可能被拒。
            # 仅在确无自有业务进程时清掉崩溃状态，避免误 zap 正常运行中的实例。
            if [[ "$action" = start || "$action" = restart ]] && ! sbd_service_process_running; then
                rc-service "$SBD_SERVICE" zap >/dev/null 2>&1 || :
            fi
            rc-service "$SBD_SERVICE" "$action" || { _error "服务 $action 失败"; return 1; }
            ;;
    esac
)

sbd_service_restore() {
    local expected="$1" state i
    case "$expected" in
        running)
            sbd_service_action restart || return 1
            for ((i = 0; i < 3; i++)); do
                sleep 1
                state=$(sbd_service_state) || return 1
                [[ "$state" = running ]] || { _error '服务未持续运行'; return 1; }
            done
            ;;
        stopped)
            state=$(sbd_service_state 2>/dev/null) || state=''
            if [[ "$state" != stopped ]]; then sbd_service_action stop || return 1; fi
            state=$(sbd_service_state) || return 1
            [[ "$state" = stopped ]] || { _error '服务未停止'; return 1; }
            ;;
        *) _error '旧运行态无效'; return 1 ;;
    esac
}

sbd_logrotate_file() { printf '/etc/logrotate.d/singbox-deploy\n'; }

sbd_openrc_service_file() { printf '/etc/init.d/%s\n' "$1"; }

sbd_tree_compare() (
    local source="$1" copy="$2" path rel
    local -a files
    shopt -s nullglob dotglob
    files=("$source"/*)
    for path in "${files[@]}"; do
        rel="${path##*/}"
        if [[ -d "$path" && ! -L "$path" ]]; then
            if [[ ! -d "$copy/$rel" ]] || ! sbd_tree_compare "$path" "$copy/$rel"; then _error "目录副本不完整: $rel"; return 1; fi
        elif [[ -L "$path" ]]; then
            [[ -L "$copy/$rel" && "$(readlink "$path")" = "$(readlink "$copy/$rel")" ]] || { _error "链接副本不一致: $rel"; return 1; }
        else
            cmp -s -- "$path" "$copy/$rel" || { _error "包文件副本不一致: $rel"; return 1; }
        fi
    done
)

sbd_engine_stopped() {
    sbd_service_restore stopped || return 1
    if sbd_service_process_running; then
        _error '服务报告停止但自有核心仍存在，拒绝替换核心包'
        return 1
    fi
}

sbd_service_reload() {
    local backend
    backend=$(sbd_backend) || return 1
    if [[ "$backend" = systemd ]]; then
        systemctl daemon-reload || { _error 'systemd daemon-reload 失败'; return 1; }
    fi
}

sbd_service_enabled() {
    local backend path output rc=0
    if ! backend=$(sbd_backend) || ! path=$(sbd_service_file "$backend"); then _error '无法确定服务后端'; return 1; fi
    if [[ ! -e "$path" && ! -L "$path" ]]; then printf 'disabled\n'; return 0; fi
    sbd_service_claim "$backend" || return 1
    if [[ "$backend" = systemd ]]; then
        output=$(systemctl is-enabled "$SBD_SERVICE" 2>/dev/null) || rc=$?
        case "$output:$rc" in
            enabled:0) printf 'enabled\n' ;;
            disabled:1) printf 'disabled\n' ;;
            *) _error '自启状态未知或非可管理状态'; return 1 ;;
        esac
    else
        output=$(rc-update show default) || { _error '读取 OpenRC runlevel 失败'; return 1; }
        if awk -v name="$SBD_SERVICE" '$1==name {found=1} END {exit !found}' <<< "$output"; then
            printf 'enabled\n'
        else
            printf 'disabled\n'
        fi
    fi
}

sbd_service_set_enabled() {
    local expected="$1" backend path current action
    case "$expected" in enabled|disabled) ;; *) _error '自启目标无效'; return 1 ;; esac
    if ! backend=$(sbd_backend) || ! path=$(sbd_service_file "$backend"); then return 1; fi
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        [[ "$expected" = disabled ]] || { _error '服务尚未创建，无法启用自启'; return 1; }
        return 0
    fi
    sbd_service_claim "$backend" || return 1
    current=$(sbd_service_enabled) || return 1
    [[ "$current" != "$expected" ]] || return 0
    if [[ "$backend" = systemd ]]; then
        action=disable; [[ "$expected" != enabled ]] || action=enable
        systemctl "$action" "$SBD_SERVICE" || { _error '修改 systemd 自启失败'; return 1; }
    else
        action=del; [[ "$expected" != enabled ]] || action=add
        rc-update "$action" "$SBD_SERVICE" default || { _error '修改 OpenRC 自启失败'; return 1; }
    fi
    current=$(sbd_service_enabled) || return 1
    [[ "$current" = "$expected" ]] || { _error '自启状态复验失败'; return 1; }
}

# 服务定义与官方 1.14.x 对齐，并注入按可见内存推算的 GOMEMLIMIT。
sbd_service_render() {
    local backend="$1" target="$2" memlimit
    memlimit=$(sbd_go_memlimit_mb) || { _error '无法计算 Go 运行时内存限制'; return 1; }
    case "$backend" in
        systemd)
            cat > "$target" <<EOF
[Unit]
Description=sing-box service (singbox-deploy)
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target network-online.target

[Service]
Environment="GOMEMLIMIT=${memlimit}MiB"
ExecStart=$SBD_BINARY -D $SBD_ROOT -c $SBD_CONFIG run
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
            ;;
        openrc)
            cat > "$target" <<EOF
#!/sbin/openrc-run
name=\$RC_SVCNAME
description="sing-box service"
supervisor="supervise-daemon"
export GOMEMLIMIT="${memlimit}MiB"
command="$SBD_BINARY"
extra_commands="checkconfig"
extra_started_commands="reload"
command_args="run --disable-color -D $SBD_ROOT -c $SBD_CONFIG"
output_log="$SBD_LOG"
error_log="$SBD_LOG"
depend() {
    after net dns
}
checkconfig() {
    ebegin "Checking \$RC_SVCNAME configuration"
    "\$command" check -D "$SBD_ROOT" -c "$SBD_CONFIG"
    eend \$?
}
start_pre() {
    umask 077
    checkpath -f -m 0600 "$SBD_LOG" || return 1
    checkconfig
}
reload() {
    ebegin "Reloading \$RC_SVCNAME"
    checkconfig && \$supervisor "\$RC_SVCNAME" --signal HUP
    eend \$?
}
EOF
            ;;
        *) _error '服务后端无效'; return 1 ;;
    esac || { _error '生成服务定义失败'; return 1; }
}

sbd_logrotate_render() {
    cat > "$1" <<EOF
"$SBD_LOG" {
    daily
    maxsize 1M
    rotate 3
    missingok
    notifempty
    compress
    copytruncate
    su root root
}
EOF
}

sbd_engine_asset() {
    local version="$1" arch="$2" family="$3" suffix=''
    version=$(sbd_release_version "$version") || return 1
    case "$arch" in amd64|arm64) ;; *) _error '发行包架构不支持'; return 1 ;; esac
    case "$family" in debian) ;; alpine) suffix=-musl ;; *) _error '发行包系统不支持'; return 1 ;; esac
    printf 'sing-box-%s-linux-%s%s.tar.gz\n' "$version" "$arch" "$suffix"
}

# GitHub 发布页的资源列表按需加载。只接受官方仓库的版本和目标包自己的摘要。
sbd_engine_page_tag() {
    awk -v RS='<' -F'"' -v prefix='https://github.com/SagerNet/sing-box/releases/expanded_assets/' '
        /^span[[:space:]][^>]*>[[:space:]]*(Pre-release|Draft)[[:space:]]*$/ { exit 1 }
        /^include-fragment[[:space:]]/ {
            for (i = 2; i <= NF; i += 2) {
                if ($(i-1) !~ /[[:space:]]src=$/ || index($i, prefix) != 1) continue
                if (++found > 1) exit 1
                print substr($i, length(prefix)+1)
            }
        }' "$1"
}

sbd_engine_page_digest() {
    awk -v RS='<' -F'"' -v label="Copy to clipboard digest for $2" '
        /^clipboard-copy[[:space:]]/ {
            name = digest = ""
            for (i = 2; i <= NF; i += 2) {
                if ($(i-1) ~ /[[:space:]]aria-label=$/) name = $i
                if ($(i-1) ~ /[[:space:]]value=$/) digest = $i
            }
            if (name == label) { matches++; result = digest }
        }
        END { if (matches == 1) print result }' "$1"
}

sbd_engine_fetch() {
    local requested="$1" stage="$2" arch family version asset endpoint tag digest pinned='' page=latest
    local releases='https://github.com/SagerNet/sing-box/releases' api='https://api.github.com/repos/SagerNet/sing-box/releases'
    if ! arch=$(sbd_arch) || ! family=$(sbd_os); then return 1; fi
    if [[ "$requested" = latest ]]; then
        endpoint="$api/latest"
    else
        pinned=$(sbd_release_version "$requested") || return 1
        endpoint="$api/tags/v$pinned"
        page="tag/v$pinned"
    fi
    if sbd_download "$endpoint" "$stage/release.json" 2>/dev/null &&
        tag=$(jq -er '.tag_name | select(type=="string" and length>0)' "$stage/release.json" 2>/dev/null); then
        jq -e '.prerelease==false and .draft==false' "$stage/release.json" >/dev/null || { _error '远端没有明确稳定版记录'; return 1; }
        page=''
    else
        sbd_info 'GitHub API 未返回有效版本，改查 GitHub 官方发布页'
        sbd_download "$releases/$page" "$stage/release.html" || return 1
        if ! tag=$(sbd_engine_page_tag "$stage/release.html") || [[ "$tag" != v* ]]; then
            _error '发布页没有可用的稳定版记录'
            return 1
        fi
    fi
    version=$(sbd_release_version "$tag") || return 1
    if [[ -n "$pinned" && "$version" != "$pinned" ]]; then _error '返回的 release 与指定版本不符'; return 1; fi
    asset=$(sbd_engine_asset "$version" "$arch" "$family") || return 1
    if [[ -n "$page" ]]; then
        sbd_download "$releases/expanded_assets/v$version" "$stage/assets.html" || return 1
        digest=$(sbd_engine_page_digest "$stage/assets.html" "$asset") || return 1
    else
        jq -e --arg name "$asset" '[.assets[]? | select(.name==$name)] | length==1' "$stage/release.json" >/dev/null || { _error "官方发行包不存在: $asset"; return 1; }
        digest=$(jq -r --arg name "$asset" '.assets[] | select(.name==$name) | .digest' "$stage/release.json") || return 1
    fi
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { _error '官方发行包缺少唯一有效的 SHA-256 摘要'; return 1; }
    sbd_download "$releases/download/v$version/$asset" "$stage/release.tar.gz" || return 1
    printf '%s  %s\n' "${digest#sha256:}" "$stage/release.tar.gz" | sha256sum -c - >/dev/null || { _error '发行包 SHA-256 校验失败'; return 1; }
    sbd_engine_unpack "$stage/release.tar.gz" "$stage/engine" "$version" "$asset"
}

sbd_engine_unpack() {
    local archive="$1" target="$2" version="$3" asset="$4" path actual
    mkdir -p -- "$target" || { _error '无法创建解压目录'; return 1; }
    tar -tzf "$archive" > "$target/../members.txt" || { _error '发行包不能读取'; return 1; }
    while IFS= read -r path; do
        [[ "$path" != /* && ! "$path" =~ (^|/)\.\.(/|$) && "$path" = */* ]] || { _error '发行包目录结构无效'; return 1; }
    done < "$target/../members.txt"
    tar -xzf "$archive" --strip-components=1 -C "$target" || { _error '发行包解压失败'; return 1; }
    actual=$(sbd_binary_version "$target/sing-box") || return 1
    [[ "$actual" = "$version" ]] || { _error '包内二进制版本与 release 不一致'; return 1; }
    if [[ "$asset" != *-musl.tar.gz && "$asset" != *-glibc.tar.gz ]]; then
        [[ -s "$target/libcronet.so" ]] || { _error '官方默认包缺少随包运行库 libcronet.so'; return 1; }
    fi
    # 记录包内自有文件清单，卸载时只删除这些文件，不碰部署根下的其他内容。
    python3 -I - "$target" <<'PY' || { _error '记录自有核心包文件清单失败'; return 1; }
from pathlib import Path
import sys
root=Path(sys.argv[1])
paths=sorted(str(p.relative_to(root)) for p in root.rglob("*") if p.is_file() and not p.is_symlink() and p.name!=".sbd-files")
(root/".sbd-files").write_text("\n".join(paths)+"\n")
PY
    if ! printf '%s\n' "$version" > "$target/../version" || ! printf '%s\n' "$asset" > "$target/../asset"; then _error '记录候选发行包失败'; return 1; fi
}

sbd_engine_logrotate_ready() {
    local family crond syslog hostname devfs path
    family=$(sbd_os) || return 1
    [[ "$family" = alpine ]] || { _error 'OpenRC 日志轮换仅支持 Alpine'; return 1; }
    crond=$(sbd_openrc_service_file crond) || return 1
    syslog=$(sbd_openrc_service_file syslog) || return 1
    hostname=$(sbd_openrc_service_file hostname) || return 1
    devfs=$(sbd_openrc_service_file devfs) || return 1
    if ! command -v logrotate >/dev/null 2>&1; then
        apk add --no-cache logrotate || { _error '安装 logrotate 失败'; return 1; }
        command -v logrotate >/dev/null 2>&1 || { _error '安装后仍缺 logrotate'; return 1; }
    fi
    if [[ ! -e "$crond" ]]; then
        apk add --no-cache busybox-openrc || { _error '安装 busybox-openrc 失败'; return 1; }
    fi
    # 精简 Alpine 可能裁掉 openrc/busybox-openrc 的 init 脚本，先从包内恢复。
    if [[ ! -e "$hostname" || ! -e "$devfs" || ! -e "$syslog" || ! -e "$crond" ]]; then
        apk fix openrc busybox-openrc || { _error '修复 OpenRC 基础服务失败'; return 1; }
    fi
    for path in "$hostname" "$devfs" "$syslog" "$crond"; do
        [[ -e "$path" ]] || { _error "修复后仍缺 OpenRC 服务: $path"; return 1; }
    done
    if ! rc-service syslog status >/dev/null 2>&1; then
        rc-service syslog start || { _error '日志服务 syslog 启动失败'; return 1; }
    fi
    if ! rc-service crond status >/dev/null 2>&1; then
        rc-service crond start || { _error '日志日常轮换所需 crond 启动失败'; return 1; }
    fi
    rc-update -q add crond default || { _error 'crond 自启设置失败'; return 1; }
    rc-service crond status >/dev/null 2>&1 || { _error '无法确认 crond 运行'; return 1; }
}

# 128 MB 档先暂停旧服务，避免候选核心校验与运行中的旧核心同时占满 cgroup。
sbd_engine_prepare_candidate() {
    local stage="$1" binary="$2" runtime="$3" dir="$4" paused=false rc=0
    if [[ "$runtime" = running ]] && sbd_low_memory; then
        sbd_snapshot "$dir" "$runtime" engine || { _error '低内存候选校验快照失败'; return 1; }
        sbd_engine_stopped || { _error '候选校验前暂停服务失败'; return 1; }
        paused=true
        sbd_info '低内存主机：候选核心校验期间暂停服务'
    fi
    SBD_BINARY="$binary" sbd_prepare_config "$stage" engine || rc=$?
    if [[ "$paused" = true ]] && ! sbd_service_restore running; then
        _error '候选核心校验后旧服务未能恢复运行'
        return 1
    fi
    return "$rc"
}

sbd_engine_commit_locked() {
    local candidate="$1" dir="$SBD_WORK/active" stage="$SBD_WORK/active/after"
    local backend runtime enabled service logrotate version asset old_revision content mode expected installed_version
    sbd_directories && sbd_recover_locked || return 1
    if ! backend=$(sbd_backend) || ! runtime=$(sbd_service_state) || ! enabled=$(sbd_service_enabled); then return 1; fi
    if ! service=$(sbd_service_file "$backend") || ! logrotate=$(sbd_logrotate_file); then return 1; fi
    expected="$enabled"
    [[ -e "$service" || -L "$service" ]] || expected=enabled
    if [[ -L "$service" ]] || { [[ "$backend" = openrc ]] && [[ -L "$logrotate" ]]; }; then _error '服务或日志轮换路径是外部链接，拒绝覆盖'; return 1; fi
    mkdir -p -- "$stage" || { _error '创建核心事务候选失败'; return 1; }
    trap sbd_apply_signal INT TERM HUP
    sbd_config_stage_current "$stage/config.json" || { _error '暂存旧配置失败'; sbd_work_remove "$dir"; return 1; }
    if ! version=$(cat "$candidate/version") || ! asset=$(cat "$candidate/asset") ||
        ! old_revision=$(jq -er '.revision' "$SBD_STATE") || ! old_revision=$(sbd_integer "$old_revision" 0 999999998); then
        _error '候选版本或管理器状态不可读'; sbd_work_remove "$dir"; return 1
    fi
    if ! sbd_engine_prepare_candidate "$stage" "$candidate/engine/sing-box" "$runtime" "$dir" ||
        [[ "$(cat "$stage/core-version")" != "$version" ]] || ! sbd_service_render "$backend" "$stage/service"; then
        _error '候选核心、配置或服务定义验证失败'
        if [[ -f "$dir/journal.json" ]]; then sbd_apply_abort; else sbd_work_remove "$dir"; fi
        return 1
    fi
    if [[ "$backend" = openrc ]]; then
        if ! sbd_logrotate_render "$stage/logrotate" || ! logrotate -d "$stage/logrotate" > "$stage/logrotate-check.log" 2>&1; then
            _error '日志轮换配置检查失败'; sbd_work_remove "$dir"; return 1
        fi
    fi
    content=$(jq --arg version "$version" --arg asset "$asset" --arg backend "$backend" --argjson revision "$((old_revision + 1))" \
        '. + {core_version:$version,core_asset:$asset,service_backend:$backend,revision:$revision}' "$SBD_STATE") || { _error '生成核心提交 state 失败'; sbd_work_remove "$dir"; return 1; }
    sbd_record_write "$stage/state.json" "$content" || { sbd_work_remove "$dir"; return 1; }
    if [[ ! -f "$dir/journal.json" ]]; then
        sbd_snapshot "$dir" "$runtime" engine || { _error '核心快照失败，未替换生产文件'; return 1; }
    fi
    sbd_engine_stopped || { sbd_apply_abort; return 1; }
    mode=644; [[ "$backend" != openrc ]] || mode=755
    if ! sbd_directory_replace "$candidate/engine" engine ||
        ! sbd_atomic_file "$stage/schema.json" "$SBD_SCHEMA" ||
        ! sbd_atomic_file "$stage/config.json" "$SBD_CONFIG" ||
        ! sbd_atomic_file "$stage/service" "$service" "$mode"; then
        sbd_apply_abort; return 1
    fi
    if [[ "$backend" = openrc ]] && ! sbd_atomic_file "$stage/logrotate" "$logrotate" 644; then sbd_apply_abort; return 1; fi
    # 候选已做 Schema/format/check，发布过程逐文件比对，不再重复加载一遍核心配置。
    if ! installed_version=$(sbd_version) || [[ "$installed_version" != "$version" ]] ||
        ! sbd_service_reload || ! sbd_service_set_enabled "$expected" || ! sbd_service_restore "$runtime" ||
        ! sbd_atomic_file "$stage/state.json" "$SBD_STATE"; then
        _error '核心落地版本、服务应用或 state 提交失败'
        sbd_apply_abort; return 1
    fi
    sbd_accept
}

sbd_engine_commit() { sbd_write_lock sbd_engine_commit_locked "$1"; }

sbd_engine_stage_remove() {
    local path="$1" resolved
    [[ -d "$path" && ! -L "$path" ]] || { _error '下载暂存目录无效'; return 1; }
    resolved=$(cd "$path" && pwd -P) || return 1
    case "$resolved" in "$SBD_WORK"/download.*) ;; *) _error '下载暂存路径范围无效'; return 1 ;; esac
    rm -rf -- "$resolved" || { _error '下载暂存清理失败'; return 1; }
}

sbd_engine_install() (
    local requested="$1" stage version backend rc=0 fresh=false
    sbd_directories || return 1
    [[ -e "$SBD_BINARY" ]] || fresh=true
    stage=$(mktemp -d "$SBD_WORK/download.XXXXXX") || { _error '创建下载暂存目录失败'; return 1; }
    trap 'sbd_engine_stage_remove "$stage" || exit 1' EXIT
    sbd_engine_fetch "$requested" "$stage" || return 1
    version=$(cat "$stage/version") || { _error '读取候选版本失败'; return 1; }
    printf '将安装 sing-box %s；首次安装完成后自动启动，已有服务保持原运行态。\n' "$version"
    if [[ "$version" != 1.14.* ]]; then sbd_info '跨 1.14 基线：请先核对官方 changelog；不自动迁移弃用配置，候选校验失败将取消'; fi
    sbd_read_required '确认安装此稳定版本？输入 y 确认，其他输入取消' || return $?
    [[ "$SBD_REPLY" = y ]] || { sbd_info '已取消核心安装'; return 2; }
    backend=$(sbd_backend) || return 1
    if [[ "$backend" = openrc ]]; then sbd_engine_logrotate_ready || return 1; fi
    sbd_engine_commit "$stage" || rc=$?
    [[ "$rc" = 0 ]] || return 1
    if [[ "$fresh" = true ]]; then
        sbd_engine_control restart || { _error '核心已提交，但首次启动失败；请检查上方错误'; return 1; }
        sbd_success "核心 $version、匹配 Schema 与服务定义已提交并启动；未验证外网连通"
    else
        sbd_success "核心 $version、匹配 Schema 与服务定义已提交；未验证外网连通"
        sbd_service_after_change || sbd_info '核心已提交，但服务尚未运行；按上方提示处理后客户端才能连接'
    fi
)

sbd_engine_control_locked() {
    local action="$1" before after
    sbd_recover_locked || return 1
    case "$action" in
        restart)
            sbd_check_config || return 1
            # 运行态未知只影响失败后的原态恢复，不能阻止用户主动重启。
            before=$(sbd_service_state 2>/dev/null) || before=''
            if ! sbd_service_restore running; then
                if [[ -n "$before" ]]; then
                    sbd_service_restore "$before" || _error '服务原运行态恢复失败'
                fi
                return 1
            fi
            ;;
        stop) sbd_service_restore stopped || return 1 ;;
        enable|disable)
            before=$(sbd_service_enabled) || return 1
            after=disabled; [[ "$action" != enable ]] || after=enabled
            if ! sbd_service_set_enabled "$after"; then
                sbd_service_set_enabled "$before" || _error '原自启状态恢复失败'
                return 1
            fi
            ;;
        *) _error '核心控制动作无效'; return 1 ;;
    esac
}

sbd_engine_control() {
    local message
    case "$1" in
        restart) message='服务已持续运行；未验证外网连通' ;;
        stop) message='已确认服务停止' ;;
        enable) message='已启用开机自启' ;;
        disable) message='已关闭开机自启' ;;
        *) _error '核心控制动作无效'; return 1 ;;
    esac
    sbd_write_lock sbd_engine_control_locked "$1" || { _error '服务操作未完成，请检查上方错误'; return 1; }
    sbd_success "$message"
}

# 配置提交后的后置条件：不把“配置已保存”当成“服务已生效”。
# 运行中只说明加载方式；停止则明确告警并询问是否立即启动，避免客户端连不上却静默报成功。
sbd_service_after_change() {
    local state
    state=$(sbd_service_state) || { _error '未确认服务运行态；配置已保存，但无法证明已生效'; return 1; }
    case "$state" in
        running)
            sbd_info '服务运行中，新配置在提交时已重启加载'
            ;;
        stopped)
            sbd_ui_message 33 注意 '配置已保存，但服务未启动，客户端目前无法连接'
            if sbd_read_required '是否立即启动服务？输入 y 启动，其他输入跳过' && [[ "$SBD_REPLY" = y ]]; then
                sbd_engine_control restart || { _error '服务启动失败；配置已保存但未生效'; return 1; }
            else
                sbd_info '服务仍未启动：可在 [10] 重启服务或 [19] sing-box 核心里启动'
            fi
            ;;
        *)
            _error '服务状态未知；配置已保存，但不代表已生效'
            return 1
            ;;
    esac
}

sbd_uninstall_plan() {
    python3 -I "$SBD_APP/support/uninstall_plan.py" plan "$SBD_ROOT" "$1" "$SBD_COMMAND" "$SBD_LOCK" || { _error '不能生成已知自有资源清单'; return 1; }
}

sbd_uninstall_locked() {
    local mode="$1" expected="$2" plan backend service rotate helper="$SBD_WORK/uninstall-helper.py"
    sbd_recover_locked || return 1
    [[ ! -d "$SBD_STATE_DIR/users" ]] || { _error '请先在用户管理中关闭共享并移除监控服务'; return 1; }
    backend=$(sbd_backend) && service=$(sbd_service_file "$backend") && rotate=$(sbd_logrotate_file) || return 1
    [[ ! -e "$service" ]] || sbd_service_claim "$backend" || return 1
    if [[ -e "$SBD_COMMAND" || -L "$SBD_COMMAND" ]]; then
        [[ -L "$SBD_COMMAND" && "$(readlink "$SBD_COMMAND")" = "$SBD_APP/singbox-deploy.sh" ]] || { _error '不删除非本部署的 sd'; return 1; }
    fi
    plan=$(sbd_uninstall_plan "$mode") || return 1
    [[ "$plan" = "$expected" ]] || { _error '卸载清单在确认后变化，请重新预览确认'; return 1; }
    # 只有确认服务停止、服务文件已撤下并完成 reload 后，独立 helper 才能删除运行文件。
    plan=$(jq '. + {ready:false}' <<< "$plan") || return 1
    sbd_record_write "$SBD_STATE_DIR/uninstall.json" "$plan" || return 1
    cp "$SBD_APP/support/uninstall_plan.py" "$helper" || { _error '保留可重试卸载 helper 失败'; return 1; }
    sbd_engine_stopped || return 1
    sbd_service_set_enabled disabled || return 1
    if [[ -e "$service" ]] && ! rm -- "$service"; then _error '服务文件删除失败，卸载未完成'; return 1; fi
    if [[ -e "$rotate" ]] && ! rm -- "$rotate"; then _error '轮换文件删除失败，卸载未完成'; return 1; fi
    sbd_service_reload || return 1
    plan=$(jq '.ready=true' "$SBD_STATE_DIR/uninstall.json") || return 1
    sbd_record_write "$SBD_STATE_DIR/uninstall.json" "$plan" || return 1
    # 首次卸载和独立重试共用同一收尾顺序。首次直接继承外层写锁。
    python3 -I "$helper" apply "$SBD_STATE_DIR/uninstall.json" "$SBD_WRITE_FD" || { _error "文件卸载未完成；清单: $SBD_STATE_DIR/uninstall.json；重试: python3 -I $helper apply $SBD_STATE_DIR/uninstall.json"; return 1; }
    if [[ "$mode" = purge ]]; then
        if [[ ! -e "$SBD_ROOT" ]]; then
            sbd_info '已清除可确认归属的数据；空的部署根目录已删除'
        else
            sbd_info "已清除可确认归属的数据；未知或未托管内容仍在 $SBD_ROOT"
        fi
    else
        sbd_info "所选保留数据及未确认归属的残留仍在 $SBD_ROOT；不删除部署根或其他服务"
    fi
}

sbd_uninstall_menu() {
    local mode plan
    sbd_policy_pick '["keep","purge"]' '卸载模式（keep 保留数据，purge 清除可确认自有数据）' || return $?
    mode="$SBD_REPLY"
    plan=$(sbd_uninstall_plan "$mode") || return 1
    jq '{mode,files,trees}' <<< "$plan" || return 1
    sbd_info "另将移除本部署服务、日志轮换和 $SBD_COMMAND；未知文件与外部文件保留。不可撤销清除的原生认证数据/文件接收不属于配置回滚"
    sbd_read_required "输入 uninstall-$mode 确认，其他输入取消" || return $?
    [[ "$SBD_REPLY" = "uninstall-$mode" ]] || return 2
    sbd_write_lock sbd_uninstall_locked "$mode" "$plan" || return 1
    # 由外层 console 消费，卸载后不再加载已删除的资源。
    # shellcheck disable=SC2034
    SBD_EXIT_MENU=true
    sbd_success '所选卸载步骤已完成；保留数据/未知残留范围已说明'
}

sbd_engine_menu() {
    local choice version page rc
    while true; do
        sbd_ui_menu 'sing-box 核心管理' '@安装与更新' '[1] 安装/更新最新稳定版' '[2] 指定稳定版' '@服务控制' '[3] 启动/重启' '[4] 停止' '[5] 启用自启' '[6] 关闭自启' '[0] 返回'
        page="$SBD_UI_PAGE"
        sbd_read_integer '请选择' 0 6 || return 0
        choice="$SBD_REPLY"
        case "$choice" in
            0) return 0 ;;
            1) sbd_engine_install latest ;;
            2)
                while true; do
                    sbd_read_required '稳定版本（如 1.14.10）' || return 0
                    if version=$(sbd_release_version "$SBD_REPLY"); then break; fi
                done
                sbd_engine_install "$version"
                ;;
            3) sbd_engine_control restart ;;
            4) sbd_engine_control stop ;;
            5) sbd_engine_control enable ;;
            6) sbd_engine_control disable ;;
        esac
        rc=$?
        if [[ "$rc" != 0 && "$rc" != 2 ]]; then _error '核心操作未完成，请检查上方错误'; fi
        sbd_ui_pause "$page"
    done
}
