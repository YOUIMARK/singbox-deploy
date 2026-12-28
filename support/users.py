#!/usr/bin/env python3
"""共享用户登记与 sing-box 原生配置之间的转换。授权走配置事务，账本独立保存。"""
import json
import os
import re
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

API_TAG = "sbd-users"
PREFIX = "sbd-quota-"
OWNER = "owner"
PROFILES = {"vless_reality", "vless_ws", "vmess_ws", "anytls", "anyreality", "hysteria2"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def write(path, data):
    tmp = path.with_name("." + path.name + "." + os.urandom(8).hex())
    try:
        with os.fdopen(os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w", encoding="utf-8") as f:
            json.dump(data, f, separators=(",", ":"))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def zone(name):
    try:
        return ZoneInfo(name)
    except ZoneInfoNotFoundError:
        if name == "Asia/Shanghai":
            return timezone(timedelta(hours=8))
        if name == "UTC":
            return timezone.utc
        raise ValueError("时区不可用，请检查系统 tzdata") from None


def period(day, tz, now=None):
    """账期起点为本月或上月的指定日期，短月取最后一天。"""
    now = now or datetime.now(tz)
    if now.day < day and (now + timedelta(days=1)).month == now.month:
        now = now.replace(day=1) - timedelta(days=1)
    return datetime(now.year, now.month, min(day, now.day), tzinfo=tz)


def quota(value):
    require(re.fullmatch(r"[0-9]{1,6}(?:\.[0-9]{1,9})?", value), "限额请输入 0–999999 GB，最多 9 位小数")
    whole, _, fraction = value.partition(".")
    return int(whole) * 10**9 + int(fraction.ljust(9, "0"))


def blocked(user, total):
    return not user["enabled"] or (user["limit"] > 0 and sum(total) >= user["limit"])


def managed_nodes(reg):
    """只解析托管节点，无关登记缺字段不应打断其他用户的计费。"""
    managed = reg["sharing"]["users"][OWNER]["nodes"]
    nodes = {}
    for node in reg["nodes"]:
        ident = node.get("id") if isinstance(node, dict) else None
        if isinstance(ident, str) and ident in managed:
            require(ident not in nodes and node.get("inbound_tag") and node.get("profile") in PROFILES,
                    "托管节点登记重复、缺少入站标识或协议不支持")
            nodes[ident] = node
    require(nodes.keys() == managed.keys(), "托管节点登记缺失，删除节点前请先解除托管")
    return nodes


def usage(size):
    for scale, unit in ((10**12, "TB"), (10**9, "GB"), (10**6, "MB"), (1000, "KB")):
        if size >= scale:
            return f"{size / scale:.2f} {unit}"
    return f"{size} B"


def gate(directory, key, deny):
    require(re.fullmatch(r"owner|guest-[0-9a-f]{16}", key), "用户 ID 无效")
    rules = [{"network": ["tcp", "udp", "icmp"]}] if deny else []
    write(directory / (key + ".json"), {"version": 3, "rules": rules})


def account(name, limit):
    return {"name": name, "limit": limit, "enabled": True, "nodes": {}, "reset": ""}


def new_group():
    import socket

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    return {"day": 1, "zone": "Asia/Shanghai", "users": {OWNER: account("本人", 0)},
            "api": {"type": "api", "tag": API_TAG, "listen": "127.0.0.1",
                    "listen_port": port, "secret": os.urandom(32).hex()}}


def change(reg, action, *args):
    import secrets
    import uuid

    if action == "manage" and "sharing" not in reg:
        reg["sharing"] = new_group()
    group = reg["sharing"]
    users = group["users"]
    managed = users[OWNER]["nodes"]
    if action == "off":
        del reg["sharing"]
    elif action == "manage":
        node, = args
        require(node not in managed, "节点已托管")
        managed[node] = True
    elif action == "release":
        node, = args
        require(node in managed and len(managed) > 1, "最后一个节点请通过关闭用户管理解除托管")
        for user in users.values():
            user["nodes"].pop(node, None)
    elif action == "cycle":
        day, name = args
        zone(name)
        require(day.isascii() and day.isdecimal() and 1 <= int(day) <= 31, "重置日须为 1–31")
        group.update(day=int(day), zone=name)
    elif action in ("add", "grant"):
        key, node, *limit = args
        require(node in managed, "节点未托管")
        if action == "add":
            name = key.strip()
            require(name.isprintable() and 0 < len(name) <= 32 and
                    not any(u["name"] == name for u in users.values()), "名称无效或重复（1–32 个可打印字符）")
            key = "guest-" + secrets.token_hex(8)
            users[key] = account(name, quota(*limit))
        require(node not in users[key]["nodes"], "已经授权该节点")
        client = managed_nodes(reg)[node]["client"]
        users[key]["nodes"][node] = str(uuid.uuid4()) if "uuid" in client else secrets.token_urlsafe(24)
    else:
        key, *values = args
        user = users[key]
        if action == "limit":
            user["limit"] = quota(*values)
        elif action == "toggle":
            user["enabled"] = not user["enabled"]
        elif action == "reset":
            user["reset"] = secrets.token_hex(8)
        elif action == "delete" and key != OWNER:
            del users[key]
        elif action == "revoke" and key != OWNER:
            del user["nodes"][values[0]]
        else:
            raise ValueError("无效操作或不能移除本人")


def listing(value):
    return value if isinstance(value, list) else [value]


def project(config, reg, directory, remove):
    """普通节点/策略编辑只看原有单用户配置。校验完整托管部分后才允许剥离。"""
    group = reg.get("sharing")
    services = config.get("services", [])
    if not group:
        require(not any(s.get("tag") == API_TAG for s in services), "共享 API 缺少登记")
        return
    users = group["users"]
    nodes = managed_nodes(reg)
    managed = users[OWNER]["nodes"]
    api = group["api"]
    require(api == {"type": "api", "tag": API_TAG, "listen": "127.0.0.1",
                    "listen_port": api["listen_port"], "secret": api["secret"]} and
            re.fullmatch("[a-f0-9]{64}", api["secret"]), "共享 API 登记异常")
    if remove:
        require(services.count(api) == 1, "共享 API 已变更")
        services.remove(api)
    else:
        require(not any(s["type"] == "api" or s.get("tag") == API_TAG for s in services),
                "已有 API 服务，拒绝覆盖")
        config.setdefault("services", []).append(api)

    for ident in managed:
        node = nodes[ident]
        matches = [i for i in config["inbounds"] if i.get("tag") == node["inbound_tag"]]
        require(len(matches) == 1, "找不到唯一的托管入站")
        inbound, = matches
        original = inbound["users"][0]
        field = "uuid" if inbound["type"] in ("vless", "vmess") else "password"
        require(original["name"] == ident and original[field] == node["client"][field]
                and inbound["type"] == node["client"]["type"], "本人凭据与节点登记不符")
        expected = [original] + [dict(original, name=k, **{field: u["nodes"][ident]})
                                 for k, u in users.items() if k != OWNER and ident in u["nodes"]]
        require(len({u[field] for u in expected}) == len(expected), "同一入站的用户凭据不能重复")
        require(inbound["users"] == (expected if remove else [original]), "入站含未登记用户或凭据已变化，取消变更")
        inbound["users"] = [original] if remove else expected

    route = config.setdefault("route", {})
    rules, sets = route.setdefault("rules", []), route.setdefault("rule_set", [])
    guards, sources = [], []
    for key, user in users.items():
        require(re.fullmatch(r"owner|guest-[0-9a-f]{16}", key) and user["nodes"].keys() <= managed.keys(),
                "用户授权记录无效")
        if not user["nodes"]:
            continue
        tag = PREFIX + key
        path = directory / (key + ".json")
        if not remove and not path.exists():
            # 已有开关由监控独占。缺失时按账本恢复，不能放行已经超额的用户。
            totals = read(directory / "ledger.json")["totals"]
            gate(directory, key, blocked(user, totals.get(key, ())))
        guards.append({"auth_user": list(managed) if key == OWNER else [key],
                       "inbound": [nodes[n]["inbound_tag"] for n in user["nodes"]],
                       "rule_set": [tag], "action": "reject"})
        sources.append({"tag": tag, "type": "local", "path": str(path)})
    if remove:
        # 1.14 format 会把单元素数组折成标量。
        actual = [{k: listing(v) if k in ("auth_user", "rule_set", "inbound") else v
                   for k, v in rule.items()} for rule in rules[:len(guards)]]
        require(actual == guards and sets[:len(sources)] == sources, "限额规则已变化，拒绝覆盖")
        del rules[:len(guards)], sets[:len(sources)]
    else:
        require(not any(s["tag"].startswith(PREFIX) for s in sets), "规则集名称与限额规则冲突")
        rules[:0], sets[:0] = guards, sources


def main(root, command, *args):
    directory = root / "state/users"
    if command == "tune":
        # 不改变核心配置的操作只更新一份登记，仍在部署写锁内原子提交。
        require(args[0] in ("limit", "toggle", "reset", "cycle"), "该操作需要配置事务")
        path = root / "state/registry.json"
        reg = read(path)
        change(reg, *args)
        write(path, reg)
        return
    if command in ("strip", "attach", "edit"):
        stage, *args = args
        stage = Path(stage)
        reg = read(stage / "registry.json")
        if command == "edit":
            change(reg, *args)
            write(stage / "registry.json", reg)
        else:
            config = read(stage / "config.json")
            project(config, reg, directory, command == "strip")
            write(stage / "config.json", config)
        return
    reg = read(root / "state/registry.json")
    group = reg.get("sharing")
    if command == "prune":
        keep = set(group["users"]) if group else set()
        for path in directory.glob("*.json"):
            if path.stem not in keep and re.fullmatch("owner|guest-[a-f0-9]{16}", path.stem):
                path.unlink()
        if not group:
            (directory / "ledger.json").unlink(missing_ok=True)
            directory.rmdir()
        return
    users = group["users"]
    if command == "link":
        key, ident = args
        credential = users[key]["nodes"][ident]
        node = managed_nodes(reg)[ident]
        if key != OWNER:
            node["client"]["uuid" if "uuid" in node["client"] else "password"] = credential
            node["name"] += " · " + users[key]["name"]
        print(json.dumps(node))
    elif command == "list":
        ledger = read(directory / "ledger.json")
        print(f'  每月 {group["day"]} 日 00:00 重置 · {group["zone"]} · 短月取月末')
        if "counters" in ledger:
            print("  计费来源 · 核心按用户累计，监控重连可补记同一核心本账期的流量")
        else:
            print("  计费来源 · 连接事件，监控离线时已关闭的连接可能漏记")
        for index, (key, user) in enumerate(users.items(), 1):
            up, down = ledger["totals"].get(key, [0, 0])
            status = "停用" if not user["enabled"] else "已用尽" if blocked(user, [up, down]) else "正常"
            limit = user["limit"]
            balance = f"上限 {limit / 1e9:.15g} GB，剩余 {usage(max(0, limit-up-down))}" if limit else "不限额"
            print(f'  [{index}] {user["name"]} · {status} · {len(user["nodes"])} 个节点 · {balance}')
            print(f'      上传 {usage(up)}  下载 {usage(down)}  已用 {usage(up + down)}')


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]), *sys.argv[2:])
    except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
        sys.exit(f"[错误] 共享用户操作失败，检查节点登记与账本。{error}")
