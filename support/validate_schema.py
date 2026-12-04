#!/usr/bin/env python3
"""只使用目标核心生成的 JSON Schema，不维护另一套配置规则。"""

import hashlib
import importlib.metadata
import json
import os
import sys
import tempfile


def main():
    if len(sys.argv) != 3:
        print("用法: validate_schema.py schema.json config.json", file=sys.stderr)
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
        failed = False
        for error in validator.iter_errors(instance):
            failed = True
            pointer = "/" + "/".join(
                str(part).replace("~", "~0").replace("/", "~1")
                for part in error.absolute_path
            )
            # 原始 message 可能包含密码或私钥，只显示位置与失败关键字。
            print(f"[错误] Schema {pointer}: {error.validator}", file=sys.stderr)
        return 1 if failed else 0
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
