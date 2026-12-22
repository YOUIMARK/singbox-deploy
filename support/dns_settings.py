#!/usr/bin/env python3
"""DNS 简易入口：地址解析、只读摘要和按 tag 切换上游。"""

import copy
import hashlib
import ipaddress
import json
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import policy_records as policy


STRATEGIES = {
    "auto": "自动",
    "prefer_ipv4": "IPv4 优先",
    "prefer_ipv6": "IPv6 优先",
    "ipv4_only": "仅 IPv4",
    "ipv6_only": "仅 IPv6",
}
PORTS = {"udp": 53, "tcp": 53, "tls": 853, "https": 443, "quic": 853}
IP_DOH_HINT = "local DNS 会被覆盖，域名 DoH 无法解析自身域名"
PRESET_TAGS = {
    "local": "system",
    "https://223.5.5.5/dns-query": "alidns",
    "https://1.12.12.12/dns-query": "dnspod",
    "https://1.1.1.1/dns-query": "cloudflare",
    "https://8.8.8.8/dns-query": "google",
}
RACE_GROUP = "dns.default.race"

# evaluate 先并发发起查询，respond 按 NOERROR/NXDOMAIN 竞争；两种 rcode 都要覆盖，
# 否则负响应无法参与竞速。
def race_rules(tags):
    return [
        {"action": "evaluate", "server": tag, "tag": "sd.dns." + tag}
        for tag in tags
    ] + [
        {"action": "respond", "match_response": "sd.dns." + tag,
         "response_rcode": rcode, "race": True}
        for rcode in ("NOERROR", "NXDOMAIN") for tag in tags
    ]


# 优先识别连续规则块；被其他规则插入时退化为按顺序的唯一子序列匹配，有歧义则不认领。
def race_indexes(rules, expected):
    starts = [
        i for i in range(len(rules) - len(expected) + 1)
        if rules[i:i + len(expected)] == expected
    ]
    if len(starts) == 1:
        return list(range(starts[0], starts[0] + len(expected)))
    if starts:
        return None
    matches = []
    for start, rule in enumerate(rules):
        if rule != expected[0]:
            continue
        indexes = [start]
        cursor = start + 1
        for wanted in expected[1:]:
            while cursor < len(rules) and rules[cursor] != wanted:
                cursor += 1
            if cursor == len(rules):
                break
            indexes.append(cursor)
            cursor += 1
        else:
            matches.append(indexes)
    return matches[0] if len(matches) == 1 else None


def host_name(value):
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        if len(value) > 253 or not all(
            re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", part)
            for part in value.split(".")
        ):
            raise ValueError("DNS 地址须为域名或 IP，URL 中 IPv6 请加方括号") from None
        return value.lower()


def parse_address(address):
    if not address or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in address):
        raise ValueError("DNS 地址不能为空或包含空白/控制字符")
    if address == "local":
        return {"type": "local"}
    if "://" not in address:
        server = host_name(address)
        return {"type": "udp", "server": server, "server_port": 53}
    url = urlsplit(address)
    if url.scheme not in PORTS or not url.hostname or url.username is not None or url.password is not None:
        raise ValueError("支持 local、IP、udp://、tcp://、tls://、quic://、https:// 地址")
    if "?" in address or "#" in address or url.netloc.endswith(":"):
        raise ValueError("地址不能带查询参数、片段或空端口；特殊配置请直接编辑 config.json")
    server = host_name(url.hostname)
    port = url.port if url.port is not None else PORTS[url.scheme]
    if not 1 <= port <= 65535:
        raise ValueError("DNS 端口须在 1 到 65535 之间")
    value = {"type": url.scheme, "server": server, "server_port": port}
    if url.scheme == "https":
        value["path"] = url.path or "/dns-query"
    elif url.path not in ("", "/"):
        raise ValueError("只有 HTTPS 地址可以带 path")
    if url.scheme in ("https", "tls", "quic"):
        value["tls"] = {"enabled": True, "server_name": server}
    return value


