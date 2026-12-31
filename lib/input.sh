#!/usr/bin/env bash

# 最近一次输出是否为字段提示：连续字段紧排，其余输出之后才空一行（对齐 xray-deploy 的紧凑向导）。
SBD_UI_AFTER_PROMPT=false

# 双列菜单右列的起始显示列（含两格缩进），与 xray-deploy 的 MENU_COL_WIDTH=23 对齐。
# 缩进+左列+间隔恰好落到该列，长短项共用同一起点，读起来才不散。
SBD_UI_COLUMN_START=23

sbd_ui_terminal() { [[ -t 0 && -t 1 && "${TERM:-dumb}" != dumb ]]; }

sbd_ui_tint() {
    local color="$1" text="$2"
    if sbd_ui_terminal && [[ -z "${NO_COLOR:-}" ]]; then printf '\033[%sm%s\033[0m' "$color" "$text"
    else printf '%s' "$text"; fi
}

sbd_ui_message() {
    SBD_UI_AFTER_PROMPT=false
    sbd_ui_tint "$1" "[$2]"
    printf ' %s\n' "$3"
}

_error() { sbd_ui_message 31 错误 "$*" >&2; }
sbd_info() { sbd_ui_message 36 信息 "$*" >&2; }
sbd_success() { sbd_ui_message 32 成功 "$*" >&2; }

sbd_ui_columns() {
    local cols="${COLUMNS:-}" size
    if [[ -z "$cols" ]] && sbd_ui_terminal; then
        if size=$(stty size 2>/dev/null); then cols="${size##* }"; fi
    fi
    sbd_integer "${cols:-80}" 20 9999 || printf '80\n'
}

sbd_ui_width() {
    # 直接读取 UTF-8 字节，避开 musl 下 printf 将单个高位字节解释成字符的问题。
    local octets byte width=0
    octets=$(printf '%s' "$1" | LC_ALL=C od -An -tu1 -v) || { _error '读取菜单显示宽度失败'; return 1; }
    for byte in $octets; do
        if (( byte < 128 )); then width=$((width+1))
        elif (( byte >= 224 )); then width=$((width+2))
        elif (( byte >= 192 )); then width=$((width+1)); fi
    done
    printf '%s\n' "$width"
}

sbd_ui_begin() {
    local cols width inner pad=2 title="$1"
    SBD_UI_AFTER_PROMPT=false
    if sbd_ui_terminal; then printf '\033[H\033[2J'; fi
    SBD_UI_PAGE=$(( ${SBD_UI_PAGE:-0} + 1 ))
    if [[ "${2:-false}" = true ]]; then
        cols=$(sbd_ui_columns)
        width=$(sbd_ui_width "$title") || return 1
        inner=$((width+8)); (( inner >= 40 )) || inner=40
        (( inner <= cols-4 )) || inner=$((cols-4))
        if (( inner > width )); then pad=$((2+(inner-width)/2)); fi
    else
        # 子菜单标题与分组标题同为【】标记，对齐 xray-deploy 的层级写法。
        printf '\n'
        title="【${title}】"
    fi
    printf '%*s' "$pad" ''; sbd_ui_tint 36 "$title"; printf '\n\n'
}

sbd_ui_pause() {
    local label='按回车返回菜单…'
    sbd_ui_terminal || return 0
    [[ -z "${1:-}" || "$1" = "${SBD_UI_PAGE:-0}" ]] || return 0
    [[ -z "${2:-}" ]] || label="$2"
    SBD_UI_AFTER_PROMPT=false
    printf '\n  '; sbd_ui_tint 33 "$label"; printf ' '
    if ! IFS= read -r; then SBD_UI_EOF=true; fi
}

sbd_ui_item() {
    local text="$1" number label
    if [[ "$text" =~ ^(\[[0-9]+\]|\[[ar]\])[[:space:]](.*)$ ]]; then
        number="${BASH_REMATCH[1]}" label="${BASH_REMATCH[2]}"
        sbd_ui_tint 32 "$number"; printf ' %s' "$label"
    else printf '%s' "$text"; fi
}

# 动态列表固定为单列。编号直接来自 JSON 下标，标签中的换行不参与分项。
sbd_ui_numbered() {
    local green='' reset=''
    SBD_UI_AFTER_PROMPT=false
    if sbd_ui_terminal && [[ -z "${NO_COLOR:-}" ]]; then green=$'\033[32m'; reset=$'\033[0m'; fi
    jq -r --arg green "$green" --arg reset "$reset" '
        to_entries[] | "  \($green)[\(.key+1)]\($reset) \(.value)"' <<< "$1"
}

