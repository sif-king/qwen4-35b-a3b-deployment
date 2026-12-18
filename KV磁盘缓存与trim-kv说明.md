# KV 磁盘缓存与 trim-kv：为什么本地模型会把盘撑满、以及不用重启的清法

> 2026-12-18 定档。配套可执行物：`deploy/trim-kv.sh`（清理脚本）、`deploy/install-trim-kv-launchd.sh`（自动触发安装）。
> 现象、数据、机制全部来自 2026-12-17~18 本机（48G M5 Pro + splash 1.8.0 + Qwen4-35B 1M 档）实测定档，非推测。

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
| **引擎空闲且缓存已被引擎自己回收** | 2026-12-18 观测到低负载时 `splash-cache-*` 会被引擎收回（T/ 目录变空，机制未深究，标注为观测）；`trim-kv.sh --check` 先看一眼再动手，0G 时脚本本身也会秒退 |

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
  3. **空闲门**：`POST /v1/memory/release` 探测，200=空闲（顺手卸权重进准壳态）/409=忙，等 600s 超时则放弃本轮。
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

- 注册为 `com.user.splash-trim-kv`，`StartInterval 1800`（每 30 分钟）。
- 磁盘健康时每 30 分钟一次 1 秒空转（代价≈0）；真紧张时等引擎空闲清一次，引擎 ~15s 自愈。
- 卸载：`launchctl bootout gui/$(id -u)/com.user.splash-trim-kv`。
- 日志：脚本目录旁 `logs/trim-kv.out.log`（每轮一行余量/缓存报告，可 grep 回溯）。

**频率怎么选**：30min 是"体感无感 vs 及时解困"的默认档；你的 88G 层是"用一阵才长满"，
10 分钟内不会被再次顶满，更密（如 5min）没有收益只有噪音。阈值按盘容量定：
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
