"""使用两个真核心和回环 TCP，验证授权、关闭事件、重连去重和精确断流。"""
import errno
import fcntl
import os
import socket
import subprocess
import sys
import time
from contextlib import ExitStack, closing
from pathlib import Path

root = Path(sys.argv[1])
binary = os.environ["SBD_TEST_BIN"]
sys.path.insert(0, str(root / "app/support"))
from users import read, write

registry = root / "state/registry.json"
reg = read(registry)
group = reg["sharing"]
guest, = set(group["users"]) - {"owner"}
directory = root / "state/users"
online = root / "run/users.online"


def wait_for(condition, timeout=8):
    deadline = time.monotonic() + timeout
    while not (result := condition()):
        if time.monotonic() >= deadline:
            raise AssertionError(f"等待超时，账本 {read(directory / 'ledger.json')}")
        time.sleep(0.05)
    return result


def update(**properties):
    group["users"][guest].update(properties)
    write(registry, reg)
    flush()


def flush():
    # 使用管理器实际的请求锁和四秒等待上限，避免测试放宽断流时序。
    subprocess.run(["bash", "-c", 'SBD_ROOT=$1; . "$SBD_ROOT/app/lib/users.sh"; sbd_users_flush',
                    "flush", root], check=True, timeout=8)


def used():
    return read(directory / "ledger.json")["totals"]


def address(port):
    return "127.0.0.1", port


def port():
    # 两个核心同时需要多个端口。先占住 TCP 和 UDP，避免内核重复分配同一端口。
    while True:
        tcp = reserved.enter_context(socket.socket())
        tcp.bind(address(0))
        udp = reserved.enter_context(socket.socket(type=socket.SOCK_DGRAM))
        try:
            udp.bind(tcp.getsockname())
            return tcp.getsockname()[1]
        except OSError as error:
            if error.errno != errno.EADDRINUSE:
                raise
            tcp.close()
            udp.close()


def stop(process):
    if process.poll() is None:
        process.terminate()
        process.wait(5)
        if process.args[0] == sys.executable:
            assert process.returncode == 0, f"监控未正常退出，状态码 {process.returncode}"


def start(*args):
    process = subprocess.Popen(args)
    stack.callback(stop, process)
    return process


def connect(index, size):
    # 服务端监控就绪时，客户端仍可能在启动。用实际业务连接验证监听状态。
    def open_front():
        assert client_process.poll() is None
        try:
            return socket.create_connection(address(ports[index]), 3)
        except ConnectionRefusedError:
            return None

    front = stack.enter_context(closing(wait_for(open_front)))
    front.sendall(b"a" * size)
    back = stack.enter_context(closing(server.accept()[0]))
    back.settimeout(3)
    with back.makefile("rb") as stream:
        assert stream.read(size) == b"a" * size
    back.sendall(b"OK")
    with front.makefile("rb") as stream:
        assert stream.read(2) == b"OK"
    return front, back


def closed(sock):
    try:
        assert sock.recv(1) == b""
    except ConnectionResetError:
        pass


