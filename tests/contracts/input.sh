#!/usr/bin/env bash
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"

numbers() {
    t_assert '端口先去前导零' test "$(sbd_integer 00065535 1 65535)" = 65535
    t_assert '全零菜单选择' test "$(sbd_integer 0000 0 10)" = 0
    t_assert '八进制样式按十进制' test "$(sbd_integer 00008 1 65535)" = 8
}
rejected() {
    t_run 1 sbd_integer 65536 1 65535
    t_run 1 sbd_integer 999999999999999999999999999 0 65535
    t_run 1 sbd_integer '1+2' 0 10
    t_run 1 sbd_integer -1 0 10
    t_run 1 sbd_integer '' 0 10
}
retry_field() {
    sbd_read_integer 端口 1 65535 > "$CASE_TMP/prompt" 2>&1 <<< $'错误\n00080' || exit 1
    t_assert '只重问后保留正确值' test "$SBD_REPLY" = 80
    t_contains "$CASE_TMP/prompt" '十进制整数'
}
eof_cancel() {
    t_run 2 sbd_read_required 密码 < /dev/null
    t_contains "$CASE_TMP/output" '已取消'
    t_run 2 sbd_read_integer 端口 1 65535 <<< '不是端口'
    t_contains "$CASE_TMP/output" '已取消'
}
prompt_once() {
    sbd_read_required 字段 > "$CASE_TMP/prompt" 2>&1 <<< '值' || exit 1
    t_assert '重定向输入只打印一次字段提示' test "$(grep -Fc -- '  字段: ' "$CASE_TMP/prompt")" = 1
}
confirm_once() {
    local answer next SBD_REPLY=node.selected
    for answer in '' n N yes 0; do
        {
            t_run 2 sbd_confirm '确认？'
            t_contains "$CASE_TMP/output" '[y/N]'
            t_absent "$CASE_TMP/output" '不能为空'
            IFS= read -r next || exit 1
            t_assert '下一行留给菜单' test "$next" = y
        } <<< "$answer"$'\ny'
    done
    t_run 2 sbd_confirm '确认？' < /dev/null
    t_run 0 sbd_confirm '确认？' <<< y
    t_run 0 sbd_confirm '确认？' <<< Y
    t_run 0 sbd_confirm '确认？' <<< $'Y\r'
    t_assert '确认不覆盖已选对象' test "$SBD_REPLY" = node.selected
}
direct_script_update() {
    t_fresh
    local commit=1234567890123456789012345678901234567890
    curl() {
        case "${!#}" in
            */commit.sha) printf '%s' "$commit" > "${!#}" ;;
            */SHA256SUMS) cp "$CASE_TMP/remote" "${!#}" ;;
            *) return 1 ;;
        esac
    }
    bash() { printf '%s %s\n' "$SBD_INSTALL_REF" "$*" > "$CASE_TMP/update"; }
    cp "$SBD_APP/SHA256SUMS" "$CASE_TMP/remote" || exit 1
    t_run 0 sbd_dispatch 18 < /dev/null
    t_contains "$CASE_TMP/output" '脚本已是最新版本'
    t_absent "$CASE_TMP/output" '[y/N]'
    printf 'changed' >> "$CASE_TMP/remote"
    t_run 2 sbd_dispatch 18 <<< ''
    t_assert '回车不更新' test ! -e "$CASE_TMP/update"
    t_run 0 sbd_dispatch 18 <<< Y
    t_contains "$CASE_TMP/update" "$commit $SBD_APP/install.sh --update --no-menu"
    t_assert '更新完成后直接退出旧菜单' test "$SBD_EXIT_MENU" = true
}
user_prompts() {
    t_fresh
    printf '%s\n' '{"nodes":[{"id":"node.a","name":"甲","profile":"anytls"}],"sharing":{"users":{"owner":{"name":"本人","nodes":{"node.a":{}}},"alice":{"name":"小明","nodes":{"node.a":{}}}}}}' > "$SBD_REGISTRY"
    sbd_users_change_locked() { printf '%s\n' "$*" >> "$CASE_TMP/actions"; }
    t_run 0 sbd_users_action 2 <<< $'2\n100'
    t_run 0 sbd_users_action 2 <<< 3
    t_run 0 sbd_users_action S < /dev/null
    t_contains "$CASE_TMP/actions" 'limit alice 100'
    t_contains "$CASE_TMP/actions" 'toggle alice'
    t_contains "$CASE_TMP/actions" 'repair'
    t_run 2 sbd_users_action 2 <<< $'4\n'
    t_run 2 sbd_users_action 2 <<< $'7\nn'
    t_run 2 sbd_users_action D <<< 0
    t_run 2 sbd_users_action 1 <<< $'7\n0'
    t_contains "$CASE_TMP/output" '请输入 0 到 4'
    t_run 2 sbd_users_action X <<< ''
    t_assert '取消不写入' test "$(wc -l < "$CASE_TMP/actions")" = 3
    t_run 0 sbd_users_action 2 <<< $'6\n1\nY'
    t_contains "$CASE_TMP/actions" 'revoke alice node.a'
}
log_prompts() {
    t_fresh
    sbd_apply() { printf '%s\n' "$*" >> "$CASE_TMP/actions"; }
    sbd_ui_pause() { printf 'pause\n' >> "$CASE_TMP/actions"; }
    t_run 0 sbd_dispatch 17 <<< $'2\n2\n3\n\n4\n5\n3\n0\n0'
    t_contains "$CASE_TMP/actions" 'sbd_observe_change level info'
    t_contains "$CASE_TMP/actions" 'sbd_observe_change log_service'
    t_contains "$CASE_TMP/actions" 'sbd_time_change disable'
    t_absent "$CASE_TMP/actions" 'log_off'
    t_assert '取消关闭日志不额外暂停' test "$(grep -c '^pause' "$CASE_TMP/actions")" = 3
}
read_only_menus() {
    sbd_check_config_tidy() { exit 1; }
    sbd_resolver_menu() { printf 'DNS view opened\n'; }
    sbd_rules_menu() { printf 'rules view opened\n'; }
    sbd_peers_menu() { printf 'tunnel view opened\n'; }
    t_run 0 sbd_dispatch 6
    t_contains "$CASE_TMP/output" 'DNS view opened'
    t_run 0 sbd_dispatch 7
    t_contains "$CASE_TMP/output" 'rules view opened'
    t_run 0 sbd_dispatch 9
    t_contains "$CASE_TMP/output" 'tunnel view opened'
}
t_case '进入网络菜单不整理或改写配置' read_only_menus
t_case '确认只读一行，回车默认取消，保留已选对象' confirm_once
t_case '用户调额、启停和修复直接操作，撤权、清零和删除需确认' user_prompts
t_case '日志级别和 NTP 直接应用，关闭日志需确认' log_prompts
t_case '脚本只在发布内容变化时确认，更新锁定已检查的提交' direct_script_update
t_case '十进制规范化' numbers
t_case '拒绝溢出和表达式' rejected
t_case '字段错误只重问当前字段' retry_field
t_case '必答 EOF 取消' eof_cancel
t_case '字段提示只输出一次' prompt_once
menu_cancel() {
    t_fresh
    t_run 2 sbd_dispatch 5 <<< 0
    t_absent "$CASE_TMP/output" '识别失败'
    t_run 0 sbd_dispatch 9 <<< $'4\n0\n0'
    t_assert '取消添加回到隧道菜单' test "$(grep -c '【隧道管理】' "$CASE_TMP/output")" = 2
    t_run 2 sbd_dispatch 1 <<< $'8\n4\n127.0.0.1\n0'
    t_absent "$CASE_TMP/output" '客户端连接地址'
}
t_case '添加出口、隧道和批量端口都可以用 0 返回' menu_cancel
t_finish
