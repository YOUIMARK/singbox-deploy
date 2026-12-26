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
sync = root / "run/users.sync"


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
    sync.touch()
    wait_for(lambda: not sync.exists())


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
    update(limit=210098)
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
    update(enabled=False)
    closed(restored)
    assert used()[guest] == [16, 2]
    update(enabled=True)
    time.sleep(0.4)
    connect(0, 7)
    flush()
    assert used()[guest] == [23, 4], used()
    print("跨节点计费、短连接、监控重启、强制断流、对照连接、核心重启、重置及停复用通过")
