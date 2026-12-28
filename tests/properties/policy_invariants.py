#!/usr/bin/env python3
"""策略登记的属性测试：任意编辑序列后，登记仍能精确描述配置。"""

import copy
import itertools
import json
import random
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "support"))
import policy_records as policy  # noqa: E402


def config_with_rules(rules):
    return {
        "dns": {"rules": [], "servers": []},
        "route": {"rules": copy.deepcopy(rules)},
        "inbounds": [],
        "outbounds": [],
        "endpoints": [],
    }


def registry():
    return {"nodes": [], "policy": {}}


def assert_aligned(config, state, complete=True):
    policy.align(config, state)
    current = policy.array(config, "route_rules")
    owned = sorted(policy.records(state, "route_rules"), key=lambda rec: rec["index"])
    if complete:
        assert [rec["index"] for rec in owned] == list(range(len(current)))
    for rec in owned:
        assert current[rec["index"]] == rec["expected"]


def rule(ident):
    return {"domain": ["property-%s.example" % ident]}


def test_edit_sequences():
    for seed in range(80):
        rng = random.Random(seed)
        initial = [rule("%d-%d" % (seed, index)) for index in range(8)]
        config = config_with_rules(initial)
        state = registry()
        policy.reconcile(config, state)
        expected = copy.deepcopy(initial)
        for step in range(80):
            owned = policy.records(state, "route_rules")
            if not owned:
                action = "add"
            else:
                action = rng.choice(("add", "add", "move", "replace", "delete"))
            if action == "add":
                position = rng.randrange(len(expected) + 1)
                ident = "p-%d-%d" % (seed, step)
                value = rule(ident)
                policy.edit(
                    config,
                    state,
                    {
                        "area": "route_rules",
                        "action": "add",
                        "id": ident,
                        "value": value,
                        "position": position,
                    },
                )
                expected.insert(position, copy.deepcopy(value))
            else:
                rec = rng.choice(owned)
                index = rec["index"]
                if action == "move":
                    destination = rng.randrange(len(expected))
                    policy.edit(
                        config,
                        state,
                        {
                            "area": "route_rules",
                            "action": "move",
                            "id": rec["id"],
                            "position": destination,
                        },
                    )
                    value = expected.pop(index)
                    expected.insert(destination, value)
                elif action == "replace":
                    value = rule("%d-%d-replaced" % (seed, step))
                    policy.edit(
                        config,
                        state,
                        {
                            "area": "route_rules",
                            "action": "replace",
                            "id": rec["id"],
                            "value": value,
                        },
                    )
                    expected[index] = copy.deepcopy(value)
                else:
                    policy.edit(
                        config,
                        state,
                        {
                            "area": "route_rules",
                            "action": "delete",
                            "id": rec["id"],
                        },
                    )
                    expected.pop(index)
            assert policy.array(config, "route_rules") == expected, (
                seed,
                step,
                action,
            )
            assert_aligned(config, state)


