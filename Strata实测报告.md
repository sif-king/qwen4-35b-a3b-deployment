# Qwen4-35B-A3B · Strata 引擎 Mac 实测报告（2026-12-08）

> 路径说明：文中 `~/.local/share/strata/` 等为作者本机目录，读者按自己放置位置替换。
>
> 本报告为独立实测：Strata 起在 8080 测试端口，未挂任何常驻形态、未改动既有 splash（12346）/ sushi（12345）。
> 引擎：`Niko1221/Strata` 0.2.28（MIT；Mac 侧 terminal 0.1.75.2）——**分层专家加载 + MTP 草稿投机 + KV 流式**。
> 权重：HF `strata-engine/Qwen4-35B-A3B-Strata`（Ultra 28.08G + PLE-Q4 11.52G + MTP 0.38G + Loop 0.15G + Vision 0.89G，共 ~48G）。
> 机器：48GB M5 Pro · macOS 27.2.1 · 干净内存态实测（与 splash 基准 `compare-splash-full40-clean.json` 同机同日）。

---

## 0. 结论先行

**Strata 的核心红利（分层专家：热专家进显存、冷专家进内存走 PCIe 流水线）依赖 NVIDIA「显存/内存」两个物理层。Mac 是统一内存，两个层退化成同一块内存，红利吃不到。** 实测热速 **59.0 t/s ≈ llama.cpp 56（略快），比 sushi 常驻 80 慢 26%**——五方案（splash / sushi / llama / ollama / Strata-Mac）里卡在垫底一档（sushi on-demand 38–49 更慢），远不满足「同题超主力 splash（165.1）≥15%」判据（需 ≥189）。

| 判定 | 结论 |
|---|---|
| 作主力（替代 splash 12346） | ❌ 不满足判据，**归档，不上** |
| 作回退/常驻壳 | ❌ 无 0 权重壳形态，且速度垫底，无保留理由 |
| NVIDIA 卡上的 Strata | ⚠️ 本报告不覆盖——「Strata 最优」的前提是 NVIDIA 分层显存，Mac 版官方自报「engine built for it, **not run with this model yet**」（截至 0.2.28，用前实查） |
| 质量 | Q1–Q4 全对，同权重下答题略工整（§3），**不是模型更强，是引擎采样/模板差异** |

**一句话：Mac 上别折腾 Strata，主力照旧 splash；有 NVIDIA 卡再回来查它的支持矩阵。**

---

## 1. 五方案对照（48GB M5 Pro / Qwen4-35B-A3B，同机同协议）

> 协议：`~/qwen4-splash/splash-bench.py` 同题 bench（Q1–Q4 质量 + 热速 512×3 + 4 路并发 + 32K 冷 prefill + 缓存重开），换引擎也测同一套，横向可比。
> 数据文件：本仓 `bench-results/compare-strata-ultra.json`（Strata）对照 `compare-splash-full40-clean.json`（splash 基准，`~/qwen4-splash/`）。

| 指标 | splash（基准） | llama | sushi 壳 | **Strata-Mac（Ultra）** |
|---|---|---|---|---|
| **热速中位 t/s** | **165.1** | 56 | 38–49（常驻 80） | **59.0**（57.3/60.7/59.0） |
| **32K 冷 prefill** | 2091 t/s | ~772 t/s（131K 档口径） | 未测 | **1279 t/s**（15.39s） |
| **缓存重开 32K** | 171 ms | — | — | **344 ms** |
| **4 路并发综合** | **62–70 t/s**（真合批） | 无（单槽） | **钳回 1（死结）** | **8.1 t/s（排队死结）** |
| **上下文上限** | 原生 1M | 196K 稳 / 262K 崩 | 384K 定档 / 1M 贴地 | 配置 131K（未压 1M） |
| **推测解码** | DFlash2 | MTP | MTP | MTP spec 2（配置 `qwen4_mtp_spec: 2`） |
| **引擎就绪** | 冷启 6s | 2.5–3.7s | 壳 3s | ~2min（Ultra 28G 权重链 + PLE 11.5G） |
| **磁盘** | 30G + 0.8G draft | 37G | 57G | **48G** |

