# Mac 本地大模型部署方案（Qwen4-35B-A3B 实测，2026-12）

面向 macOS Apple Silicon 用户的本地大模型部署方案：**多引擎路线对比 + 可复用流水线**。本文以 **Qwen4-35B-A3B（M5 Pro / 48GB 实测）** 为已验证实例，覆盖四条路线：**llama.cpp**（日常主力）、**splash**（Qwen4 特化，1M 上下文）、**sushi**（进阶，loop 深推理）、**Ollama**（最省心兜底）。

> **📌 30 秒速读卡**（读不全长文的人 / LLM 直接看这段）：
> - **定位**：Apple Silicon Mac 本地大模型的**硬核实测 + 性能边界 + 多引擎对比**，不是一键脚本仓。数据为 M5 Pro / 48GB 截至 2026-12 实测。
> - **关键结论**（Qwen4-35B-A3B）：上下文 **196K 稳 / 262K 崩**（llama.cpp 线）；超长 1M 走 **splash**（Qwen4 特化，原生 1M、实测 500K 稳出正文，热速 ~165 t/s）；loop 深推理走 **sushi**；省心兜底走 Ollama。
> - **四步用法**：① `bash bench/check-memory.sh` 内存预检（2 秒出结果，不下载不加载）→ ② §二决策树选引擎 → ③ `bash bench/ctx_sweep.sh` 扫自己机器的稳定档 → ④ 固化参数封装成日常启动模板。
> - **可迁移**：流水线七步（预检 → 量化选型 → 引擎选型 → 上下文扫描 → 基准测速 → 崩溃边界 → 封装）**不限 Qwen4**，换模型只换权重，流水线照用。

> **TL;DR · 30 秒版**（实测环境 M5 Pro / 48GB，引擎 build 号见下方注）：
> - **上下文**：**196K 可稳跑**（llama.cpp 默认档），**262K 崩**（Metal 显存分配失败，别碰）；要超长上下文走 **splash**（Qwen4 特化、原生 1M、实测 500K 稳出正文，见 §二路线表）或 sushi 路线。
> - **速度**：llama.cpp 日常生成 **~56 t/s**（decode 512 tok 口径、含 MTP）；splash 满配 **~165 t/s**、loop 档 ~148 t/s；sushi on-demand ~38–49 t/s（常驻热态 ~80）。
> - **内存**：下载 ~36GB ≠ 常驻 **~24.7G**（n-gram 表留 SSD 按需读）。
> - **路线选择**：见 §二决策树。四条路线不能同时常驻 48GB，需错峰切。

**⚡ 先测你这台机器能开多大上下文**（不下载权重、不加载模型，只算内存账，2 秒出结果）：

```bash
bash bench/check-memory.sh          # 默认按 UD-Q4_K_XL 算；可传 q3 / q5 / q8
```

它会读你的统一内存，报出建议档位和预计预填耗时。**这是估算**，确认实测上限再跑 `bash bench/ctx_sweep.sh`。

覆盖：llama.cpp 引擎选型、Unsloth UD-Q4_K_XL 量化档位选择、n-gram 表 SSD offload、MTP 投机解码、**上下文档位实测（32K/65K/131K/196K/262K）**、国内直连下载、完整避坑。

> **最后实测：2026-12-07** · llama.cpp b12977（1.1.1-dev，Mac arm64 预编译包）· splash 1.7.7 · macOS 26（M5 Pro / 48GB）
> 引擎 build 号会迭代，**动手前实查 GitHub releases 最新 Mac arm64 包**（见第二节命令）；本文数据基于 b12977 观测，引擎行为可能随版本变化。

## 这份指南给谁

- macOS M 系列芯片（M1–M5），内存 ≥ 32GB（48GB 为本文完整实测环境）
- 已部署过 Qwen3.8（Ollama 路线）想换新引擎的读者：本文引擎从 Ollama 换成 llama.cpp / splash / sushi，理由见第三节

## 这份指南不适合谁

- **非 Apple Silicon**（Intel Mac / Windows / Linux + NVIDIA）：本文所有 Metal 实测与内存分档不适用；NVIDIA 路线走 SGLang/vLLM + NVFP4，见文末延伸阅读
- **内存 < 16GB**：最低档 3-bit 都要 ~17GB 常驻内存，跑不动
- **生产级高并发**：本文是单机自用（单槽位），高并发走 vLLM/SGLang

---

## 一、先搞清楚这个模型（最反直觉的一点）

名字里的 **35B 不是文件大小，更不是显存口径**。全参数拆开 ~57B，由三块组成：

