#!/usr/bin/env python3
"""订阅 sing-box 连接事件。仅监控进程写账本，流量和去重游标一起提交。"""
import fcntl
import http.client
import os
import queue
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
    conn, response = request(api, "SubscribeConnections", FAST_INTERVAL if fast else b"")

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
        require(self.state["version"] == 1, "未知账本版本")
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

    def rollover(self, now=None):
        schedule = [self.group["day"], self.group["zone"]]
        start = period(schedule[0], self.tz, now)
        cycle = start.year * 12 + start.month
        self.start_ms = int(start.timestamp()) * 1000
        changed = schedule != self.state.get("schedule")
        due = not changed and cycle > self.state["cycle"]
        if changed or due:
            self.state.update(schedule=schedule, cycle=cycle)
            self.dirty = True
        for key, user in self.users.items():
            if due or self.state["reset"].get(key) != user["reset"]:
                self.state["reset"][key] = user["reset"]
                self.totals[key] = [0, 0]
                self.dirty = True

    def events(self, data, first):
        # 首帧含活跃连接和最多 1000 条最近关闭的连接。重连时按 UUID 去重，
        # 关流按最终绝对值补差，跨账期仅清用量，保留在途连接的计数起点。
        seen = set()
        urgent = False
        for ident, name, up, down, closed in decode_events(data, first):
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
                write(self.path, dict(self.state, closed=list(self.closed)))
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
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    online.unlink(missing_ok=True)
    try:
        while True:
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
                    meter.events(next(frames), True)
                    applied = meter.enforce(force=True)
                    if fast != meter.fast():
                        continue
                    online.touch()
                    if requested and applied:
                        sync.unlink(missing_ok=True)
                    for data in frames:
                        if data is not None:
                            meter.events(data, False)
                        else:
                            meter.rollover()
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
