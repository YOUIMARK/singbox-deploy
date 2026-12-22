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

## 核心版本与数组迁移

`tests/contracts/schema.sh` 使用当前核心生成的 Schema 运行 `array_migration.py`，检查字段路径、类型保护和重复迁移。默认验收核心仍为 1.14.10。

在仓库根目录执行以下命令可依次运行两个版本的完整套件。将路径换成已解压的官方核心路径。

```bash
SBD_TEST_BIN=/path/to/1.14.10/sing-box \
SBD_TEST_BIN_115=/path/to/1.15.0-beta.4/sing-box \
SBD_TEST_JOBS=4 bash tests/run-tests.sh
```

第二轮额外运行 `tests/alignment/engine.sh` 中的升级事务，使用 1.14.10 生成配置，检查非法输入拒绝、1.15 数组转换及旧版本恢复。预发布版本只在测试进程内放行。省略 `SBD_TEST_BIN_115` 时仅测试默认版本，设置 `SBD_TEST_FULL=1` 可包含重型套件。
