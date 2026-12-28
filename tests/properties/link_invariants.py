#!/usr/bin/env python3
"""分享链接的属性测试：拒绝静默丢字段，且合法输入不因随机组合而漂移。"""

import base64
import json
import random
import string
import sys
from pathlib import Path
from urllib.parse import quote


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "support"))
import outbound_link as links  # noqa: E402


UUID = "11111111-1111-1111-1111-111111111111"
TLS_CASES = (
    ("sni", "sni.example"),
    ("peer", "peer.example"),
    ("servername", "servername.example"),
    ("fp", "chrome"),
    ("alpn", "h2,http/1.1"),
    ("insecure", "1"),
    ("allowinsecure", "1"),
)
VMESS_LEGACY_TLS_CASES = tuple(
    item for item in TLS_CASES if item[0] not in ("peer", "servername")
)
SS_METHODS = (
    "none",
    "aes-128-gcm",
    "aes-192-gcm",
    "aes-256-gcm",
    "chacha20-ietf-poly1305",
    "xchacha20-ietf-poly1305",
)


def must_parse(text, label):
    try:
        return links.parse(text)
    except Exception as error:
        raise AssertionError("%s: 合法链接解析失败: %s" % (label, error)) from error


def must_reject(text, label):
    try:
        links.parse(text)
    except links.LinkError:
        return
    except Exception as error:
        raise AssertionError(
            "%s: 拒绝时泄漏了非 LinkError 异常 %s" % (label, type(error).__name__)
        ) from error
    raise AssertionError("%s: 应拒绝却被接受" % label)


def legacy_link(payload):
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode()
    return "vmess://" + base64.b64encode(raw).decode()


def vmess_payload():
    return {
        "v": "2",
        "ps": "legacy",
        "add": "example.com",
        "port": "443",
        "id": UUID,
        "aid": "0",
        "scy": "auto",
        "net": "tcp",
        "type": "none",
        "host": "",
        "path": "",
        "tls": "",
    }


def vmess_url(extra="", security="none"):
    query = "type=tcp&security=" + security
    if extra:
        query += "&" + extra
    return "vmess://%s@example.com:443?%s#vmess" % (UUID, query)


def test_alter_id():
    for aid in (1, 2, 17, 999999, "01"):
        payload = vmess_payload()
        payload["aid"] = aid
        must_reject(legacy_link(payload), "VMess alterId=%r" % (aid,))
    payload = vmess_payload()
    payload["aid"] = "0"
    must_parse(legacy_link(payload), "VMess alterId=0")


def test_tls_fields_are_not_silently_dropped():
    must_parse(vmess_url("insecure=0&alpn=&sni="), "VMess 明文 + 空/假 TLS 参数")
    for name, value in TLS_CASES:
        must_reject(
            vmess_url("%s=%s" % (name, quote(value, safe=""))),
            "VMess 明文 + %s" % name,
        )
        payload = vmess_payload()
        payload[name] = value
        must_reject(legacy_link(payload), "VMess JSON 明文 + %s" % name)
        must_parse(
            vmess_url("%s=%s" % (name, quote(value, safe="")), security="tls"),
            "VMess TLS + %s" % name,
        )
        payload = vmess_payload()
        payload["tls"] = "tls"
        payload[name] = value
        if (name, value) in VMESS_LEGACY_TLS_CASES:
            must_parse(legacy_link(payload), "VMess JSON TLS + %s" % name)

    must_reject(
        "vless://%s@example.com:443?security=none&type=tcp&sni=evil.example#vless"
        % UUID,
        "VLESS 明文 + sni",
    )


def test_vmess_legacy_alias_consistency():
    payload = vmess_payload()
    payload.update({"insecure": False, "allowinsecure": True})
    must_reject(legacy_link(payload), "VMess JSON insecure=false 与 allowinsecure=true")

    payload = vmess_payload()
    payload.update(
        {"insecure": False, "allowinsecure": False, "skip-cert-verify": True}
    )
    must_reject(legacy_link(payload), "VMess JSON false/true 别名冲突")

    payload = vmess_payload()
    payload.update(
        {"insecure": False, "allowinsecure": False, "skip-cert-verify": False}
    )
    result = must_parse(legacy_link(payload), "VMess JSON 全 false 别名")
    assert "tls" not in result[1]

    payload = vmess_payload()
    payload.update(
        {
            "tls": "tls",
            "insecure": True,
            "allowinsecure": True,
            "skip-cert-verify": True,
        }
    )
    result = must_parse(legacy_link(payload), "VMess JSON 全 true 别名")
    assert result[1]["tls"]["insecure"] is True

    for invalid in (2, "maybe", [], {}):
        payload = vmess_payload()
        payload["insecure"] = invalid
        must_reject(legacy_link(payload), "VMess JSON 非法 insecure=%r" % (invalid,))


