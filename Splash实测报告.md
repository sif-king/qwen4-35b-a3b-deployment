# Qwen4-35B-A3B · splash 引擎实测报告（2026-12-07）

> ⚠️ **本文是 2026-12-07 的实测快照（历史记录，数值保留原样不改）。**
> **现行生产配置**：`--idle-release` **600s**（原实测 30/300 档）、`--max-cache-disk` **80G**（保持原值）。
> ⚠️ 2026-12-14 曾误降 30G 一天后回滚：46 万 token KV≈35G>30G → cache=0 → TTFT 1114s（80G 时 346s）。**别砍这个兜底。**
> 现行配置以本机避坑规范 + `部署与验证方案.md` 为准。


> 路径说明：文中 `~/qwen4-splash/`、`~/qwen4-sushi/`、`~/qwen4-35b-a3b/` 均为作者本机目录，读者按自己克隆/放置位置替换；`~/.workbuddy/` 为 WorkBuddy 助手配置目录（公开产品）。

> 本报告为独立实测：splash 起在 8001 测试端口，未挂任何常驻形态、未改动既有 sushi 壳（12345）的配置。是否替换现有路线，见 §5 选型结论。
> 引擎：`incoai/splash` 1.7.7（开源 Metal + DFlash2 推测解码，围绕 Qwen4 特化；1.7.6+ 才支持 Qwen4-35B-A3B）。
> 权重：`mlx-community/Qwen4-35B-A3B-4bit`（30G/7 片，魔搭国内源下）+ `RadixArk/Qwen4-35B-A3B-Dflash2`（790MB draft）。
> **⚠️ 本报告为 12-07 历史实测，权重仍指原版 4bit + RadixArk draft。** 本机主力已于 12-10 切到 `unsloth/Qwen4-35B-A3B-MLX-4bit`（校准版 33G）+ `Qwen4-35B-A3B-Dflash2-inco`（见《部署与验证方案》§12.4）；原版 KLD 高、易复读，**新部署请下校准版**，本报告数据勿当作"当前推荐权重"。
> 机器：48GB M5 Pro · macOS 27.2.1 · 本次在**受限内存态**下测（Metal 焊死 ~24G + swap 21G，前几轮 OOM 残留），详见§5 诚实标注。

---

## 0. 结论先行

**splash 在"上下文上限 + 真·多路合批 + 开箱省心"三点上优于 llama，速度满配也稳压；它不是"又一个通用引擎"，而是"为 Qwen4 特化、能吃 1M 上下文"的更优主力。是否替换现有 llama/sushi，取决于是否需要 splash 没有的"0 权重常驻壳"形态。**

| 能否替代现有路线 | 判定 |
|---|---|
| 替代 **llama**（MTP 56 t/s / 262K 崩 / 无并发） | ✅ 全面可替代，且上下文 + 并发是质的提升 |
| 替代 **sushi**（常驻 80 / 壳 on-demand 38-49 / 并发钳回 1） | ✅ 性能与上下文可替代，**但丢"0 权重常驻壳"形态**（需另定常驻方案） |

---

## 1. 三方对照（48GB M5 Pro / Qwen4-35B-A3B）

> 干净满配 = 重启清掉 Metal 焊死+swap 后、40G 预算实测（`compare-splash-full40-clean.json`）。受限档 = 重启前 swap 满时的地板值，作鲁棒性对照。

| 指标 | llama（MTP） | sushi | **splash 干净满配（重启后）** | splash 受限档（地板对照） | 官方满配预期 |
|---|---|---|---|---|---|
| **热速 t/s** | 56 | 常驻 80 / 壳 38–49 | **165.1（中位）** | 72 | **174**（MLX4bit） |
| **4 路合批** | 无（单槽） | **钳回 1（无解）** | **~65 综合**（62–67） | 6.5 综合 | — |
| **上下文上限** | **131K 稳 / 262K 崩** | 384K / 512K / 1M贴地 | **256K / 1M 全开** | 262K 起得来 | 原生 **1M** |
| **冷启** | 2.5–3.7s | 壳 3s | **6s** | 3–15s | — |
| **32K 缓存重开** | — | — | **171ms** | 379ms | 123ms |
| **32K 冷 prefill** | — | — | **2091 t/s** | 1648 t/s | 2706 t/s |
| **loop 档速度** | — | loop2 **8–16 t/s**（掉 80–90%） | **t2 147.7 / t3 133.1**（掉 ~10–19%） | — | 官方 M5Max：t2 178 / t3 137 |
| **常驻待机** | router 壳 | **0 权重壳 + 3s 重载 ✅** | `--idle-release` 卸权重，**重载 ~4s、卸后常驻 ~4G** | 同 | — |
| **推测解码** | MTP | MTP | DFlash2 | DFlash2 | — |

