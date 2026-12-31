#!/usr/bin/env bash
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/entries.sh"

# 仅隔离系统服务，配置事务、导出和核心均使用生产实现。
sbd_users_service() { printf '%s\n' "$1" >> "$CASE_TMP/service"; }
user_change() { sbd_write_lock sbd_users_change_locked "$@"; }

users_contract() {
    local first second guest
    t_seed
    t_entry_add vless_ws
    first=$NODE_ID
    cp "$SBD_EXPORTS/$first.txt" "$CASE_TMP/original"
    t_run 0 user_change manage "$first"
    t_run 0 user_change add 小明 "$first" 125.25
    guest=$(jq -er '.sharing.users|keys[0]' "$SBD_REGISTRY") || exit 1
    t_assert '只监听回环，使用随机密钥，拒绝规则在最前' jq -e '
        (.services[0] | .listen=="127.0.0.1" and (.secret|length)==64) and
        .route.rules[0].action=="reject" and (.inbounds[0].users|length)==2' "$SBD_CONFIG"
    t_assert '十进制 GB 精确换算为字节' jq -e --arg key "$guest" '.sharing.users[$key].limit==125250000000' "$SBD_REGISTRY"
    t_run 0 sbd_users_link "$guest" "$first"
    t_contains "$CASE_TMP/output" "$(jq -r '.inbounds[0].users[1].uuid' "$SBD_CONFIG")"
    t_absent "$CASE_TMP/output" "$(jq -r '.inbounds[0].users[0].uuid' "$SBD_CONFIG")"
    t_run 0 sbd_users_link owner "$first"
    t_assert '本人原链接不变' cmp "$CASE_TMP/original" "$CASE_TMP/output"
    t_run 1 user_change add 小明 "$first" 10
    t_run 1 user_change limit "$guest" -1
    t_run 1 user_change delete owner
    t_run 1 user_change release "$first"
    t_run 1 sbd_apply sbd_entry_change "$first" delete ''
    t_run 1 sbd_history_restore
    t_run 1 sbd_uninstall_locked purge '{}'
    t_contains "$CASE_TMP/output" '先在用户管理中关闭'
    t_run 0 sbd_apply sbd_entry_change "$first" name '修改名称'
    t_run 0 sbd_apply sbd_entry_change "$first" listen '{"listen":"127.0.0.1","listen_port":19632}'
    t_assert '换端口后名单和规则跟随新 tag' jq -e '
        .inbounds[0].tag as $tag | (.inbounds[0].users|length)==2 and
        all(.route.rules[]; ([.inbound]|flatten)==[$tag])' "$SBD_CONFIG"
    t_entry_add vmess_ws
    second=$NODE_ID
    t_run 0 user_change manage "$second"
    t_run 0 user_change grant "$guest" "$second"
    cp "$SBD_CONFIG" "$CASE_TMP/before-tidy"
    t_run 0 sbd_check_config_tidy
    t_assert '整理登记时保留完整的核心配置' cmp "$CASE_TMP/before-tidy" "$SBD_CONFIG"
    t_assert '内部规则不冒充分流菜单的普通登记' jq -e '
        (.policy.route_rules|length)==0 and (.policy.rule_sets|length)==0' "$SBD_REGISTRY"
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"port":[443],"action":"reject"}'
    t_assert '普通路由追加在限额保护之后' jq -e '(.route.rules|length)==3 and .route.rules[2].port!=null' "$SBD_CONFIG"
    t_entry_save
    t_run 0 sbd_dispatch 7 <<< $'3\n1\n\n0'
    t_absent "$CASE_TMP/output" 'sbd-quota-'
    t_entry_unchanged
    t_run 0 sbd_dispatch 7 <<< $'3\n1\ny\n0'
    t_contains "$CASE_TMP/output" '路由规则已删除'
    t_assert '仅删除普通规则，保留全部限额保护' jq -e '
        (.route.rules|length)==2 and all(.route.rules[]; .auth_user!=null)' "$SBD_CONFIG"
    t_run 0 sbd_apply sbd_policy_rule route_rules add '' '{"port":[443],"action":"reject"}'
    t_run 0 user_change revoke "$guest" "$first"
    t_run 0 user_change release "$second"
    t_run 0 user_change delete "$guest"
    t_run 0 user_change off
    t_assert '关闭后移除 API、限额保护并保留普通规则' jq -e '
        .services==null and (.route.rules|length)==1 and .route.rules[0].port!=null and
        all(.inbounds[];(.users|length)==1)' "$SBD_CONFIG"
    t_assert '清除账本' test ! -d "$SBD_STATE_DIR/users"
    t_run 1 sbd_history_restore
    t_run 2 sbd_dispatch 21 <<< 0
    t_contains "$CASE_TMP/output" '未开启'
}

