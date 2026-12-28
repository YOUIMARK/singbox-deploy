#!/usr/bin/env python3
"""监控进程入口。将协议解析和计费放在导入模块中，减少主脚本长驻的编译内存。"""
import fcntl
import http.client
import os
import signal
import sys
import time
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from traffic_meter import Meter, subscribe
from users import read

# 保留独立诊断脚本读取原生连接事件所用的接口。
from traffic_meter import decode_events, frame, request


def sync_stamp(path):
    # 断流或连接 API 超时期间，上一轮请求可能已被管理器撤销并替换。
    try:
        stat = path.stat()
    except FileNotFoundError:
        return None
    return stat.st_ino, stat.st_ctime_ns


def acknowledge(sync, requested):
    # 与管理器创建下一次请求互斥，防止核对后、删除前路径被复用。
    fd = os.open(sync.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        if sync_stamp(sync) != requested:
            return False
        sync.unlink(missing_ok=True)
        return True
    finally:
        os.close(fd)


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
            requested = sync_stamp(sync)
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
                with closing(subscribe(meter.group["api"], fast, meter.omit_active)) as frames:
                    meter.receive(next(frames), True)
                    applied = meter.enforce(force=True)
                    if fast != meter.fast():
                        continue
                    online.touch()
                    # 旧精简首帧不能替后来停用或调额的请求确认断流。
                    if requested and applied and not acknowledge(sync, requested):
                        continue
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
