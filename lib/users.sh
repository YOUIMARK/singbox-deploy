#!/usr/bin/env bash

sbd_users() { python3 -I -B -S "$SBD_APP/support/users.py" "$SBD_ROOT" "$@"; }

sbd_users_running() {
    # 探测者之间共享读锁，只有监控进程会持有独占锁。
    [[ -d "$SBD_STATE_DIR/users" ]] && ! flock -sn "$SBD_STATE_DIR/users" true
}

sbd_users_ledger_ready() {
    local dir="$SBD_STATE_DIR/users"
    [[ ! -L "$dir" && -f "$dir/ledger.json" && ! -L "$dir/ledger.json" ]] ||
        { _error '用量账本缺失或路径异常，请先恢复备份'; return 1; }
}

sbd_users_stage() {
    if [[ -d "$SBD_STATE_DIR/users" ]]; then
        sbd_users_ledger_ready && sbd_users "$@"
    elif grep -Eq '"sharing"[[:space:]]*:' "$2/registry.json"; then
        _error '共享用户账本目录缺失，请先恢复备份'; return 1
    fi
}

sbd_users_flush() {
    local i request="$SBD_ROOT/run/users.sync"
    # 与监控核对、删除请求互斥。只锁创建过程，等待首帧时必须释放。
    ( flock 9 && : > "$request" ) 9< "$SBD_ROOT/run" || return 1
    for ((i=0; i<40; i++)); do
        sleep 0.1
        [[ -e "$request" ]] || return 0
    done
    rm -f -- "$request"
    return 1
}

sbd_users_service() (
    local action="$1" backend file stage mode=644 i core="$SBD_SERVICE"
    SBD_SERVICE="$SBD_SERVICE-users"
    backend=$(sbd_backend) && file=$(sbd_service_file "$backend") || return 1
    if [[ -L "$file" ]] || { [[ -e "$file" ]] && ! grep -Fqx "# $SBD_ROOT/app/support/traffic.py" "$file"; }; then
        _error '监控服务路径已被占用，拒绝覆盖'; return 1
    fi
    if [[ "$action" = remove ]]; then
        if [[ -e "$file" ]]; then
            sbd_service_set_enabled disabled && sbd_service_action stop || return 1
            rm -- "$file" && sbd_service_reload || return 1
        fi
        if sbd_users_running; then
            _error '监控仍在写入账本，暂不清理，请停止后重试'
            return 1
        fi
        rm -f -- "$SBD_ROOT/run/users.online" "$SBD_ROOT/run/users.sync"
        return $?
    fi
    stage=$(mktemp "$SBD_WORK/users.XXXXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    if [[ "$backend" = systemd ]]; then
        cat > "$stage" <<EOF || return 1
# $SBD_ROOT/app/support/traffic.py
[Unit]
Description=singbox-deploy 用户流量监控
After=$core.service

[Service]
ExecStart=/usr/bin/python3 -I -B -S $SBD_APP/support/traffic.py $SBD_ROOT
Restart=always
RestartSec=2
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
    else
        mode=755
        cat > "$stage" <<EOF || return 1
#!/sbin/openrc-run
# $SBD_ROOT/app/support/traffic.py
description="singbox-deploy user traffic monitor"
supervisor="supervise-daemon"
command="/usr/bin/python3"
command_args="-I -B -S $SBD_APP/support/traffic.py $SBD_ROOT"
respawn_delay=2
respawn_max=0
error_log="$SBD_LOG"
depend() {
    after $core
}
EOF
    fi
    sbd_atomic_file "$stage" "$file" "$mode" && sbd_service_reload &&
        sbd_service_set_enabled enabled && sbd_service_action restart || return 1
    # 同时验证 Python 已取得唯一写者锁，服务管理器收到启动请求不等于进程启动成功。
    for ((i=0; i<30; i++)); do
        sleep 0.1
        sbd_users_running && return 0
    done
    _error '监控未取得账本写锁，请检查服务日志'
    return 1
)

sbd_users_edit() { sbd_users edit "$@"; }

sbd_users_sync() {
    [[ "$1" != running ]] || sbd_users_flush ||
        { _error '用户配置已保存，但未确认监控生效，请检查服务并修复监控'; return 1; }
}

sbd_users_change_locked() {
    local dir="$SBD_STATE_DIR/users" runtime result=0
    sbd_recover_locked || return 1
    runtime=$(sbd_service_state) || return 1
    [[ ! -L "$dir" ]] || { _error '共享用户目录不能是符号链接'; return 1; }
    if [[ ! -d "$dir" ]]; then
        [[ "$1" = manage ]] && jq -e 'has("sharing")|not' "$SBD_REGISTRY" >/dev/null ||
            { _error '请先开启托管，已有登记缺失账本时请恢复备份'; return 1; }
        mkdir -m 700 -- "$dir" || return 1
        if ! sbd_record_write "$dir/ledger.json" '{"version":1,"totals":{},"live":{},"closed":[],"reset":{}}'; then
            rmdir -- "$dir"; return 1
        fi
    fi
    if [[ "$1" = off ]] && jq -e 'has("sharing")|not' "$SBD_REGISTRY" >/dev/null; then
        sbd_users_service remove && sbd_users prune
        return $?
    fi
    sbd_users_ledger_ready || return 1
    if [[ "$1" = repair ]] || { [[ "$1" != off ]] && ! sbd_users_running; }; then
        sbd_users_service install || result=1
    fi
    if [[ "$result" = 0 ]]; then
        case "$1" in
            repair) ;;
            reset|limit|toggle|cycle)
                if [[ "$1" = reset && "$runtime" = running ]] && ! sbd_users_flush; then
                    _error '无法确认清零前的流量，取消本次操作'; return 1
                fi
                sbd_users tune "$@" && sbd_users_sync "$runtime"
                return $? ;;
            *) sbd_apply_locked sbd_users_edit "$@" || result=1 ;;
        esac
    fi
    [[ ! -e "$SBD_WORK/active/journal.json" ]] || return 1
    if jq -e 'has("sharing")|not' "$SBD_REGISTRY" >/dev/null; then
        sbd_users_service remove || { _error '监控服务清理失败，请重试关闭'; return 1; }
    elif [[ "$result" = 0 ]]; then
        sbd_users_sync "$runtime" || return 1
    fi
    sbd_users prune || return 1
    return "$result"
}