| 模块 | 参数量 | 跑起来时在哪 |
|---|---|---|
| MoE 主体（256 专家，每 token 激活 8 路由 + 1 共享 ≈ 3B 参与计算） | 35B | 常驻内存/GPU |
| n-gram 嵌入表（10M bigram/trigram，第 2 层查 16 行） | 20B | **可留在 SSD 按需读（offload），不占常驻内存** |
| MTP 多 token 预测头（投机解码） | 2B | 常驻（可量化） |

「18GB 内存装得下 57B」的秘密在中间那行：n-gram 表是查词字典，每吐一个字只翻 16 行，引擎默认把它留在 SSD 上按需读。**下载文件 ~36GB ≠ 常驻内存 ~24.7G（XL 实测；4-bit 纯权重量粗估约 22G）**——两头都对，口径不同。抄参数前先分清「下载多大」和「内存要塞多少」。

## 二、引擎选型：四条路线对比与决策树

### 2.1 路线实测对比（48GB / M5 Pro；splash/llama/sushi/Ollama 为 2026-12-07，Strata / Kapitsa 为 2026-12-08 归档）

| 路线 | 48GB 实测上下文 | decode 速度 | 磁盘 | 一句话定位 |
|---|---|---|---|---|
| **splash**（Qwen4 特化） | **原生 1M**（实测 500K 稳出正文，顶格未测） | **165 t/s**（单请求口径，见表下注）/ loop t2 148 | ~30G（MLX 4bit；也吃社区 GGUF） | 1M + 4 路真合批 + loop 不掉速，Qwen 家族优先（见《部署与验证方案》§12） |
| **llama.cpp**（本仓主力） | 196K 封顶、可稳跑（262K 崩） | 热态 ~56 t/s | ~37G | 快、稳、魔搭直连，日常默认 |
| **sushi**（进阶） | 384K 默认（1M 可临时顶） | on-demand 稳态 ~38–49 t/s（常驻热态 ~80） | ~57G | 1M 上下文 / loop 深推理独占，用时再切 |
| **Ollama** | 默认档即可（别调高；上下文余量比 llama 更紧） | 本机未实测 | ~37G | 两条命令最省心，长材料别用它 |
| **Strata**（Mac 归档，勿选） | 131K（未压 1M） | **59 t/s（≈llama 56，仅快 sushi on-demand，远逊 splash 165）** | ~48G | 红利需 NVIDIA 显存/内存分层，Mac 统一内存吃不到；NVIDIA 卡再查支持矩阵（§13） |
| **Kapitsa**（Mac 归档，勿选） | 128K（未压 1M） | **79.7 t/s（≈sushi 常驻 80，splash 的 48%）** | ~35G | Apple Silicon 树形投机；「3.5× llama」未兑现、单槽并发死结、无壳无 1M，归档（§14） |

> **splash 数字口径**（均 2026-12-07 实测 · splash 1.7.7 · MLX 4bit + DFlash2 draft · M5 Pro 48GB，明细见《Splash实测报告》§2–3）：
> - **前提**：DFlash2 draft（~790MB）是 Qwen4 路线的必备件——**引擎不带 `--draft-model` 起不来**，不是可选加速器；165 t/s 以挂 draft 为前提。
> - **165 t/s** = 单请求 / 短上下文（131K 窗口）/ 40G 预算 / 干净内存态，命中官方 174 基准的 95%。**它不是普适值**：官方 1.7.6 口径里同一引擎在不同内存/量化/上下文档从 46 t/s（24GB · Q4_K_M · 124K 上下文）到 246 t/s（64GB · Q4_K_M · 短上下文）都有——复现对不上时先查这三档，别默认 165 是通用速度。
> - **路线表的 ~30G 是磁盘占用**，不是常驻内存：splash 常驻由 `--max-memory` 预算决定（本文 40G，Metal 实际钳到 36.4G），`--idle-release` 卸权重后常驻 ~4G——磁盘与内存两个口径别混。
> - **4 路合批 ~62 t/s 是综合口径**（每路 ~16）——**综合低于单请求峰值（165）是实测事实、不是数据错误**：合批换的是"4 路不用排队"（sushi 会钳回 1 路），不是更高吞吐；综合为何随并发下降本文未做机制剖析。
> - **上下文**：1M 窗口全开。300K 档真冷 prefill ~2.4 分钟（一次性读材料成本）、稳出正文；500K 档 prefill 实测 ~2 分钟但**命中 300K 档 60% 前缀缓存**（增量 ~186K 实测，真冷 500K 未测）；**长上下文 decode 明显下降**——500K 档实测 ~80 tok/s（64 token 样本）、300K 档仅 4 token 微样本，"稳出正文" ≠ "和短上下文一样快"。**顶格 1M 未实测**。

### 2.2 选哪条？（决策树）

**第一步：查模型是否在 splash 支持矩阵**
- ✅ 在（Qwen 家族）+ 有 DFlash2 draft → **优先 splash**（详见《部署与验证方案》§12 + 《引擎选型卡》）
- ❌ 不在 → 进第二步