sbd_ui_rows() {
    local cols left right width right_width pad span gap
    span=$(( ${SBD_UI_COLUMN_START:-23} - 2 ))
    gap="${SBD_UI_COLUMN_GAP:-3}"
    SBD_UI_AFTER_PROMPT=false
    if (( $# > 1 )) && [[ "${SBD_UI_SINGLE_COLUMN:-false}" != true ]]; then
        cols=$(sbd_ui_columns)
        (( cols <= 100 )) || cols=100
    fi
    while (( $# > 0 )); do
        left="$1"; shift
        right="${1:-}"
        (( $# == 0 )) || shift
        printf '  '; sbd_ui_item "$left"
        if [[ -n "$right" ]]; then
            pad=0
            if [[ "${SBD_UI_SINGLE_COLUMN:-false}" != true ]] && (( cols >= 76 )); then
                width=$(sbd_ui_width "$left") || return 1
                right_width=$(sbd_ui_width "$right") || return 1
                if (( width <= span-gap && right_width <= cols-span-4 )); then pad=$((span-width)); fi
            fi
            if (( pad )); then printf '%*s' "$pad" ''; else printf '\n  '; fi
            sbd_ui_item "$right"
        fi
        printf '\n'
    done
}

sbd_ui_section() {
    SBD_UI_AFTER_PROMPT=false
    [[ "${2:-true}" != true ]] || printf '\n'
    printf '  '; sbd_ui_tint 36 "【$1】"; printf '\n'
}

sbd_ui_status_field() {
    local field="$1" label value color=36
    SBD_UI_AFTER_PROMPT=false
    if [[ "$field" != *': '* ]]; then printf '%s' "$field"; return 0; fi
    label="${field%%: *}" value="${field#*: }"
    case "$value" in
        *未知*) color=33 ;;
        *未安装*|*已停止*|*已关闭*|*未创建*|*未设置*) color=31 ;;
        *运行中*|*已开启*|*已存在*) color=32 ;;
    esac
    printf '%s: ' "$label"; sbd_ui_tint "$color" "$value"
}

sbd_ui_status_row() {
    # 分隔符固定为两格空白加竖线，不按上下行补空格：补出来的对齐只让同一行内的间隔忽宽忽窄。
    local cols field width used=0
    SBD_UI_AFTER_PROMPT=false
    cols=$(sbd_ui_columns)
    for field in "$@"; do
        [[ -n "$field" ]] || continue
        width=$(sbd_ui_width "$field") || return 1
        if (( used > 0 )); then
            if (( used+5+width > cols-4 )); then
                printf '\n'; used=0
            else
                printf '  |  '; used=$((used+5))
            fi
        fi
        (( used > 0 )) || printf '  '
        sbd_ui_status_field "$field"
        used=$((used+width))
    done
    (( used == 0 )) || printf '\n'
    return 0
}

sbd_ui_status_table() {
    # 每行三个字段成组；行内间隔由 sbd_ui_status_row 统一给出。
    while (( $# > 0 )); do
        sbd_ui_status_row "$1" "${2:-}" "${3:-}" || return 1
        if (( $# <= 3 )); then break; fi
        shift 3
    done
}

sbd_ui_options() {
    local item width span single=false zero_separate=false
    local SBD_UI_COLUMN_GAP=3 SBD_UI_SINGLE_COLUMN=false
    local -a rows=()
    span=$(( ${SBD_UI_COLUMN_START:-23} - 2 ))
    SBD_UI_AFTER_PROMPT=false
    while :; do
        case "${1:-}" in
            --compact) SBD_UI_COLUMN_GAP=2; shift ;;
            # 返回项是否单独隔开由调用方声明：只有首页需要，子菜单（含自绘标题的向导菜单）一律紧跟上一项。
            --zero-separate) zero_separate=true; shift ;;
            *) break ;;
        esac
    done
    # 分组各自决定单双列：长说明只让所在组单列，其余组仍可两列，避免整屏稀疏或长短项交错。
    for item in "$@"; do
        if [[ "$item" = @* || "$item" = '[0] '* ]]; then
            if (( ${#rows[@]} > 0 )); then
                SBD_UI_SINGLE_COLUMN=$single
                sbd_ui_rows "${rows[@]}" || return 1
            fi
            rows=(); single=false; SBD_UI_SINGLE_COLUMN=false
            if [[ "$item" = @* ]]; then
                sbd_ui_section "${item#@}"
            else
                # 子菜单里的返回项紧跟上一项，只有首页把它单独隔开（对齐 xray-deploy 的主菜单/子菜单差别）。
                [[ "$zero_separate" != true ]] || printf '\n'
                sbd_ui_rows "$item" || return 1
            fi
            continue
        fi
        rows+=("$item")
        [[ "$single" = true ]] && continue
        width=$(sbd_ui_width "$item") || return 1
        (( width <= span-SBD_UI_COLUMN_GAP )) || single=true
    done
    if (( ${#rows[@]} > 0 )); then
        SBD_UI_SINGLE_COLUMN=$single
        sbd_ui_rows "${rows[@]}" || return 1
    fi
}

sbd_ui_menu() {
    local title="$1"; shift
    sbd_ui_begin "$title"
    if [[ "${1:-}" = @* ]]; then
        sbd_ui_section "${1#@}" false
        shift
    fi
    sbd_ui_options "$@"
}

sbd_ui_prompt() {
    # 首个字段与上文隔一行，连续字段紧排；对齐 xray-deploy 的紧凑向导。
    [[ "${SBD_UI_AFTER_PROMPT:-false}" = true ]] || printf '\n' >&2
    SBD_UI_PROMPT="  $1: "
    SBD_UI_AFTER_PROMPT=true
}

sbd_ui_readline_utf8() {
    local locale="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    locale="${locale,,}"
    [[ "$locale" = *utf-8* || "$locale" = *utf8* ]]
}

# 读取一行到 SBD_REPLY：终端下由 readline 带着提示一起重绘，避免长中文提示换行后错位残留；
# 非 UTF-8 locale 或重定向输入退回普通 read，提示仍由本函数补印。
sbd_ui_read_line() {
    local rc=0
    if [[ -t 0 ]] && sbd_ui_readline_utf8; then
        IFS= read -e -r -p "${SBD_UI_PROMPT:-}" SBD_REPLY || rc=$?
    else
        [[ -z "${SBD_UI_PROMPT:-}" ]] || printf '%s' "$SBD_UI_PROMPT" >&2
        IFS= read -r SBD_REPLY || rc=$?
        [[ -t 0 ]] || printf '\n' >&2
    fi
    return "$rc"
}

sbd_integer() {
    local value="${1:-}" low="${2:-0}" high="${3:-999999999}" zeros
    [[ "$value" =~ ^[0-9]+$ && "$low" =~ ^[0-9]{1,9}$ && "$high" =~ ^[0-9]{1,9}$ ]] || return 1
    zeros="${value%%[!0]*}"
    value="${value#"$zeros"}"
    value="${value:-0}"
    [[ ${#value} -le 9 ]] || return 1
    (( 10#$low <= 10#$high && 10#$value >= 10#$low && 10#$value <= 10#$high )) || return 1
    printf '%s\n' "$((10#$value))"
}

# 批量节点保留输入顺序并拒绝重复，规则多选按编号升序去重。解析完成前不输出。
sbd_selection() {
    local raw="$1" maximum="$2" mode="$3" token low high n
    local -a tokens=() choices=()
    local -A seen=()
    [[ "$maximum" =~ ^[0-9]{1,9}$ && "$raw" != *$'\n'* && "$raw" != *$'\r'* ]] || return 1
    raw="${raw//，/ }"; raw="${raw//、/ }"; raw="${raw//,/ }"; raw="${raw//；/ }"; raw="${raw//;/ }"
    read -ra tokens <<< "$raw" || return 1
    for token in "${tokens[@]}"; do
        if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            low=$(sbd_integer "${BASH_REMATCH[1]}" 1 "$maximum") || return 1
            high=$(sbd_integer "${BASH_REMATCH[2]}" 1 "$maximum") || return 1
            (( low <= high )) || return 1
        else
            low=$(sbd_integer "$token" 1 "$maximum") || return 1
            high=$low
        fi
        for ((n=low; n<=high; n++)); do
            if [[ -n "${seen[$n]:-}" ]]; then
                [[ "$mode" = sorted ]] || return 1
                continue
            fi
            seen[$n]=1
            choices+=("$n")
        done
    done
    (( ${#choices[@]} > 0 )) || return 1
    if [[ "$mode" = sorted ]]; then
        printf '%s\n' "${choices[@]}" | sort -n
    else
        printf '%s\n' "${choices[@]}"
    fi
}

sbd_read_required() {
    local label="$1"
    [[ "${SBD_UI_EOF:-false}" != true ]] || return 2
    SBD_REPLY=''
    while true; do
        sbd_ui_prompt "$label"
        if ! sbd_ui_read_line; then
            sbd_info '输入结束，已取消'
            return 2
        fi
        [[ -n "$SBD_REPLY" ]] && return 0
        _error '此字段不能为空，请重新输入'
    done
}

sbd_read_optional() {
    [[ "${SBD_UI_EOF:-false}" != true ]] || return 2
    # 是否可留空由调用方的提示语说明（默认值、留空随机等），这里不再追加通用后缀。
    sbd_ui_prompt "$1"
    SBD_REPLY=''
    sbd_ui_read_line || { sbd_info '输入结束，已取消'; return 2; }
}

# 确认只读一次。回车、EOF 和非 y/Y 输入均取消，不消费下一条菜单指令。
sbd_confirm() {
    local SBD_REPLY
    sbd_read_optional "$1 [y/N]" || return 2
    [[ "${SBD_REPLY%$'\r'}" = [yY] ]] || return 2
}

sbd_read_choice() {
    sbd_ui_options '[0] 返回'
    sbd_read_integer "$1" 0 "$2" || return $?
    [[ "$SBD_REPLY" != 0 ]] || return 2
}

sbd_read_integer() {
    local label="$1" low="$2" high="$3" value
    while true; do
        sbd_read_required "$label" || return $?
        if value=$(sbd_integer "$SBD_REPLY" "$low" "$high"); then
            SBD_REPLY="$value"
            return 0
        fi
        _error "请输入 $low 到 $high 的十进制整数"
    done
}

sbd_config_hint() {
    printf '\n  高级设置请直接编辑: %s\n' "$SBD_CONFIG"
}