**splash 实打实赢的 5 点**
1. **上下文**：llama 262K 直接 Metal OOM；splash 256K/1M 全开，300K/500K 长 prompt 仍稳出正文（§3）。
2. **真·合批**：sushi 那条"`--max-concurrent` N>1 全钳回 1、多会话只能排队"的死结，splash 用 `--max-concurrent-requests` 真合批解掉（干净满配 4 路 ~65 综合 t/s）。这正对应"不切 vllm-metal 的两个顾虑（丢 1M、丢 MTP）"——splash 两者都保住。
3. **速度**：干净满配 165.1 t/s，命中官方 174 基准 95%；超 llama 56 约 2.9×、超 sushi 壳 on-demand 38–49。
4. **loop 档速度（本次补测坐实）**：开 loop 后 splash 只掉 ~10–19%（t2 147.7 / t3 133.1），**sushi loop2 掉 80–90%（80→8–16 t/s）**——loop 档 splash 比 sushi 快 **9–18×**；且 loop 不降智（t2/t3 各题加预算后正文完整）。这是 splash loop 真正"吊打"的硬数据。
5. **质量不降 + 对内存压力鲁棒**：Q1–Q4 全对（llama 该题为空回复）；干净态 vs 受限态热速只差 ~3%，靠 SSD 溢出兜底，**不像 llama 内存一紧就 OOM**。

**splash 没做到的 1 点（已被 §2c 弱化）**
- **常驻壳形态**：sushi 那个"0 权重独立壳 + 3s 就绪"的极致形态 splash 没有——但 splash 用 `--idle-release` 挂 launchd 能做到**等价 9 成**（卸权重后重载 ~4s、常驻 ~4G vs 壳的 0G + 3s）。**差距就是"多占 4G + 慢 1s"，换来 1M + 合批 + 165 t/s**——48G 机器上这 4G 不构成约束（§2c idle-release 实测）。

---

## 2. splash 满配档实测（40G 预算 / 131K 窗口）

### 2a. 干净满配（重启清内存态后，2026-12-07 13:49，`compare-splash-full40-clean.json`）
冷启 **6s**。质量 4 题全对（同 bench-compare.py 的 Q1–Q4）：
| 题 | 耗时 | token | t/s | 正文 |
|---|---|---|---|---|
| Q1 质数筛 | 0.5s | 117 | 219 | 标准埃氏筛 ✅ |
| Q2 FastAPI | 4.0s | 654 | 165 | 完整 FastAPI ✅ |
| Q3 网关架构 | 9.7s | 1030 | 106 | 模块表 + 流式重试边界 ✅（llama 此题为空） |
| Q4 深层取值 | 4.1s | 652 | 160 | get_nested + 用例 ✅ |

- **热速中位 165.1 t/s**（3 次 158.4/165.1/165.1，命中官方 174 基准 95%）
- **4 路合批 62.4 综合 t/s**（单路均 15.6；受限档 67.2，两态在噪声内持平）
- **32K 冷 prefill 2091 t/s、缓存重开 171ms**（官方 123ms，已八成）

### 2b. 受限档（重启前 swap 满，作鲁棒性对照，`compare-splash-full40.json`）
热速中位 159.6、4 路合批 67.2、32K prefill 1978、缓存重开 161。

**鲁棒性结论**：干净 vs 受限两态，热速只差 ~3%（165 vs 159）、合批/缓存持平——splash 靠 `--max-cache-disk` SSD 溢出兜底，**内存紧也稳**，这是它比 llama（内存一紧就 Metal OOM）更稳的隐藏优势。

数据文件：`bench-results/compare-splash-full40-clean.json`（干净）+ `compare-splash-full40.json`（受限）

### 2c. loop 档实测（2026-12-07 14:35–14:39，`compare-splash-loop-t2.json` + `compare-splash-loop-t3.json`）

