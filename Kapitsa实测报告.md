# Qwen4-35B-A3B · Kapitsa 引擎 Mac 实测报告（2026-12-08）

> 路径说明：文中 `~/.cache/kapitsa/`、`~/.local/bin/` 等为作者本机目录，读者按自己放置位置替换。
>
> 本报告为独立实测：Kapitsa 起在 8080 测试端口，未挂任何常驻形态、未改动既有 splash（12346）/ sushi（12345）。测时 splash 已 bootout 独占内存（两个 35B 权重不能同时热载）。
> 引擎：`nace-ai/kapitsa` 0.2.45（截至 2026-12-08 观测，用前实查）——Apple Silicon 推理引擎，主打 **KFlash 树形投机解码 + MTP head**（MTP head 已加载，speculative 2 ahead）。
> 权重：`nace-ai/Qwen4-35B-A3B-MLX-4bit`（MLX 4bit，35.35G 含 MTP head + PLE + dflash2），落 `~/.cache/kapitsa/models/`。
> 机器：48GB M5 Pro · macOS · 干净内存态实测（与 splash 基准 `compare-splash-full40-clean.json` 同机同日）。

---

## 0. 结论先行

**Kapitsa 是"中游档"，不是垫底，但够不上换主力。** 实测热速 **79.7 t/s ≈ splash（165.1）的 48%、≈ sushi 常驻（80）打平**，远不满足「同题超主力 splash（165.1）≥15%」判据（需 ≥189，差 2.4×）。并发是**单槽排队死结**（4 路综合 5.2 t/s），与 llama / sushi 同型——35B 上合批红利拿不到。

| 判定 | 结论 |
|---|---|
| 作主力（替代 splash 12346） | ❌ 不满足判据（79.7 < 189），**归档，不上** |
| 作回退/常驻壳 | ❌ 无 0 权重壳形态、速度中游（打平 sushi 常驻），无独占保留价值 |
| 与 Strata 的关系 | 同为 Mac 上测了、同样达不成「超主力 ≥15%」的候选，一并归档 |
| 质量 | Q1–Q4 全对，同权重下与 splash/Strata 同一水平（§3），**不是模型更强，是引擎采样/模板差异** |

**一句话：Mac 上主力照旧 splash；Kapitsa 速度中游（≈sushi 常驻）、并发死结、无壳、无 1M，无独占价值，归档。**

---

## 1. 多方案对照（48GB M5 Pro / Qwen4-35B-A3B，同机同协议）

> 协议：`~/qwen4-splash/splash-bench.py` 同题 bench（Q1–Q4 质量 + 热速 512×3 + 4 路并发 + 32K 冷 prefill + 缓存重开），换引擎也测同一套，横向可比。
> 数据文件：本仓 `bench-results/compare-kapitsa-qwen4.json`（Kapitsa）对照 `compare-splash-full40-clean.json`（splash 基准，`~/qwen4-splash/`）。

| 指标 | splash（基准） | llama | sushi 壳 | Strata-Mac | **Kapitsa** |
|---|---|---|---|---|---|
| **热速中位 t/s** | **165.1** | 56 | 常驻 80 / 壳 38–49 | 59.0（垫底） | **79.7**（79.7/76.9/83.2） |
| **32K 冷 prefill** | 2091 t/s | ~772 t/s | 未测 | 1279 t/s | **795 t/s**（24.76s） |
| **缓存重开 32K** | 171 ms | — | — | 344 ms | **229 ms** |
| **4 路并发综合** | **62–70 t/s**（真合批） | 无（单槽） | 钳回 1（死结） | 8.1（死结） | **5.2（单槽死结）** |
| **上下文** | 原生 1M | 196K 稳 / 262K 崩 | 384K 定档 / 1M 贴地 | 131K（未压 1M） | **128K**（本机 `--ctx 131072`） |
| **推测解码** | DFlash2 | MTP | MTP | MTP spec 2 | MTP head（speculative 2 ahead） |
| **权重 / 磁盘** | 30G + 0.8G draft | 37G | 57G | 48G | **35.35G（MLX 4bit 含 MTP+PLE+dflash2）** |

