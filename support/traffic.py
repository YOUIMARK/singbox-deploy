#!/usr/bin/env python3
"""订阅 sing-box 用户累计值或连接事件。仅监控进程写账本，流量和游标一起提交。"""
import fcntl
import http.client
import os
import queue
import re
import signal
import socket
import sys
import threading
import time
from collections import OrderedDict
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from users import OWNER, blocked, gate, managed_nodes, period, read, require, write, zone

CLOSED_WINDOW = 1000  # 首帧最多回放的已关闭连接数
# SubscribeConnectionsRequest.interval 是纳秒 varint。默认 1 秒，接近限额时改为 50 毫秒。
FAST_INTERVAL = b"\x08\x80\xe1\xeb\x17"
FAST_MARGIN = 128_000_000  # 约能覆盖 1 Gbit/s 的一次常规采样


# daemon/started_service.proto。只解本功能需要的两种 wire type，跳过其他定长字段。
def fields(data):
    require(isinstance(data, bytes), "API 消息字段类型无效")
    pos = 0

    def number():
        nonlocal pos
        value = 0
        for shift in range(0, 70, 7):
            require(pos < len(data), "API 整数字段不完整")
            byte = data[pos]
            pos += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError("API 整数字段过长")

    while pos < len(data):
        tag = number()
        key, wire = tag >> 3, tag & 7
        if wire == 0:
            yield key, number()
        elif wire == 2:
            length = number()
            require(pos + length <= len(data), "API 数据不完整")
            yield key, data[pos:pos+length]
            pos += length
        elif wire in (1, 5):
            pos += 8 if wire == 1 else 4
            require(pos <= len(data), "API 定长字段不完整")
        else:
            raise ValueError("未知的 API 字段类型")


def decode_events(data, first):
    """完整校验一帧后再更新账本，防止坏帧留下半批增量。"""
    reset = False
    events = []
    for field, raw in fields(data):
        if field == 2:
            require(raw in (0, 1), "API 重置标记无效")
            reset = bool(raw)
        elif field == 1:
            event = dict(fields(raw))
            ident = event.get(2, b"")
            kind = event.get(1, 0)
            require(isinstance(ident, bytes) and len(ident) == 36 and kind in (0, 1, 2), "API 连接事件无效")
            conn = dict(fields(event.get(3, b"")))
            require((conn or kind != 0) and (not first or conn), "API 连接快照不完整")
            if conn:
                name = (conn.get(2, b""), conn.get(10, b""))
                require(all(isinstance(v, bytes) for v in name), "API 连接归属无效")
                up, down = conn.get(16, 0), conn.get(17, 0)
            else:
                name = None
                up, down = event.get(4, 0), event.get(5, 0)
            closed = conn.get(13) or event.get(6, 0 if kind == 2 else None)
            require(all(isinstance(v, int) and v < 2**63 for v in (up, down, closed or 0)),
                    "API 连接计数无效")
            events.append((ident.decode("ascii"), name, up, down, closed))
    require(reset == first, "API 连接快照标记错误")
    return events


# 自编译核心可选扩展。官方核心会略过未知请求字段，仍返回原有连接事件。
USER_TOTALS = b"\xc8\x3e\x01"  # SubscribeConnectionsRequest.user_totals = 1001


def validate_ledger(state):
    # 损坏的累计游标不能当成首次接入，否则整段历史都会重新收费。
    version = state.get("version")
    require(type(version) is int and version == (2 if "counters" in state else 1), "未知账本版本")
    if version == 1:
        return
    cursor = state["counters"]
    require(isinstance(cursor, dict) and isinstance(cursor.get("epoch"), str) and
            re.fullmatch("[0-9a-f]{32}", cursor["epoch"]) and int(cursor["epoch"], 16) and
            isinstance(cursor.get("values"), dict) and type(cursor.get("gap", False)) is bool and
            state.get("live") == {} and state.get("closed") == [], "累计账本游标无效")
    for table in (cursor["values"], state.get("totals")):
        require(isinstance(table, dict) and all(
            isinstance(pair, list) and len(pair) == 2 and all(type(n) is int and n >= 0 for n in pair)
            for pair in table.values()), "累计账本计数无效")
    schedule = state.get("schedule")
    require(isinstance(state.get("reset"), dict) and state["totals"].keys() == state["reset"].keys() and
            all(isinstance(token, str) for token in state["reset"].values()) and
            type(state.get("cycle")) is int and state["cycle"] > 0 and
            isinstance(schedule, list) and len(schedule) == 2 and type(schedule[0]) is int and
            1 <= schedule[0] <= 31 and isinstance(schedule[1], str) and schedule[1], "累计账本重置或账期记录无效")


