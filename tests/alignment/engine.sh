#!/usr/bin/env bash
# 服务与下载窄桩由真实生命周期函数调用；所有文件和核心校验使用实际实现。
# shellcheck disable=SC2329,SC2034
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"

e_fixture() {
    local backend="${1:-systemd}" installed="${2:-yes}"
    t_fresh
    sbd_go_memlimit_mb() { printf '40\n'; }
    SBD_BINARY="$SBD_BIN_DIR/sing-box"
    mkdir -p "$CASE_TMP/etc" "$CASE_TMP/candidate/engine" || exit 1
    cp "$SBD_TEST_BIN" "$CASE_TMP/candidate/engine/sing-box" || exit 1
    # 随包文件必须参与整组替换，不能只测可执行文件。
    printf 'new-runtime-library' > "$CASE_TMP/candidate/engine/libcronet.so" || exit 1
    t_candidate_metadata
    printf '%s\n' "$backend" > "$CASE_TMP/backend" || exit 1
    printf 'stopped\n' > "$CASE_TMP/runtime" || exit 1
    printf 'disabled\n' > "$CASE_TMP/enabled" || exit 1
    sbd_backend() { cat "$CASE_TMP/backend"; }
    sbd_service_file() { printf '%s/etc/service\n' "$CASE_TMP"; }
    sbd_logrotate_file() { printf '%s/etc/logrotate\n' "$CASE_TMP"; }
    sbd_openrc_service_file() { printf '%s/etc/%s\n' "$CASE_TMP" "$1"; }
    systemctl() {
        printf '%s\n' "$*" >> "$CASE_TMP/actions"
        case "$1" in
            show)
                if [[ "$(cat "$CASE_TMP/runtime")" = running ]]; then
                    printf 'ActiveState=active\nSubState=running\nMainPID=123\n'
                else
                    printf 'ActiveState=inactive\nSubState=dead\nMainPID=0\n'
                fi
                ;;
            is-enabled)
                cat "$CASE_TMP/enabled"
                [[ "$(cat "$CASE_TMP/enabled")" = enabled ]]
                ;;
            enable) printf 'enabled\n' > "$CASE_TMP/enabled" ;;
            disable) printf 'disabled\n' > "$CASE_TMP/enabled" ;;
            restart|start) printf 'running\n' > "$CASE_TMP/runtime" ;;
            stop) printf 'stopped\n' > "$CASE_TMP/runtime" ;;
            daemon-reload) return 0 ;;
            *) return 1 ;;
        esac
    }
    rc-service() {
        printf '%s\n' "$*" >> "$CASE_TMP/actions"
        case "$2" in
            status)
                printf ' * status: %s\n' "$(cat "$CASE_TMP/runtime" | sed 's/running/started/')"
                [[ "$(cat "$CASE_TMP/runtime")" = running ]] || return 3
                ;;
            restart|start) printf 'running\n' > "$CASE_TMP/runtime" ;;
            stop) printf 'stopped\n' > "$CASE_TMP/runtime" ;;
            *) return 1 ;;
        esac
    }
    rc-update() {
        printf '%s\n' "$*" >> "$CASE_TMP/actions"
        local action="$1"
        [[ "$action" != -q ]] || action="$2"
        case "$action" in
            show) if [[ "$(cat "$CASE_TMP/enabled")" = enabled ]]; then printf '%s | default\n' "$SBD_SERVICE"; fi ;;
            add) printf 'enabled\n' > "$CASE_TMP/enabled" ;;
            del) printf 'disabled\n' > "$CASE_TMP/enabled" ;;
            *) return 1 ;;
        esac
    }
    logrotate() { [[ "$1" = -d && -s "$2" ]]; }
    sleep() { :; }
    if [[ "$installed" = yes ]]; then
        cp "$SBD_TEST_BIN" "$SBD_BINARY" || exit 1
        printf 'old-runtime-library' > "$SBD_BIN_DIR/libcronet.so" || exit 1
        cp "$ROOT/tests/fixtures/valid.json" "$SBD_CONFIG" || exit 1
        t_prepare_live || exit 1
        sbd_service_render "$backend" "$CASE_TMP/etc/service" || exit 1
        if [[ "$backend" = openrc ]]; then sbd_logrotate_render "$CASE_TMP/etc/logrotate" || exit 1; fi
        cp "$SBD_CONFIG" "$CASE_TMP/old-config" || exit 1
        cp "$SBD_SCHEMA" "$CASE_TMP/old-schema" || exit 1
        cp "$CASE_TMP/etc/service" "$CASE_TMP/old-service" || exit 1
    fi
    cp "$SBD_STATE" "$CASE_TMP/old-state" || exit 1
}