**第二步：按需求选路线**
- 日常默认，快稳魔搭直连 → **llama.cpp**（本文主力）
- 要 1M 上下文或 loop 深推理 → **sushi**（进阶，用时再切）
- 只图省事，两条命令跑起来 → **Ollama**（兜底）

### 2.3 数据口径说明（重要：别混着看）

| 方案 | 数据在哪看 | 适用场景 |
|---|---|---|
| **llama.cpp** | §三量化表、§四快速开始、§七上下文档位实测 | 日常默认，非 Qwen 模型 |
| **splash** | 《部署与验证方案》§12、《Splash实测报告》、《引擎选型卡》 | Qwen 家族，要 1M / loop / 真合批 |
| **sushi** | 《Sushi实测报告》、《Sushi操作手册》、《Sushi路线调研与量化质量对比》 | 非 Qwen，要 1M / loop 深推理 |
| **Ollama** | 本机未实测，仅参考官方文档 | 兜底，两条命令跑起来 |
| **Strata（归档）** | 《Strata实测报告》、《部署与验证方案》§13 | Mac 勿选；NVIDIA 卡再查其支持矩阵 |
| **Kapitsa（归档）** | 《Kapitsa实测报告》、《部署与验证方案》§14 | Mac 勿选；候选引擎池已清零（《引擎选型卡》§七停止规则） |
| **oMLX（未实测归档）** | 《部署与验证方案》§15、《引擎选型卡》§三 | 是 splash 的管理壳非竞品（splash 被列为其外部引擎）：~100 纯 MLX / ~150.6 挂 splash 均 <189；独占价值＝多模型 LRU + 分层 KV 跨会话 + GUI，多模型共存场景才试壳 |
| **LM Studio（未实测归档）** | 《部署与验证方案》§15、《引擎选型卡》§三 | GUI 下限档：无 DFlash2 / 无真合批，「省心」被 Ollama + splash 覆盖，不测 |
| **Seppia（NVIDIA-only，本机不可用）** | 《部署与验证方案》§15、《引擎选型卡》§三 | 纯 CUDA 引擎（RTX 4090 上 858/412/200+ tok/s + 1M SealKV），**无 Metal 路径、M5 Pro 装不上**；与 Strata 同族，公开数据归档 |

> **关键提醒**：四条主力路线的数据不能直接对比。比如 splash 的 165 t/s 是 Qwen4 特化引擎 + MLX 4bit 权重，llama.cpp 的 56 t/s 是 GGUF 量化 + n-gram offload，口径不同。选型看《引擎选型卡》，别跨方案比速度。Strata / Kapitsa 是已实测归档的候选（Mac 上均劣于 splash，不上）：结论只看报告结论段，数据细节不必与四主力混比。

### 2.4 为什么用 llama.cpp，不是 Ollama（llama.cpp 专属）

| 维度 | Ollama | llama.cpp（推荐主力） |
|---|---|---|
| Qwen4 支持 | 模型卡 Ollama 链接上架不稳（2026-12-04 观测时一度 404） | ✅ day-0 官方直接给 GGUF 分档 + MTP 头 |
| n-gram offload SSD | 不透明 | ✅ 显式参数可控（`--lazy-mode on`） |
| 自动显存适配 | 一般 | ✅ 自动算卸载层数（**别照搬旧脚本的 `-ngl`**，见 TROUBLESHOOTING ②） |
| OpenAI 兼容 API | ✅ | ✅ 且更完整 |
| MTP 投机解码 | 需 Modelfile 配 | 现成 MTP 头，`--spec-type draft-mtp` 直接挂 |

定位：**Unsloth Desktop**（最省心，先验手感）→ **llama-server**（主力，接 API/Agent）→ **Ollama**（保留现有生态时）。

### 2.5 最终结论与建议（2026-12-07）

**一句话**：Qwen 家族要 1M / 合批 / loop → **splash**；日常默认 → **llama.cpp**；非 Qwen 要 1M / loop → **sushi**；只图省事 → **Ollama**。

| 场景 | 推荐路线 | 关键依据（48G M5 Pro 实测） |
|---|---|---|
| Qwen 家族 + 要 1M 上下文 / 多路合批 / loop 不掉速 | **splash（主力）** | 165 t/s（单请求）、原生 1M（实测 500K）、4 路合批综合 ~62、loop t2 148 t/s |
| 日常写码 / Agent / 通用默认 | **llama.cpp** | 56 t/s、稳、魔搭直连、196K 内不崩 |
| 非 Qwen 模型 + 要 1M / loop 深推理 | **sushi** | 0 权重常驻壳、loop 深推理 |
| 只图省事、两条命令跑起来 | **Ollama** | 最省心，但性能下限、量化档粗 |