**Kapitsa 的判读**：
1. **热速 79.7 t/s ≈ sushi 常驻档（80），不是 Strata（59.0）那种垫底**——它卡在"中游"：比 llama（56）、sushi 壳 on-demand（38–49）、Strata（59）都快，但只有 splash（165.1）的 48%。KFlash 树形投机（MTP head 2 ahead）的官方宣传"3.5× llama.cpp"在本机没兑现成对 splash 的领先。
2. **并发死结同病复发**：4 路综合 5.2 t/s（比 Strata 的 8.1 还低），与 llama/sushi「35B 单槽 N>1 钳回 1」同型——**Mac 上 35B 合批红利拿不到，只有 splash 的 4 路真合批是例外**。
3. **无 0 权重壳、无 1M 上下文**：常驻就吃 35G 权重（两个 35B 不能同时热载）；本机起在 128K，没压 1M（splash 1M 是独占卖点，Kapitsa 无对应优势去追）。

**一个诚实的亮点**：Q1–Q4 全对，长输出题（Q3 网关架构 1233 tok）出结构化 markdown 表格，质量与 splash/Strata 同一水平——但两边跑的是同一套 Qwen4 权重，差异来自引擎侧采样/模板，**不是"Kapitsa 模型更强"**。

---

## 2. Kapitsa 实测数据（`compare-kapitsa-qwen4.json`，2026-12-08）

### 2.1 质量 4 题（Q1–Q4，与 splash/llama/Strata 同题协议）

| 题 | 耗时 | token | t/s | 结果 |
|---|---|---|---|---|
| Q1 质数筛 | 2.8s | 167 | 59.7 | 标准埃氏筛 ✅ |
| Q2 FastAPI | 7.1s | 596 | 84.0 | 完整 FastAPI ✅（含类型注解 / CORS） |
| Q3 网关架构 | 24.4s | 1233 | 50.5 | 模块划分 ✅（markdown 表格，比 splash 同题更结构化） |
| Q4 深层取值 | 4.2s | 341 | 80.5 | get_nested ✅（dict 键 + list 下标） |

**质量没输（全对），t/s 波动 50.5–84.0**——短输出题（Q1/Q4）80+，长输出题（Q3 1233 tok）掉到 50.5。对照 splash 同题 t/s 稳定在 106–219。**短快长慢，是热速 79.7 的逐题体现。**

### 2.2 速度锚点

- **热速 512×3**：79.7 / 76.9 / 83.2 → **中位 79.7 t/s**。
- **32K 冷 prefill 795 t/s / 24.76s**（splash 同项 2091 t/s，差 2.6×）。
- **缓存重开 229 ms**（splash 171 ms，差 ~1.3×，仍可用；比 Strata 344 ms 好）。
- **4 路并发综合 5.2 t/s**（单槽排队死结，合批红利吃不到，同 llama/sushi）。

### 2.3 配置与启动（Mac 侧，留档备用）

```bash
# 引擎：bash kapitsa-install.sh --prefix ~/.local/bin（无需编译器 / sudo；不碰 splash）
# 权重：kapitsa pull nace-ai/Qwen4-35B-A3B-MLX-4bit（35.35G MLX 4bit，含 MTP head + PLE + dflash2）
#   ⚠️ 默认 `kapitsa pull 35b` 拉的是 Qwen3.6（alias 35b=qwen3.6-35b-a3b），不是 Qwen4！
#   要跑 Qwen4 必须显式拉 nace-ai/Qwen4-35B-A3B-MLX-4bit（0.2.45 里 Qwen4 还不是内置 alias）。
# 起法（OpenAI 兼容，8080；--private 只听 127.0.0.1）：
HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 kapitsa serve \
  --model nace-ai/Qwen4-35B-A3B-MLX-4bit \
  --model-id qwen4-kapitsa --port 8080 --private --ctx 131072
#   ⚠️ 每次启动默认联网拉 HF 文件清单；网络不通会卡死在 "Fetching the file list"。
#   权重已在本地时加 HF_HUB_OFFLINE=1 离线起（或 --model 直接指本地文件夹）。
```

**注意**：35.35G 权重与 splash 30G **不能同时热载**（48G 机），测 Kapitsa 时 splash 已 bootout。本机 0.2.45 起的是「常驻前台 + idle-unload」形态，无 splash 那种极致 0 权重壳。

---

## 3. 诚实标注（读数据前必看）

