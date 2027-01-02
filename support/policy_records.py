#!/usr/bin/env python3
"""维护无原生 ID 的规则关联及存活引用；字段格式仍交官方 Schema/check。"""

import copy
import ipaddress
import json
import re
import secrets
import sys
from collections import OrderedDict, defaultdict


AREAS = {
    "route_rules": ("route", "rules"),
    "dns_rules": ("dns", "rules"),
    "dns_servers": ("dns", "servers"),
    "rule_sets": ("route", "rule_set"),
    "endpoints": ("", "endpoints"),
    "connectors": ("", "inbounds"),
}
POSITIONAL = {"route_rules", "dns_rules"}


def array(config, area):
    section, key = AREAS[area]
    parent = config.setdefault(section, {}) if section else config
    return parent.setdefault(key, [])


def records(registry, area):
    return registry.setdefault("policy", {}).setdefault(area, [])


def locate(config, area, record, by_tag=None):
    values = array(config, area)
    if area in POSITIONAL:
        index = record["index"]
        if not isinstance(index, int) or index < 0 or index >= len(values):
            raise ValueError("规则位置已变化，请重新进入分流设置刷新列表")
        return values[index]
    if by_tag is None:
        found = [v for v in values if v.get("tag") == record["id"]]
    else:
        found = by_tag.get(record["id"], ())
    if len(found) != 1:
        raise ValueError("配置标识缺失或重复，请检查配置后重试")
    return found[0]


def align(config, registry, *, sync=False):
    for area in AREAS:
        owned = records(registry, area)
        by_tag = None
        if owned and area not in POSITIONAL:
            by_tag = defaultdict(list)
            for value in array(config, area):
                tag = value.get("tag")
                if isinstance(tag, str):
                    by_tag[tag].append(value)
        ids, indexes = set(), set()
        for rec in owned:
            if rec["id"] in ids:
                raise ValueError("托管登记 ID 重复")
            ids.add(rec["id"])
            if area in POSITIONAL:
                if rec["index"] in indexes:
                    raise ValueError("托管规则位置登记重复")
                indexes.add(rec["index"])
            actual = locate(config, area, rec, by_tag)
            if sync:
                rec["expected"] = copy.deepcopy(actual)
            elif actual != rec["expected"]:
                fields = sorted(
                    key
                    for key in set(actual) | set(rec["expected"])
                    if actual.get(key) != rec["expected"].get(key)
                )
                raise ValueError(
                    f"配置在操作期间发生变化：{area}/{rec['id']}，字段 {', '.join(fields)}；请重新进入设置刷新列表"
                )


def rule_key(value):
    """保留 JSON 值的相等语义：对象键无序，数组有序，数值按 Python 比较。"""
    if isinstance(value, dict):
        return frozenset((key, rule_key(item)) for key, item in value.items())
    if isinstance(value, list):
        return tuple(map(rule_key, value))
    return value


def match_rules(values, owned):
    by_content = defaultdict(OrderedDict)
    by_position = defaultdict(list)
    for order, rec in enumerate(owned):
        key = rule_key(rec.get("expected"))
        by_content[key][order] = rec
        by_position[key, rec["index"]].append(order)

    for index, actual in enumerate(values):
        key = rule_key(actual)
        remaining = by_content.get(key)
        if not remaining:
            yield None
            continue
        # 同内容先匹配原位置，再取登记顺序中最早且尚未匹配的记录。
        same_position = by_position.get((key, index), ())
        order = next((order for order in same_position if order in remaining), None)
        if order is None:
            yield remaining.popitem(last=False)[1]
        else:
            yield remaining.pop(order)