> **别跨方案比速度**：splash 165 t/s 是 MLX 4bit + 特化内核，llama 56 t/s 是 GGUF + n-gram offload，口径不同。横向对比看《引擎选型卡》。

**本机当前落地**：splash（12346）主力 + sushi 壳（12345）回退，"共存"策略——先用 splash，跑稳再决定是否撤 sushi。48GB 装不下两份 35B 热载，需错峰切。

## 三、量化档位怎么选（llama.cpp 专属）

| 档位 | 文件大小 | 常驻内存（n-gram 在 SSD） | 精度 | 适合硬件 |
|---|---|---|---|---|
| 3-bit UD-IQ3_XXS | 28.7G | ~17.2G | 94.8% | 16–24GB |
| 4-bit UD-IQ4_XS | 32.0G | ~20.5G | 95.2%（拐点） | 24–32GB |
| **4-bit UD-Q4_K_XL** ⭐ | 36.2G | ~24.7G | 官方 good default | **32–48GB（本文）** |
| 6-bit Q6_K | 51.0G | ~29.2G | 接近无损 | 48GB+ |
| 8-bit Q8_0 | 59.4G | ~37.6G | 近无损 | 64GB+ |
| BF16 | ~114G | — | 原精度 | 128GB+ |

**48GB 选 UD-Q4_K_XL**：4-bit 是精度拐点天花板，6/8-bit 收益小、内存翻倍没必要；MoE 只激活 3B 带宽压力小，省下的内存留给上下文更划算。
最小可跑集 = 主分片 36.24G（n-gram 表已打包在内）+ mmproj 0.9G ≈ **37.14G**；独立 engram 表（11.5G）是可选换装件，非运行必需。

> **splash 路线的量化**：12-07 实测口径＝原版 MLX 4bit（`weights/Qwen4-35B-A3B-4bit`，30G/7 片）。**⚠️ 12-10 已切档到更干净的 `unsloth/Qwen4-35B-A3B-MLX-4bit`（Unsloth 动态混合 4-bit 校准版，33G/9 片，含 vision+MTP）+ `Qwen4-35B-A3B-Dflash2-inco`（Inco 长上下文精调 draft）**——原版 4bit 的社区量化 KLD 0.3356（PPL +21%），是 agent 工具调用格式错乱 / 复读循环的模型层诱因之一，**新部署请下载校准版，别下原版**（原版仅本机保留做回滚，随仓不附带）。完整切档记录 + 门禁 5 项见《部署与验证方案》§12.4。splash 也吃 GGUF（官方口径：1.7.6 起支持 Unsloth 全档量化、1.7.7 起加社区 GGUF；本文未实测 GGUF 档），已有 GGUF 权重可复用、不必重下。

## 四、快速开始（llama.cpp，Mac 三步）

**前置**：macOS + Apple Silicon；磁盘 ≥ 42G 可用（权重 37G + 5G 余量）。

### 1. 准备引擎（官方预编译包，17MB）

```bash
# 引擎包不随仓附带；直接取官方 GitHub release 的 Mac arm64 预编译包。
# build 号会涨，用前实查最新 tag：
#   curl -s https://api.github.com/repos/ggml-org/llama.cpp/releases/latest | grep tag_name
wget https://github.com/ggml-org/llama.cpp/releases/download/<最新build>/llama-<最新build>-bin-macos-arm64.tar.gz
tar xzf llama-<最新build>-bin-macos-arm64.tar.gz   # 得到 llama-b<build>/（桩 + 全部 dylib，整目录保留）
# 预编译包是「启动桩 + dylib」，必须整目录跑，不能只拷 llama-server 一个文件
```

### 2. 下载权重（国内直连魔搭，~15-20MB/s）

```bash
# 本仓已备好自愈续传脚本（断点 -C - + GGUF 魔数校验 + 磁盘检查）：
bash deploy/download.sh
# 权重落到 deploy/weights/：shard1 24.72G + shard2 11.52G + mmproj 0.90G
```

### 3. 起服务 + 验收

```bash
# 默认 196K 上下文（48GB 实测可稳跑默认档，见第七节）；贴地稳跑用 CTX=131072，留余量 CTX=65536
CTX=200704 bash deploy/start-llama.sh 思考     # 思考模式（写代码/Agent）
bash deploy/verify.sh                          # 另一终端：7 项验收
```

服务起在 `http://127.0.0.1:8000/v1`（OpenAI 兼容）。接到你的工具链：把本地模型的 `base_url` 指到 8000 即可。

### 4（推荐）常驻「轻壳」+ 按需装卸模型 —— 平时 0 权重，随时调得通