**⚠️ 先校准"loop 完爆"的前提**：loop 不是 splash 的独占能力——sushi 也有 loop2，**两边都掉速，差别在掉多少**。本次 adapter 来源 `sliderforthewin/Looped-Qwen4-35B-A3B` 的 `mlx/default_t2|t3`（各 24MB，loop 中间层 12–27 共 16 层重跑 2/3 遍）。

| 指标 | **splash 无 loop（§2a）** | **splash loop-t2** | **splash loop-t3** | **sushi 无 loop（常驻热）** | **sushi loop2** |
|---|---|---|---|---|---|
| 热速中位 t/s | **165.1** | **147.7**（141.7/147.7/162.4） | **133.1**（113.3/139.8/133.1） | 80 | **8–16** |
| 开 loop 掉速幅度 | — | **~10%** | ~19% | — | **~80–90%** |
| Q3 网关架构（加预算重跑） | 1030tok 完整 | 1740tok/1018字 正文完整 ✅ | 1486tok/1453字 正文完整 ✅ | 正常 | 1244tok 完整（248s，5.0 t/s） |

**关键发现（"完爆"坐实的那半）**：
- **splash 开 loop 几乎不掉速**（t2 147.7 vs 无 loop 165.1，只掉 10%；官方 bench 也自洽：无 loop 236→t2 178→t3 137，M5 Max 口径），**sushi 开 loop 掉 80–90%**（80→8–16 t/s）。loop 档 splash 比 sushi 快 **9–18×**。这是 splash loop 真正吊打 sushi loop 的硬数据。
- **loop 不降智**：t2/t3 各题正文加预算后全完整（初跑部分题正文 0 字是 `max_tokens` 被 reasoning 吃光的已知假象，重跑坐实）；官方 commit 基准"identity-gate adapter 三遍与基线贪心输出逐字一致"同向印证。
- **诚实标注**：① 两引擎 loop 质量增益幅度**未做同题 A/B**（本次比的是"开 loop 后的速度 + 正文完整性"，sushi loop2 的 4 题数据在 `~/qwen4-sushi/bench-results/compare-sushi-loop2.json`）；② loop 掉速比例两引擎不同（splash ~10% vs sushi ~85%），说明 splash 的 loop 实现（中间层重跑 + DFlash2 桥接 + Metal 定制内核）比 sushi 的通用 loop 高效得多，**这是 splash 架构优势，不是"loop 本身更快"**。

**idle-release 常驻形态实测（回应"要不要壳"，2026-12-07 14:45）**：
`--idle-release 30` 起 splash：热态 Metal wired ~41.8G（40G 预算+系统）→ **30s 无请求后自动 unbind 权重，free% 从 ~13% 回 81%**（wired 降到 ~4.3G 基线，比 sushi 壳的 0 权重略高——splash 卸的是 Metal 权重，进程仍常驻占 ~4G）→ 再发请求 **4s 重载+首响应**（含 prefill，纯重载 ~3s，与冷启 6s 同量级）。
**结论：splash `--idle-release` 挂 launchd = "准壳"形态**，常驻占用 ~4G（非 0 权重）、重载 4s（比 sushi 壳 3s 略慢一档）。与 sushi 壳"真 0 权重 + 3s"相比：**多占 ~4G、慢 1s，但换来 1M 上下文 + 4 路合批 + 165 t/s 热速**——48G 机器 4G 常驻占用不构成约束。

数据文件：`bench-results/compare-splash-loop-t2.json` + `compare-splash-loop-t3.json`（`~/qwen4-splash/`）

---

## 3. 上下文证明（splash 对 llama 最硬的差异）

对照 llama 锚点「131K 稳 / 262K 崩」。splash 在 256K 窗口 + 1M 窗口实测：

| 档位 | 实际喂 token | 受限态 prefill | 干净态 prefill | 是否稳出正文 |
|---|---|---|---|---|
| 131K 档 | 122,138 | 57.0s | — | ✅ 出正文 |
| 200K 档 | 186,356 | 34.0s | — | ✅ 出正文 |
| 250K 档（贴 256K 顶） | 232,940 | 25.7s | — | ✅ 出正文 |
| **300K（超 256K 窗口，进 1M 档）** | 279,524 | 18.7s ⚠️ | **141.9s（冷）** | ✅ 出正文 |
| **500K（1M 档中段）** | 465,860 | 114s | 116.8s ⚠️（命中 60% 前缀缓存，见本节末注） | ✅ 出正文 |