def reconcile(config, registry):
    """以当前配置重建策略登记；规则按内容匹配，不把旧位置当作身份。"""
    config = copy.deepcopy(config)
    for area in AREAS:
        values, owned = array(config, area), records(registry, area)
        updated = []
        if area in POSITIONAL:
            reserved = {r["id"] for r in owned}
            for index, (actual, rec) in enumerate(zip(values, match_rules(values, owned))):
                if rec is not None:
                    rec = copy.deepcopy(rec)
                else:
                    ident = "rule." + secrets.token_hex(8)
                    while ident in reserved:
                        ident = "rule." + secrets.token_hex(8)
                    reserved.add(ident)
                    rec = {"id": ident}
                rec.update(index=index, expected=copy.deepcopy(actual))
                updated.append(rec)
        else:
            by_id = defaultdict(list)
            for rec in owned:
                by_id[rec["id"]].append(rec)
            seen = set()
            for actual in values:
                if area == "endpoints" and actual.get("type") != "wireguard":
                    continue
                if area == "connectors" and actual.get("type") != "cloudflared":
                    continue
                ident = actual.get("tag")
                if not isinstance(ident, str) or not ident:
                    continue
                if ident in seen:
                    raise ValueError(f"{area} 存在重复 tag，无法同步登记")
                seen.add(ident)
                matches = by_id.get(ident, ())
                rec = copy.deepcopy(matches[0]) if len(matches) == 1 else {"id": ident}
                if area == "dns_servers" and not matches:
                    # 检测到手工上游不代表切换预设时可以自动清理它。
                    rec["external"] = True
                if area == "rule_sets" and rec.get("expected") != actual:
                    # 手工改来源后不沿用旧目录的删除权或导入来源。
                    rec["directory"] = ""
                    rec["origin"] = ({"kind": "file", "value": actual["path"],
                                      "format": actual.get("format", "binary")}
                                     if actual.get("type") == "local" else {})
                rec["expected"] = copy.deepcopy(actual)
                updated.append(rec)
        owned[:] = updated
    align(config, registry)


def edit_rule_sets(config, registry, request):
    """只在内存里逐项登记。整批成功后，调用方才写暂存文件并校验配置。"""
    entries, action = request["entries"], request["action"]
    if not isinstance(entries, list) or not entries or action not in ("add", "replace", "delete"):
        raise ValueError("规则集请求无效")
    occupied = None
    if action == "add":
        occupied = {tag for item in array(config, "rule_sets") for tag in tags(item.get("tag"))}
        occupied.update(rec["id"] for rec in records(registry, "rule_sets"))
    for entry in entries:
        tag, value = entry["tag"], entry["value"].copy()
        if (not isinstance(tag, str) or not re.fullmatch(r"[A-Za-z][A-Za-z0-9_.@!-]{0,63}", tag)
                or value.get("tag") not in (None, tag)):
            raise ValueError("规则集标识无效或与原生 tag 不一致")
        value["tag"] = tag
        kind = value.get("type", "inline")
        directory, origin = "", {}
        if kind == "local":
            directory, origin = entry["directory"], entry["origin"]
        elif kind == "remote":
            # URL 由提交前的统一 HTTPS 检查校验，保留已有的缓存与 HTTP client。
            if value.get("http_client") is None:
                value["http_client"] = {"version": 2}
            if config.get("experimental") is None:
                config["experimental"] = {}
            if config["experimental"].get("cache_file") is None:
                config["experimental"]["cache_file"] = {"enabled": True, "path": request["cache"]}
        elif kind != "inline":
            raise ValueError("规则集类型只能是 local/remote/inline")
        edit(config, registry, dict(area="rule_sets", action=action, id=tag, value=value,
                                    directory=directory, origin=origin), occupied=occupied)


def edit(config, registry, request, *, occupied=None):
    area, action = request["area"], request["action"]
    values, owned = array(config, area), records(registry, area)
    ident = request.get("id")
    # 批量添加传入配置和登记的并集，避免每次重扫已添加的项。
    matches = [] if occupied is not None else [r for r in owned if r["id"] == ident]
    rec = matches[0] if len(matches) == 1 else None
    if action == "add":
        if matches:
            raise ValueError("托管 ID 已存在")
        rec = {"id": ident}
        if area in POSITIONAL:
            index = request.get("position", len(values))
            if not isinstance(index, int) or index < 0 or index > len(values):
                raise ValueError("插入位置无效")
            for r in owned:
                if r["index"] >= index:
                    r["index"] += 1
            values.insert(index, request["value"])
            rec["index"] = index
        else:
            if occupied is None:
                occupied = {tag for item in values for tag in tags(item.get("tag"))}
            if ident in occupied:
                raise ValueError("标识已被配置占用；不会自动接管")
            occupied.add(ident)
            values.append(request["value"])
        owned.append(rec)
    elif action == "delete_group":
        if area not in POSITIONAL:
            raise ValueError("此对象没有规则组")
        selected = [r for r in owned if r.get("group") == ident]
        if not selected:
            raise ValueError("不存在托管规则组")
        for r in sorted(selected, key=lambda r: r["index"], reverse=True):
            delete_at(values, owned, r)
        return
    else:
        if rec is None:
            raise ValueError("所选配置已变化，请重新进入设置刷新列表")
        if area in POSITIONAL:
            index = rec["index"]
        else:
            index = values.index(locate(config, area, rec))
        if action == "delete":
            if area in POSITIONAL:
                delete_at(values, owned, rec)
            else:
                values.pop(index)
                owned.remove(rec)
            return
        if action == "move":
            if area not in POSITIONAL:
                raise ValueError("此对象不能调整规则顺序")
            dest = request["position"]
            if not isinstance(dest, int) or dest < 0 or dest >= len(values):
                raise ValueError("移动位置无效")
            value = values.pop(index)
            values.insert(dest, value)
            for r in owned:
                p = r["index"]
                if r is rec:
                    r["index"] = dest
                elif index < p <= dest:
                    r["index"] -= 1
                elif dest <= p < index:
                    r["index"] += 1
            return
        if action != "replace":
            raise ValueError("未知策略操作")
        values[index] = request["value"]
    if area not in POSITIONAL and request["value"].get("tag") != ident:
        raise ValueError("修改时保留原生 tag；变更标识须先迁移引用")
    for field in ("directory", "origin", "group"):
        if field in request:
            rec[field] = request[field]
    # 本次变更暂记输入，native format 后才同步最终 expected。
    rec["expected"] = copy.deepcopy(request["value"])