def user_snapshot(data, first, names):
    """校验一整份核心累计值，只合并登记过的入站和认证用户名。"""
    body = reset = None
    events = False
    for field, raw in fields(data):
        if field == 1001:
            require(body is None, "重复的用户快照")
            body = raw
        elif field == 2:
            require(reset is None, "重复的快照标记")
            reset = raw
        elif field == 1:
            events = True
    if body is None:
        return None
    require((0 if reset is None else reset) == int(first) and not events, "用户快照标记错误")
    epoch = started = None
    totals, live, seen = {}, {}, set()
    for field, raw in fields(body):
        if field == 1:
            require(epoch is None, "重复的计数实例")
            epoch = raw
        elif field == 2:
            require(started is None, "重复的实例时间")
            started = raw
        elif field == 3:
            row = list(fields(raw))
            values = {}
            for tag, value in row:
                if tag in (1, 2, 3, 4):
                    require(tag not in values, "重复的用户计数字段")
                    values[tag] = value
            name = (values.get(1, b""), values.get(2, b""))
            require(all(isinstance(v, bytes) for v in name) and name not in seen, "用户计数归属错误")
            seen.add(name)
            key = names.get(name)
            if key is None:
                continue
            total = totals.setdefault(key, [0, 0])
            for i in (0, 1):
                value = values.get(3+i, 0)
                require(isinstance(value, int) and value < 2**63, "用户计数无效")
                total[i] += value
            for tag, ident in row:
                if tag == 5:
                    require(isinstance(ident, bytes) and len(ident) == 36, "活跃连接 ID 无效")
                    ident = ident.decode("ascii")
                    require(ident not in live, "活跃连接重复")
                    live[ident] = [key, 0, 0]
    require(isinstance(epoch, bytes) and len(epoch) == 16 and any(epoch) and
            isinstance(started, int) and 0 < started < 2**63, "用户计数实例无效")
    return epoch.hex(), started, totals, live


def request(api, method, message=b""):
    conn = http.client.HTTPConnection("127.0.0.1", api["listen_port"], timeout=3)
    try:
        conn.request("POST", "/daemon.StartedService/" + method,
                     b"\0" + len(message).to_bytes(4, "big") + message,
                     {"Content-Type": "application/grpc-web+proto",
                      "Authorization": "Bearer " + api["secret"]})
        response = conn.getresponse()
        require(response.status == 200, f"API HTTP {response.status}")
        return conn, response
    except Exception:
        conn.close()
        raise


def frame(response):
    header = response.read(5)
    require(len(header) == 5, "API 事件流已结束")
    length = int.from_bytes(header[1:], "big")
    require(length <= 32 * 1024 * 1024, "API 帧过大")
    data = response.read(length)
    require(len(data) == length and header[0] in (0, 128), "无效的 API 帧")
    if header[0]:
        require(b"grpc-status: 0" in data.lower().splitlines(), "API 调用失败")
        return None
    return data


def disconnect(api, ident):
    data = ident.encode("ascii")
    require(len(data) == 36, "连接 ID 无效")
    conn, response = request(api, "CloseConnection", b"\x0a\x24" + data)
    try:
        require(frame(response) == b"" and frame(response) is None, "断流响应异常")
    finally:
        response.close()
        conn.close()


