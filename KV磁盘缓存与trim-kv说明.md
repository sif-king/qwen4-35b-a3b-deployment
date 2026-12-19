# KV 磁盘缓存与 trim-kv：为什么本地模型会把盘撑满、以及不用重启的清法

> 2026-12-18 定档，2026-12-19 增补「已删未还句柄」形态（§二.2、§五检测层、§八 12-19 行）。
> 现象、数据、机制全部来自 2026-12-17~19 本机（48G M5 Pro + splash 1.8.0 + Qwen4-35B 1M 档）实测定档，非推测。

## 一、现象（老板报的原始问题）

重启电脑后 Data 卷有 ~90G 余量；用几次本地模型（尤其是 1M 长上下文会话）后，硬盘快速掉回"只剩 20G"。
只能靠重启续命。

## 二、根因链（每一环都有实测锚点）

```
1M 上下文 × int8 KV × 多会话长对话
        │  单会话 200K~900K token 的 KV 状态就有 10~40G
        ▼
RAM 池（--max-memory 40G）装不下
        ▼
引擎把 KV 溢出写盘：$TMPDIR/splash-cache-*（上限 = --max-cache-disk 80G）
        ▼
涨满 ~88G 且只写不清 → 磁盘从 110G 余量掉到 20G
        ▼
重启 → macOS 清空 /private/var/folders/*/T/ 临时目录 + 重建 swap → 88G 消失
        ▼
再用模型 → 缓存原样长回来（有界，不会超 88G）→ 循环
```

实测锚点：
- 88G 构成：`splash-cache-MQRM2H` 80,559MB（正好顶满 80G 上限）+ `splash-cache-WMwx7r` 8,353MB，均位于
  `/private/var/folders/3w/0lcg.../T/`，由引擎 native 进程持有（lsof 实查）。
- 重启前后对照：Data 卷 875G→806G used（回收 ~69G，2026-12-17）；
  手动清一次：可用 27G→103G（**释放 76G**，2026-12-18 21:09）。
- 关键辨析：**"盘满"不是权重文件的锅**（权重 360G 是静态的、重启不动它），
  而是"静态盘占没留余量 + 模型运行时的易失 KV 溢出层（≤88G）叠上去顶满"。

### 第二形态：已删未还句柄（2026-12-19 定档）

引擎低负载自回收时会 `unlink` 掉 `splash-cache-*` 的文件名，**但 native 引擎进程不关句柄**。
文件系统规则：删文件名 ≠ 释放磁盘块，**所有持有句柄的进程都关闭后块才归还 APFS**。
结果：T 目录看起来是空的（旧逻辑 `ls splash-cache-*` 报 0G），可用空间却卡在低位起不来，
只有杀引擎（或重启电脑）才解。

实测锚点（12-19）：引擎 12-18 深夜跑了两个 1M 级请求（out 日志 request 13 `input 1,005,664`、
request 32/33 `input 1,004,882`），溢写 93G（83.9G+9.2G）进 T 目录；12-19 早晨 T 目录文件名已空，
`lsof +L0 -p <engine>` 显示引擎仍握着 2 个已删 inode，avail 卡 19G；
`trim-kv.sh`（加检测层后）杀引擎，15s 新引擎就绪，avail 19G→99G（**+80G**）。
**这就是"重启能释放空间"的精确机制**：重启 = 关全部句柄 = 块立即归还 + T/ 目录重建。

注意：检测已删句柄必须用 `lsof +L0`（硬链接数=0 即"文件名已删"）；`+L1` 只列"硬链接=1 的存活文件"，
看不到已删文件，会误报 0G（trim-kv.sh 初版踩过）。

## 三、为什么"重启电脑"能释放，而脚本做的是同一件事

重启对这块空间的作用只有两步：① 清空用户 T/ 临时目录（`splash-cache-*` 在这）；② 重建 swap。
`trim-kv.sh` 做的是完全等价的三步：

1. **杀 native 引擎进程**（fd 一释放，文件就可删）；
2. **删 `splash-cache-*`**（纯可再生 KV，无用户数据）；
3. **什么都不做，等 launchd 把引擎拉起来**（KeepAlive，~15s 就绪）。

为什么杀引擎是安全的——splash 是**两层进程**：

| 层 | 进程 | 生命周期 |
|---|---|---|
| Python HTTP 层 | `server.server`（常驻） | 请求排队、API 端点都在这层，杀引擎**不影响它在飞请求的排队与应答通道** |
| native 引擎 | `splash serve-native` | 被杀后由 shell 脚本 wait 失败 → launchd KeepAlive 重拉（日志行 `Engine restarted`，实测 ~15s） |