users_traffic() {
    local guest profile
    t_seed
    t_entry_add vless_ws
    t_run 0 user_change manage "$NODE_ID"
    t_run 0 user_change add 测试 "$NODE_ID" 1
    guest=$(jq -er '.sharing.users|keys[0]' "$SBD_REGISTRY") || exit 1
    for profile in vmess_ws vless_reality anytls anyreality hysteria2; do
        t_entry_add "$profile"
        t_run 0 user_change manage "$NODE_ID"
        t_run 0 user_change grant "$guest" "$NODE_ID"
    done
    t_run 0 python3 -I -B -S "$ROOT/tests/support/user_traffic.py" "$SBD_ROOT"
    t_absent "$CASE_TMP/output" 'Exception in thread'
    t_absent "$CASE_TMP/output" 'Traceback'
    t_absent "$CASE_TMP/output" 'Fatal Python error'
}

users_reject() {
    t_seed
    t_entry_add shadowsocks
    t_entry_save
    t_run 1 user_change manage "$NODE_ID"
    t_entry_unchanged
    t_assert '首次托管失败清理临时账本' test ! -e "$SBD_STATE_DIR/users"
    t_entry_add anytls
    t_run 0 user_change manage "$NODE_ID"
    t_run 0 user_change add alice "$NODE_ID" 0
    t_run 0 sbd_users_link "$(jq -r '.sharing.users|keys[0]' "$SBD_REGISTRY")" "$NODE_ID"
    t_contains "$CASE_TMP/output" "$(jq -r '.inbounds[1].users[1].password' "$SBD_CONFIG")"
    jq '.inbounds[1].users[1].password="external"' "$SBD_CONFIG" > "$CASE_TMP/edit" && mv "$CASE_TMP/edit" "$SBD_CONFIG" || exit 1
    t_entry_save
    t_run 1 user_change off
    t_entry_unchanged
}

users_calendar() {
    t_run 0 python3 -I -B -S - "$ROOT/support" "$CASE_TMP" <<'PY'
from datetime import datetime
from pathlib import Path
import sys
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
from users import account, blocked, period, quota, write, zone
from traffic_meter import Meter
directory = Path(sys.argv[2])
write(directory / 'ledger.json', dict(version=1, totals={}, live={}, closed=[], reset={}))
m = Meter(directory)
u = account('本人', 100)
group = dict(day=31, zone='UTC', users=dict(owner=u))
reg = dict(nodes=[], sharing=group)
m.configure(reg)
utc = zone('UTC')
p = lambda y, month, d: period(31, utc, datetime(y,month,d,tzinfo=utc))
assert p(2028,2,28) == p(2028,1,31) < p(2028,2,29) == p(2028,3,30) < p(2028,3,31)
assert p(2027,2,28) == p(2027,3,1) and p(2027,1,1) == p(2026,12,31)
assert quota("0.000000001") == 1 and quota("125") == 125000000000
m.totals["owner"] = [10,90]
assert blocked(u, m.totals["owner"])
group.update(day=1, zone="Asia/Shanghai")
m.configure(reg)
assert m.totals["owner"] == [10,90]
m.state['cycle'] -= 1
u['enabled'] = False
m.rollover()
assert m.totals["owner"] == [0,0] and blocked(u, m.totals["owner"])
m.group["api"] = {}
m.live["active"] = ["owner", 100, 0]
with patch("traffic_meter.write", side_effect=OSError("disk full")), patch("traffic_meter.disconnect") as close:
    assert not m.enforce() and m.dirty
    close.assert_called_once_with({}, "active")
with patch("traffic_meter.disconnect"):
    assert m.enforce() and not m.dirty and m.denied["owner"]
PY
}