def subscribe(api, fast):
    """主线程持有套接字。仅在收到快照后启动阻塞读，退出时主动唤醒读线程。"""
    messages = queue.Queue(64)
    conn, response = request(api, "SubscribeConnections", (FAST_INTERVAL if fast else b"") + USER_TOTALS)

    def receive():
        try:
            while True:
                data = frame(response)
                require(data is not None, "API 事件流已关闭")
                messages.put(data, timeout=5)
        except (OSError, ValueError, http.client.HTTPException, queue.Full) as error:
            if not messages.full():
                messages.put_nowait(error)

    reader = threading.Thread(target=receive, daemon=True)
    try:
        first = frame(response)
        require(first is not None and conn.sock is not None, "缺少初始连接快照")
        yield first
        conn.sock.settimeout(None)
        reader.start()
        tick = time.monotonic() + 0.5
        while True:
            if time.monotonic() >= tick:
                tick = time.monotonic() + 0.5
                yield None
            try:
                data = messages.get(timeout=max(0, tick - time.monotonic()))
            except queue.Empty:
                require(reader.is_alive(), "API 读取已停止")
                continue
            if isinstance(data, Exception):
                raise data
            yield data
    finally:
        if conn.sock is not None:
            try:
                conn.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        # HTTPConnection.close 也会关闭响应流，必须等阻塞读完全退出。
        if reader.is_alive():
            reader.join()
        conn.close()


