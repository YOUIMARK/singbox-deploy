#!/usr/bin/env python3
"""只使用目标核心生成的 JSON Schema，不维护另一套配置规则。"""

import hashlib
import importlib.metadata
import json
import os
import sys
import tempfile


# 仅处理 1.14 的单值/数组联合类型在 1.15 收紧为数组的字段。
# 按核心 Schema 定义定位，包括内嵌的 TLS、HTTP 客户端和证书提供者。
LEGACY_ARRAYS = {
    "ACMEProviderDNS01Challenge": {"resolvers"},
    "Endpoint": {"advertise_tags", "data_ciphers", "routes", "redirect_gateway_flags"},
    "Hysteria2InboundRealm": {"stun_servers"},
    "Hysteria2Realm": {"stun_servers"},
    "InboundTLSOptions": {"cipher_suites", "curve_preferences"},
    "OutboundTLSOptions": {"cipher_suites", "curve_preferences"},
    "OpenVPNPushDNSServerOptions": {"addresses", "resolve_domains"},
    "OpenVPNPushOptions": {"routes", "search_domains", "dhcp_options", "redirect_gateway_flags"},
    "Outbound": {"server_ports", "host_key_algorithms"},
    "RouteOptions": {"dhcp_lease_files"},
    "WireGuardPeer": {"allowed_ips"},
}


def migrate_legacy_arrays(schema, instance):
    """沿目标 Schema 的声明路径转换；不遍历自由键值表，不推断其他类型。"""
    def visit(node, value, definition=None):
        if not isinstance(value, (dict, list)):
            return
        ref = node.get("$ref", "")
        if ref.startswith("#/$defs/"):
            definition = ref.split("/")[-1]
            node = schema["$defs"][definition]
        properties = node.get("properties", {})
        # oneOf 的协议和 DNS 提供商分支通过 type / provider 常量区分。
        if isinstance(value, dict) and any(
            "const" in spec and value.get(key) != spec["const"]
            for key, spec in properties.items()
        ):
            return
        # mesh_with 等字段通过 anyOf 同时接受单个对象和对象数组。
        for union in ("oneOf", "anyOf"):
            for branch in node.get(union, ()):
                visit(branch, value, definition)
        if isinstance(value, list):
            if "items" in node:
                for item in value:
                    visit(node["items"], item)
            return
        for key, item in value.items():
            if key not in properties:
                continue
            spec = properties[key]
            if (key in LEGACY_ARRAYS.get(definition, ()) and spec.get("type") == "array"
                    and isinstance(item, str)):
                value[key] = [item]
            else:
                visit(spec, item)

    visit(schema, instance)


def main():
    migrate = sys.argv[3:] == ["--migrate-1.14-arrays"]
    if len(sys.argv) != 3 and not migrate:
        print("用法: validate_schema.py schema.json config.json [--migrate-1.14-arrays]", file=sys.stderr)
        return 1
    try:
        from jsonschema import Draft202012Validator, FormatChecker

        with open(sys.argv[1], "rb") as stream:
            schema_bytes = stream.read()
        schema = json.loads(schema_bytes)
        with open(sys.argv[2], encoding="utf-8") as stream:
            instance = json.load(stream)
        if schema.get("$schema") != "https://json-schema.org/draft/2020-12/schema":
            print("[错误] 核心 Schema 不是 Draft 2020-12", file=sys.stderr)
            return 1
        cache = schema_check_cache(schema_bytes)
        if cache is None:
            Draft202012Validator.check_schema(schema)
        else:
            try:
                with open(cache, "rb") as stream:
                    checked = stream.read() == schema_cache_key(schema_bytes)
            except OSError:
                checked = False
            if not checked:
                Draft202012Validator.check_schema(schema)
                write_schema_check_cache(cache, schema_bytes)
        validator = Draft202012Validator(schema, format_checker=FormatChecker())
        if migrate:
            migrate_legacy_arrays(schema, instance)
        failed = False
        for error in validator.iter_errors(instance):
            failed = True
            pointer = "/" + "/".join(
                str(part).replace("~", "~0").replace("/", "~1")
                for part in error.absolute_path
            )
            # 原始 message 可能包含密码或私钥，只显示位置与失败关键字。
            print(f"[错误] Schema {pointer}: {error.validator}", file=sys.stderr)
        if failed:
            return 1
        if migrate:
            # 调用方只传入事务中的 input.json；原配置由后续 format/check 成功后提交。
            with open(sys.argv[2], "w", encoding="utf-8") as stream:
                json.dump(instance, stream, ensure_ascii=False)
        return 0
    except Exception as error:
        print(f"[错误] Schema 校验无法完成 ({type(error).__name__})", file=sys.stderr)
        return 1


def schema_cache_key(schema_bytes):
    # 只缓存 Schema 元校验；配置实例仍在本次调用中完整校验。
    try:
        library_version = importlib.metadata.version("jsonschema")
    except importlib.metadata.PackageNotFoundError:
        library_version = "unknown"
    digest = hashlib.sha256()
    digest.update(b"singbox-deploy-schema-meta-v1\0")
    digest.update(library_version.encode())
    digest.update(repr(sys.version_info[:2]).encode())
    digest.update(schema_bytes)
    return digest.hexdigest().encode()


def schema_check_cache(schema_bytes):
    cache_dir = os.environ.get("XDG_CACHE_HOME") or tempfile.gettempdir()
    uid = getattr(os, "getuid", lambda: 0)()
    directory = os.path.join(cache_dir, "singbox-deploy", "schema-meta-%s" % uid)
    try:
        os.makedirs(directory, mode=0o700, exist_ok=True)
    except OSError:
        return None
    return os.path.join(directory, schema_cache_key(schema_bytes).decode())


def write_schema_check_cache(path, schema_bytes):
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(schema_cache_key(schema_bytes))
    except OSError:
        pass


if __name__ == "__main__":
    sys.exit(main())