with ExitStack() as stack:
    reserved = stack.enter_context(ExitStack())
    server = stack.enter_context(socket.socket())
    server.settimeout(3)
    server.bind(address(0))
    server.listen()
    config = read(root / "confs/config.json")
    assert len(config["inbounds"]) == 6
    # REALITY 握手只访问本机 TLS 服务，WS 直接走源站，不访问 CDN。
    cert = next(i["tls"] for i in config["inbounds"] if i["type"] == "anytls" and "reality" not in i["tls"])
    group["api"]["listen_port"] = config["services"][0]["listen_port"] = port()
    write(registry, reg)
    local = port()
    for inbound in config["inbounds"]:
        inbound["listen_port"] = port()
        if "transport" in inbound:
            inbound["transport"]["path"] = "/test"
        if "reality" in inbound.get("tls", {}):
            inbound["tls"]["reality"]["handshake"] = {"server": "127.0.0.1", "server_port": local}
    write(root / "server.json", config)
    client = {"log": {"level": "error"}, "inbounds": [], "outbounds": [], "route": {"rules": []}}
    ports = []
    for index, node in enumerate(reg["nodes"] + reg["nodes"][:1]):
        inbound = next(i for i in config["inbounds"] if i["tag"] == node["inbound_tag"])
        tag = "test" + str(len(ports))
        ports.append(port())
        client["inbounds"].append({"tag": tag, "type": "direct", "listen": "127.0.0.1",
                                   "listen_port": ports[-1], "override_address": "127.0.0.1",
                                   "override_port": server.getsockname()[1]})
        target = dict(node["client"], tag=tag, server="127.0.0.1", server_port=inbound["listen_port"])
        if index < 6:
            target["uuid" if "uuid" in target else "password"] = group["users"][guest]["nodes"][node["id"]]
        if "transport" in inbound:
            target.pop("tls")
            target["transport"] = inbound["transport"]
        client["outbounds"].append(target)
        client["route"]["rules"].append({"inbound": [tag], "action": "route", "outbound": tag})
    write(root / "client.json", client)
    args = (sys.executable, "-I", "-B", root / "app/support/traffic.py", root)
    core = (binary, "run", "-c", root / "server.json")
    reserved.close()
    start("openssl", "s_server", "-accept", f"127.0.0.1:{local}", "-cert", cert["certificate_path"],
          "-key", cert["key_path"], "-quiet", "-www", "-tls1_3", "-alpn", "h2,http/1.1")
    server_process = start(*core)
    client_process = start(binary, "run", "-c", root / "client.json")
    # 复现服务管理器的状态查询恰好先于监控取得账本锁。
    probe = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(probe, fcntl.LOCK_SH)
        watcher = start(*args)
        time.sleep(0.25)
        assert watcher.poll() is None
    finally:
        os.close(probe)
    wait_for(online.exists)
    sessions = [connect(i, 10000 * (i + 1)) for i in range(6)]
    owner, peer = connect(6, 2748)
    short, short_peer = connect(0, 83)
    short.close()
    short_peer.close()
    flush()
    expected = {guest: [210083, 14], "owner": [2748, 2]}
    assert used() == expected, used()
    stop(watcher)
    watcher = start(*args)
    wait_for(online.exists)
    assert used() == expected, used()
    # 连接保持在线时在精简和完整快照间切换，原用量不变，已有连接仍要能断流。
    update(limit=0)
    assert used() == expected
    if os.environ.get("SBD_TEST_USER_TOTALS") == "1":
        from traffic_meter import subscribe, user_snapshot
        names = {(node["inbound_tag"].encode(), guest.encode()): guest for node in reg["nodes"]}
        for omit in (False, True, False):
            with closing(subscribe(group["api"], False, omit)) as frames:
                _, _, totals, live = user_snapshot(next(frames), True, names)
                assert totals[guest] == expected[guest]
                # 旧扩展忽略精简请求。指定新扩展时必须确认 ID 真的省去了。
                counts = (0,) if os.environ.get("SBD_TEST_OMIT_ACTIVE") == "1" else (0, len(sessions))
                assert len(live) in (counts if omit else (len(sessions),)), live
    update(limit=210098)
    assert used() == expected
    sessions[1][0].sendall(b"!")
    for front, _ in sessions:
        closed(front)
    assert used()[guest] == [210084, 14], used()
    owner.sendall(b"ok")
    assert peer.recv(2) == b"ok"
    # 本地规则集由文件监视器异步加载，等待其合并写事件。
    time.sleep(0.6)
    with socket.create_connection(address(ports[0]), 3) as denied:
        denied.sendall(b"blocked")
        closed(denied)
    stop(server_process)
    wait_for(lambda: not online.exists())
    server_process = start(*core)
    wait_for(online.exists)
    assert used()[guest] == [210084, 14]
    with socket.create_connection(address(ports[1]), 3) as denied:
        denied.sendall(b"blocked")
        closed(denied)
    update(reset="next")
    assert used()[guest] == [0, 0]
    time.sleep(0.4)
    restored, _ = connect(1, 16)
    update(limit=0)
    assert used()[guest] == [16, 2]
    update(enabled=False)
    closed(restored)
    assert used()[guest] == [16, 2]
    update(enabled=True)
    time.sleep(0.4)
    connect(0, 7)
    flush()
    assert used()[guest] == [23, 4], used()
    state = read(directory / "ledger.json")
    if os.environ.get("SBD_TEST_USER_TOTALS") == "1":
        assert "counters" in state, "未启用核心累计计费"
    else:
        assert state["version"] == 1 and "counters" not in state, "官方核心应继续使用逐连接账本"
    if "counters" in state:
        # 强杀监控，在同一核心内新建超过回放上限的连接。按凭据逐向对账。
        watcher.kill()
        watcher.wait(5)
        online.unlink(missing_ok=True)
        expected = state["totals"]
        for i in range(1001):
            index = 6 if i % 2 else 0
            size = 100 + i % 9
            front, back = connect(index, size)
            front.close()
            back.close()
            pair = expected["owner" if index == 6 else guest]
            pair[0] += size
            pair[1] += 2
        watcher = start(*args)
        wait_for(online.exists)
        for _ in range(2):
            assert used() == expected, used()
            flush()
        assert used() == expected, used()
        official = os.environ.get("SBD_TEST_OFFICIAL_BIN")
        if official:
            # 用同一份配置和账本真实切换 v2 → v1 → v2，再分别重启监控和重复同步。
            for executable, version in ((official, 1), (binary, 2)):
                stop(server_process)
                wait_for(lambda: not online.exists())
                if version == 2:
                    stop(watcher)
                server_process = start(executable, *core[1:])
                if version == 2:
                    # 新实例在监控之前产生的首笔流量必须补收。
                    def ready():
                        assert server_process.poll() is None
                        with socket.socket() as probe:
                            return probe.connect_ex(address(group["api"]["listen_port"])) == 0
                    wait_for(ready)
                    front, back = connect(1, 61)
                    front.close()
                    back.close()
                    expected[guest][0] += 61
                    expected[guest][1] += 2
                    watcher = start(*args)
                wait_for(online.exists)
                ledger = read(directory / "ledger.json")
                assert ledger["version"] == version and ("counters" in ledger) == (version == 2)
                assert ledger["totals"] == expected
                front, back = connect(0, 37)
                expected[guest][0] += 37
                expected[guest][1] += 2
                flush()
                stop(watcher)
                watcher = start(*args)
                wait_for(online.exists)
                assert used() == expected, used()
                front.close()
                back.close()
                flush()
                flush()
                assert used() == expected, used()
    print("跨节点计费、短连接、监控重启、强制断流、对照连接、核心重启、重置及停复用通过")