users_replay() {
    t_run 0 python3 -I -B -S - "$ROOT/support" "$CASE_TMP" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from users import account, write, zone
from traffic_meter import Meter
from datetime import datetime

directory = Path(sys.argv[2])
write(directory / "ledger.json", dict(version=1, totals={}, live={}, closed=[], reset={}))
u = account("本人", 0)
u["nodes"]["n"] = True
reg = dict(nodes=[dict(id="n", inbound_tag="tag", profile="vless_ws"), dict(id="unrelated")],
           sharing=dict(day=31, zone="Asia/Shanghai", users=dict(owner=u)))
m = Meter(directory)
m.configure(reg)
tz = zone("Asia/Shanghai")
m.state["cycle"] = 1
m.rollover(datetime(2028, 3, 15, tzinfo=tz))
boundary = int(datetime(2028, 2, 29, tzinfo=tz).timestamp() * 1000)

def varint(n):
    return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + varint(n >> 7)

def closed(seq, when):
    # 与 started_service.proto 相同的入站、用户名、关闭时间和上下行累计值。
    conn = b"\x12\x03tag\x52\x01n\x68" + varint(when) + b"\x80\x01\x5a\x88\x01\x0a"
    event = b"\x12\x24" + f"{seq:036}".encode() + b"\x1a" + varint(len(conn)) + conn
    return b"\x0a" + varint(len(event)) + event

batch = closed(1, boundary - 1) + closed(2, boundary)
for invalid in (batch, batch + b"\x10\x01\x0a\x02\x12\x80"):
    try:
        m.events(invalid, True)
    except ValueError:
        pass
    else:
        raise AssertionError("异常首帧被接受")
    assert m.totals["owner"] == [0, 0] and not m.closed and not m.live
m.events(batch + b"\x10\x01", True)
assert m.totals["owner"] == [90, 10] and len(m.closed) == 2
assert m.save()
m.events(batch + b"\x10\x01", True)
assert not m.dirty and m.totals["owner"] == [90, 10]

# 重订阅时即使最新关闭的连接排在最前，也不能提前挤掉尚未回放的 ID。
shared = b"".join(closed(i, boundary) for i in range(3, 1002))
m.events(shared + closed(1002, boundary) + b"\x10\x01", True)
replay = closed(1003, boundary) + shared + b"\x10\x01"
for _ in range(2):
    m.events(replay, True)
    assert len(m.closed) == 1000 and m.totals["owner"] == [90180, 10020]

# 首帧顺序未知。按实际关闭顺序推进窗口，实时关闭后回放不能再累计。
from random import Random
rng = Random(20261226)
ids = list(range(3, 1002)) + [1003]
for seq in range(1004, 1020):
    m.events(closed(seq, boundary), False)
    ids = ids[1:] + [seq]
    shuffled = ids.copy()
    for _ in range(2):
        rng.shuffle(shuffled)
        m.events(b"".join(closed(i, boundary) for i in shuffled) + b"\x10\x01", True)
        assert len(m.closed) == 1000 and m.totals["owner"] == [90*(seq-1), 10*(seq-1)]

# 连续关闭超过一窗仍有界，持久化后重启也不能漏掉最后一窗。
m.events(b"".join(closed(i, boundary) for i in range(1020, 3020)), False)
assert len(m.closed) < 2000 and m.save()
m = Meter(directory)
m.configure(reg)
before = list(m.totals["owner"])
m.events(b"".join(closed(i, boundary) for i in range(3019, 2019, -1)) + b"\x10\x01", True)
assert len(m.closed) == 1000 and m.totals["owner"] == before
PY
}

users_sampling() {
    t_run 0 python3 -I -B -S - "$ROOT/support" "$CASE_TMP" <<'PY'
import sys
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
from users import account, write
from traffic_meter import FAST_INTERVAL, Meter, fields

assert dict(fields(FAST_INTERVAL)) == {1: 50_000_000}
directory = Path(sys.argv[2])
write(directory / "ledger.json", dict(version=1, totals={}, live={}, closed=[], reset={}))
m = Meter(directory)
u = account("本人", 10**9)
u["nodes"]["n"] = True
reg = dict(nodes=[dict(id="n", inbound_tag="tag", profile="vless_ws")],
           sharing=dict(day=1, zone="UTC", users=dict(owner=u), api={}))
m.configure(reg)
with patch("traffic_meter.time.monotonic", return_value=10) as clock, patch("traffic_meter.decode_events") as decode:
    decode.return_value = [("a", (b"tag", b"n"), 1, 0, None)]
    m.events(b"", False)
    assert not m.fast()
    u["limit"] = 10
    m.configure(reg)
    assert m.fast()
    clock.return_value = 14
    m.events(b"", True)
    assert not m.fast() and m.totals["owner"] == [1, 0]
    decode.return_value = [("a", None, 3, 5, None)]
    m.events(b"", False)
    assert m.fast() and not m.denied.get("owner")
    decode.return_value = [("a", None, 0, 1, None)]
    with patch("traffic_meter.disconnect") as close:
        m.events(b"", False)
        close.assert_called_once_with({}, "a")
    assert m.denied["owner"] and m.totals["owner"] == [4, 6]
PY
}