1. **「3.5× llama.cpp」没兑现**：Kapitsa 官方宣传 KFlash 树形投机"快 llama.cpp 最多 3.5×"。本机 llama 该态 56 t/s、Kapitsa 79.7 t/s，比值 ~1.4×，**没到 3.5×**——投机解码的收益上限受"模型接受率 + 显存带宽"钳制，本机 4bit 权重带宽不是瓶颈时树形投机红利有限。引用官方倍数前先查它的数据是哪种硬件/哪种权重。
2. **Qwen4 在 0.2.45 里还不是内置模型名**：内置 alias 到 Qwen3.6 / Qwen3.8-flash-next 为止，Qwen4 属"2026/12 新加入"能力，必须显式拉 `nace-ai/Qwen4-35B-A3B-MLX-4bit`（官方自己转的 MLX 4bit），**不能直接喂 splash 的 `mlx-community` 权重**（tensor 布局不同，缺 `attn_hyper_connection.block_inject_weight` 会 fatal）。截至 0.2.45，用前实查 Qwen4 是否进了内置 alias。
3. **上下文没压 1M**：本机起在 128K（`--ctx 131072`），没测 1M 上限（splash 1M 是 splash 独占卖点，Kapitsa Mac 侧无对应优势去追）。要超长上下文 → 照旧走 splash。
4. **质量差异的归因**：Q3 比 splash 工整（结构化表格）是「同权重 + 不同引擎采样/模板」，不是「Kapitsa 模型更强」。别把引擎侧差异读成模型侧增益。
5. **并发 5.2 是排队死结真实现象**，非测量噪声——35B 上单槽 N>1 钳回 1，与 llama/sushi 同型。

---

## 4. 选型结论与路线取舍

| 选项 | 动作 | 收益 | 风险/代价 |
|---|---|---|---|
| **A 上 Kapitsa 作主力** | 删 splash、挂 Kapitsa 8080 launchd | 无——热速只有 splash 48%、并发死结、无 1M、无壳 | 全面劣于 splash，无保留价值 |
| **B 共存（Kapitsa 试验位）** | 留 8080、splash 仍主力 | 可继续观察 Kapitsa 质量 | 35G 权重与 splash 30G 不能同时热载，Kapitsa 一被打到就抢 splash 内存 |
| **C 归档（本报告推荐）** | 删 35G 权重、留本文档 + bench JSON | 主力 splash 不动、省 35G 盘 | 无——Kapitsa 在 Mac 无独占价值 |

**我的建议**：**C 归档**。判据是「同题超主力 splash ≥15%」——Kapitsa 79.7 连 sushi 常驻 80 打平行都没超，离 189（165.1×1.15）差 2.4×，不满足。它和 Strata 是同一类结论：**Mac 上测了、都达不成「超主力 ≥15%」，都归档**。回滚保险照旧用 sushi 壳（0 权重 + 3s 重载），**不用留 35G 的 Kapitsa 当保险**。

**触发重测的条件（别现在动手）**：
- Kapitsa 官方把 Qwen4 列进内置模型 alias 且给出 Apple Silicon 上的"超 splash"实测数据（现在 0.2.45 要显式拉官方转的 MLX 4bit）；
- 或本机升级到 ≥64G，Kapitsa 的树形投机 + 常驻壳形态真能同时吃下「权重 + splash 主力」两路；
- 在此之前 **归档**，主力照旧 splash。

**防折腾停止规则（本文档配套，跨方案通用）**：测试预算用完即停、胜出定档跑满 2 周、新引擎须同题超主力 ≥15% 且 2 周稳定才定档。Strata 已归档（§13），**Kapitsa 是停止规则列名的"剩余试验预算 1 个"，本次用完即停**——本仓候选引擎已实测归档完毕，别无脑再试下一套。

---

## 附：本次落盘文件
- `bench-results/compare-kapitsa-qwen4.json` —— Kapitsa 全套 bench（Q1–Q4 + 热速 + 并发 + 32K prefill + 缓存重开），`~/qwen4-splash/bench-results/` 持久化
- `~/.local/bin/kapitsa` —— 引擎 0.2.45（`bash kapitsa-install.sh --prefix ~/.local/bin` 安装，留档备用）
- `~/.cache/kapitsa/models/nace-ai--Qwen4-35B-A3B-MLX-4bit` —— 35.35G 权重链（**建议删，见 §4 归档**；重测走 HF 重下 `nace-ai/Qwen4-35B-A3B-MLX-4bit`）
- `~/qwen4-splash/bench-results/compare-splash-full40-clean.json` —— 对照基准（splash 165.1）