想"平时几乎不占内存、调模型时随时调得通、用完即卸"，用 **router 壳**（llama.cpp 内置的 router 模式，Ollama 式模型管理）：

```bash
bash deploy/start-router.sh          # 起 router 壳（默认 8000；0 模型常驻，内存极小）
bash deploy/unload-qwen4.sh         # 用完卸 35B、留壳（再调时按需重载 ~3.2s）
bash deploy/install-launchd.sh     # 开机自启 + 崩溃自拉（挂 launchd；作者环境已验）
```

- **壳本身 0 权重常驻**：不载 35B 时只占极小内存（日志 `models will be automatically loaded on-demand`，`/v1/models` 全 `unloaded`）。请求一进来才把 35B 拉起来，按你 WorkBuddy `models.json` 的模型名（`qwen4-sushi`）正确路由。
- **唤醒快、不需要留 30min**（2026-12-05 实测，48GB 机）：冷载 ~3.7s、**卸载后重载 ~3.2s**——远不是 Ollama 那种"冷启动特别慢"，所以**不挂 `--sleep-idle-seconds` 30min 常驻**，用完 `unload-qwen4.sh` 即卸、留壳即可。
- 多分片 35B 的 mmproj/MTP/ctx 等参数由 `deploy/router-preset.ini` 绑死（加载 00001 时 llama 自动补 00002）；换模型改 preset 对应 section。

> 壳起在 `http://127.0.0.1:8000/v1`（OpenAI 兼容），接工具链同第三节：把本地模型 `base_url` 指到 8000。
> **不用常驻壳、只临时用**的更轻方案：`bash deploy/ensure-qwen4.sh`（服务在就 `READY` 直接调，不在就按其提示拉起，用完会话结束自然释放）。

> 沙箱注意（见 TROUBLESHOOTING ⑩/⑫）：真正「拉起并保活到会话结束」必须由**调用方**以被追踪后台任务跑（本仓 `start-router.sh` / `start-llama.sh`）；脚本内 `&` 起子进程再退出会被沙箱 SIGKILL。跨会话/重启后服务不会自己活——下个会话再 ensure / 再起一次壳即可。

### splash 最小启动（Qwen 家族 1M / 合批 / loop 路线）

```bash
# 权重（主 + draft 缺一不可——不带 draft 引擎起不来）：
#   主权重 = Unsloth 动态混合 4-bit 校准版（~33G，含 vision+MTP）
#   draft  = Inco 长上下文精调版 DFlash2（~790MB）
# 旧版（mlx-community 原版 4bit 30G + RadixArk 原版 draft）KLD 高、易复读，仅留作回滚，勿新下。
# 权重路径换成你自己的目录；模型名可自定，接 API 时 `model` 填这个名字
splash serve --model local/qwen4-mlx-4bit \
  --model-dir weights/Qwen4-35B-A3B-4bit-calibrated \
  --draft-model weights/Qwen4-35B-A3B-Dflash2-inco \
  --max-memory 40G --max-context 131072
# 128K 是保守起点；1M 是架构上限（实测顶到 500K），日常 128K–384K 起步、按需再拉。
# 完整参数（--kv-format / --max-cache-disk SSD 溢出 / --idle-release / --loop-adapter）见《部署与验证方案》§12.4。
```

## 五、接到 OpenAI 兼容客户端（通用）

```bash
curl http://127.0.0.1:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen4","max_tokens":500,"reasoning_effort":"low",
       "messages":[{"role":"user","content":"写一个 LRU 缓存，直接给代码。"}]}'
```

- 思考模式默认开：正文在 `content`，推理在 `reasoning_content`；只想要正文传顶层 `"reasoning_effort":"low"`（⚠️ 塞进 `chat_template_kwargs` 会 500，见 TROUBLESHOOTING ①）
- **思考档位只有 `low / high / xhigh`**：发 `medium` 或 `max` 会 400（服务端硬拒、不静默降级），`off` 关思考。客户端（WorkBuddy / hermes）「中 / 极高 / 最高」对应 `medium / max` 会报错，「超高」= `xhigh` 可用，见 TROUBLESHOOTING ⑬
- 非思考快答模式：`bash deploy/start-llama.sh 非思考`（temp 0.7 / top_p 0.8 / presence 1.5 防复读）

> **splash / sushi 路线**：同样走 OpenAI 兼容 API，端口分别是 12346 / 12345，详见各方案文档。

## 六、关键参数（llama.cpp 专属，照抄可用）

