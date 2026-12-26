#!/usr/bin/env bash
set -u
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
FAIL=0 PASS=0 SKIPPED=0
unset SBD_TEST_FROM_BIN
# 指定第二个真实核心时，先执行默认基线，再执行 1.15 全套及跨版本事务。
if [[ -n "${SBD_TEST_BIN_115:-}" ]]; then
    target=$SBD_TEST_BIN_115
    unset SBD_TEST_BIN_115
    export SBD_TEST_FULL=1
    bash "$ROOT/tests/run-tests.sh" || exit 1
    export SBD_TEST_FROM_BIN="$SBD_TEST_BIN" SBD_TEST_BIN="$target"
fi
if [[ -z "${SBD_TEST_BIN:-}" || ! -x "$SBD_TEST_BIN" ]]; then
    printf '失败: 请显式设置可执行的 SBD_TEST_BIN；不自动下载或跳过\nSUMMARY pass=0 fail=1\n' >&2
    exit 1
fi
SBD_TEST_BIN=$(readlink -f -- "$SBD_TEST_BIN") || exit 1
export SBD_TEST_BIN
for tool in jq python3 flock cmp mktemp openssl; do
    command -v "$tool" >/dev/null 2>&1 || { printf '失败: 缺少 %s\nSUMMARY pass=0 fail=1\n' "$tool" >&2; exit 1; }
done
if ! command -v curl >/dev/null 2>&1; then
    printf '失败: 缺少 curl，拒绝让安装测试触发真实包安装\nSUMMARY pass=0 fail=1\n' >&2
    exit 1
fi
python3 -c 'from jsonschema import Draft202012Validator' >/dev/null 2>&1 || { printf '失败: 缺少 Draft202012Validator\nSUMMARY pass=0 fail=1\n' >&2; exit 1; }
core_version=$("$SBD_TEST_BIN" version) || { printf '失败: 无法执行测试核心\nSUMMARY pass=0 fail=1\n' >&2; exit 1; }
SBD_TEST_VERSION=1.14.10
if [[ -n "${SBD_TEST_FROM_BIN:-}" ]]; then
    SBD_TEST_FROM_BIN=$(readlink -f -- "$SBD_TEST_FROM_BIN") || exit 1
    SBD_TEST_VERSION=1.15.0-beta.4
fi
export SBD_TEST_VERSION
[[ "${core_version%%$'\n'*}" = "sing-box version $SBD_TEST_VERSION" ]] || { printf '失败: 本阶段验收核心须为 %s\nSUMMARY pass=0 fail=1\n' "$SBD_TEST_VERSION" >&2; exit 1; }
printf '测试核心: %s\n' "${core_version%%$'\n'*}"
for file in "$ROOT"/install.sh "$ROOT"/singbox-deploy.sh "$ROOT"/lib/*.sh "$ROOT"/tests/*.sh "$ROOT"/tests/*/*.sh; do
    bash -n "$file" || { printf '失败: Bash 语法 %s\nSUMMARY pass=0 fail=1\n' "$file" >&2; exit 1; }
