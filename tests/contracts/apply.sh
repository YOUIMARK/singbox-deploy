#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"

commit_valid() {
    t_seed
    t_run 0 sbd_apply t_edit_debug
    t_assert '配置生效' jq -e '.log.level=="debug"' "$SBD_CONFIG"
    t_assert 'Schema 与配置同目录' test -s "$SBD_SCHEMA"
    t_assert '部署根不再放配置' test ! -e "$SBD_LEGACY_CONFIG" -a ! -e "$SBD_LEGACY_SCHEMA"
    # shellcheck disable=SC2016
    t_assert 'state 最后提交' jq -e --arg version "$SBD_TEST_VERSION" '.revision==1 and .core_version==$version' "$SBD_STATE"
    t_contains "$SBD_EXPORTS/node.txt" '新链接'
    t_assert '当前事务收尾' test ! -e "$SBD_WORK/active"
    t_assert '保留最近恢复版本' test -f "$SBD_WORK/previous/journal.json"
}
unchanged_files() {
    local before
    t_seed
    t_run 0 sbd_apply true
    before=$(stat -c %i "$SBD_SCHEMA" "$SBD_CONFIG" "$SBD_REGISTRY" "$SBD_EXPORTS") || exit 1
    chmod 644 "$SBD_CONFIG" || exit 1
    t_run 0 sbd_apply true
    t_assert '未变文件和导出目录保持原位' test "$before" = "$(stat -c %i "$SBD_SCHEMA" "$SBD_CONFIG" "$SBD_REGISTRY" "$SBD_EXPORTS")"
    t_assert '配置权限仍校正' test "$(stat -c %a "$SBD_CONFIG")" = 600
}
policy_validation() {
    t_seed
    sbd_validate_schema() {
        printf 'validate\n' >> "$CASE_TMP/checks"
        ( . "$ROOT/lib/schema.sh" && sbd_validate_schema "$@" )
    }
    t_run 0 sbd_apply sbd_resolver_default strategy prefer_ipv4
    t_assert '相同候选配置仅校验一次' test "$(wc -l < "$CASE_TMP/checks")" = 1
    cp "$SBD_CONFIG" "$CASE_TMP/valid" || exit 1
    late_change() {
        sbd_resolver_default "$1" strategy prefer_ipv6 || return 1
        cp "$ROOT/tests/fixtures/invalid-key.json" "$1/config.json"
    }
    t_run 1 sbd_apply late_change
    t_assert '策略校验后的配置变化必须重新校验' test "$(wc -l < "$CASE_TMP/checks")" = 3
    t_assert '拒绝发布无效配置' cmp "$SBD_CONFIG" "$CASE_TMP/valid"
}
manual_edit_source() {
    t_seed
    producer() { :; }
    jq '.log.level="debug"' "$SBD_CONFIG" > "$CASE_TMP/edited" || exit 1
    cp "$CASE_TMP/edited" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_check_config
    t_run 0 sbd_apply producer
    t_assert '手工编辑的单配置是下一次事务来源' jq -e '.log.level=="debug"' "$SBD_CONFIG"
}
format_only_manual() {
    t_seed
    jq --indent 4 . "$SBD_CONFIG" > "$CASE_TMP/pretty.json" || exit 1
    if cmp -s "$CASE_TMP/pretty.json" "$SBD_CONFIG"; then
        printf '测试未能制造纯排版差异\n' >&2
        exit 1
    fi
    cp "$CASE_TMP/pretty.json" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_check_config
    t_absent "$CASE_TMP/output" 'merged.json.raw'
    t_absent "$CASE_TMP/output" "$SUITE_TMP"
    t_assert '检查配置不重写单配置文件' cmp -s "$CASE_TMP/pretty.json" "$SBD_CONFIG"
}
check_tidy_formatting() {
    t_seed
    jq --indent 4 . "$SBD_CONFIG" > "$CASE_TMP/pretty.json" || exit 1
    cp "$CASE_TMP/pretty.json" "$SBD_CONFIG" || exit 1
    t_run 0 sbd_check_config_tidy
    t_contains "$CASE_TMP/output" '配置缩进已整理'
    jq -S . "$SBD_CONFIG" > "$CASE_TMP/tidied-sorted.json" || exit 1
    jq -S . "$CASE_TMP/pretty.json" > "$CASE_TMP/pretty-sorted.json" || exit 1
    t_assert '整理只改排版' cmp -s "$CASE_TMP/tidied-sorted.json" "$CASE_TMP/pretty-sorted.json"
    cp "$SBD_CONFIG" "$CASE_TMP/tidied.json" || exit 1
    t_run 0 sbd_check_config_tidy
    t_contains "$CASE_TMP/output" '配置缩进已符合核心格式'
    t_assert '重复检查不再改写' cmp -s "$SBD_CONFIG" "$CASE_TMP/tidied.json"
}
check_tidy_invalid_untouched() {
    t_seed
    cp "$ROOT/tests/fixtures/invalid-key.json" "$SBD_CONFIG" || exit 1
    cp "$SBD_CONFIG" "$CASE_TMP/bad-config" || exit 1
    t_run 1 sbd_check_config_tidy
    t_assert '检查失败时不整理' cmp -s "$SBD_CONFIG" "$CASE_TMP/bad-config"
}
invalid_single_reported() {
    t_seed
    cp "$ROOT/tests/fixtures/invalid-key.json" "$SBD_CONFIG" || exit 1
    t_run 1 sbd_check_config
    t_contains "$CASE_TMP/output" '核心语义检查失败'
}
check_failure_reported() {
    t_seed
    # 变量由生成的窄包装器解释，其他动作仍调用真实核心。
    # shellcheck disable=SC2016
    printf '#!/usr/bin/env bash\nif [[ "$1" = check ]]; then printf "mock check failure\\n" >&2; exit 1; fi\nexec "%s" "$@"\n' "$SBD_TEST_BIN" > "$CASE_TMP/core-wrapper" || exit 1
    chmod +x "$CASE_TMP/core-wrapper" || exit 1
    # shellcheck disable=SC2034
    SBD_BINARY="$CASE_TMP/core-wrapper"
    t_run 1 sbd_check_config
    t_contains "$CASE_TMP/output" '核心语义检查失败'
    t_contains "$CASE_TMP/output" 'mock check failure'
}
format_failure() {
    t_seed
    # 变量由生成的窄包装器解释，其他动作仍调用真实核心。
    # shellcheck disable=SC2016
    printf '#!/usr/bin/env bash\nif [[ "$1" = format ]]; then exit 1; fi\nexec "%s" "$@"\n' "$SBD_TEST_BIN" > "$CASE_TMP/core-wrapper" || exit 1
    chmod +x "$CASE_TMP/core-wrapper" || exit 1
    # shellcheck disable=SC2034
    SBD_BINARY="$CASE_TMP/core-wrapper"
    t_run 1 sbd_apply t_edit_debug
    t_contains "$CASE_TMP/output" '格式化失败'
    t_unchanged
}
state_failure() {
    t_seed
    mv() {
        if [[ "${!#}" = "$SBD_STATE" && ! -e "$CASE_TMP/failed" ]]; then
            : > "$CASE_TMP/failed"
            return 1
        fi
        command mv "$@"
    }
    t_run 1 sbd_apply t_edit_debug
    t_assert '确实到达 state 提交阶段' test -f "$CASE_TMP/failed"
    t_unchanged
    t_assert '普通回滚已收尾' test ! -e "$SBD_WORK/active"
}
runtime_failure() {
    t_seed
    sbd_service_state() { printf 'running\n'; }
    sbd_service_restore() {
        if [[ ! -f "$CASE_TMP/restarted" ]]; then
            : > "$CASE_TMP/restarted"; return 1
        fi
        cmp -s "$SBD_CONFIG" "$CASE_TMP/old-config"
    }
    t_run 1 sbd_apply t_edit_debug
    t_assert '启动确实失败一次' test -f "$CASE_TMP/restarted"
    t_unchanged
}
rollback_failure() {
    t_seed
    mv() { [[ "${!#}" != "$SBD_STATE" ]] || return 1; command mv "$@"; }
    t_run 1 sbd_apply t_edit_debug
    t_assert '恢复失败保留记录' test -f "$SBD_WORK/active/journal.json"
    t_assert '恢复失败保留源' test -f "$SBD_WORK/active/before/state"
    unset -f mv
    t_run 0 sbd_recover
    t_unchanged
}
kill_recovery() {
    local target
    t_seed
    mv() {
        command mv "$@" || return 1
        if [[ "${!#}" = "$target" ]]; then kill -KILL "$BASHPID"; fi
    }
    # 依次截断所有发布前缀，包括 state 已替换、accepted 尚未写入的窗口。
    for target in "$SBD_SCHEMA" "$SBD_CONFIG" "$SBD_REGISTRY" "$SBD_EXPORTS" "$SBD_STATE"; do
        # 为每个故障点构造确实发生变化的资源。
        if [[ "$target" = "$SBD_SCHEMA" ]]; then
            printf '\n' >> "$SBD_SCHEMA"
            cp "$SBD_SCHEMA" "$CASE_TMP/old-schema" || exit 1
        fi
        t_run 137 sbd_apply t_edit_debug
        t_assert "中断后仍有 pending 日志 $target" jq -e '.phase=="pending"' "$SBD_WORK/active/journal.json"
        (unset -f mv; t_run 0 sbd_recover; t_run 0 sbd_recover) || exit 1
        t_unchanged
    done
}
journal_consistency() {
    local dir key change
    t_seed
    dir="$SBD_WORK/active"
    t_run 0 sbd_snapshot "$dir" stopped
    cp "$dir/journal.json" "$CASE_TMP/good" || exit 1
    printf '{"edited":true}\n' > "$SBD_SCHEMA" || exit 1
    for key in schema config registry exports state; do
        for change in 'del(.present[$key])' '.present[$key]="true"' '.present[$key]=(.present[$key]|not)'; do
            jq --arg key "$key" "$change" "$CASE_TMP/good" > "$dir/journal.json" || exit 1
            t_run 1 sbd_recover
            t_assert "日志冲突时不写第一个资源 $key $change" jq -e '.edited' "$SBD_SCHEMA"
            t_assert '损坏日志保留恢复源' test -s "$dir/before/config"
        done
    done
    for change in '.created_materials=false' '.retired_materials=["/tmp/outside"]' '.created_materials=["\n"]'; do
        jq "$change" "$CASE_TMP/good" > "$dir/journal.json" || exit 1
        t_run 1 sbd_recover
        t_assert '材料记录损坏时不写活跃事实' jq -e '.edited' "$SBD_SCHEMA"
    done
    cp "$CASE_TMP/good" "$dir/journal.json" || exit 1
    t_run 0 sbd_recover
    t_run 0 sbd_recover
    t_unchanged
}
cleanup_interrupted() {
    local phase="$1"
    t_seed
    if [[ "$phase" = accepted ]]; then
        t_run 0 sbd_apply t_edit_debug
    else
        # 只让提交失败一次，恢复原文件成功后再中断清理。
        mv() {
            if [[ "${!#}" = "$SBD_STATE" && ! -e "$CASE_TMP/failed" ]]; then
                : > "$CASE_TMP/failed"; return 1
            fi
            command mv "$@"
        }
    fi
    rm() {
        local dir
        for dir in "$@"; do
            if [[ -d "$dir/before" ]]; then
                command rm -- "$dir/before/config" || exit 1
                kill -KILL "$BASHPID"
            fi
        done
        command rm "$@"
    }
    t_run 137 sbd_apply t_edit_debug
    unset -f rm mv
    t_run 0 sbd_recover
    t_run 0 sbd_recover
    t_assert '清理中断后可重复恢复' test ! -e "$SBD_WORK/active"
    if [[ "$phase" = accepted ]]; then
        t_assert '已接受的修订不回退' jq -e '.revision==2' "$SBD_STATE"
        t_assert '留下的快照恰为上一版' jq -e '.revision==1' "$SBD_WORK/previous/before/state"
        t_assert '上一版仍可恢复' sbd_journal_valid "$SBD_WORK/previous"
    else
        t_unchanged
    fi
}
history_materials() {
    local directory n
    t_seed
    t_run 0 sbd_apply sbd_tls_material_add self_signed 192.0.2.1
    directory=$(jq -er '.tls.certificates[0].directory' "$SBD_REGISTRY") || exit 1
    for n in 1 2 3; do
        t_run 0 sbd_history_restore
        t_assert '撤销与再做都要保留所需材料' test -s "$directory/key.pem"
        t_assert '偶数次撤销才有证书登记' test "$(jq '.tls.certificates|length' "$SBD_REGISTRY")" = "$((1 - n % 2))"
    done
    t_run 0 sbd_apply t_edit_debug
    t_assert '最后一个引用该材料的快照过期后回收私钥' test ! -e "$directory"
}
tidy_after_crash() {
    t_seed
    mv() { [[ "${!#}" != "$SBD_STATE" ]] || kill -KILL "$BASHPID"; command mv "$@"; }
    t_run 137 sbd_apply t_edit_debug
    unset -f mv
    t_run 0 sbd_check_config_tidy
    t_assert '已打开的另一个菜单先恢复再整理' test ! -e "$SBD_WORK/active"
    t_assert '整理不能采纳半提交的配置' cmp -s "$CASE_TMP/old-config" "$SBD_CONFIG"
    t_assert '修订号没有前进' jq -e '.revision==0' "$SBD_STATE"
}
lock_collision() {
    t_seed
    mkdir -p -- "$(dirname -- "$SBD_LOCK")" || exit 1
    exec {held}>"$SBD_LOCK" || exit 1
    flock -n "$held" || exit 1
    t_run 1 sbd_apply t_edit_debug
    t_contains "$CASE_TMP/output" '另一个操作'
    t_unchanged
}
t_case '未变内容免替换' unchanged_files
t_case '完整提交与修订号' commit_valid
t_case '手工编辑单配置作为事务输入' manual_edit_source
t_case '单配置仅重新排版仍可检查' format_only_manual
t_case '检查配置成功时整理缩进且幂等' check_tidy_formatting
t_case '检查配置失败时不整理' check_tidy_invalid_untouched
t_case '单配置非法语义由真实 check 拒绝' invalid_single_reported
t_case '检查配置失败时显示核心 stderr' check_failure_reported
t_case 'format 失败不落盘' format_failure
t_case 'state 提交失败整组回滚' state_failure
t_case '启动失败恢复旧文件后再恢复服务' runtime_failure
t_case '回滚再失败保留恢复源并可重试' rollback_failure
t_case '每个发布步骤后 SIGKILL 都能重复恢复' kill_recovery
t_case '存在性记录和材料列表损坏时整组拒绝，修正后可重试' journal_consistency
t_case '已接受后淘汰旧快照时遭 SIGKILL' cleanup_interrupted accepted
t_case '回滚完成后清理现场时遭 SIGKILL' cleanup_interrupted pending
t_case '撤销互为逆操作，材料随最终持有者回收' history_materials
t_case '配置整理先恢复其他会话的未完成事务' tidy_after_crash
t_case '真实写锁冲突拒绝变更' lock_collision
t_case '策略保存复用同一候选的校验，后续改动重新校验' policy_validation
t_finish