**在飞请求的实测行为**（2026-12-18 20:28 案例）：request 1009 在"Engine restarted"前一秒 Started，
6.5 分钟后正常 `Done · output 15,236`——它活下来了，代价是付了一次冷 prefill（TTFT 43.8s）。
但超长请求（968K 那种）有被客户端超时的真实风险（同批 1011 被 Cancelled，output 0）。
→ 所以脚本**默认带空闲门**，不在有任务在跑时杀引擎。

引擎本身**没有**在线清缓存的 API：splash 1.8.0 的 HTTP 路由表共 18 个端点
（`/health /ready /status /metrics /v1/chat/completions /v1/responses /v1/messages /v1/memory/release …`，
已逐个核对 server.py 的 ROUTES），`/v1/memory/release` 只卸权重（RAM 侧），不碰盘上 KV。
清缓存唯一路径就是重启 native 引擎层。

## 四、哪些情况下**不需要**这个脚本

| 场景 | 为什么不需要 |
|---|---|
| **公司/生产集群部署**（vLLM 等引擎 + PagedAttention） | PagedAttention 把 KV 按页分配、**请求结束即还页**，池有界、不跨请求累积；配大盘 headroom + 磁盘监控告警 + 请求短命周期，"越跑越满"在架构上不存在。那套体系的运维动作是 drain/扩节点，不是清盘 |
| **上下文档位小（131K 轻载档）** | KV 总量远小于 80G 上限，磁盘缓存基本不增长（增长的是 RAM 侧，引擎自己管） |
| **磁盘余量充足的大盘机器** | 88G 有界层叠上去也不顶满，无感知，不装自动触发也无需手动清 |
| **llama.cpp 路线** | KV 全驻 RAM、无 SSD 溢出通道（见部署方案 §12），磁盘上不涨 KV——代价是 262K 即崩，两害相权 |
| **引擎空闲且缓存已被引擎自己回收** | 2026-12-18 观测到低负载时 `splash-cache-*` 会被引擎收回（T/ 目录变空，机制未深究，标注为观测）；`trim-kv.sh --check` 先看一眼再动手，0G 时脚本本身也会秒退。**但注意第二形态（§二.2）**：引擎自回收只删文件名不关句柄时，空间卡着不回来，这种情况恰恰需要脚本——新版检测层会识别并清掉 |

一句话判据：**只有"小盘 + 静态盘占未留余量 + 1M 长上下文常驻 + 无人值守"四件叠满时才需要它。**

## 五、脚本用法（`deploy/trim-kv.sh`，macOS 专用）

```
bash trim-kv.sh              # 手动：等引擎空闲（最多 600s）再清；忙则跳过不杀（exit 1）
bash trim-kv.sh --force      # 不等空闲直接清（有在飞任务时慎用：超长请求可能被客户端超时）
bash trim-kv.sh --check      # 只报状态（T 目录/缓存大小/数据卷余量），不动任何东西
bash trim-kv.sh --min 40     # 缓存 <40G 不杀引擎直接退出（减少无谓的冷 prefill）
bash trim-kv.sh --auto       # 自动触发专用：三层门（见下），健康时 1s 空转退出
```

- 端口：默认 12346，`SPLASH_PORT=8001 bash trim-kv.sh` 可覆盖（不写死，部署端口随环境变）。
- 数据卷：macOS 固定 `/System/Volumes/Data`；T 目录动态检测（`getconf DARWIN_USER_TEMP_DIR` 优先、lsof 兜底），**换用户/换机器不用改脚本**。
- 三层门（`--auto` 全开，手动默认开空闲门）：
  1. **余量门**：数据卷可用 ≥ `SPLASH_TRIM_MIN_FREE`（默认 40G）→ 直接退出；
  2. **阈值门**：缓存 < `SPLASH_TRIM_MIN_CACHE`（默认 20G）→ 清了也不解困，直接退出；
  3. **空闲门**：`POST /v1/memory/release` 探测，200=空闲（顺手卸权重进准壳态）/409=忙，等 `SPLASH_TRIM_WAIT_MAX`（默认 600s；自动触发任务由 plist 注入 1800s）超时则放弃本轮。
- **检测层（2026-12-19 增）**：有效占用 = `max(T 目录现存 splash-cache-* 大小, 引擎进程持有的已删 cache 句柄大小)`。
  已删句柄用 `LC_ALL=C lsof +L0 -p <engine>` 抓（`+L0`=硬链接 0，即文件名已删；必须 `LC_ALL=C`，
  否则 lsof 输出里的多字节字符会让 BSD awk 报 `towc: multibyte conversion failure`）。
  没有这层，第二形态（§二.2）下脚本会看到"缓存 0G"而永远跳过，空间永久卡死。
- 退出码：0=完成或无需清理；1=忙到超时跳过 / 引擎 180s 未就绪；2=参数或环境错误。

## 六、自动触发配置（"像会话自动压缩上下文那样"的磁盘版）