def reset(config, registry, category):
    align(config, registry)
    nodes = registry["nodes"]
    tunnel_tags = {
        f"reality-tunnel-{node['id']}"
        for node in nodes
        if node.get("reality_mode") == "tunnel"
    }
    tunnel_groups = {
        f"reality-tunnel.{node['id']}"
        for node in nodes
        if node.get("reality_mode") == "tunnel"
    }

    def tunnel_rule(rec):
        if rec.get("group") in tunnel_groups:
            return True
        expected = rec.get("expected")
        return isinstance(expected, dict) and any(tag in tunnel_tags for tag in tags(expected.get("inbound")))

    if category == "nodes":
        owned = {n["inbound_tag"] for n in nodes} | tunnel_tags
        rule_records = records(registry, "route_rules")
        for rec in sorted(
            (r for r in rule_records if tunnel_rule(r)),
            key=lambda r: r["index"],
            reverse=True,
        ):
            delete_at(array(config, "route_rules"), rule_records, rec)
        config["inbounds"] = [v for v in config.get("inbounds", []) if v.get("tag") not in owned]
        registry["nodes"] = []
        return
    areas = {"rules_dns": ["route_rules", "dns_rules", "dns_servers", "rule_sets"], "peers": ["endpoints", "connectors"]}[category]
    for area in areas:
        values, owned = array(config, area), records(registry, area)
        if area in POSITIONAL:
            for rec in sorted(list(owned), key=lambda r: r["index"], reverse=True):
                if category == "rules_dns" and area == "route_rules" and tunnel_rule(rec):
                    continue
                delete_at(values, owned, rec)
        else:
            ids = {r["id"] for r in owned}
            values[:] = [v for v in values if v.get("tag") not in ids]
            owned[:] = []


def delete_at(values, owned, rec):
    index = rec["index"]
    values.pop(index)
    owned.remove(rec)
    for r in owned:
        if r["index"] > index:
            r["index"] -= 1


def is_global_resolve(rule):
    return rule.get("action") == "resolve" and rule.keys() <= {
        "action", "server", "strategy", "client_subnet", "disable_cache",
        "disable_optimistic_cache", "rewrite_ttl", "timeout", "route_only",
    }


