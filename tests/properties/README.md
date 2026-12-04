# 属性测试

这里用可重复的随机输入检查不变量，不依赖 Hypothesis 等额外库。属性测试不是形式化证明：
它会在固定种子下搜索反例，失败时给出具体输入，适合守住历史上修过的边界。

## 已固化的不变量

| 历史修复 | 不变量 |
| --- | --- |
| `5431b74` | VMess `alterId` 非零必须拒绝；WS early data 不能静默降级 |
| `74deca2` | 解析失败必须显式报错，不能把未知字段当成默认值 |
| VMess TLS 字段 | 未启用 TLS 时出现 `sni`/`alpn`/`fp` 等 TLS 参数必须拒绝，不能静默丢弃 |
| Shadowsocks SIP002 | 任意合法密码经过百分号编码后必须原样往返 |
| Hysteria2 端口 | `mport` 的端口范围必须规范化且保留全部区间 |
| 策略编辑 | 任意 add/move/replace/delete 序列后，登记索引连续且 `expected` 与配置一致 |
| 策略重排 | `reconcile` 必须幂等；未变规则的内容身份不能漂移 |
| 引用闭包 | 缺失 tag、detour 环、DNS bootstrap 缺失和错误响应顺序必须拒绝 |
| 默认规则 | `prepend_defaults` 重复执行结果稳定，不改变托管规则内容 |

运行：

```bash
python3 -I tests/properties/link_invariants.py
python3 -I tests/properties/policy_invariants.py
```

两个脚本都由 `tests/contracts/properties.sh` 纳入轻量测试套件。
