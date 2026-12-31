# singbox-deploy 架构导览

这份文件按实际代码描述项目。读完下面几节，可以定位安装、菜单操作、事务提交、恢复和测试的入口。

## 1. 先看这五个入口

| 文件 | 责任 |
| --- | --- |
| install.sh | 下载或接收发布包，校验清单，创建安装事务 |
| singbox-deploy.sh | 启动命令，加载 manifest.txt 列出的 lib/*.sh，进入菜单 |
| lib/host.sh | 计算部署路径，创建目录，取得部署私有写锁 |
| lib/apply.sh | 统一事务、快照、发布、回滚和最近版本恢复 |
| lib/engine.sh | sing-box 核心、systemd/OpenRC 服务和卸载流程 |

菜单功能主要位于 lib/entries.sh、lib/rules.sh、lib/tls.sh、lib/peers.sh 和 lib/users.sh。记录写入集中在 lib/records.sh。核心 Schema、版本和配置检查集中在 lib/schema.sh。

在线安装和更新优先查询 GitHub API。查询失败时，管理器从本仓库 main 的 Atom 订阅锁定首条提交，按同一提交下载并校验清单。核心从 sing-box 官方最新稳定版或指定版本发布页读取版本，再从资源列表提取对应发行包的 SHA-256。版本不符、摘要缺失或校验失败时停止安装。

## 2. 一次菜单操作如何运行

交互选择由 `lib/console.sh` 分发。需要确认的操作在菜单层调用 `sbd_confirm`，只读一行，取消时返回 2，不覆盖上一步的 `SBD_REPLY`。菜单收到 2 跳过结果页暂停。写锁内不等待用户输入。

进入 DNS、分流、隧道菜单只读配置。删除路由规则时，确认后才在事务内同步登记，核对所选位置和规则内容，再按稳定 ID 删除。首页 `[16]` 负责完整校验、整理缩进和同步登记。检查脚本更新时比较发布摘要和本地文件，更新时复用检查过的提交号。

节点编辑按稳定 ID 刷新当前节点，可以连续修改多个字段。批量创建按项提交，单项失败不影响已成功项。批量删除从显示列表提取稳定 ID，整批走一次配置事务。遇到引用冲突时全部保留，也不会把选择后新建的节点加入删除范围。

配置写入流程如下。

1. singbox-deploy.sh 读取发布清单并加载模块。
2. 需要修改部署时，sbd_write_lock 在 SBD_ROOT/run/singbox-deploy.lock 上取得 flock。
3. sbd_apply_locked 先调用 sbd_recover_locked，处理上一次留下的 work/active。
4. 当前配置、登记、导出和状态被复制到 work/active/before，日志记录资源存在性和运行态。
5. 菜单回调只修改 work/active/after，随后执行记录检查、Schema 检查和核心 check。策略编辑需要先按核心格式同步登记。若最终配置与本次已校验的 checked.json 逐字节相同，就复用校验结果。附加用户等步骤改变配置后，重新校验完整候选。
6. 通过检查后，文件用同目录临时文件和 mv 原子替换，目录用候选目录替换。
7. 所有资源和运行态提交成功后，日志变为 accepted，sbd_finish_accepted 归档旧快照。

锁覆盖整个事务。服务动作会在 lib/engine.sh 中确认服务后端和实际核心进程。

## 3. 事务目录和状态事实

| 路径 | 含义 |
| --- | --- |
| confs/config.json | 当前单文件配置 |
| confs/schema.json | 当前核心 Schema |
| state/state.json | 修订号、版本和安装状态 |
| state/registry.json | 节点、TLS、策略和用户登记 |
| exports/ | 由配置派生的分享链接和节点文件 |
| work/active/ | 正在提交或等待恢复的事务 |
| work/previous/ | 最近一次已接受事务的 before 快照 |
| run/singbox-deploy.lock | 部署私有写锁 |

journal.json 是恢复所需的事实来源。它记录事务类型、阶段、运行态、资源是否原本存在，以及材料的创建和退休列表。sbd_journal_valid 会先验证日志和恢复副本，再允许任何恢复写入。

## 4. 中断、失败和恢复

### pending 事务

候选生成或发布中断后，work/active/journal.json 仍是 pending。下次写操作会先调用 sbd_restore_snapshot，按日志恢复原资源和运行态，再回收本事务创建且不再引用的材料。

### accepted 事务

新事实已经提交后，日志变为 accepted。恢复只完成归档收尾，不回退已提交版本。旧 previous 快照在移入 active/obsolete 前先验证，清理中断后重试也不会把半成品当成恢复源。

### 最近版本恢复

sbd_history_restore_locked 持有同一把写锁，先校验 previous，只复制将被检查的配置，验证成功后恢复整组资源。恢复失败时，active 保留现场，下一次操作可以继续恢复。

## 5. 卸载顺序

卸载计划由 support/uninstall_plan.py 生成。未知文件和外部链接会保留，计划只记录能够确认归属的文件和目录。

计划先以 ready=false 写入 state/uninstall.json。核心停止、服务禁用、服务文件和日志轮换文件删除、服务 reload 全部完成后才写成 ready=true。独立重试 helper 取得同一写锁，并拒绝处理 ready=false 的计划。文件清理完成后，helper 才处理保留模式的 state、入口链接、重试资料和写锁。

## 6. 测试地图

| 命令 | 覆盖范围 |
| --- | --- |
| bash tests/contracts/input.sh | 确认默认值、菜单取消、用户操作、脚本更新与只读入口 |
| bash tests/contracts/entries.sh | 节点向导、批量创建与删除、引用冲突回滚 |
| bash tests/contracts/properties.sh | 链接解析、策略登记、编号选择、规则集、URL、导出和用户累计属性 |
| bash tests/contracts/apply.sh | 提交、失败恢复、强杀恢复、材料回收和日志损坏拒绝 |
| bash tests/alignment/uninstall.sh | 保留或清除数据、停止失败、部分清理失败、锁冲突和独立重试 |
| SBD_TEST_FULL=1 bash tests/run-tests.sh | 默认核心上的完整合同和对齐回归 |
| z3 tests/properties/invariants.smt2 | 小模型的不变量检查，所有查询应为 unsat |

测试使用窄服务桩和隔离目录。真实核心只用于 Schema、format、check 和兼容性验证。测试不会把宿主机的 systemd、OpenRC 或网络服务当作夹具。

## 7. 修改时的最短路径

先看调用方和对应的 tests/contracts 或 tests/alignment。涉及文件发布时，优先复用 sbd_record_write、sbd_atomic_file、sbd_apply 和 sbd_recover。涉及菜单列表时，保持编号来自同一个 JSON 数组，显示和取值不能各自重新解析数据。

生产文件变化后运行 sha256sum -c SHA256SUMS，因为 manifest.txt 由发布安装和测试夹具共同消费。README、架构说明和测试资料不在生产发布清单中。

## 8. 当前验证边界

属性测试覆盖历史修复归并出的行为类别，不能把 93 个历史 fix 提交逐个等同为形式化证明。SMT 文件只描述小模型，事务模型没有覆盖真实文件系统、内核信号时序和外部服务实现。菜单提速数字来自隔离 WSL 夹具，不能直接推导整个项目或真实 VPS 的固定倍数。