def prepend_defaults(config, registry, defaults):
    """补齐默认规则并重算托管规则位置；与默认规则完全相同的旧登记不再保留。"""
    align(config, registry)
    values, owned = array(config, "route_rules"), records(registry, "route_rules")
    # 关闭 route_only 后仍可能保留 strategy、server 等全局解析参数。
    default_resolve = {"action": "resolve"}
    custom_resolve = None
    if default_resolve in defaults:
        resolves = [i for i, rule in enumerate(values) if is_global_resolve(rule)]
        custom = [i for i in resolves if values[i] != default_resolve]
        if custom and len(resolves) > 1:
            raise ValueError("存在多条全局 resolve，请先检查路由规则")
        if custom:
            custom_resolve = custom[0]
            defaults = [values[custom_resolve] if rule == default_resolve else rule for rule in defaults]
    tunnel_groups = {
        f"reality-tunnel.{node['id']}"
        for node in registry.get("nodes", [])
        if node.get("reality_mode") == "tunnel"
    }
    tunnel_tags = {
        f"reality-tunnel-{node['id']}"
        for node in registry.get("nodes", [])
        if node.get("reality_mode") == "tunnel"
    }
    by_index = {rec["index"]: rec for rec in owned}
    tunnel, kept = [], []
    for index, rule in enumerate(values):
        if rule in defaults:
            continue
        rec = by_index.get(index)
        expected = rec.get("expected") if rec else None
        if rec and (
            rec.get("group") in tunnel_groups
            or isinstance(expected, dict) and any(tag in tunnel_tags for tag in tags(expected.get("inbound")))
        ):
            tunnel.append((index, rule))
        else:
            kept.append((index, rule))
    position = 0
    for index, rule in enumerate(defaults):
        if isinstance(rule, dict) and rule.get("action") == "sniff" and set(rule) <= {"action", "sniffer", "timeout"}:
            position = index + 1
            break
    config.setdefault("route", {})["rules"] = (
        list(defaults[:position])
        + [rule for _, rule in tunnel]
        + list(defaults[position:])
        + [rule for _, rule in kept]
    )
    indexes = {}
    if custom_resolve is not None:
        # 带参数的解析规则仍归原登记管理，位置可能因 Tunnel 插入而变化。
        indexes[custom_resolve] = config["route"]["rules"].index(values[custom_resolve])
    cursor = position
    for old_index, _ in tunnel:
        indexes[old_index] = cursor
        cursor += 1
    cursor += len(defaults) - position
    for old_index, _ in kept:
        indexes[old_index] = cursor
        cursor += 1
    updated = []
    for rec in owned:
        index = rec.get("index")
        if index not in indexes:
            continue
        rec = dict(rec)
        rec["index"] = indexes[index]
        updated.append(rec)
    owned[:] = updated
    align(config, registry)


def tags(value):
    return [value] if isinstance(value, str) else value if isinstance(value, list) else []


def objects(rules):
    for rule in rules:
        yield rule
        if rule.get("type") == "logical":
            yield from objects(rule.get("rules", []))


def resolver_tag(value):
    return value.get("server", "") if isinstance(value, dict) else value or ""


def is_domain(value):
    if not value:
        return False
    try:
        ipaddress.ip_address(value)
        return False
    except ValueError:
        return True


def references(config):
    """校验 tag 引用、bootstrap/detour 环与 DNS 响应顺序；缺失、循环或顺序破坏一律拒绝。"""
    dns = config.get("dns", {})
    route = config.get("route", {})
    servers = {s.get("tag"): s for s in dns.get("servers", []) if s.get("tag")}
    targets = {v.get("tag"): v for v in config.get("outbounds", []) + config.get("endpoints", []) if v.get("tag")}
    endpoints = {v.get("tag"): v for v in config.get("endpoints", []) if v.get("tag")}
    inbound = {v.get("tag") for v in config.get("inbounds", [])} | set(endpoints)
    sets = {t for v in route.get("rule_set", []) for t in tags(v.get("tag"))}
    clients = {v.get("tag") for v in config.get("http_clients", [])}

    def require(value, available, label):
        for tag in tags(value):
            if tag and tag not in available:
                raise ValueError(f"{label} 仍引用不存在的标识: {tag}")

    require(dns.get("final"), servers, "dns.final")
    require(route.get("final"), targets, "route.final")
    default_resolver = resolver_tag(route.get("default_domain_resolver"))
    require(default_resolver, servers, "默认 domain_resolver")
    require(route.get("default_http_client"), clients, "默认 HTTP client")
    ntp = config.get("ntp", {})
    require(ntp.get("detour"), targets, "NTP detour")
    require(resolver_tag(ntp.get("domain_resolver")), servers, "NTP domain_resolver")
    for section in (route, dns):
        for rule in objects(section.get("rules", [])):
            require(rule.get("inbound"), inbound, "规则 inbound")
            require(rule.get("rule_set"), sets, "规则 rule_set")
            if section is route:
                require(rule.get("preferred_by"), targets, "路由 preferred_by")
                require(rule.get("outbound"), targets, "路由 outbound")
                if rule.get("action") == "resolve":
                    require(rule.get("server"), servers, "路由 resolve server")
            elif rule.get("action", "route") in ("route", "evaluate"):
                require(rule.get("server"), servers, "DNS 规则 server")
            if section is dns:
                require(rule.get("preferred_by"), servers, "DNS preferred_by")

    # 检查向导及导入所使用的原生拨号引用，避免上游域名 bootstrap 自引用。
    graph = {}
    for kind, values in (("dns", servers), ("out", targets)):
        for tag, value in values.items():
            node = kind + ":" + tag
            edges = graph.setdefault(node, set())
            detour = value.get("detour")
            require(detour, targets, "detour")
            if detour:
                edges.add("out:" + detour)
            if kind == "out":
                require(value.get("outbounds"), targets, "出站组成员")
                require(value.get("default"), targets, "出站组默认成员")
                edges.update("out:" + member for member in tags(value.get("outbounds")))
            resolve = resolver_tag(value.get("domain_resolver"))
            require(resolve, servers, "domain_resolver")
            addresses = [value.get("server")]
            if value.get("type") == "wireguard":
                addresses.extend(peer.get("address") for peer in value.get("peers", []))
            if any(is_domain(address) for address in addresses) and not detour:
                resolve = resolve or default_resolver or dns.get("final")
                if kind == "dns" and not resolve:
                    raise ValueError("域名 DNS 上游缺少 bootstrap domain_resolver")
                if resolve:
                    edges.add("dns:" + resolve)
    for value in config.get("http_clients", []) + route.get("rule_set", []) + config.get("certificate_providers", []):
        client = value.get("http_client", value)
        if isinstance(client, str):
            require(client, clients, "rule-set HTTP client")
        elif isinstance(client, dict):
            require(client.get("detour"), targets, "HTTP client detour")
            require(resolver_tag(client.get("domain_resolver")), servers, "HTTP client domain_resolver")
    for value in config.get("inbounds", []):
        require(value.get("detour"), inbound, "inbound detour")
        handshake = value.get("tls", {}).get("reality", {}).get("handshake", {})
        require(resolver_tag(handshake.get("domain_resolver")), servers, "Reality handshake domain_resolver")
        require(handshake.get("detour"), targets, "Reality handshake detour")
        for field in ("control_dialer", "tunnel_dialer"):
            dialer = value.get(field, {})
            require(dialer.get("detour"), targets, "Cloudflared " + field)
            require(resolver_tag(dialer.get("domain_resolver")), servers, "Cloudflared " + field)
    visiting, done = set(), set()

    def visit(node):
        if node in visiting:
            raise ValueError("DNS bootstrap 或 detour 存在循环引用")
        if node in done:
            return
        visiting.add(node)
        for child in graph.get(node, ()):
            visit(child)
        visiting.remove(node)
        done.add(node)

    for node in graph:
        visit(node)
    dns_order(dns.get("rules", []))


