#!/usr/bin/env bash
. "$(dirname -- "${BASH_SOURCE[0]}")/../support/harness.sh"

link_properties() {
    t_run 0 python3 -I "$ROOT/tests/properties/link_invariants.py"
    t_contains "$CASE_TMP/output" 'link-properties ok:'
}

policy_properties() {
    t_run 0 python3 -I "$ROOT/tests/properties/policy_invariants.py"
    t_contains "$CASE_TMP/output" 'policy-properties ok:'
}

t_case '分享链接属性：拒绝静默丢字段且随机变异不泄漏内部异常' link_properties
t_case '策略登记属性：任意编辑后登记闭包、身份稳定且重排幂等' policy_properties
t_finish
