"""用真实核心 Schema 验证迁移范围；最小片段仅用于检查字段路径。"""

import json
import sys
from copy import deepcopy
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "support"))
from validate_schema import migrate_legacy_arrays


def main():
    schema = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    # 只有标为单值的字段应当被包装。其他同名字段、非法类型及多值列表均保持原样。
    config = {
        "endpoints": [
            {"type": "wireguard", "peers": [{"allowed_ips": "单值"}]},
            {"type": "openvpn-client", "data_ciphers": "单值", "routes": "单值",
             "redirect_gateway_flags": "单值"},
            {"type": "openvpn-server", "data_ciphers": "单值", "push": {
                "routes": "单值", "dhcp_options": "单值", "search_domains": "单值",
                "redirect_gateway_flags": "单值",
                "dns_servers": [{"addresses": "单值", "resolve_domains": "单值"}],
            }},
            {"type": "tailscale", "advertise_tags": "单值"},
        ],
        "outbounds": [
            {"type": "hysteria", "server_ports": "单值"},
            {"type": "hysteria2", "server_ports": "单值", "realm": {"stun_servers": "单值"},
             "tls": {"cipher_suites": "单值", "curve_preferences": "单值"}},
            {"type": "ssh", "host_key_algorithms": "单值"},
            {"type": "direct", "server_ports": "不应转换"},
            {"type": "hysteria2", "server_ports": 123},
            {"type": "hysteria2", "server_ports": ["a", "b"]},
        ],
        "inbounds": [{"type": "hysteria2", "realm": {"stun_servers": "单值"},
                      "tls": {"cipher_suites": "单值", "curve_preferences": "单值"}}],
        "route": {"dhcp_lease_files": "单值", "rule_set": [{
            "type": "remote", "http_client": {"tls": {"curve_preferences": "单值"}},
        }]},
        "services": [{"type": "derp", "mesh_with": [
            {"tls": {"cipher_suites": "单值"}}, {"tls": {"curve_preferences": "单值"}},
        ]}],
        "certificate_providers": [{"type": "acme", "dns01_challenge": {
            "provider": "cloudflare", "resolvers": "单值"}}],
        "custom": {"tls": {"cipher_suites": "不应转换"}, "routes": "不应转换"},
    }
    expected = deepcopy(config)
    if sys.argv[2].startswith("1.15."):
        expected = json.loads(json.dumps(config, ensure_ascii=False).replace('"单值"', '["单值"]'))
    for _ in range(2):
        migrate_legacy_arrays(schema, config)
        if config != expected:
            raise AssertionError(config)


if __name__ == "__main__":
    main()
