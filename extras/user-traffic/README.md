# 可选的按用户累计计费

## 适用范围

该补丁用于 sing-box 1.14.10 和 1.15.0-beta.4 的本地源码构建。使用新监控和补丁核心时，即使监控进程被杀、核心关闭历史被清空，也能在**同一核心实例、同一账期**内按用户补记转发的上、下行。无需额外端口、后台进程、数据库或 Python 包。此扩展由本项目提供，未合入上游。管理器仍按原渠道下载官方稳定版，安装或更新管理器不会替换核心。

在用户管理页查看“计费来源”。显示“核心按用户累计”表示账本已切换至版本 2。显示“连接事件”说明使用原有回放，已清理的关闭记录无法补记。监控离线时原有拒绝规则仍保留，新达到限额的用户需等监控恢复后才能断流。

## 原理

- 两版官方 Linux 核心的 [连接历史](https://github.com/SagerNet/sing-box/blob/v1.14.10/common/trafficcontrol/manager.go#L30) 上限均为 1,000 条。[清理回调](https://github.com/SagerNet/sing/blob/7151e5119da6/common/cleanup/cleanup.go#L59) 能提前清空历史。[事件队列](https://github.com/SagerNet/sing/blob/7151e5119da6/common/observable/subscriber.go#L14) 满时会跳过投递。全局总量无法判断哪个用户产生了缺口。
- [V2Ray Stats](https://github.com/SagerNet/sing-box/blob/v1.14.10/experimental/v2rayapi/stats.go#L65) 需额外构建标记、独立 gRPC 监听，按用户名匹配。两个官方包均未包含。SSM API 只适用于实现 ManagedSSMServer 的入站。这里沿用管理器的回环地址、Bearer 鉴权及原有断流接口。
- 核心在成功移除连接时复用关闭锁，将两个已有字节计数归入对应的入站和认证用户名。每次快照把在途字节加回副本并带回活跃 ID。每次关闭增加一次按键归并，单包转发路径不新增原子加法。关闭累计表独立于被清理的历史。条目上限为 65,536 对，超过限制将停止提供累计快照并报错，避免静默淘汰或无界增长。
- 原生 SubscribeConnections 请求用私有字段 1001 选择累计模式，返回帧同号字段带有随机实例 ID、起始时间和完整读数。未请求时仍走原始路径。默认每秒采样，临近限额时为 50 毫秒，开关连接会在约 10 毫秒内合并唤醒。没有活跃连接和新关流时跳过表复制。若未来上游使用此字段，需先复核协议再适配新版本。
- 监控只采纳登记过的入站和用户名。跨节点按账户合并，上、下行分别补差。读数和账期用量原子替换，重复读数收费为零。累计模式仅在内存中保留断流所需的活跃 ID。重连时不叠加关闭回放。单次快照和在途处理量随用户数及活跃连接数增长。

## 构建与回归

在 Linux amd64 独立工作目录构建。需要 Bash、Git、GNU coreutils、tar、Go、protoc 和 protoc-gen-go。验证环境使用 Go 1.26.12、protoc 33.5、protoc-gen-go 1.36.11。下载与 Go 模块使用运行环境的临时代理设置。脚本按版本核对源码包 SHA-256，只在临时副本里打补丁和重新生成 protobuf，仅写入不存在的输出文件。运行前确保已按自己的环境设置代理。

~~~bash
v=1.14.10
curl -fLsS "https://codeload.github.com/SagerNet/sing-box/tar.gz/refs/tags/v$v" -o "$v.tgz"
bash extras/user-traffic/build.sh "$v" "$v.tgz" "$PWD/meter-core"
SBD_TEST_USER_TOTALS=1 SBD_TEST_BIN="$PWD/meter-core" bash tests/contracts/users.sh
python3 -IBS tests/properties/user_totals.py
~~~

在上述用户测试中额外设置 `SBD_TEST_OFFICIAL_BIN=/path/to/official-sing-box`，可在同一份测试账本上依次运行扩展核心、官方核心、扩展核心。测试会核对版本 2 → 1 → 2 切换前后的用量、重启和重放去重，以及新实例在监控启动前产生的首笔流量。

另测 1.15.0-beta.4 时使用独立输出路径，并为测试子进程设置 SBD_TEST_VERSION=1.15.0-beta.4。预发布版仅用于兼容性验证。若要单独做 Go 竞态检测，先在临时源码树应用 user-totals.patch，再将同目录下的 user_totals_test.go 复制到 common/trafficcontrol/，在源码树根目录运行以下命令。需要可用的 C 编译器。

~~~bash
CGO_ENABLED=1 go test -race -count=2 -ldflags "$(cat release/LDFLAGS)" ./common/trafficcontrol
~~~

## 切换和边界

1. 首次准备时备份配置、登记和用户账本。先更新监控，确认原来账本可读且流量已经同步。仅在计划的维护窗口更换核心，重启会断开已有连接。官方更新会换回普通核心，升级后应复查计费来源。
2. 如需回退，保留新监控，先换回官方核心，等首帧确认切回“连接事件”，检查账本已回到版本 1 后再回退管理器。旧监控会拒读版本 2，切勿手工改版本号或删除游标。
3. 版本 1 没有核心实例 ID。若核心启动时间不晚于旧账本最后写入时间，且账本有连接、用量或手动重置记录，首次迁移只建立累计基线，避免重复收费。此时无法补记旧监控最后同步到新监控首次采样之间的差额。恢复备份改变文件时间也可能影响判断。版本 2 的游标结构损坏时监控会拒绝加载，请从同一份完整备份恢复用量和游标。
4. 若监控离线期间核心也重启，旧实例中尚未写入账本的量无法找回。若离线跨账期，累计值没有逐字节时间信息，无法拆分的部分仅建立基线并记录警告。在线空闲跨期保留上一读数，随后在本期内停机仍可补差。手动清零保留读数游标，调账期沿用原策略。
5. 该方法计量核心转发计数，不含公网传输开销。强制断流、网络在途、时钟调整和月界附近的采样仍有误差。当前测试没有覆盖全部协议的 UDP、极端数量的用户、长期满载或主机断电。上游源码及补丁使用上游许可，见 [LICENSE](https://github.com/SagerNet/sing-box/blob/v1.14.10/LICENSE)。