class Meter:
    def __init__(self, directory):
        self.directory = directory
        self.path = directory / "ledger.json"
        self.state = read(self.path)
        # 旧监控不理解累计游标，拒绝让它把核心的关闭历史再计一次。
        validate_ledger(self.state)
        self.legacy_saved = self.path.stat().st_mtime_ns // 1_000_000
        self.totals = self.state["totals"]
        self.live = self.state["live"]
        self.closed = OrderedDict.fromkeys(self.state.pop("closed"))
        self.dirty = False
        self.denied = {}
        self.fast_until = 0
        self.last_save = time.monotonic()
        self.group = None

    def configure(self, reg):
        self.group = group = reg["sharing"]
        self.users = group["users"]
        self.tz = zone(group["zone"])
        nodes = managed_nodes(reg)
        self.names = {(nodes[node]["inbound_tag"].encode(), (node if key == OWNER else key).encode()): key
                      for key, user in self.users.items() for node in user["nodes"]}
        for key in list(self.totals):
            if key not in self.users:
                self.totals.pop(key)
                self.state["reset"].pop(key, None)
                self.dirty = True
        self.rollover()
        # 调低限额时，已有长连接也应立即切换采样间隔。
        for key in {key for key, _, _ in self.live.values()} & self.users.keys():
            self.check_quota(key)

    def check_quota(self, key):
        user = self.users[key]
        if not user["enabled"] or not user["limit"]:
            return False
        left = user["limit"] - sum(self.totals[key])
        if 0 < left <= FAST_MARGIN:
            # 流量暂停几秒再降频，避免间歇传输反复重建全量快照。
            self.fast_until = time.monotonic() + 3
        return left <= 0

    def fast(self):
        return time.monotonic() < self.fast_until

    def rollover(self, now=None, *, connected=False):
        schedule = [self.group["day"], self.group["zone"]]
        start = period(schedule[0], self.tz, now)
        cycle = start.year * 12 + start.month
        self.start_ms = int(start.timestamp()) * 1000
        changed = schedule != self.state.get("schedule")
        due = not changed and cycle > self.state["cycle"]
        # 在线跨期沿用上一采样游标。核心空闲时不发帧，之后的本期重连仍须补差。
        if due and not connected and "counters" in self.state:
            self.state["counters"]["gap"] = True
        if changed or due:
            self.state.update(schedule=schedule, cycle=cycle)
            self.dirty = True
        for key, user in self.users.items():
            if due or self.state["reset"].get(key) != user["reset"]:
                self.state["reset"][key] = user["reset"]
                self.totals[key] = [0, 0]
                self.dirty = True

    def cumulative(self, first, epoch, started, readings, live):
        """用户累计快照是独立计费来源，绝不再叠加逐连接的增量或回放。"""
        cursor = self.state.get("counters", {})
        same = cursor.get("epoch") == epoch
        require(first or same, "计数实例中途发生变化")
        previous = cursor["values"] if same else {}
        for key, old in previous.items():
            if key in self.users:
                require(key in readings and len(old) == 2 and all(a >= b for a, b in zip(readings[key], old)),
                        "同一核心用户累计值回退")
        # 同一核心在监控停机期间跨月时，只有累计量，无法还原月初的分界值。
        # 以第一份可用读数为新起点，避免把旧账期流量扣到本期。
        uncertain = first and started < self.start_ms and (not same or cursor.get("gap"))
        # 旧监控若已在本实例记过逐连接流量，无法从新累计量中分离已收部分。
        # 历史被清理后，旧监控的空快照也会清掉 live。已记用量或手动重置仍是计费证据。
        legacy = not cursor and started <= self.legacy_saved and (
            self.closed or self.live or any(map(any, self.totals.values())) or any(self.state["reset"].values()))
        if uncertain or legacy:
            print("跨账期或切换计费来源，无法拆分的累计值已作为新基线。", file=sys.stderr)
        opened = {entry[0] for ident, entry in live.items() if ident not in self.live}
        urgent = False
        for key, pair in readings.items():
            old = previous.get(key, [0, 0])
            changed = pair != old
            if changed and not (uncertain or legacy):
                self.totals[key][0] += pair[0] - old[0]
                self.totals[key][1] += pair[1] - old[1]
            if changed or key in opened:
                urgent |= self.check_quota(key) or (self.denied.get(key, False) and key in opened)
        if not same or previous != readings or cursor.get("gap"):
            self.state["counters"] = {"epoch": epoch, "values": readings}
            self.dirty = True
        self.state["version"] = 2
        self.state["live"] = self.live = live
        self.closed.clear()
        if urgent and not first:
            self.enforce()

    def receive(self, data, first):
        if first or "counters" in self.state:
            snapshot = user_snapshot(data, first, self.names)
            if snapshot is not None:
                self.cumulative(first, *snapshot)
                return
            require(first, "用户累计快照缺失")
        self.events(data, first)
        if first:
            self.legacy_saved = time.time_ns() // 1_000_000

    def events(self, data, first):
        # 完整校验旧接口首帧后再切换，坏帧不能破坏累计游标。
        events = decode_events(data, first)
        if "counters" in self.state:
            require(first, "用户累计快照缺失")
            del self.state["counters"]
            self.state["version"] = 1
            self.live.clear()
            self.dirty = True
        # 首帧含活跃连接和最多 1000 条最近关闭的连接。重连时按 UUID 去重，
        # 关流按最终绝对值补差，跨账期仅清用量，保留在途连接的计数起点。
        seen = set()
        urgent = False
        for ident, name, up, down, closed in events:
            if ident in self.closed:
                if first:
                    self.closed.move_to_end(ident)
                continue
            current = self.live.get(ident)
            new = current is None
            if new:
                key = self.names.get(name)
                if key is None:
                    continue
                current = [key, 0, 0]
                self.live[ident] = current
                self.dirty = True
            key, old_up, old_down = current
            if name is None:
                up, down = old_up + up, old_down + down
            changed = up > old_up or down > old_down
            # 断线跨过账期后，首帧可能回放上月已结束且此前未见的短连接。
            if key in self.totals and (not closed or closed >= self.start_ms):
                total = self.totals[key]
                total[0] += max(0, up - old_up)
                total[1] += max(0, down - old_down)
                if self.denied.get(key):
                    # 规则热更新完成前仍可能有新连接进入。
                    urgent |= new and closed is None
                elif new or changed:
                    urgent |= self.check_quota(key)
            if closed is not None:
                del self.live[ident]
                self.closed[ident] = None
                self.dirty = True
            else:
                if changed:
                    self.dirty = True
                current[1:] = max(up, old_up), max(down, old_down)
                if first:
                    seen.add(ident)
        # 快照顺序不代表关闭先后。下一次快照前，保留上帧和随后最多一窗增量；
        # 收到一整窗新关闭事件后，上帧才确定全部过期。首帧整批去重后再收缩。
        capacity = CLOSED_WINDOW if first else 2 * CLOSED_WINDOW - 1
        while len(self.closed) > capacity:
            self.closed.popitem(last=False)
        if first:
            for ident in self.live.keys() - seen:
                del self.live[ident]
                self.dirty = True
        elif urgent:
            # 一帧内可能有多个节点同时到量，合并处理，不等下一次维护。
            self.enforce()

    def save(self):
        if self.dirty:
            try:
                # 累计模式只持久化每个用户的读数，活跃 ID 仅用于本次订阅的断流。
                write(self.path, dict(self.state, live={} if "counters" in self.state else self.live,
                                      closed=list(self.closed)))
            except OSError as error:
                # 存储异常不应让已超额的用户继续转发。保留内存游标，下轮重试。
                print(f"流量保存失败，将重试。{error}", file=sys.stderr)
                self.last_save = float("-inf")
                return False
            self.last_save = time.monotonic()
            self.dirty = False
        return True

    def enforce(self, force=False, connected=True):
        denied = {k: blocked(u, self.totals[k]) for k, u in self.users.items()}
        for key in self.denied.keys() - denied.keys():
            del self.denied[key]
        ok = True
        if force or denied != self.denied or time.monotonic() - self.last_save >= 5:
            ok = self.save()
        for key, deny in denied.items():
            if self.denied.get(key) != deny:
                try:
                    gate(self.directory, key, deny)
                except OSError as error:
                    print(f"用户规则更新失败，将重试。{error}", file=sys.stderr)
                    ok = False
                    continue
                self.denied[key] = deny
        if connected and any(denied.values()):
            for ident, (key, _, _) in self.live.items():
                if denied.get(key):
                    try:
                        disconnect(self.group["api"], ident)
                    except (ValueError, OSError, http.client.HTTPException) as error:
                        print(f"断流失败，将重试。{error}", file=sys.stderr)
                        ok = False
        return ok