| 参数 | 值 | 为什么 |
|---|---|---|
| `-fa on --jinja` | Flash Attention + 模型自带模板 | 长上下文省内存；多模态/工具调用必需 |
| `-c 200704` | 上下文（`CTX=` 可覆盖） | 48GB 单槽位实测默认档（196K 可稳跑），见第七节 |
| `--parallel 1` | **单槽位** | 默认 4 槽每槽各占一份 KV（4× 内存），自用必须加，见 TROUBLESHOOTING ⑨ |
| `--load-mode mmap --lazy-mode on` | mmap + n-gram 放 SSD | 本模型核心省内存机制 |
| `--spec-type draft-mtp --spec-draft-n-max 2` | MTP 投机解码 | 全在显存时 2 最快（3/4 反而慢，见③） |
| **不写 `-ngl`** | 让引擎自动显存适配 | 旧脚本照搬 `-ngl 99` 会关掉自动适配导致死循环，见② |

## 七、上下文档位实测（llama.cpp，48GB / UD-Q4_K_XL / 单槽位，2026-12-04）

预填探针法（喂入量 = min(设定值, 该档窗口 − 4096)，永远比窗口小一截、绝不超窗；看能否出字 + free%/swap），可复现：`bash bench/ctx_sweep.sh`（注：本仓在受限沙箱里运行时脚本内 `&` 子进程会被外层环境撕掉，请普通终端直接跑）：

| 档 | 实际喂入预填实测 | free% | 判决 |
|---|---|---|---|
| 32K | 4936 tok / 7.9s ≈ 629 t/s | 15% | 稳 |
| 65K | 36886 tok / 43.6s ≈ 847 t/s | 16% | 稳、宽裕 |
| 131K | 76207 tok / 98.7s ≈ 772 t/s | 加载 13% → 预填后 7% | 可稳跑（贴地，保守） |
| **196K** | **161758 tok / 358.6s ≈ 451 t/s（冷，约 6 分钟；喂到窗口 200704 的 81%）** | 预填后 10% | **可稳跑（默认档，更大但 prefill 慢）** |
| 262K | 预填时 Metal 显存分配失败，服务 abort | — | **装不下** |

> free% 口径说明：各档的 free% 是**该档预填完成那一刻**的即时读数（131K 那次是 8000+8001 双实例压测快照，196K 是单实例干净态），**非同刻同负载测量，不能跨档直接比"哪个更松"**。判断"能不能稳跑"看"预填能否跑完 + 是否 abort"，free% 只是辅证。

**结论：默认 `-c 200704`（196K，可稳跑、不崩，~16 万 tok 冷 prefill 约 6 分钟、喂到窗口 81%）；又要快又要余量降 `-c 131072`（98.7s、free 7%）；留余量 65536；别开 262K/1M（Metal 崩）。** 日常对话不会塞满窗口，各档 decode 速度相同（~56 t/s）。与 Qwen3.8（48GB）"262K 装不下"的历史结论一致。

**速度口径**（同环境同日实测）：decode 512 tok ≈ 56 t/s（含 MTP，`reasoning_effort=low`）；MTP draft acceptance 0.57–0.68（全批次明细见《实测数据与主流模型对比》）。社区 100–174 tok/s 是不同量化/加速口径，别直接套。

> **splash 路线的上下文**：原生支持 1M（1048576），当前配置 131072（128K），可临时拉高；实测喂 300K/500K 稳出正文、顶格 1M 未测（长上下文 decode 会降的口径见 §2.1 注）。最小启动命令见 §四；完整参数见《部署与验证方案》§12.4。
> **sushi 路线的上下文**：默认 384K，可临时顶 1M。详见《Sushi实测报告》。

## 八、验收清单（llama.cpp，deploy/verify.sh 覆盖）

1. 基础对话 200 + 非空正文 2. thinking 字段：思考进 `reasoning_content`，`reasoning_effort=low` 出正文
3. 速度基线（对照 `/metrics` 的 `tokens_predicted_seconds`）4. MTP：日志 `draft acceptance` 0.4–0.68
5. 32K 长文稳定、不 OOM 不截断（verify.sh 长文项即 32K 档） 6. 多模态：`TEST_IMG=/path/img.png bash deploy/verify.sh`
7. 控制台无 `Metal 溢出/OOM`、无 draft 模型加载失败

> 数据必须标注实测环境（芯片/内存/引擎 build/量化/上下文/日期）。未实测的档位写"未实测"。

## 九、延伸阅读（NVIDIA 路线 + 其他方案）

有 NVIDIA 卡走 SGLang/vLLM + NVFP4（32GB 5090 实测峰值显存 27.7G、开 MTP 224–512 tok/s；PLE 表另需 ~25G 主机内存），本文不覆盖。