def addresses(value):
    raw = value.replace("，", ",").replace("、", ",").replace("；", ",")
    values = [item.strip() for item in raw.split(",")]
    if not all(values) or len(set(values)) != len(values):
        raise ValueError("DNS 地址不能为空或重复；多个地址请用逗号或分号分隔（中英文均可）")
    for item in values:
        parse_address(item)
    return values


def custom_addresses(value):
    parsed = []
    for item in addresses(value):
        server = parse_address(item)
        if server.get("type") != "https" or policy.is_domain(server.get("server", "")):
            raise ValueError("自定义 DNS 只支持 IP DoH（https://IP/...）；" + IP_DOH_HINT)
        parsed.append(server)
    return parsed


def retarget_resolvers(value, selected, target):
    if isinstance(value, dict):
        for key in list(value):
            child = value[key]
            if key in ("domain_resolver", "default_domain_resolver"):
                tag = policy.resolver_tag(child)
                if tag and tag not in selected:
                    value[key] = dict(child, server=target) if isinstance(child, dict) else target
                continue
            if key == "server" and value.get("action") == "resolve":
                tags = policy.tags(child)
                if tags:
                    updated = []
                    for tag in tags:
                        new_tag = tag if tag in selected else target
                        if new_tag not in updated:
                            updated.append(new_tag)
                    value[key] = updated[0] if len(updated) == 1 else updated
                continue
            retarget_resolvers(child, selected, target)
    elif isinstance(value, list):
        for child in value:
            retarget_resolvers(child, selected, target)


def clear_area(config, registry, area):
    values = policy.array(config, area)
    while values:
        owned = policy.records(registry, area)
        if owned:
            policy.edit(config, registry, {"area": area, "action": "delete", "id": owned[0]["id"]})
        else:
            values.clear()


def custom_rules(tags):
    return race_rules(tags) + [{"server": tags[0], "speculative": True}]


def generated_tag(value, used):
    digest = hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()[:12]
    base = "dns.quick." + digest
    tag, suffix = base, 1
    while tag in used:
        tag = f"{base}.{suffix}"
        suffix += 1
    return tag


# 非最终动作不会终止规则遍历（官方文档：hijack-dns 为非最终动作，route/reject 才是
# 最终动作）；缺省动作是最终动作 route。
NON_FINAL_ACTIONS = {"sniff", "resolve", "hijack-dns", "route-options"}

# Rule 中表示匹配条件或逻辑结构的字段；带任意一个就不是“无条件覆盖全部流量”。
ROUTE_MATCH_FIELDS = {
    "type", "mode", "rules", "invert",
    "inbound", "ip_version", "network", "auth_user", "protocol", "client",
    "domain", "domain_suffix", "domain_keyword", "domain_regex",
    "source_ip_cidr", "source_ip_is_private",
    "source_port", "source_port_range", "source_hostname", "source_mac_address",
    "port", "port_range", "process_name", "process_path", "process_path_regex",
    "package_name", "package_name_regex", "user", "user_id", "clash_mode",
    "ip_cidr", "ip_is_private", "rule_set", "rule_set_ip_cidr_match_source",
    "wifi_ssid", "wifi_bssid", "network_type", "network_is_expensive",
    "network_is_constrained", "network_interface_address", "interface_address",
    "default_interface_address", "preferred_by", "dns_search_domain",
    "dns_server_address", "gateway_mac_address",
}


def global_resolves(rules):
    """全局 resolve 必须无匹配条件，且排在所有无条件的最终动作之前。"""
    for index, rule in enumerate(rules):
        if not isinstance(rule, dict):
            continue
        if policy.is_global_resolve(rule):
            yield index, rule
        if rule.get("action", "route") not in NON_FINAL_ACTIONS and not (
            set(rule) & ROUTE_MATCH_FIELDS
        ):
            break


def has_global_resolve_rule(rules):
    return next(global_resolves(rules), None) is not None