sbd_users_change() {
    sbd_write_lock sbd_users_change_locked "$@" || return 1
    sbd_success '用户设置已保存'
}

sbd_users_pick_node() {
    local values
    values=$(jq -c --arg mode "$1" --arg key "${2:-owner}" '
        (.sharing.users.owner.nodes // {}) as $all | (.sharing.users[$key].nodes // {}) as $mine |
        [.nodes[] | select(.profile!="shadowsocks") |
          select(if $mode=="manage" then $all[.id]==null
                 elif $mode=="grant" then $all[.id]!=null and $mine[.id]==null
                 else $mine[.id]!=null end) | {name,id}]' "$SBD_REGISTRY") || return 1
    sbd_entry_choose "$values" '选择节点'
}

sbd_users_link() (
    local file
    file=$(mktemp "$SBD_WORK/link.XXXXXXXX") || return 1
    trap 'rm -f -- "$file"' EXIT
    sbd_users link "$1" "$2" > "$file" && sbd_share_build "$file"
)

sbd_users_action() {
    local choice="$1" key name day
    case "$choice" in
        M|R)
            if [[ "$choice" = M ]]; then
                sbd_users_pick_node manage || return $?
                sbd_info '原链接归本人，默认不限额。新增用户请分发各自专属链接。'
                sbd_confirm "确认托管 $SBD_REPLY 并启用监控？" || return $?
                sbd_users_change manage "$SBD_REPLY"
            else
                sbd_users_pick_node release || return $?
                sbd_info '此节点的专属链接将失效，原链接恢复不限额。'
                sbd_confirm "确认解除 $SBD_REPLY 的托管？" || return $?
                sbd_users_change release "$SBD_REPLY"
            fi ;;
        A)
            sbd_users_pick_node owned || return $?
            key=$SBD_REPLY
            sbd_read_required '用户名称' || return $?
            name=$SBD_REPLY
            sbd_read_required '每月限额（GB，0 不限）' || return $?
            sbd_users_change add "$name" "$key" "$SBD_REPLY" ;;
        D)
            sbd_read_choice '每月重置日（短月取月末）' 31 || return $?
            day=$SBD_REPLY
            sbd_read_optional '账期时区（如 UTC、Asia/Shanghai，留空沿用当前时区）' || return $?
            sbd_users_change cycle "$day" "${SBD_REPLY:-$(jq -r '.sharing.zone' "$SBD_REGISTRY")}" ;;
        S) sbd_users_change repair ;;
        X)
            sbd_info '关闭将删除用户和账本，撤销全部专属链接，原链接恢复不限额。'
            sbd_confirm "确认关闭用户管理并清理监控？" || return $?
            sbd_users_change off ;;
        *)
            key=$(jq -er --arg i "$choice" '.sharing.users | keys_unsorted |
                select($i|test("^[1-9][0-9]{0,5}$")) | .[($i|tonumber)-1] // empty' "$SBD_REGISTRY") ||
                { _error '请选择有效用户'; return 1; }
            name=$(jq -r --arg k "$key" '.sharing.users[$k].name' "$SBD_REGISTRY") || return 1
            sbd_ui_begin "$name" || return 1
            sbd_ui_options '[1] 专属链接' '[2] 调整限额' '[3] 停用或恢复' '[4] 清零用量'
            if [[ "$key" = owner ]]; then
                sbd_read_choice '请选择' 4 || return $?
            else
                sbd_ui_options '[5] 授权节点' '[6] 撤销节点' '[7] 删除用户'
                sbd_read_choice '请选择' 7 || return $?
            fi
            case "$SBD_REPLY" in
                1) sbd_users_pick_node owned "$key" || return $?; sbd_users_link "$key" "$SBD_REPLY" ;;
                2) sbd_read_required '每月限额（GB，0 不限）' || return $?; sbd_users_change limit "$key" "$SBD_REPLY" ;;
                3) sbd_users_change toggle "$key" ;;
                4)
                    sbd_confirm "确认清零 $name 的本期用量？" || return $?
                    sbd_users_change reset "$key" ;;
                5) sbd_users_pick_node grant "$key" || return $?; sbd_users_change grant "$key" "$SBD_REPLY" ;;
                6)
                    sbd_users_pick_node owned "$key" || return $?
                    sbd_confirm "确认撤销 $name 对 $SBD_REPLY 的授权？" || return $?
                    sbd_users_change revoke "$key" "$SBD_REPLY" ;;
                7)
                    sbd_confirm "确认删除 $name 及其全部授权？" || return $?
                    sbd_users_change delete "$key" ;;
            esac ;;
    esac
}