def dns_order(rules):
    available, untagged, any_evaluated = set(), False, False
    for rule in rules:
        for item in objects([rule]):
            match = item.get("match_response")
            if match is True and not untagged or isinstance(match, str) and match not in available:
                raise ValueError("match_response 缺少前置 evaluate；拒绝破坏规则顺序")
            if item.get("action") == "respond" and not any_evaluated:
                raise ValueError("respond 缺少前置 evaluate")
        if rule.get("action") == "evaluate":
            any_evaluated = True
            if rule.get("tag"):
                if rule["tag"] in available:
                    raise ValueError("evaluate tag 重复")
                available.add(rule["tag"])
            else:
                untagged = True


def write_stage(stage, registry, config=None):
    """只写本次事务的暂存文件。同步登记时保留核心格式化的配置原文。"""
    for name, value in (("registry", registry), ("config", config)):
        if value is not None:
            with open(f"{stage}/{name}.json", "w", encoding="utf-8") as stream:
                json.dump(value, stream, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
                stream.write("\n")


def main():
    try:
        command, stage = sys.argv[1:3]
        with open(stage + "/config.json", encoding="utf-8") as f:
            config = json.load(f)
        with open(stage + "/registry.json", encoding="utf-8") as f:
            registry = json.load(f)

        def request_data():
            if len(sys.argv) > 3:
                return sys.argv[3]
            return sys.stdin.read()

        if command == "align":
            align(config, registry)
            return 0
        if command == "refs":
            references(config)
            return 0
        if command == "defaults":
            prepend_defaults(config, registry, json.loads(request_data()))
        elif command == "edit":
            edit(config, registry, json.loads(request_data()))
        elif command == "rule-sets":
            edit_rule_sets(config, registry, json.loads(request_data()))
        elif command == "reset":
            reset(config, registry, sys.argv[3])
        elif command == "reconcile":
            reconcile(config, registry)
        elif command == "sync":
            references(config)
            align(config, registry, sync=True)
        else:
            raise ValueError("未知策略记录操作")
        write_stage(stage, registry, None if command in ("reconcile", "sync") else config)
        return 0
    except (OSError, KeyError, TypeError, ValueError, IndexError, AttributeError) as error:
        message = str(error) if type(error) is ValueError and not isinstance(error, json.JSONDecodeError) else type(error).__name__
        print("[错误] 策略关联处理失败: " + message, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