macOS 没有"磁盘占用到 X% 就回调"的系统级钩子（FSEvents 监听的是文件变化，不是卷余量），
标准做法是 **launchd 周期检查 + 脚本自身门槛**：

```
# 一次性安装（用户终端跑，agent 沙箱在 GUI 域 bootstrap 会 I/O error）：
bash ~/qwen4-35b-a3b/deploy/install-trim-kv-launchd.sh            # 默认用仓内 deploy/trim-kv.sh
bash ~/qwen4-35b-a3b/deploy/install-trim-kv-launchd.sh ~/qwen4-splash/trim-kv.sh   # 指到本地独立脚本
# 调阈值（不改脚本本体）：
SPLASH_TRIM_MIN_FREE=30 SPLASH_TRIM_MIN_CACHE=15 bash .../install-trim-kv-launchd.sh
```

- 注册为 `com.user.splash-trim-kv`，`StartInterval 300`（每 5 分钟；2026-12-19 由 30min 改 5min，见下）。
- 磁盘健康时 1 秒空转（代价≈0）；真紧张时等引擎空闲（`SPLASH_TRIM_WAIT_MAX`，默认 1800s）清一次，引擎 ~15s 自愈。
- 卸载：`launchctl bootout gui/$(id -u)/com.user.splash-trim-kv`。
- 日志：脚本目录旁 `logs/trim-kv.out.log`（每轮一行余量/缓存报告，可 grep 回溯）。
- 调空闲等待（不改脚本本体）：`SPLASH_TRIM_WAIT_MAX=3600 bash .../install-trim-kv-launchd.sh`。

**频率怎么选（2026-12-19 定档：30min → 5min，原因有事故锚点）**：原 30min 档的前提是"缓存只涨不删"，
30 分钟里不会被再次顶满。但 §二.2 第二形态（引擎自回收删文件不关句柄）定档后，暴露一个组合盲区：
**引擎持续忙（跑长任务）时，30min 间隔 + 600s 空闲门永远抓不到空闲窗口**——12-19 上午实测：
缓存 33→79G 一路上涨，自动任务 4 轮全部"引擎一直忙，跳过本轮"，avail 99G→18G，最长 30min 才清一次。
改为 5min 间隔 + 1800s 空闲门后：健康时仍是 1 秒空转（无噪音）；忙时 5min 轮询 + 每轮 30min 等待
形成持续盯梢，引擎一空立即清，最坏盲区 ~5min。阈值按盘容量定不变：
80~100G 盘余量门 40G 即可；盘小（≤256G）可收到 20G 更保守。

## 七、边界与注意

- **只删 `splash-cache-*`**：权重、其他临时文件、用户数据一律不碰。
- **别把 `--max-cache-disk` 砍到 30G**（12-14 实测教训：46 万 token KV≈35G 装不下 → cache=0
  → 全量冷 prefill → TTFT 1114s；80G 下 346s）。盘紧时正确动作是清（本文），不是砍兜底。
- 清理的唯一代价：**下一次长请求付冷 prefill**（与重启电脑后首请求成本相同，不更差）。
  所以 `--min`/阈值门存在的意义就是"不值得杀就别杀"。
- 引擎 1.8.0 无在线清缓存 API（§三），若未来版本加了（如 `/v1/cache/trim` 类端点），
  脚本应优先改调它——届时本说明的"杀引擎"步骤即可退役，只留删文件 + 校验。
- 本说明里标注"观测"的两处（低负载自回收、925K 热停摆线）机制未深究，按观测值用，不据此做容量承诺。

## 八、实测数据存档（本机，2026-12-17~18）

| 时点 | 事件 | 数据 |
|---|---|---|
| 12-17 17:38 | 重启前 | Data 卷 used 875G / avail 12G（99%），swap 15G |
| 12-17 18:29 | 老板重启 | 同卷 used 806G / avail 92G（回收 ~69G） |
| 12-18 20:05 | 用几次模型后 | avail 33G；`splash-cache-*` 共 88.4G（80.6+8.4） |
| 12-18 20:28 | 首次 trim（手杀引擎+删文件） | avail 27G→103G（**+76G**），引擎 15s 就绪，在飞 request 1009 存活 |
| 12-18 21:09 | trim-kv.sh v2 执行 | avail 102G（缓存已被引擎低负载自清为 0G，本次 +0G 属正常） |
| 12-18 深夜 | 引擎跑了 1M 级请求（request 13 / 32 / 33，input ≈1,005K） | 溢写 93G（83.9G+9.2G）进 T/ |
| 12-19 早 | 第二形态现身：T/ 文件名空，引擎仍握 86.8G 已删句柄 | avail 卡 19G；trim-kv 22 轮全因"缓存 0G"跳过（旧检测层盲区） |
| 12-19 09:58 | trim-kv v3（加已删句柄检测层）执行 | avail 19G→99G（**+80G**），引擎 15s 就绪 |