def value_key(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def test_reconcile_is_stable_and_keeps_identity():
    for seed in range(300):
        rng = random.Random(10000 + seed)
        initial = [rule("%d-%d" % (seed, index)) for index in range(rng.randint(0, 16))]
        config = config_with_rules(initial)
        state = registry()
        policy.reconcile(config, state)
        before_ids = {
            value_key(rec["expected"]): rec["id"]
            for rec in policy.records(state, "route_rules")
        }

        mutated = copy.deepcopy(initial)
        rng.shuffle(mutated)
        for _ in range(rng.randint(0, 4)):
            if mutated and rng.random() < 0.5:
                mutated.pop(rng.randrange(len(mutated)))
            else:
                mutated.insert(
                    rng.randrange(len(mutated) + 1),
                    rule("new-%d-%d" % (seed, rng.randrange(100000))),
                )
        if mutated and rng.random() < 0.6:
            mutated.insert(rng.randrange(len(mutated) + 1), copy.deepcopy(rng.choice(mutated)))
        config["route"]["rules"] = copy.deepcopy(mutated)

        policy.reconcile(config, state)
        assert_aligned(config, state)
        after = {value_key(rec["expected"]): rec["id"] for rec in policy.records(state, "route_rules")}
        for key, ident in before_ids.items():
            if sum(value_key(value) == key for value in mutated) == 1:
                assert after[key] == ident, (seed, key, ident, after.get(key))

        first = copy.deepcopy(state)
        policy.reconcile(config, state)
        assert state == first, (seed, "reconcile 非幂等")


def test_reconcile_exhaustive_orderings():
    values = [rule("perm-%d" % index) for index in range(5)]
    for length in range(len(values) + 1):
        for ordering in itertools.permutations(values[:length]):
            config = config_with_rules(ordering)
            state = registry()
            policy.reconcile(config, state)
            assert_aligned(config, state)
            first = copy.deepcopy(state)
            policy.reconcile(config, state)
            assert state == first


def test_reconcile_duplicate_identity():
    original = {"rules": [{"port": 443, "domain": ["a.example", "b.example"]}]}
    equivalent = {"rules": [{"domain": ["a.example", "b.example"], "port": 443.0}]}
    reordered = {"rules": [{"port": 443, "domain": ["b.example", "a.example"]}]}
    previous = (original, equivalent, original, reordered)
    for positions in itertools.product(range(3), repeat=len(previous)):
        owned = [
            {"id": f"old-{order}", "index": index, "expected": value, "group": f"group-{order}"}
            for order, (index, value) in enumerate(zip(positions, previous))
        ]
        for current in itertools.product((equivalent, reordered, rule("new")), repeat=3):
            remaining = list(owned)
            expected = []
            for index, value in enumerate(current):
                matches = [rec for rec in remaining if rec["expected"] == value]
                matched = next((rec for rec in matches if rec["index"] == index), None)
                if matched is None and matches:
                    matched = matches[0]
                if matched is not None:
                    remaining.remove(matched)
                expected.append((matched["id"], matched["group"]) if matched else (None, None))

            config = config_with_rules(list(current))
            state = {"policy": {"route_rules": copy.deepcopy(owned)}}
            policy.reconcile(config, state)
            actual = [
                (rec["id"] if rec["id"].startswith("old-") else None, rec.get("group"))
                for rec in policy.records(state, "route_rules")
            ]
            assert actual == expected, (positions, current, actual, expected)


def test_reference_closure():
    base = {
        "dns": {
            "servers": [{"tag": "dns-direct", "type": "udp", "server": "1.1.1.1"}],
            "rules": [],
        },
        "outbounds": [
            {"tag": "direct", "type": "direct"},
            {"tag": "proxy", "type": "socks", "server": "127.0.0.1", "server_port": 1080},
        ],
        "route": {
            "rule_set": [
                {
                    "tag": "geosite",
                    "type": "remote",
                    "format": "binary",
                    "url": "https://example.com/geosite.srs",
                }
            ],
            "rules": [
                {
                    "domain": ["example.com"],
                    "outbound": "proxy",
                    "rule_set": ["geosite"],
                }
            ],
            "final": "direct",
        },
    }
    policy.references(base)

    broken = copy.deepcopy(base)
    broken["outbounds"] = [item for item in broken["outbounds"] if item["tag"] != "proxy"]
    try:
        policy.references(broken)
    except ValueError:
        pass
    else:
        raise AssertionError("缺失 outbound 引用未被拒绝")

    broken = copy.deepcopy(base)
    broken["route"]["rule_set"] = []
    try:
        policy.references(broken)
    except ValueError:
        pass
    else:
        raise AssertionError("缺失 rule_set 引用未被拒绝")

    cyclic = copy.deepcopy(base)
    cyclic["outbounds"] = [
        {"tag": "a", "type": "socks", "server": "1.1.1.1", "server_port": 1, "detour": "b"},
        {"tag": "b", "type": "socks", "server": "1.1.1.1", "server_port": 1, "detour": "a"},
    ]
    cyclic["route"]["rules"] = []
    cyclic["route"]["rule_set"] = []
    cyclic["route"]["final"] = "a"
    try:
        policy.references(cyclic)
    except ValueError:
        pass
    else:
        raise AssertionError("detour 环未被拒绝")

    bootstrap = {
        "dns": {"servers": [{"tag": "remote", "type": "udp", "server": "dns.example"}]},
    }
    try:
        policy.references(bootstrap)
    except ValueError:
        pass
    else:
        raise AssertionError("域名 DNS 上游缺少 bootstrap 未被拒绝")

    ordered = {
        "dns": {
            "servers": [{"tag": "dns-direct", "type": "udp", "server": "1.1.1.1"}],
            "rules": [{"action": "respond", "server": "dns-direct"}],
        }
    }
    try:
        policy.references(ordered)
    except ValueError:
        pass
    else:
        raise AssertionError("respond 缺少前置 evaluate 未被拒绝")


def test_prepend_defaults_is_idempotent():
    defaults = [
        {"action": "sniff"},
        {"action": "route", "outbound": "direct"},
    ]
    config = config_with_rules([rule("kept")])
    state = registry()
    policy.reconcile(config, state)
    policy.prepend_defaults(config, state, defaults)
    first = copy.deepcopy(config)
    policy.prepend_defaults(config, state, defaults)
    assert config == first
    assert_aligned(config, state, complete=False)


def test_batch_tag_ownership():
    # 每个 tag 有空闲、手工、托管三种状态。独立模型只认集合与顺序。
    names = ("a", "b!", "c@cn")
    for states in itertools.product(range(3), repeat=len(names)):
        existing = [tag for tag, state in zip(names, states) if state]
        owned = [tag for tag, state in zip(names, states) if state == 2]
        for size in range(5):
            for batch in itertools.product(names, repeat=size):
                config, state = config_with_rules([]), registry()
                values = policy.array(config, "rule_sets")
                values.extend({"tag": tag} for tag in existing)
                records = policy.records(state, "rule_sets")
                records.extend(dict(id=tag, expected={"tag": tag}) for tag in owned)
                entries = [dict(tag=tag, value=dict(type="remote", url="https://example.org/" + tag))
                           for tag in batch]
                valid = bool(batch) and not set(existing).intersection(batch) and len(set(batch)) == size
                try:
                    policy.edit_rule_sets(config, state, dict(action="add", entries=entries, cache="cache.db"))
                except ValueError:
                    assert not valid, (states, batch)
                    continue
                assert valid, (states, batch)
                assert [v["tag"] for v in values] == existing + list(batch)
                assert [r["id"] for r in records] == owned + list(batch)
                assert config["experimental"]["cache_file"] == dict(enabled=True, path="cache.db")
                assert all(v["http_client"] == {"version": 2} for v in values[len(existing):])
                policy.align(config, state)
                values.reverse()
                for v in values:
                    v["format"] = "binary"
                policy.align(config, state, sync=True)
                assert [r["expected"]["tag"] for r in records] == owned + list(batch)
                policy.align(config, state)


def test_resolve_restore():
    # 0d57cc3：带参数的全局解析仍属原登记，条件解析不能被吞并。
    defaults = [{"action": "sniff"}, {"action": "resolve"}, {"action": "reject", "ip_is_private": True}]
    conditional = dict(action="resolve", domain_suffix=["example.org"])
    for strategy, route_only in itertools.product(("prefer_ipv4", "prefer_ipv6"), (True, False, None)):
        resolve = dict(action="resolve", strategy=strategy)
        if route_only is not None:
            resolve["route_only"] = route_only
        for initial in itertools.permutations([resolve, conditional, rule("ordinary"), defaults[0]]):
            config, state = config_with_rules(list(initial)), registry()
            policy.reconcile(config, state)
            before = {r["id"]: r["expected"] for r in policy.records(state, "route_rules")
                      if r["expected"] != defaults[0]}
            policy.prepend_defaults(config, state, defaults)
            assert config["route"]["rules"] == [defaults[0], resolve, defaults[2]] + [
                v for v in initial if v not in (resolve, defaults[0])]
            assert {r["id"]: r["expected"] for r in policy.records(state, "route_rules")} == before
            snapshot = copy.deepcopy((config, state))
            policy.prepend_defaults(config, state, defaults)
            assert snapshot == (config, state)


def main():
    test_edit_sequences()
    test_reconcile_is_stable_and_keeps_identity()
    test_reconcile_exhaustive_orderings()
    test_reconcile_duplicate_identity()
    test_reference_closure()
    test_prepend_defaults_is_idempotent()
    test_batch_tag_ownership()
    test_resolve_restore()
    print("policy-properties ok: 批量归属, 全局解析恢复, 编辑序列, 重排幂等, 穷举重排, 重复规则身份, 引用闭包, 默认规则幂等")
    return 0


if __name__ == "__main__":
    sys.exit(main())