done
# 重型套件：真实核心 Schema/check、真实服务操作或 DNS 竞速，单套件 40 秒以上（合计约 40 分钟）。
# 默认跳过，只跑轻量套件（默认 4 路并行）；发版或改动核心事务时用 SBD_TEST_FULL=1 跑完整回归
# （完整回归默认串行；可显式设置 SBD_TEST_JOBS 控制并发）。
SLOW_SUITES=(
    contracts/apply.sh
    contracts/classic.sh
    contracts/dns-settings.sh
    contracts/entries.sh
    contracts/export.sh
    contracts/peers.sh
    contracts/resolver.sh
    contracts/rules.sh
    contracts/time.sh
    contracts/users.sh
    alignment/classic.sh
    alignment/engine.sh
    alignment/entries.sh
    alignment/peers.sh
    alignment/policy.sh
    alignment/time.sh
    alignment/tls-export.sh
    alignment/uninstall.sh
)
LOGS=$(mktemp -d "${TMPDIR:-/tmp}/singbox-runner.XXXXXX") || exit 1
TEST_BIN_DIR=
case "$SBD_TEST_BIN" in
    /mnt/*)
        # WSL 的 /mnt 走 9p；394 次核心启动会放大跨文件系统开销。
        TEST_BIN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/singbox-test-bin.XXXXXX") || exit 1
        if cp -- "$SBD_TEST_BIN" "$TEST_BIN_DIR/sing-box" 2>/dev/null &&
            chmod 700 "$TEST_BIN_DIR/sing-box" 2>/dev/null; then
            SBD_TEST_BIN="$TEST_BIN_DIR/sing-box"
            export SBD_TEST_BIN
            printf '测试核心已复制到原生文件系统: %s\n' "$TEST_BIN_DIR/sing-box"
        else
            rm -rf -- "$TEST_BIN_DIR"
            TEST_BIN_DIR=
        fi
        ;;
esac
cleanup() {
    case "${LOGS:-}" in "${TMPDIR:-/tmp}"/singbox-runner.*) rm -rf -- "$LOGS" ;; esac
    case "${TEST_BIN_DIR:-}" in "${TMPDIR:-/tmp}"/singbox-test-bin.*) rm -rf -- "$TEST_BIN_DIR" ;; esac
}
trap cleanup EXIT
SUITES=()
for suite in "$ROOT"/tests/contracts/*.sh "$ROOT"/tests/alignment/*.sh; do
    rel=${suite#"$ROOT"/tests/}
    if [[ "${SBD_TEST_FULL:-0}" != 1 ]]; then
        for slow in "${SLOW_SUITES[@]}"; do
            if [[ "$rel" = "$slow" ]]; then
                SKIPPED=$((SKIPPED + 1))
                printf '跳过重型套件: %s\n' "$rel"
                continue 2
            fi
        done
    fi
    SUITES+=("$rel")
done

JOBS=${SBD_TEST_JOBS:-4}
if [[ "${SBD_TEST_FULL:-0}" = 1 && -z "${SBD_TEST_JOBS:-}" ]]; then JOBS=1; fi
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || { printf '失败: SBD_TEST_JOBS 必须是正整数\n' >&2; exit 1; }

if (( JOBS == 1 )); then
    for rel in "${SUITES[@]}"; do
        bash "$ROOT/tests/$rel" > "$LOGS/current.log" 2>&1
        printf '%s\n' "$?" > "$LOGS/current.rc"
        mv -- "$LOGS/current.log" "$LOGS/${rel//\//__}.log" || exit 1
        mv -- "$LOGS/current.rc" "$LOGS/${rel//\//__}.rc" || exit 1
    done
else
    for rel in "${SUITES[@]}"; do
        while (( $(jobs -rp | wc -l) >= JOBS )); do wait -n; done
        (
            bash "$ROOT/tests/$rel" > "$LOGS/${rel//\//__}.log" 2>&1
            printf '%s\n' "$?" > "$LOGS/${rel//\//__}.rc"
        ) &
    done
    wait
fi

for rel in "${SUITES[@]}"; do
    log="$LOGS/${rel//\//__}.log"
    cat "$log"
    rc=$(cat "$LOGS/${rel//\//__}.rc")
    summary=$(tail -n 1 "$log")
    if [[ "$summary" =~ ^SUMMARY\ pass=([0-9]+)\ fail=([0-9]+)$ ]]; then
        passed="${BASH_REMATCH[1]}" failed="${BASH_REMATCH[2]}"
        PASS=$((PASS + passed)) FAIL=$((FAIL + failed))
        if [[ "$rc" != 0 && "$failed" = 0 ]]; then FAIL=$((FAIL + 1)); fi
    else
        printf '失败: 套件异常结束: %s\n' "$rel"
        FAIL=$((FAIL + 1))
    fi
done
if [[ "$SKIPPED" != 0 ]]; then
    printf '提示: 跳过 %s 个重型套件；完整回归请设 SBD_TEST_FULL=1\n' "$SKIPPED"
fi
printf 'RESULT passed=%s failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" = 0 ]]