**其他方案文档**：
- splash 路线：《部署与验证方案》§12、《Splash实测报告》、《引擎选型卡》
- sushi 路线：《Sushi实测报告》、《Sushi操作手册》、《Sushi路线调研与量化质量对比》
- Strata 路线（**Mac 归档，别上**）：《部署与验证方案》§13、《Strata实测报告》——热速 59 t/s ≈llama 56、远逊 splash 165；红利需 NVIDIA 显存/内存分层，Mac 统一内存吃不到；有 NVIDIA 卡再查支持矩阵
- Kapitsa 路线（**Mac 归档，别上**）：《部署与验证方案》§14、《Kapitsa实测报告》——热速 79.7 t/s ≈sushi 常驻 80、splash 的 48%，单槽并发死结、无壳无 1M，官方「3.5× llama」未兑现
- oMLX / LM Studio（**未实测，公开数据归档，别占试验预算**）：《部署与验证方案》§15、《引擎选型卡》§三——oMLX 是 splash 的管理壳（挂 splash 外部引擎 ~150.6 t/s，纯 MLX ~100，均 <189），独占价值在多模型 LRU + 分层 KV 跨会话 + GUI；LM Studio 是 GUI 下限档，不测
- Seppia（**NVIDIA-only，本机 M5 Pro 装不上，公开归档**）：《部署与验证方案》§15.4、《引擎选型卡》§三——纯 CUDA 引擎，RTX 4090 上 858/412/200+ tok/s + SealKV 压 1M 进 24G；无 Metal 路径，与 Strata 同族；数字在独立显卡上，与本机 48G 统一内存不可比，侧面印证 DFlash2 草稿引擎选对了
- 跨模型分流：《引擎选型卡》（先查 splash 支持矩阵，再按权重格式走 sushi/llama，最后 Ollama 兜底；含防折腾停止规则 §七）

## 十、接入下一个模型（llama.cpp 流水线的复用价值）

本仓的「道」：**引擎 + 流水线固定，换模型只改几个旋钮**。以后来 qwen4-27B、或任意 llama.cpp 能吃的 GGUF，**不用重新研究部署**——按下面 4 步接进去，5 分钟可用。

**前提（判真再动手）**：
- 引擎够新、认得该模型架构（Qwen 系需 llama.cpp 1.1.0-dev+，见踩坑⑥）；
- 权重要有 GGUF 量化版（官方或 Unsloth/量化社区仓）；
- 内存装得下（按第三节量化表估常驻，跑前查 `memory_pressure`）。

**4 步接入**：

1. **下权重**——`download.sh` 的旋钮默认是 35B，覆盖成目标模型即可（纯文本模型关掉 mmproj）：
   ```bash
   MODEL_REPO="https://modelscope.cn/models/<owner>/<新模型>-GGUF/resolve/master" \
   MAIN_FILES="<相对路径>/qwen4-27b-UD-Q4_K_XL-00001-of-00002.gguf <第二分片...>" \
   MM_FILE=none NEED_G=<按体积估> \
   bash deploy/download.sh
   ```
2. **起服务**——`start-llama.sh` 换主权重 + 端口，按需关 MTP/视觉：
   ```bash
   MAIN_GGUF="qwen4-27b-UD-Q4_K_XL-00001-of-00002.gguf" \
   MM_GGUF=none MTP_SPEC=<none 若该模型无 MTP 头> LAZY_MODE=<on 若有 n-gram 表> \
   PORT=8001 bash deploy/start-llama.sh 思考
   ```
3. **验收**——`MODEL=<新模型名> PORT=8001 bash deploy/verify.sh`（多模态项跳过）。
4. **接工具链**——把 agent 的本地 `base_url` 指到 8001、`model` 填新名（WorkBuddy `models.json` / hermes `config.yaml` 各加一条，参照本仓 §五 示例）。

**旋钮对照（不设 = 35B 默认，行为不变；换模型才覆盖）**：

| 旋钮 | 含义 | 35B 默认 | 换模型时 |
|---|---|---|---|
| `MAIN_GGUF` | 主权重文件名（多分片填 shard1） | `Qwen4-35B-A3B-UD-Q4_K_XL-00001-...` | 填新模型分片 |
| `MM_GGUF` | 视觉投影；`none`=纯文本 | `mmproj-BF16.gguf` | 纯文本设 `none` |
| `MTP_SPEC` | MTP 投机深度；`none`=无 MTP 头 | `2` | 无 MTP 头设 `none` |
| `LAZY_MODE` | n-gram SSD offload | `on` | 无 n-gram 表设 `off` |
| `PORT` | 端点（多模型并跑各占一个） | `8000` | 8001/8002… |
| `CTX` | 上下文（以 `ctx_sweep.sh` 实测为准） | `200704` | 按内存档位调（196K 默认 / 131K 贴地 / 262K 崩） |

> ⚠️ **48GB 双模型内存账**：35B(~24G) 与 27B(~18G) **同跑会贴地**（实测 8000+8001 双实例 free 掉到 13%、MTP 报 500）。**正确姿势 = 各占一个端口、按需轮流起**（用到谁 ensure 谁），不是常驻两个。