def route_only(config, registry, mode):
    if mode not in ("true", "false"):
        raise ValueError("无效的代理目标解析方式")
    policy.align(config, registry)
    rules = policy.array(config, "route_rules")
    matches = list(global_resolves(rules))
    if len(matches) > 1:
        raise ValueError("存在多条全局 resolve，请先检查路由规则")
    if matches:
        index, rule = matches[0]
        if mode == "true":
            rule["route_only"] = True
        else:
            rule.pop("route_only", None)
        for rec in policy.records(registry, "route_rules"):
            if rec["index"] == index:
                rec["expected"] = copy.deepcopy(rule)
    else:
        # 保留最前面的嗅探和 DNS 劫持顺序，不改写有条件的 resolve。
        index = 0
        while index < len(rules) and rules[index].get("action") in ("sniff", "hijack-dns"):
            index += 1
        value = {"action": "resolve"}
        if mode == "true":
            value["route_only"] = True
        policy.edit(config, registry, {"area": "route_rules", "action": "add",
                    "id": "dns.default.resolve", "value": value, "position": index})
    return []


def switch(config, registry, address):
    policy.align(config, registry)
    if address == "default":
        raise ValueError("默认 DoH 竞速已移除，请选择具体 DNS 上游")
    chosen, used = [], set()
    for item in addresses(address):
        value = parse_address(item)
        if value.get("type") != "local" and (
            value.get("type") != "https" or policy.is_domain(value.get("server", ""))
        ):
            raise ValueError("预设切换只支持 local 或 IP DoH（https://IP/...）；" + IP_DOH_HINT)
        tag = PRESET_TAGS.get(item) or generated_tag(value, used)
        if tag in used:
            continue
        chosen.append((tag, value))
        used.add(tag)
    tags = [tag for tag, _ in chosen]
    target = tags[0]
    retarget_resolvers(config, set(tags), target)
    dns = config.setdefault("dns", {})
    dns["final"] = target
    route = config.setdefault("route", {})
    old = route.get("default_domain_resolver")
    route["default_domain_resolver"] = dict(old, server=target) if isinstance(old, dict) else target
    clear_area(config, registry, "dns_rules")
    clear_area(config, registry, "dns_servers")
    for tag, value in chosen:
        policy.edit(config, registry, {
            "area": "dns_servers", "action": "add", "id": tag, "value": dict(value, tag=tag),
        })
    if len(tags) > 1:
        for index, rule in enumerate(race_rules(tags)):
            policy.edit(config, registry, {"area": "dns_rules", "action": "add", "id": f"{RACE_GROUP}.{index}",
                                          "group": RACE_GROUP, "value": rule})
        # 显式拨号解析器会绕过 DNS 路由；代理目标先通过原生 resolve 动作解析。
        if not has_global_resolve_rule(route.get("rules", [])):
            policy.edit(config, registry, {"area": "route_rules", "action": "add", "id": "dns.default.resolve",
                                          "value": {"action": "resolve"}, "position": 0})
    policy.references(config)
    return []


def switch_custom(config, registry, address):
    selected = custom_addresses(address)
    policy.align(config, registry)
    tags = [f"custom_dns{index:02d}" for index in range(1, len(selected) + 1)]
    target = tags[0]
    retarget_resolvers(config, set(tags), target)
    dns = config.setdefault("dns", {})
    dns["final"] = target
    route = config.setdefault("route", {})
    old = route.get("default_domain_resolver")
    route["default_domain_resolver"] = dict(old, server=target) if isinstance(old, dict) else target
    clear_area(config, registry, "dns_rules")
    clear_area(config, registry, "dns_servers")
    for tag, value in zip(tags, selected):
        policy.edit(config, registry, {
            "area": "dns_servers", "action": "add", "id": tag, "value": dict(value, tag=tag),
        })
    for index, rule in enumerate(custom_rules(tags)):
        policy.edit(config, registry, {
            "area": "dns_rules", "action": "add", "id": f"{RACE_GROUP}.{index}",
            "group": RACE_GROUP, "value": rule,
        })
    if len(tags) > 1 and not has_global_resolve_rule(route.get("rules", [])):
        policy.edit(config, registry, {
            "area": "route_rules", "action": "add", "id": "dns.default.resolve",
            "value": {"action": "resolve"}, "position": 0,
        })
    policy.references(config)
    return []


def unchanged(config, registry, address):
    candidate = copy.deepcopy(config)
    switch(candidate, copy.deepcopy(registry), address)
    return candidate == config