**结论**：splash 在 1M 窗口下喂 300K/500K token 仍稳出正文（**顶格 1M 未实测**，500K 是本文测过的最高档）——这是 llama（262K 即 Metal OOM）**完全进不去的区**。

**⚠️ 300K 冷 prefill 修正（重要，别拿 18.7s 吹）**：受限态那次的 18.7s 是**前缀缓存命中假象**（我刚喂过 250K，300K 命中了 250K 的短前缀，只有增量走真 prefill）。**干净态全新 session、无前缀可命中的冷 prefill，300K 实际要 141.9s**（≈2000 t/s，与 32K 冷 prefill 2091 t/s 自洽）。也就是说：**1M 窗口的超长 prefill 是一次性"读超长材料"的固定成本（300K 冷要 ~2.4 分钟），不是 decode 速度**；一旦喂过一次，同前缀的后续请求缓存重开只要几百 ms。"1M 值不值"要看场景是"一次性读超长"还是"反复挖同一份长材料"。

**⚠️ 本节数字的三条口径（对原始日志 `splash-ctx1m-clean.log` 复核后补，别把"稳出正文"读成"没有代价"）**：

1. **500K 档 prefill 命中 60% 前缀缓存**：原始日志 request 2 为 `input 465,860 · cached 279,488 · reuse ended: prompt parts from the cache at 279,488`——500K 档在 300K 档之后顺序跑，复用了其 60% 前缀，真正新增 prefill 只有 ~186K（115.5s ≈ 1616 t/s 增量）。**真冷 500K prefill 未实测**；要冷读一份全新 500K 材料，时间要按比 116.8s 更长的预算。
2. **长上下文 decode 明显下降**：同两条请求的 decode 速率——300K 档 ~57 tok/s（仅出 4 token，微样本、方向参考）、500K 档 **~80 tok/s**（出 64 token）——对比短上下文 165 t/s 掉到约 1/2–1/3。引擎把长请求的 KV 放 SSD 缓存（启动日志原文 "Long requests keep their KV on the SSD cache"），decode 要读盘是下降方向之一。**"稳出正文" = prefill 不 OOM + 正文完整生成，≠ 和短上下文一样快**。
3. **llama 的 262K 崩溃点已被覆盖**：本表 300K 档（喂 279,524 tok）已越过 llama 的 262K 崩溃点且稳出正文——262K 这一档无需单独再测。

---

## 4. 诚实标注（读数据前必看，避免误读）

> **2026-12-07 13:49 已重启清内存态、满配 40G 复测完成**（`compare-splash-full40-clean.json` + `probe-1m-clean.log`）。下面 1–3 条是"当时受限态测的时候"的注意事项，**现在已按干净态修正**，保留在此是为了说明数据怎么来的。

1. **满配两档对照（受限 → 干净）**：初测在受限内存态（Metal 焊死 ~24G + swap 21G）拿到热速 159.6 t/s；**重启清内存态后干净满配 165.1 t/s**，两态只差 ~3%（splash 靠 `--max-cache-disk` SSD 溢出兜底，鲁棒性比 llama 强——这是"对内存压力鲁棒"这一赢点的实测依据）。
2. **prefill 数字含 prefix cache 命中，§3 已修正**：受限态那组"越长越快"（2143→5489→9066→300K 反而降到 18.7s）是喂重复串时命中短前缀、只有增量走真 prefill，**反向证明前缀缓存在工作，但不是冷 prefill 吞吐**。§3 已把 300K 冷 prefill 修正为 **141.9s**（干净态全新 session、无前缀可命中），别拿 18.7s 当冷 prefill 速度用。
3. **4 路合批两态持平**：受限态 67.2 综合 t/s、干净态 62.4 综合 t/s，差距在噪声范围内，**不是"干净态会更高"的方向**（之前 §4.3 猜"干净内存态满配合批会更高"，实测两态持平，按实际数据走）。
4. **splash 只吃支持矩阵内的模型**（§6 决策树详述），别默认它能替代所有引擎。

---

## 5. 选型结论与路线取舍