> 已验证实例 = 35B（第八节全绿）。其它模型走完第 2–3 步且 `verify.sh` 通过，即可视为「接入成功」。

---

## 配套文件

**文档（选型、实测、踩坑）**

- [TROUBLESHOOTING.md](./TROUBLESHOOTING.md)（踩坑 ①–⑭，偏"参数 / 启动"坑）
- [部署与验证方案.md §12.6.3](./部署与验证方案.md)（**运行时"慢 / 卡 / 复读 / 卡死"三病分诊表**：病 1 模型层复读（reasoning 跑飞 / 工具调用循环）/ 病 2 物理死锁（在途请求等内存，撤在途请求才解）/ 病 3 thermal 降频，附分诊顺序、客户端看门狗差异、应用层指纹熔断（可自建守卫）——机器卡死先查这里，绝大多数不用重启）
- [部署与验证方案.md](./部署与验证方案.md)（完整版，含模型架构与代际对比；splash 路线见 §12）
- [实测数据与主流模型对比.md](./实测数据与主流模型对比.md)（本机实测汇总 + 同机 3.8 对比 + 主流模型基准/定价/成本算账，选型与对外引用看这里）
- [Sushi实测报告.md](./Sushi实测报告.md)（sushi 路线实测：A/B 降智对比 / 1M 上下文压测 / loop 涨分边界，结论回填在部署方案 §三）
- [Sushi操作手册.md](./Sushi操作手册.md)（sushi 壳模式：三档模式 / 启动切档 / 验收）
- [Sushi路线调研与量化质量对比.md](./Sushi路线调研与量化质量对比.md)（loop 机制技术核查 + GGUF vs STQ 量化质量坐实）
- [Splash实测报告.md](./Splash实测报告.md)（splash 路线实测：干净满配 165 t/s / 1M / 4 路真合批 / loop t2·t3 / idle-release 常驻形态，结论回填在部署方案 §12）
- [Strata实测报告.md](./Strata实测报告.md)（Strata 路线 Mac 实测归档：热速 59 t/s 垫底档（≈llama 56、sushi on-demand 38–49 更慢）、4 路并发死结、48G 权重，红利需 NVIDIA 分层；结论回填在部署方案 §13）
- [Kapitsa实测报告.md](./Kapitsa实测报告.md)（Kapitsa 路线 Mac 实测归档：热速 79.7 t/s ≈ sushi 常驻 80 / splash 48%、4 路并发 5.2 单槽死结、无壳无 1M，"3.5× llama" 未兑现；结论回填在部署方案 §14）
- [引擎选型卡.md](./引擎选型卡.md)（跨模型分流判据：先查 splash 支持矩阵，再按权重格式走 sushi/llama，最后 Ollama 兜底；含引擎优先级决策树 + 防折腾停止规则 §七）
- [bench/qwen3.8-27b-ab.md](./bench/qwen3.8-27b-ab.md)（上一代 3.8 对照可追溯摘要）

**脚本与配置（流水线入口与旋钮）**

> 常用三条：`bash deploy/download.sh` → `CTX=200704 bash deploy/start-llama.sh 思考` → `bash deploy/verify.sh`；想知道本机能开多大上下文，跑 `bash bench/ctx_sweep.sh`（会真加载模型分档实测）。

- [deploy/download.sh](./deploy/download.sh)（下载，旋钮见 §十）
- [deploy/start-llama.sh](./deploy/start-llama.sh)（单模型启动，旋钮见 §十）
- [deploy/verify.sh](./deploy/verify.sh)（验收）
- [deploy/ensure-qwen4.sh](./deploy/ensure-qwen4.sh)（agent/工具调用前按需拉起）
- [bench/check-memory.sh](./bench/check-memory.sh)（**不加载模型**，只算内存账：本机能开多大上下文 + 预计预填耗时）
- [bench/ctx_sweep.sh](./bench/ctx_sweep.sh)（上下文扫测，会加载模型）
- [deploy/start-router.sh](./deploy/start-router.sh)（**常驻轻壳**：0 权重、按需加载 35B，§四.4）
- [deploy/unload-qwen4.sh](./deploy/unload-qwen4.sh)（用完卸 35B、留壳）
- [deploy/router-preset.ini](./deploy/router-preset.ini)（router 壳的 35B 参数绑定，多分片/mmproj/MTP/ctx/alias）
- [deploy/install-launchd.sh](./deploy/install-launchd.sh)（开机自启 + 崩溃自拉；🚫 仓须放 TCC 保护区外，见 TROUBLESHOOTING ⑭）
- [deploy/uninstall-launchd.sh](./deploy/uninstall-launchd.sh)（移除 launchd）