def unchanged_custom(config, registry, address):
    candidate = copy.deepcopy(config)
    switch_custom(candidate, copy.deepcopy(registry), address)
    return candidate == config


def server_address(server):
    kind = server.get("type")
    if kind == "local":
        return "系统 DNS"
    if kind not in PORTS or not server.get("server"):
        return "高级配置（" + str(kind or "未知类型") + "）"
    host = server["server"]
    if ":" in host:
        host = f"[{host}]"
    port = server.get("server_port", PORTS[kind])
    port_text = "" if port == PORTS[kind] else f":{port}"
    path = server.get("path", "/dns-query") if kind == "https" else ""
    return f"{kind}://{host}{port_text}{path}"


def summary(config):
    dns = config.get("dns", {})
    servers = dns.get("servers", [])
    tag = dns.get("final") or (servers[0].get("tag") if servers else None)
    found = [server for server in servers if server.get("tag") == tag] if tag else []
    address = server_address(found[0]) if len(found) == 1 else "未设置" if not tag else "未知（默认上游缺失或重复）"
    strategy = dns.get("strategy", "auto")
    result = {"address": address, "strategy": STRATEGIES.get(strategy, f"未知（{strategy}）")}
    matches = list(global_resolves(config.get("route", {}).get("rules", [])))
    result["resolve_mode"] = ("未设置全局解析" if not matches else "多条全局解析规则" if len(matches) > 1
                              else "仅用于路由" if matches[0][1].get("route_only") else "使用解析结果")
    rules = dns.get("rules", [])
    tags = [rule["server"] for rule in rules if rule.get("action") == "evaluate" and rule.get("tag") == "sd.dns." + rule.get("server", "")]
    expected = race_rules(tags)
    if len(tags) > 1 and race_indexes(rules, expected) is not None:
        mapped = {server.get("tag"): server for server in servers}
        result["address"] = ", ".join(server_address(mapped.get(tag, {})) for tag in tags)
        result["race"] = "开启" if has_global_resolve_rule(config.get("route", {}).get("rules", [])) else "仅 DNS 查询（代理目标未接入）"
    else:
        result["race"] = "自定义规则" if any(rule.get("race") for rule in policy.objects(rules)) else "关闭"
    # 输出到终端前去掉配置文本中的控制字符，不执行任何终端转义。
    return {key: "".join(c for c in text if c.isprintable()) for key, text in result.items()}


def main():
    try:
        command = sys.argv[1]
        if command == "parse":
            parsed = [parse_address(item) for item in addresses(sys.argv[2])]
            result = parsed[0] if len(parsed) == 1 else parsed
        elif command == "custom-parse":
            result = custom_addresses(sys.argv[2])
        elif command == "summary":
            with open(sys.argv[2], encoding="utf-8") as stream:
                result = summary(json.load(stream))
        elif command in ("switch", "switch-custom", "route-only"):
            stage, address = sys.argv[2:4]
            with open(stage + "/config.json", encoding="utf-8") as stream:
                config = json.load(stream)
            with open(stage + "/registry.json", encoding="utf-8") as stream:
                registry = json.load(stream)
            change = {"switch": switch, "switch-custom": switch_custom, "route-only": route_only}[command]
            removed = change(config, registry, address)
            result = {"config": config, "registry": registry, "removed": removed}
        elif command == "unchanged":
            config_path, registry_path, address = sys.argv[2:5]
            with open(config_path, encoding="utf-8") as stream:
                config = json.load(stream)
            with open(registry_path, encoding="utf-8") as stream:
                registry = json.load(stream)
            result = {"unchanged": unchanged(config, registry, address)}
        elif command == "unchanged-custom":
            config_path, registry_path, address = sys.argv[2:5]
            with open(config_path, encoding="utf-8") as stream:
                config = json.load(stream)
            with open(registry_path, encoding="utf-8") as stream:
                registry = json.load(stream)
            result = {"unchanged": unchanged_custom(config, registry, address)}
        else:
            raise ValueError("未知 DNS 操作")
        print(json.dumps(result, ensure_ascii=False))
        return 0
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError) as error:
        message = str(error) if type(error) is ValueError else "DNS 配置无法读取或解析"
        print("[错误] " + message, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