| 选项 | 动作 | 收益 | 风险/代价 |
|---|---|---|---|
| **A 全替换（splash 常驻 + 删 sushi 壳）** | splash `--idle-release 300` 挂 launchd → 删 `com.user.sushi-12345` launchd → 12345 让给 splash | 一套引擎管到底：1M + 4 路合批 + 165 t/s + loop 148 t/s；无两套权重错峰切 | 常驻占用 ~4G（vs 壳 0）；冷重载 4s（vs 壳 3s）；sushi 侧 loop2/stock 档全没 |
| **B 共存（splash 管重活·长上下文·并发，sushi 壳留作 0 权重待机）** | 各挂各的 launchd；用 splash 时手动卸 sushi 壳（反之亦然） | 两头好处：要极致省内存切 sushi 壳（0 常驻），要 1M/合批/loop 切 splash | 手动切（48G 装不下两份 35B 热载）；切时冷载 ~4s |
| **C 维持候选** | splash 留着，12345 继续 sushi 壳，想切再上 | 零风险 | 吃不到 1M + 合批 + loop 红利 |

**sushi 壳还剩什么优势（loop/idle-release 实测后重估，2026-12-07）**：
- ① **0 权重常驻**（free 85%+） vs splash `--idle-release` 卸后 ~4G（free 81%）——差 4G，**48G 机器不构成约束**；
- ② **重载 3s vs 4s**——差 1s，**无实际感知**；
- ③ **sushi 侧 loop2/stock 质量数据全在**（`~/qwen4-sushi/bench-results/` 4 套）——但这些数据 splash 侧等价或更优（本次 loop 4 题全完整、热速高 9–18×），**留着只为"万一 splash 出 bug 回滚"的保险**；
- ④ **sushi 壳 launchd 已跑稳 4 天**（`com.user.sushi-12345` 稳定托管）——工程稳定性上 sushi 壳是"已验证资产"，splash launchd 还没上。

**我的建议**：**B（共存）**，理由不是"splash 没完爆 sushi"，而是**工程纪律**——sushi 壳 0 常驻 + 已稳跑 4 天，留着当"回滚保险 + 极致省内存档"，splash 挂 launchd 管主力；两者错峰用（`unload-qwen4.sh` 卸壳再切 splash，反之亦然）。**"A 全替换"不是性能问题（splash 实测确实完爆），是"删掉一个已跑稳 4 天的 launchd 常驻壳、换上一个还没挂的"——这个代价值得等 splash launchd 跑稳一周后再删 sushi 壳**，不是现在删。

**需决策的三项**：① B 共存还是 A 全替换；② splash launchd 用什么端口；③ `models.json` 指向何时切（建议 launchd 挂稳后再切，避免断服务）。

**选型决策（2026-12-07）**：① **B 共存**——先用 splash 效果，确实好用再删 sushi；② **端口 = 新建 12346 给 splash（不抢 12345）**——实测 12346 空着，两引擎各占各端口并行共存；未来删 sushi（12345）后 splash 的 12346 归属不变、继续正常用；③ `models.json` 切换 SOP 见《部署与验证方案》§12.5（先挂 splash launchd 跑稳 ≥1 天 → models.json 先加不删 sushi 条目 → 切默认指向 12346 → 跑稳 1–2 周再删 sushi + 移除其条目）。

---

## 6. 附带回答：其他模型还能不能套"splash + 本地流水线"？

**分两层，别混：**

**① splash 引擎本身——不能对所有模型套用。**
splash 是"围绕单个模型特化"的引擎：每个模型要**专用 Metal 内核 + 训练好的 DFlash2 draft + 定制内存计划**，缺一就不发挥。它当前支持矩阵有限（Qwen 家族为主：Qwen4-35B-A3B / Qwen3.8-27B / Qwen3.6-35B-A3B / Ornith-122B / Flash-Next / Flint / Inkling-2-Mini，官方后续会扩）。**判断某模型能不能走 splash，就一句话判据：它在不在这个支持矩阵里 + 有没有配好的 DFlash2 draft——两者缺一不可。** MiniMax H3、非 Qwen 模型等，splash 不认，仍得回 llama / sushi / MLX。