sbd_users_menu() {
    local choice rc
    while true; do
        sbd_ui_begin '用户管理 · 跨节点合计上传和下载' || return 1
        if jq -e '.sharing != null' "$SBD_REGISTRY" >/dev/null; then
            sbd_users list || return 1
            if [[ ! -f "$SBD_ROOT/run/users.online" ]] || ! sbd_users_running; then
                sbd_info '监控未连接，请检查核心状态或修复监控'
            fi
            sbd_ui_options '[A] 添加用户' '[M] 托管节点' '[R] 解除托管' '[D] 账期设置' '[S] 修复监控' '[X] 关闭用户管理'
        else
            sbd_info '未开启。支持 VLESS、VMess、AnyTLS、Hysteria2。开启时将安装本机监控并重启运行中的核心。'
            sbd_ui_options '[M] 托管节点'
            [[ ! -d "$SBD_STATE_DIR/users" ]] || sbd_ui_options '[X] 清理残留监控'
        fi
        sbd_ui_options '[0] 返回主菜单'
        sbd_read_required '选择用户编号或操作' || return $?
        choice=${SBD_REPLY^^}
        [[ "$choice" != 0 ]] || return 2
        rc=0; sbd_users_action "$choice" || rc=$?
        [[ "$rc" = 2 ]] || sbd_ui_pause
    done
}