**Strata 实打实输的 3 点**：
1. **热速 59.0 t/s 垫底档**：splash 的 1/2.8、与 llama（56）基本打平、仅比 sushi 壳 on-demand（38–49）快一截。spec 2 的 MTP 草稿在 Mac 统一内存上没兑现加速——分层专家的热/冷流水线依赖 PCIe 显存带宽分层，统一内存里没有这个物理分界。
2. **并发死结同病复发**：4 路综合 8.1 t/s，与 sushi「`--max-concurrent` N>1 钳回 1」同型——**单槽排队，合批红利 Mac 上拿不到**。
3. **48G 权重比 sushi 还重**（sushi 57G 是含多档量化，Strata 这一档 Ultra+PLE+MTP+Loop+Vision 就是 48G），换来的是比 sushi 还慢的热速——**重且慢，双重不占优**。

**Strata 的一个亮点（§3 展开）**：同题质量略工整（Q2 结构更全、Q3 模块划分更系统）——但两边跑的是同一套 Qwen4 权重，差异来自引擎侧采样/模板配置，不是「Strata 模型更强」。

---

## 2. Strata 实测数据（`compare-strata-ultra.json`，2026-12-08）

### 2.1 质量 4 题（Q1–Q4，与 splash/llama 同题协议）

| 题 | 耗时 | token | t/s | 结果 |
|---|---|---|---|---|
| Q1 质数筛 | 4.2s | 161 | 38.1 | 标准埃氏筛 ✅（多了一段 docstring） |
| Q2 FastAPI | 34.3s | 900 | 26.2 | 完整 FastAPI ✅（logging + asynccontextmanager，结构比 splash 完整） |
| Q3 网关架构 | 27.7s | 1471 | 53.0 | 模块划分 ✅（「模型注册表 = 路由唯一事实来源」式表述，比 splash 工整） |
| Q4 深层取值 | 6.9s | 427 | 62.0 | get_nested ✅（多 `str(path)` 防御） |

**质量没输（全对），但 t/s 波动大**（26.2–62.0）——同题短输出题（Q1/Q4）能到 60+，长输出题（Q2 900 tok）掉到 26.2。对照 splash 同题 t/s 稳定在 106–219。**短快长慢，是热速 59 的逐题体现。**

### 2.2 速度锚点

- **热速 512×3**：57.3 / 60.7 / 59.0 → **中位 59.0 t/s**。
- **32K 冷 prefill 1279 t/s / 15.39s**（splash 同项 2091 t/s，差 1.6×）。
- **缓存重开 344 ms**（splash 171 ms，差 ~2×，仍可用）。
- **4 路并发综合 8.1 t/s**——排队死结，合批红利吃不到（同 sushi 钳 1）。

### 2.3 配置与启动（Mac 侧，留档备用）

```bash
# 引擎：install.sh → ~/.local/share/strata/terminal/0.1.75.2（136M 程序）
# 权重链（~/.local/share/strata/Strata-data/models/qwen4-35b-a3b/）：
#   metal/ultra/Ultra.gguf（28.08G）+ PLE-Q4.gguf（11.52G）+ mtp/rt（0.38G）
#   + Looped-Q4（0.15G）+ vision/mmproj-Q4（0.89G）
# 配置：~/.local/share/strata/install/strata-qwen4-35b-a3b-ultra.json
#   --expert-cache 64 --mmap-experts --spec 2 --max-context 131072 --vision
# 起法（OpenAI 兼容，8080）：
cd ~/.local/share/strata/terminal/0.1.75.2
./python/bin/python3 serve/server.py --engine strata \
  --config ~/.local/share/strata/install/strata-qwen4-35b-a3b-ultra.json --port 8080
```

**注意**：Mac 侧无 loop 菜单项但权重链带 MTP.strata 文件；`--spec 2` 是 MTP 投机深度（非 loop 档）。48G 权重与 splash 30G **不能同时热载**（48G 机），测 Strata 时 splash 已 bootout。

---

## 3. 诚实标注（读数据前必看）