**② "本地部署抽象出的流水线"——可复用，跟模型无关。**
这套是通用方法论，换模型换源即可：
1. **权重走国内源**（魔搭 `modelscope download`，~13MB/s；HF 直连国内龟速，走本地代理要 16h）——**这条是省 200× 时间的大头**；
2. **引擎/小文件走本地代理（端口按各自环境）+ 循环断点续传**（GitHub release 的 SSL 会抖，裸拉必挂，要 `-C -` + retry 循环兜）；
3. **本地 `--model-dir` + `--draft-model` 离线起**，`--port` 避开既有服务；
4. **沙箱坑：`&` 起的进程会被撕** → 服务本身做"被追踪后台任务"常驻；
5. **内存态先量化**（`vm_stat wired` + `memory_pressure` + `swap`）再定 `--max-memory`，紧就 `--max-cache-disk` 走 SSD 溢出；
6. **bench 指标对齐**（4 质量题 + 热速×3 + N 路合批 + 缓存重开 TTFT + 上下文 sweep），换引擎也测同一套，才能横向比。

**一句话**：**流水线（选源 + 引擎 + 常驻壳 + 对齐 bench）是资产，可跨模型复用；splash 只是这条流水线上的"引擎"之一，只吃它支持矩阵 + 有 draft 的模型。**

### 6.1 引擎优先级决策树（回应"splash→sushi→llama→ollama"那个排序）

"`splash→sushi→llama→ollama`"这个排序的**大方向对**——性能强度上 splash（支持矩阵内）> sushi > llama > ollama，这是实测坐实的。但它藏了一个会被一句话反驳的漏洞：

> **反驳点**：把 splash 放"第一优先"，隐含前提是"这个模型 splash 认"。如果不先查支持矩阵就无脑开 splash，MiniMax H3 / 任何非 Qwen 模型上来就 400，**先走一步错的路再退回来，比直接走对路更慢**。

**校正归因**：引擎该不该优先，取决于**"这个模型在不在 splash 支持矩阵 + 有没有配套 DFlash2 draft"这个二值判断**，不是"引擎品牌"的固定顺序。splash 不是"更强的通用引擎"，是"为特定模型特化的引擎"——判断依据是**模型**，不是引擎本身。

**更硬的版（可直接照做的决策树）**：

```
第 0 步（唯一入口，先看模型）：
  这个模型在 splash 支持矩阵里吗？（Qwen 家族为主，见 §6① 那份名单）
  且有配套的 DFlash2 draft 吗？（RadixArk 等，缺一即失败）

  ┌─ 两者都满足 ──► 走 splash（Qwen4 就是这一档，本次 165.1 t/s / 1M / 4 路合批）
  │                收益最大，开箱省心
  └─ 任一不满足 ─► 进第 1 步（按量化格式支持度分流）

第 1 步：这个模型的权重是 GGUF 吗？
  ┌─ GGUF + 内存够（sushi 壳 38–49 t/s 档能带动）
  │   ─► 优先 sushi（唯一不可替代价值＝0 权重常驻壳、on-demand 载模型、idle-evict）
  │       —— "优先考虑 sushi 的效果"这条判据对
  └─ GGUF + 内存小带不动 sushi / 或需要超大上下文窗口
      ─► llama（Metal 通用兜底；但 262K 即 OOM、无并发合批，是下限档）

第 2 步（最后兜底）：上面都不方便（非 GGUF、要开箱即用、不想自己管常驻）
  ─► ollama（最通用最省心，但性能下限，量化档位粗）
```

**落到本次 Qwen4**：第 0 步两个条件都满足（在矩阵内 + RadixArk draft 有）→ **走 splash，正确**。"优先考虑 splash"这个结论，**对 Qwen4 家族成立**；把它推广成"以后所有模型都先试 splash"就过头了——正确说法是"**先查 splash 支不支持，支持就走 splash，不支持再按量化格式走 sushi/llama，最后 ollama 兜底**"。

---

## 附：本次落盘文件（`~/qwen4-splash/`）
- `bench-results/compare-splash-full40.json` —— 满配核心数据（热速/合批/缓存/质量4题）
- `bench-results/compare-splash-q4.json` —— 受限 16G 地板档数据
- `probe-1m.log` —— 300K/500K 超长上下文证明
- `splash-bench.py` / `conc2.py` / `splash-ctx-sweep.sh` / `start-splash.sh` —— 可复跑的 bench 脚本
- `weights/Qwen4-35B-A3B-4bit/`（30G）+ `weights/Qwen4-35B-A3B-Dflash2/`（790MB）—— 本地权重 + draft
- `splash-bin/splash-1.7.7-arm64-macos26/` + `bin/splash`（shim）—— 引擎本体