users_repair() {
    local dir="$CASE_TMP/root/state/users"
    t_seed
    t_entry_add vless_ws
    t_run 0 user_change manage "$NODE_ID"
    t_run 0 user_change limit owner 1
    t_run 0 sbd_record_write "$dir/ledger.json" '{"version":1,"totals":{"owner":[1000000000,1]},"reset":{"owner":""},"live":{},"closed":[]}'
    rm -- "$dir/owner.json" || exit 1
    t_run 0 sbd_apply sbd_entry_change "$NODE_ID" name 修改
    t_assert '缺失的规则开关按账本恢复，超额者仍拒绝转发' jq -e '.rules|length==1' "$dir/owner.json"
    touch "$SBD_ROOT/run/users.online"
    t_run 2 sbd_dispatch 21 <<< 0
    t_contains "$CASE_TMP/output" '监控未连接'
    . "$ROOT/install.sh"
    : > "$CASE_TMP/service"
    t_run 0 sbd_install_publish "$ROOT" "$SBD_ROOT" "$SBD_COMMAND" "$SBD_LOCK"
    t_contains "$CASE_TMP/service" install
    t_assert '更新脚本保留已用流量' jq -e '.totals.owner==[1000000000,1]' "$dir/ledger.json"
    mv "$dir/ledger.json" "$dir/ledger.bak" || exit 1
    t_run 1 user_change limit owner 200
    t_assert '账本缺失时调额不能静默提交' jq -e '.sharing.users.owner.limit==1000000000' "$SBD_REGISTRY"
}

users_openrc() {
    t_seed
    mkdir -m 700 "$SBD_STATE_DIR/users" || exit 1
    . "$ROOT/lib/users.sh"
    # 只渲染、检查脚本和服务命令，禁止写入宿主的 /etc/init.d。
    # shellcheck disable=SC2329
    sbd_backend() { echo openrc; }
    # shellcheck disable=SC2329
    sbd_service_file() { echo "$CASE_TMP/$SBD_SERVICE"; }
    # shellcheck disable=SC2329
    sbd_service_set_enabled() { echo "$1" >> "$CASE_TMP/actions"; }
    # shellcheck disable=SC2329
    sbd_service_action() { echo "$1" >> "$CASE_TMP/actions"; }
    # shellcheck disable=SC2329
    flock() { grep -qx stop "$CASE_TMP/actions" 2>/dev/null; }
    t_run 1 sbd_users_service remove
    t_contains "$CASE_TMP/output" '监控仍在写入账本'
    t_run 0 sbd_users_service install
    local file="$CASE_TMP/singbox-deploy-users"
    t_run 0 sh -n "$file"
    t_contains "$file" 'supervisor="supervise-daemon"'
    t_contains "$file" "$SBD_APP/support/traffic.py $SBD_ROOT"
    t_run 0 sbd_users_service remove
    t_assert '监控随关闭移除' test ! -e "$file"
    t_assert '自启与停止命令顺序' diff -u <(printf '%s\n' enabled restart disabled stop) "$CASE_TMP/actions"
}

t_case '共享用户授权、独立链接、普通配置事务与关闭恢复' users_contract
t_case '六种配置档双核心回环跨节点统计、短连接、断流隔离和重启恢复' users_traffic
t_case '拒绝 SS、未登记用户和异常凭据，保留原配置' users_reject
t_case '账期时区、月末、字节精度和人工停用' users_calendar
t_case '过滤上期关闭事件、拒绝异常整帧、忽略无关节点损坏' users_replay
t_case '临近限额加速、空闲降频和到量当帧断流' users_sampling
t_case '恢复超额规则、失效的在线标记、脚本更新和账本缺失保护' users_repair
t_case 'OpenRC 监控服务渲染、启停与清理' users_openrc
t_finish
