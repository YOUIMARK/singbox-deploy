"""只在回环地址验证分享链接导入的整证书指纹，使用 HTTP CONNECT 观察握手结果。"""

import hashlib
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "support"))
from outbound_link import parse


def connect(port, process):
    deadline = time.monotonic() + 5
    while True:
        try:
            return socket.create_connection(("127.0.0.1", port), timeout=3)
        except ConnectionRefusedError:
            if process.poll() is not None or time.monotonic() >= deadline:
                raise
            time.sleep(0.05)


def probe(context, pin, good):
    # 使用与 Hysteria2 分享链接相同的 insecure 参数，导入后必须仍强制核验指纹。
    tls = parse(f"hy2://test@127.0.0.1:443?sni=localhost&insecure=1&pinSHA256={pin}")[1]["tls"]
    with socket.create_server(("127.0.0.1", 0)) as listener:
        port = listener.getsockname()[1]
    with socket.create_server(("127.0.0.1", 0)) as server:
        server.settimeout(5)
        config = {
            "inbounds": [{"type": "direct", "listen": "127.0.0.1", "listen_port": port,
                          "override_address": "127.0.0.1", "override_port": 80}],
            "outbounds": [{"type": "http", "version": 1, "server": "127.0.0.1",
                           "server_port": server.getsockname()[1], "tls": tls}],
        }
        Path("test.json").write_text(json.dumps(config), encoding="utf-8")
        process = subprocess.Popen([sys.argv[1], "run", "-c", "test.json"], stderr=subprocess.PIPE)
        try:
            with connect(port, process) as client:
                client.sendall(b"test")
                with server.accept()[0] as raw:
                    raw.settimeout(5)
                    try:
                        with context.wrap_socket(raw, server_side=True) as stream:
                            if not good or not stream.recv(64).startswith(b"CONNECT "):
                                raise AssertionError("证书校验结果与预期不符")
                    except ssl.SSLError as error:
                        if good or error.reason != "SSLV3_ALERT_BAD_CERTIFICATE":
                            raise
        finally:
            process.terminate()
            try:
                process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()


def main():
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-nodes", "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                    "-keyout", "key.pem", "-out", "cert.pem"], check=True, stderr=subprocess.DEVNULL)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("cert.pem", "key.pem")
    der = ssl.PEM_cert_to_DER_cert(Path("cert.pem").read_text(encoding="ascii"))
    probe(context, hashlib.sha256(der).hexdigest(), True)
    probe(context, "00" * 32, False)


if __name__ == "__main__":
    main()