1. **「Strata 最优」的前提是 NVIDIA 卡**：本文档所有数据是 Mac 统一内存下的地板值。它的分层专家架构（热专家进 GPU 显存、冷专家进主存走 PCIe 流水线）在 NVIDIA「显存/内存」两个物理层上才有红利；统一内存把两层退化成一块，PCIe 流水线没了物理分界，spec 2 的 MTP 也兑现不出加速。**引用「Strata 比 splash 快」的文章时，先查它的数据是哪种硬件**（刘聪 NLP 公众号 2026-12-07 那篇是 NVIDIA 口径，别照搬到 Mac）。
2. **官方自报未跑过 Qwen4**：Strata 0.2.28 官方口径「Mac 版 engine built for it, **not run with this model yet**」（截至 2026-12-08，用前实查支持矩阵）。本报告是社区权重链（`strata-engine/Qwen4-35B-A3B-Strata`）下的先行实测，不是官方背书。
3. **上下文没压 1M**：配置停在 131K，没测 1M 上限（splash 1M 是 splash 独占卖点，Strata Mac 侧无对应优势去追）。要超长上下文 → 照旧走 splash。
4. **质量差异的归因**：Q2/Q3 比 splash 工整是「同权重 + 不同引擎采样/模板」，不是「Strata 模型更强」。两边跑的是同一套 Qwen4 权重，别把引擎侧差异读成模型侧增益。
5. **热速 t/s 逐题波动大**（26.2–62.0）是真实现象，非测量噪声——短输出题快、长输出题慢，与 59 中位自洽。

---

## 4. 选型结论与路线取舍

| 选项 | 动作 | 收益 | 风险/代价 |
|---|---|---|---|
| **A 上 Strata 作主力** | 删 splash、挂 Strata 8080 launchd | 无——热速垫底、并发死结、无 1M、无壳 | 全面劣于 splash，无保留价值 |
| **B 共存（Strata 试验位）** | 留 8080、splash 仍主力 | 可继续观察 Strata 质量 | 48G 机两个 35B 不能同时热载，Strata 一被打到就抢 splash 内存 |
| **C 归档（本报告推荐）** | 删 48G 权重、留本文档 + bench JSON | 主力 splash 不动、省 48G 盘 | 无——Strata 在 Mac 无独占价值 |

**我的建议**：**C 归档**。判据是「同题超主力 splash ≥15%」——Strata-Mac 59.0 与 llama 56 基本打平（略快 5%），离 189（165.1×1.15）差 3.2 倍，不满足。留 Strata 没有「万一 splash 出 bug」的回滚价值（速度垫底档 + 48G 权重抢内存 + 无壳形态），**回滚保险照旧用 sushi 壳（0 权重 + 3s 重载）**。

**触发重测的条件（别现在动手）**：
- Strata 官方把 Qwen4 列入 Mac 支持矩阵（现在自报未跑过）；
- 或官方出 NVIDIA 卡上的 Qwen4 Strata 数据且你手上有 NVIDIA 卡；
- 或本机升级到 ≥64G 内存、分层专家能真吃内存分层红利（48G 装不下「权重+专家热载+splash 主力」三样）。

**防折腾停止规则（本文档配套，跨方案通用）**：测试预算用完即停、胜出定档跑满 2 周、新引擎须同题超主力 ≥15% 且 2 周稳定才定档。Strata 已归档，本仓剩余候选见《引擎选型卡》（Kapitsa 等），别无脑再试第 5 套。

---

## 附：本次落盘文件
- `bench-results/compare-strata-ultra.json` —— Strata 全套 bench（Q1–Q4 + 热速 + 并发 + 32K prefill + 缓存重开），本仓 `~/qwen4-splash/bench-results/` 持久化
- `~/.local/share/strata/install/strata-qwen4-35b-a3b-ultra.json` —— Mac 侧 Strata 配置（归档留档）
- `~/.local/share/strata/Strata-data/models/qwen4-35b-a3b/` —— 48G 权重链（**已删，见卸载 SOP**；重测走 HF `strata-engine/Qwen4-35B-A3B-Strata` 重下）
- `~/qwen4-splash/bench-results/compare-splash-full40-clean.json` —— 对照基准（splash 165.1）