e_old() {
    t_assert '核心恢复为真实旧文件' cmp -s "$SBD_BINARY" "$SBD_TEST_BIN"
    t_contains "$SBD_BIN_DIR/libcronet.so" old-runtime-library
    t_assert '配置还原原字节' cmp -s "$SBD_CONFIG" "$CASE_TMP/old-config"
    t_assert 'Schema 还原原字节' cmp -s "$SBD_SCHEMA" "$CASE_TMP/old-schema"
    t_assert '服务定义还原' cmp -s "$CASE_TMP/etc/service" "$CASE_TMP/old-service"
    t_assert 'state 还原' cmp -s "$SBD_STATE" "$CASE_TMP/old-state"
}

asset_contract() {
    t_assert '默认 amd64 包' test "$(sbd_engine_asset 1.14.10 amd64 debian)" = sing-box-1.14.10-linux-amd64.tar.gz
    t_assert 'Alpine musl 包' test "$(sbd_engine_asset v1.14.10 arm64 alpine)" = sing-box-1.14.10-linux-arm64-musl.tar.gz
    t_run 1 sbd_engine_asset 1.14.10 386 alpine
    t_run 1 sbd_engine_asset 1.14.10-beta.1 amd64 debian
    t_run 1 sbd_engine_asset 1.13.9 amd64 debian
    t_assert '规范化完整三段版本' test "$(sbd_release_version 01.014.010)" = 1.14.10
}
unpack_contract() {
    e_fixture
    local package="sing-box-$SBD_TEST_VERSION-linux-amd64"
    mkdir -p "$CASE_TMP/package/$package" || exit 1
    cp -a "$CASE_TMP/candidate/engine/." "$CASE_TMP/package/$package/" || exit 1
    tar -czf "$CASE_TMP/archive.tar.gz" -C "$CASE_TMP/package" "$package" || exit 1
    t_run 0 sbd_engine_unpack "$CASE_TMP/archive.tar.gz" "$CASE_TMP/unpacked/engine" "$SBD_TEST_VERSION" "$package.tar.gz"
    t_contains "$CASE_TMP/unpacked/engine/libcronet.so" new-runtime-library
    t_contains "$CASE_TMP/unpacked/engine/.sbd-files" sing-box
    t_contains "$CASE_TMP/unpacked/engine/.sbd-files" libcronet.so
    t_run 1 sbd_engine_unpack "$CASE_TMP/archive.tar.gz" "$CASE_TMP/wrong/engine" 1.14.3 sing-box-1.14.3-linux-amd64.tar.gz
    printf 'broken archive' > "$CASE_TMP/broken.tar.gz" || exit 1
    t_run 1 sbd_engine_unpack "$CASE_TMP/broken.tar.gz" "$CASE_TMP/broken/engine" 1.14.10 x.tar.gz
}
fetch_contract() {
    e_fixture
    sbd_os() { printf 'alpine\n'; }
    sbd_arch() { printf 'arm64\n'; }
    sbd_download() {
        printf '%s\n' "$1" >> "$CASE_TMP/downloads"
        if [[ "$1" = *api.github.com* ]]; then
            cp "$CASE_TMP/metadata.json" "$2"
        else printf 'transport-boundary' > "$2"; fi
    }
    sbd_engine_unpack() { printf '%s\n' "$3 $4" > "$CASE_TMP/unpack-args"; }
    # 官方摘要必须拒绝模拟包，校验失败时不能进入解包阶段。
    cp "$ROOT/tests/fixtures/release-1.14.10.json" "$CASE_TMP/metadata.json" || exit 1
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    t_contains "$CASE_TMP/output" '发行包 SHA-256 校验失败'
    t_assert '摘要不符时未解包' test ! -e "$CASE_TMP/unpack-args"
    # 成功路径只替换目标包的摘要，匹配下载桩返回的 transport-boundary。
    jq '(.assets[] | select(.name=="sing-box-1.14.10-linux-arm64-musl.tar.gz").digest) =
        "sha256:4bc37329ae8e38e8085fc102535e20204bc6fb3ff32b1f1b19b4a4828c048f9b"' \
        "$ROOT/tests/fixtures/release-1.14.10.json" > "$CASE_TMP/metadata.json" || exit 1
    : > "$CASE_TMP/downloads"
    t_run 0 sbd_engine_fetch latest "$CASE_TMP"
    t_contains "$CASE_TMP/downloads" /releases/latest
    t_contains "$CASE_TMP/unpack-args" '1.14.10 sing-box-1.14.10-linux-arm64-musl.tar.gz'
    t_run 0 sbd_engine_fetch 1.14.10 "$CASE_TMP"
    t_contains "$CASE_TMP/downloads" /releases/tags/v1.14.10
    t_absent "$CASE_TMP/downloads" /expanded_assets/
    printf '%s' '{"tag_name":"v1.14.10","prerelease":true,"draft":false}' > "$CASE_TMP/metadata.json"
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    t_contains "$CASE_TMP/output" '远端没有明确稳定版记录'
}
fetch_fallback() {
    local base=https://github.com/SagerNet/sing-box/releases name=sing-box-1.14.10-linux-arm64-musl.tar.gz
    local hash=4bc37329ae8e38e8085fc102535e20204bc6fb3ff32b1f1b19b4a4828c048f9b
    local badge='' body='transport-boundary' row
    row="<clipboard-copy value=\"sha256:$hash\" aria-label=\"Copy to clipboard digest for $name\"></clipboard-copy>"
    sbd_os() { echo alpine; }
    sbd_arch() { echo arm64; }
    sbd_download() {
        printf '%s\n' "$1" >> "$CASE_TMP/downloads"
        case "$1" in
            https://api.github.com/*/latest) return 1 ;;
            https://api.github.com/*/tags/*) printf 'bad json' > "$2" ;;
            "$base/latest"|"$base/tag/"*)
                printf '%s<include-fragment src="%s/expanded_assets/v1.14.10">' "$badge" "$base" > "$2" ;;
            "$base/expanded_assets/v1.14.10") printf '%s' "$row" > "$2" ;;
            "$base/download/v1.14.10/$name") printf '%s' "$body" > "$2" ;;
            *) return 1 ;;
        esac
    }
    sbd_engine_unpack() { printf '%s\n' "$3 $4" >> "$CASE_TMP/unpacked"; }
    t_run 0 sbd_engine_fetch latest "$CASE_TMP"
    t_contains "$CASE_TMP/downloads" "$base/latest"
    t_contains "$CASE_TMP/unpacked" "1.14.10 $name"
    t_run 0 sbd_engine_fetch v1.14.10 "$CASE_TMP"
    t_contains "$CASE_TMP/downloads" "$base/tag/v1.14.10"
    body=corrupted
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    t_contains "$CASE_TMP/output" '发行包 SHA-256 校验失败'
    t_assert '损坏包未进入解包' test "$(wc -l < "$CASE_TMP/unpacked")" = 2
    : > "$CASE_TMP/downloads"
    t_run 1 sbd_engine_fetch 1.14.11 "$CASE_TMP"
    badge='<span class="Label">Pre-release</span>'
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    badge="<include-fragment src=\"$base/expanded_assets/v1.14.10\">"
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    t_absent "$CASE_TMP/downloads" /expanded_assets/
    badge=''
    local original="$row"
    row="$original<clipboard-copy aria-label=\"Copy to clipboard digest for $name\"></clipboard-copy>"
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    t_contains "$CASE_TMP/output" '缺少唯一有效的 SHA-256 摘要'
    row="$original$original"
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    row=${row//arm64/amd64}
    t_run 1 sbd_engine_fetch latest "$CASE_TMP"
    t_absent "$CASE_TMP/downloads" /download/
}
fresh_install() {
    e_fixture systemd no
    t_run 0 sbd_engine_commit "$CASE_TMP/candidate"
    t_assert '首次安装默认自启' test "$(cat "$CASE_TMP/enabled")" = enabled
    t_assert '首次安装不意外启动' test "$(cat "$CASE_TMP/runtime")" = stopped
    t_contains "$CASE_TMP/etc/service" 'Environment="GOMEMLIMIT='
    # shellcheck disable=SC2016
    t_assert 'state 记录实际包' jq -e --arg v "$SBD_TEST_VERSION" '.core_version==$v and .core_asset==("sing-box-"+$v+"-linux-amd64.tar.gz") and .service_backend=="systemd" and .revision==1' "$SBD_STATE"
    t_run 0 sbd_check_config
    t_contains "$SBD_BIN_DIR/libcronet.so" new-runtime-library
    t_assert '基线无业务节点' jq -e '(.inbounds // [])==[]' "$SBD_CONFIG"
    t_assert '首次安装生成单配置' test -s "$SBD_CONFIG"
    t_assert '首次安装生成匹配 Schema' test -s "$SBD_SCHEMA"
    t_assert '首次安装不在部署根留下配置' test ! -e "$SBD_LEGACY_CONFIG" -a ! -e "$SBD_LEGACY_SCHEMA"
}
keep_reinstall() {
    e_fixture systemd yes
    rm "$SBD_BINARY" || exit 1
    t_run 0 sbd_engine_commit "$CASE_TMP/candidate"
    t_assert '重装后核心已恢复' test -x "$SBD_BINARY"
    t_assert '重装使用候选核心保留单配置' jq -e '.log.level=="warn"' "$SBD_CONFIG"
}
running_upgrade() {
    e_fixture
    printf 'running\n' > "$CASE_TMP/runtime" || exit 1
    printf 'enabled\n' > "$CASE_TMP/enabled" || exit 1
    t_run 0 sbd_engine_commit "$CASE_TMP/candidate"
    t_assert '运行态恢复' test "$(cat "$CASE_TMP/runtime")" = running
    t_assert '原有自启保留' test "$(cat "$CASE_TMP/enabled")" = enabled
    t_contains "$CASE_TMP/actions" stop
    t_contains "$CASE_TMP/actions" restart
}
kill_recover() {
    e_fixture
    mv() { if [[ "${!#}" = "$SBD_STATE" ]]; then kill -KILL "$BASHPID"; fi; command mv "$@"; }
    t_run 137 sbd_engine_commit "$CASE_TMP/candidate"
    t_contains "$SBD_BIN_DIR/libcronet.so" new-runtime-library
    unset -f mv
    t_run 0 sbd_recover
    e_old
}
low_memory_upgrade() {
    e_fixture
    printf 'running\n' > "$CASE_TMP/runtime" || exit 1
    printf 'enabled\n' > "$CASE_TMP/enabled" || exit 1
    sbd_low_memory() { return 0; }
    t_run 0 sbd_engine_commit "$CASE_TMP/candidate"
    t_contains "$CASE_TMP/actions" stop
    t_contains "$CASE_TMP/actions" restart
    t_contains "$SBD_BIN_DIR/libcronet.so" new-runtime-library
    t_assert '低内存升级后服务恢复运行' test "$(cat "$CASE_TMP/runtime")" = running
}
low_memory_kill_recover() {
    e_fixture
    printf 'running\n' > "$CASE_TMP/runtime" || exit 1
    printf 'enabled\n' > "$CASE_TMP/enabled" || exit 1
    sbd_low_memory() { return 0; }
    sbd_prepare_config() { kill -KILL "$BASHPID"; }
    t_run 137 sbd_engine_commit "$CASE_TMP/candidate"
    unset -f sbd_prepare_config
    t_assert '低内存暂停前已写恢复快照' test -s "$SBD_WORK/active/journal.json"
    t_run 0 sbd_recover
    e_old
    t_assert '低内存暂停中断后运行态恢复' test "$(cat "$CASE_TMP/runtime")" = running
}
logrotate_ready_contract() {
    e_fixture
    mkdir -p "$CASE_TMP/bin" "$CASE_TMP/etc" || exit 1
    printf '#!/bin/sh\nexit 0\n' > "$CASE_TMP/bin/logrotate" || exit 1
    chmod +x "$CASE_TMP/bin/logrotate" || exit 1
    PATH="$CASE_TMP/bin:$PATH"
    apk() {
        printf '%s\n' "$*" >> "$CASE_TMP/actions"
        case "$*" in
            'add --no-cache busybox-openrc') : > "$CASE_TMP/etc/crond"; : > "$CASE_TMP/etc/syslog" ;;
            'fix openrc busybox-openrc') : > "$CASE_TMP/etc/hostname"; : > "$CASE_TMP/etc/devfs"; : > "$CASE_TMP/etc/syslog"; : > "$CASE_TMP/etc/crond" ;;
        esac
    }
    sbd_os() { printf 'alpine\n'; }
    rc-service() {
        printf '%s\n' "$*" >> "$CASE_TMP/actions"
        case "$2" in
            status) [[ "$(cat "$CASE_TMP/$1.state" 2>/dev/null)" = running ]] ;;
            start) printf 'running\n' > "$CASE_TMP/$1.state" ;;
            stop) printf 'stopped\n' > "$CASE_TMP/$1.state" ;;
            *) return 1 ;;
        esac
    }
    t_run 0 sbd_engine_logrotate_ready
    t_contains "$CASE_TMP/actions" 'add --no-cache busybox-openrc'
    t_contains "$CASE_TMP/actions" 'fix openrc busybox-openrc'
    t_contains "$CASE_TMP/actions" 'syslog start'
    t_contains "$CASE_TMP/actions" 'crond start'
    t_contains "$CASE_TMP/actions" 'add crond default'
    t_assert 'syslog 已启动' test "$(cat "$CASE_TMP/syslog.state")" = running
    t_assert 'crond 已启动' test "$(cat "$CASE_TMP/crond.state")" = running
    t_assert 'crond 已自启' test "$(cat "$CASE_TMP/enabled")" = enabled
    : > "$CASE_TMP/actions"
    t_run 0 sbd_engine_logrotate_ready
    t_absent "$CASE_TMP/actions" 'add --no-cache busybox-openrc'
    t_absent "$CASE_TMP/actions" 'fix openrc busybox-openrc'
    t_absent "$CASE_TMP/actions" 'syslog start'
    t_absent "$CASE_TMP/actions" 'crond start'
}
upgrade_arrays() {
    e_fixture systemd no
    cp "$SBD_TEST_FROM_BIN" "$SBD_BINARY" || exit 1
    printf 'old-runtime-library' > "$SBD_BIN_DIR/libcronet.so" || exit 1
    sbd_service_render systemd "$CASE_TMP/etc/service" || exit 1
    jq --slurpfile wg "$ROOT/tests/fixtures/endpoint-wireguard.json" '
        .endpoints=[($wg[0] | .peers[0].allowed_ips=["0.0.0.0/0"])] |
        .outbounds += [{type:"hysteria2", tag:"hy2", server:"192.0.2.2", server_port:443,
            password:"fixture", server_ports:["20000:20100"], tls:{enabled:true,
            cipher_suites:["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"],curve_preferences:["X25519","P256"]}}]' \
        "$ROOT/tests/fixtures/valid.json" > "$SBD_CONFIG" || exit 1
    t_prepare_live
    t_assert '旧核心确实生成单值' jq -e '
        .endpoints[0].peers[0].allowed_ips=="0.0.0.0/0" and .outbounds[1].server_ports=="20000:20100" and
        .outbounds[1].tls.cipher_suites=="TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"' "$SBD_CONFIG"
    cp "$SBD_CONFIG" "$CASE_TMP/old-config" || exit 1
    cp "$SBD_SCHEMA" "$CASE_TMP/old-schema" || exit 1
    cp "$CASE_TMP/etc/service" "$CASE_TMP/old-service" || exit 1
    # 非核心切换路径不能静默修复旧输入。
    mkdir "$CASE_TMP/strict" || exit 1
    cp "$SBD_CONFIG" "$CASE_TMP/strict/config.json" || exit 1
    SBD_BINARY="$SBD_TEST_BIN" t_run 1 sbd_prepare_config "$CASE_TMP/strict"
    t_contains "$CASE_TMP/output" '官方 JSON Schema 校验未通过'
    t_patch_config '.outbounds[1].server_ports=123'
    cp "$SBD_CONFIG" "$CASE_TMP/invalid" || exit 1
    t_run 1 sbd_engine_commit "$CASE_TMP/candidate"
    t_contains "$CASE_TMP/output" '官方 JSON Schema 校验未通过'
    t_assert '无效输入原样保留' cmp -s "$SBD_CONFIG" "$CASE_TMP/invalid"
    cp "$CASE_TMP/old-config" "$SBD_CONFIG" || exit 1
    SBD_TEST_BIN="$SBD_TEST_FROM_BIN" e_old
    # 模拟新核心与迁移后的配置已落地、state 尚未发布时进程退出。
    mv() { if [[ "${!#}" = "$SBD_STATE" ]]; then kill -KILL "$BASHPID"; fi; command mv "$@"; }
    t_run 137 sbd_engine_commit "$CASE_TMP/candidate"
    unset -f mv
    t_assert '中断发生在数组配置落地之后' jq -e '.outbounds[1].server_ports==["20000:20100"]' "$SBD_CONFIG"
    t_run 0 sbd_recover
    SBD_TEST_BIN="$SBD_TEST_FROM_BIN" e_old
    t_run 1 sbd_core_supports certificate_sha256
    t_run 0 sbd_check_config
    t_run 0 sbd_engine_commit "$CASE_TMP/candidate"
    t_run 0 sbd_core_supports certificate_sha256
    t_run 0 sbd_check_config
    t_assert '新核心仅转换单值，保留多值顺序' jq -e '
        .endpoints[0].peers[0].allowed_ips==["0.0.0.0/0"] and .outbounds[1].server_ports==["20000:20100"] and
        .outbounds[1].tls.cipher_suites==["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"] and
        .outbounds[1].tls.curve_preferences==["X25519","P256"]' "$SBD_CONFIG"
    t_run 0 sbd_history_restore
    t_run 1 sbd_core_supports certificate_sha256
    t_assert '恢复旧核心' cmp -s "$SBD_BINARY" "$SBD_TEST_FROM_BIN"
    t_assert '恢复旧配置' cmp -s "$SBD_CONFIG" "$CASE_TMP/old-config"
    t_assert '恢复旧 Schema' cmp -s "$SBD_SCHEMA" "$CASE_TMP/old-schema"
    t_run 0 sbd_check_config
}
if [[ -n "${SBD_TEST_FROM_BIN:-}" ]]; then
    t_case '1.14 单值升级至 1.15 数组、拒绝非法类型并恢复旧核心' upgrade_arrays
fi
t_case '稳定版与 amd64/arm64 默认-musl 映射' asset_contract
t_case '完整发行包解压与版本实测' unpack_contract
t_case 'latest 与指定稳定版下载实际参数' fetch_contract
t_case 'API 失败后核对发布页、指定版本与唯一包摘要' fetch_fallback
t_case '首次核心安装自启但保持停止' fresh_install
t_case '核心文件缺失时使用候选核心保留单配置重装' keep_reinstall
t_case '运行升级停止后再启动验证' running_upgrade
t_case '核心提交 SIGKILL 后自动恢复' kill_recover
t_case '低内存升级成功路径' low_memory_upgrade
t_case '低内存暂停校验 SIGKILL 后可恢复' low_memory_kill_recover
t_case 'OpenRC 基础服务缺失时修复包文件并启动日志依赖' logrotate_ready_contract
t_finish