def test_ss_password_roundtrip():
    rng = random.Random(20261204)
    alphabet = string.ascii_letters + string.digits + ":/@+ =%?&_-.~"
    for index in range(300):
        password = "".join(rng.choice(alphabet) for _ in range(rng.randint(1, 48)))
        method = rng.choice(SS_METHODS)
        tag = "节点-%d" % index
        text = "ss://%s:%s@example.com:%d#%s" % (
            method,
            quote(password, safe=""),
            rng.randint(1, 65535),
            quote(tag, safe=""),
        )
        result = must_parse(text, "Shadowsocks 随机密码")
        assert result[1]["password"] == password, (index, password, result)
        assert result[0] == tag, (index, tag, result[0])


def test_socks_delimiter():
    rng = random.Random(6380363)
    for _ in range(256):
        suffix = "".join(rng.choices("ab09:/@+%?#中文", k=rng.randint(1, 32)))
        user, password = "u:" + suffix, "p:" + suffix
        for auth, expected in ((quote(user, safe=""), None),
                               (quote(user, safe="") + ":" + quote(password, safe=""), password)):
            _, outbound, _ = must_parse(f"socks5://{auth}@example.org:1080", "SOCKS 字段分隔")
            assert outbound["username"] == user and outbound.get("password") == expected


def test_hysteria2_port_ranges():
    rng = random.Random(20261205)
    for _ in range(120):
        first = rng.randint(1, 65535)
        second = rng.randint(1, 65535)
        low, high = sorted((first, second))
        result = must_parse(
            "hysteria2://secret@example.com:443?mport=%d-%d#hy2" % (low, high),
            "Hysteria2 mport",
        )
        assert result[1]["server_ports"] == ["%d:%d" % (low, high)], result
    for invalid in ("0-1", "65536-65537", "1000-", "2000-1000-3000"):
        must_reject(
            "hysteria2://secret@example.com:443?mport=%s#hy2" % invalid,
            "Hysteria2 非法 mport %s" % invalid,
        )


def test_query_order_is_stable():
    rng = random.Random(20261206)
    pairs = [
        ("security", "tls"),
        ("type", "ws"),
        ("host", "cdn.example.com"),
        ("path", "/socket"),
        ("sni", "tls.example.com"),
        ("alpn", "h2,http/1.1"),
        ("fp", "chrome"),
    ]
    canonical = "vless://%s@example.com:443?%s#ordered" % (
        UUID,
        "&".join("%s=%s" % (key, quote(value, safe="")) for key, value in pairs),
    )
    expected = must_parse(canonical, "VLESS canonical")
    for _ in range(150):
        shuffled = pairs[:]
        rng.shuffle(shuffled)
        text = "vless://%s@example.com:443?%s#ordered" % (
            UUID,
            "&".join("%s=%s" % (key, quote(value, safe="")) for key, value in shuffled),
        )
        assert must_parse(text, "VLESS shuffled") == expected


def test_mutations_only_fail_as_link_errors():
    rng = random.Random(20261207)
    bases = [
        vmess_url(),
        legacy_link(vmess_payload()),
        "vless://%s@example.com:443?security=tls&type=ws&path=%%2F&host=a.example#v"
        % UUID,
        "hysteria2://secret@example.com:443?sni=a.example&mport=1000-2000#h",
        "anytls://secret@example.com:443?sni=a.example#a",
        "ss://aes-128-gcm:secret@example.com:8388#s",
        "socks://user:secret@example.com:1080#s",
    ]
    alphabet = string.ascii_letters + string.digits + "%:@/?#&=+._-[]~!$" + "中文"
    for _ in range(3000):
        text = rng.choice(bases)
        for _ in range(rng.randint(1, 4)):
            position = rng.randrange(len(text) + 1)
            text = text[:position] + rng.choice(alphabet) + text[position:]
        try:
            links.parse(text)
        except links.LinkError:
            pass
        except Exception as error:
            raise AssertionError(
                "随机变异触发内部异常: %s: %r" % (type(error).__name__, text)
            ) from error


def main():
    test_alter_id()
    test_tls_fields_are_not_silently_dropped()
    test_vmess_legacy_alias_consistency()
    test_ss_password_roundtrip()
    test_socks_delimiter()
    test_hysteria2_port_ranges()
    test_query_order_is_stable()
    test_mutations_only_fail_as_link_errors()
    print(
        "link-properties ok: alterId, TLS 无损, 旧版别名, SS 密码, SOCKS 分隔, Hy2 端口, 查询顺序, 变异"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