def monitor(root):
    directory = root / "state/users"
    reg = root / "state/registry.json"
    pending = root / "work/active/journal.json"
    sync = root / "run/users.sync"
    online = root / "run/users.online"
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    # 启动检查可能正短暂持有共享锁，给它让出时间，持续占用才判为重复实例。
    deadline = time.monotonic() + 1
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                sys.exit("已有监控进程持有账本锁")
            time.sleep(0.02)
    meter = Meter(directory)
    stamp = None
    # 保存和计数更新必须完成整帧，避免收到终止信号后落盘半份累计差额。
    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    online.unlink(missing_ok=True)
    try:
        while not stopping:
            # 先看同步请求，再读对应的登记，避免用上次配置确认一次新调额。
            requested = sync.exists()
            modified = reg.stat().st_mtime_ns
            if (requested or modified != stamp) and not pending.exists():
                registry = read(reg)
                if not pending.exists():
                    if registry.get("sharing"):
                        meter.configure(registry)
                    else:
                        meter.group = None
                    stamp = modified
            if not meter.group:
                time.sleep(0.5)
                continue
            meter.rollover()
            meter.enforce(force=True, connected=False)
            try:
                fast = meter.fast()
                with closing(subscribe(meter.group["api"], fast)) as frames:
                    meter.receive(next(frames), True)
                    applied = meter.enforce(force=True)
                    if fast != meter.fast():
                        continue
                    online.touch()
                    if requested and applied:
                        sync.unlink(missing_ok=True)
                    for data in frames:
                        if stopping:
                            return
                        if data is not None:
                            meter.receive(data, False)
                        else:
                            meter.rollover(connected=True)
                            meter.enforce()
                            if sync.exists() or (not pending.exists() and reg.stat().st_mtime_ns != stamp):
                                break
                        if fast != meter.fast():
                            break
            except (OSError, ValueError, http.client.HTTPException) as error:
                if online.exists() or not isinstance(error, ConnectionRefusedError):
                    print(f"重新连接统计 API。{error}", file=sys.stderr)
                online.unlink(missing_ok=True)
                meter.save()
                time.sleep(1)
            finally:
                online.unlink(missing_ok=True)
    finally:
        online.unlink(missing_ok=True)
        meter.save()
        os.close(fd)


if __name__ == "__main__":
    os.umask(0o077)
    monitor(Path(sys.argv[1]))
