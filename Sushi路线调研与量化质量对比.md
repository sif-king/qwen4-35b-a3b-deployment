# Sushi 路线调研：loop、量化质量、与 llama.cpp 的取舍

> 整理：2026-12-06 · 环境：M5 Pro / 48GB 统一内存 / macOS 27.2.1
> 触发：刘聪 NLP 两篇公众号 + `jasontitus/loopedqwen` 项目，判断「能否参考、项目是干啥的、对本地部署有没有用、装上」。
> 纪律：外部数字给来源+日期；口径不一致处明标「勿直接比」；未实测写「待实测」，不编数字。

---

## 0. 结论先行

| 问题 | 结论 |
|---|---|
| 两篇公众号靠谱吗 | **人靠谱、数字可回源，但标题党**：+18.3pp 只在 LiveCodeBench v6 单套；8 套 681 题总平均 +5.71pp，AIME +3.33pp，HumanEvalFix 0。当信号源可以，当结论源不行。 |
| loopedqwen 是干啥 | 个人项目（358 star / MIT / 12-05 仍更新），给 Qwen 做**循环推理**：中间层 L12–27 重复跑 2–3 遍，用计算时间换参数空间。核心产物＝22.8MB adapter。 |
| 值不值得用 | **技术上真有用，但** —— ① llama.cpp 跑不了（算子不兼容，Qwen4 loop 无任何 llama.cpp 支持）；② depth 是加载时定的，不是请求级开关；③ 换 sushi 才能用。 |
| gguf→STQ 会降智吗 | **无证据降智**：都 4-bit 档、top-1 一致率 90%+；但没有同题同条件的可比值，坐实靠装好后 A/B 实测（见 §3）。 |
| 建议 | **llama.cpp 路线完整保留**（已验证、文章已写）；sushi 作为进阶路线，实测跑通后补进部署方案。两套并存、错峰用，不同时装两份权重。 |

---

## 1. 两篇文章的可靠性核查

### 1.1 第一篇《Qwen4-35B-A3B 终于来了》（2026-12-04）

| 说法 | 核实 | 判定 |
|---|---|---|
| 3:1 混合注意力（3 层 Gated DeltaNet 线性 + 第 4 层 QSA 稀疏回看） | 与官方模型卡一致 | ✅ |
| 35B 激活 3B、架构同 Flash-Next(125B) | 与官方一致（3.8B 激活口径） | ✅ |
| Spark 上 Q4_K_M 85 tok/s | 作者自标「还没细测」；Spark 是 NVIDIA DGX 非 Mac | ⚠️ 粗测，勿与本机 56 t/s 比 |
| 「用 3.8-27B 的可以整体换掉」 | 与本机结论一致 | ✅ |
| Qwen4-27B 即将开源、transformers 已有 PR | 作者自标「小道消息」 | ⚠️ 传闻，等一手 |

### 1.2 第二篇《已经被 Loop 了》（2026-12-06）

正文经搜狗快照还原，核心数字逐条回源到仓库 scorecard：

| 说法 | 回源 | 判定 |
|---|---|---|
| LiveCodeBench v6 48.3%→66.7%（+18.3pp） | `runs/qwen4_35b_v41/SCORECARD_QWEN4_35B.md`：48.33%→66.67%（29/60→40/60） | ✅ 数字真 |
| 22.8MB adapter、训 40 步、循环 L12-27 | scorecard：Step 40 ckpt_best、0 active LoRA、Core L12..27 | ✅ |
| 「真逆天了」 | 8 套宏平均只 +5.71pp；AIME +3.33pp；HumanEvalFix 0 | ❌ 标题党 |
| Strata 100+ tok/s | 那是 Strata 引擎的测试，与 loop 无关 | ⚠️ 别混 |

**判断密度**：作者方法论扎实（有 d=1 消融对照、配对统计 7 胜 1 平 0 负、零污染审计），但传播时把单套峰值当整体结论。

### 1.3 我的文章/方案可补什么

- ✅ 注意力配比那句硬信息（每 4 层里 3 层 GDN + 1 层 QSA）——我们的文章目前只讲了 256 专家 + 3B 激活。
- ✅ 「不必等 27B」可加「transformers 已有 PR，但作者自标小道消息，等一手」。
- ✅ 【道】层素材：同一份权重，推理时把中间层重复跑几遍就涨智能——「用计算时间换参数空间」。
- ❌ 不能抄：85 tok/s（Spark 粗测）、100+ tok/s（Strata）、前端 case 主观评价。

---

## 2. loop 项目技术核查

### 2.1 它是什么

`jasontitus/loopedqwen`（358 star / 43 fork / MIT / created 2026-11-24 / push 12-05）：
- 核心思路：把 Qwen 中间层重复跑 T 遍（T=2/3，甚至 8），配 small cross-pass mixers + LoRA，40 层模型 → 有效 56/72 层。
- Qwen4 版 adapter：`sliderforthewin/Looped-Qwen4-35B-A3B`（22.8MB，MIT，Step 40，0 个 LoRA 权重生效，纯 HCWorkspace + 4 个 QSA HCCrossPassMixer）。
- **跑得到它的引擎**：sushi v1.9.2+（Cooler 原生内核）、vLLM（H100）、scalable MLX。**llama.cpp 不行**。

### 2.2 llama.cpp 能跑 loop 吗

**答案：没有。** 查证 `ggml-org/llama.cpp` 全部 loop 相关 PR：
- Inkling-2-Mini loop（`inkling2_loop`）：一堆 PR 全 open，bug 一堆（nan、显存、tool_choice 循环到 max_tokens）
- SenseNova Loop（#32588）：官方贡献，仍 open 未合并
- **Qwen4-35B-A3B 的 loop adapter：零支持**

根因：loop adapter 依赖自定义算子（`HCWorkspaceEntry` / `HCCrossPassMixer` / `delta_rms_match` / LoopCD-Hidden），只存在于 sushi 的 Metal 内核和 vLLM 插件里，llama.cpp 计算图没有这些算子，不是加参数能解决。

### 2.3 档位机制（我前两版图讲错过，以此为准）

depth 是**启动参数**（`--loop-depth 2/3`）或 `~/.sushi/model-settings.json` 配置，Web UI 改完要 **reload 模型**才生效——**不是请求级参数**。所以同一时刻服务只有一个档位。官方建议：T=2 是日常甜点（代码 54 tok/s @ M1 Max 4bpw，76–88% of stock），T=3 给难推理（约 52–56% of stock）。

### 2.4 收益（官方实测，标注硬件/样本量）

- H100 上 8 套 681 题：Stock 75.37% → T=3 81.08%（+5.71pp，7 胜 1 平 0 负）。
- M5 Ultra 上 LCB v6 10 题：stock 6/10 → T=2 10/10、T=3+LoopCD 10/10（-13.5% token）。**n=10 只是方向性检查，不是榜单成绩。**
- 老 M1 Max 32GB 4bpw：stock 代码档 64.4/61.8/58.2 tok/s（4k/8k/16k），loop T=2 保持 76–88%。
- 结论：**推理/代码类任务变强，简单任务没差甚至白慢**——匹配"开发助理"用途，不匹配纯写作。

---

## 3. 量化质量：GGUF Q4_K_XL vs STQ-4bpw（会不会降智）

### 3.1 可用的可比数据

| 量化 | 相对 BF16 的 KLD | top-1 一致率 | 来源 |
|---|---|---|---|
| **sushi STQ-4bpw** | **0.0499** | 93.68% | sushi 官方 README（8-category reading，first-EOS） |
| GGUF Q4_K_M（Qwen4-35B uncensored 改版） | 0.0655 | 90.52% | HF `AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF`，87 个 4096-token 窗口 |
| GGUF Q8_0（同上，近无损上限） | 0.0510 | 91.60% | 同上 |

### 3.1b 磁盘与内存实测（2026-12-06 本机坐实）

| 项 | STQ-4bpw 实测值 | 备注 |
|---|---|---|
| 磁盘合计 | **56.82 GiB** | 官方 README 标注；本机逐文件核对一致 |
| ├ 40 个 layer（专家层） | 16.0 GB（15.15 GiB） | 常驻内存 |
| ├ model-trunk + trunk-stq | 3.4 GB（2.27 GiB） | 常驻 |
| ├ mtp-0 | 401 MB（442 MiB） | 常驻 |
| └ **ngram-00000~00010（11 个）** | **~38 GB（38.15 GiB）** | **留 SSD、不占内存，但必须下** |
| 内存常驻 | ~18.4 GiB（GPU 权重） | +KV 后 48GB 上可配 1M |
| 缺 ngram 的后果 | 启动报 `missing ngram-00000.safetensors, which its weights index names` | 无法加载，不是降级 |

> ⚠️ **换档不省磁盘**：3bpw/2.25bpw 的 ngram 表是同一份 38.15 GiB，只省专家层（15.15→11.40→8.59 GiB）。

### 3.1c 下载通路实测（本机）

| 源 | 速度 | 结论 |
|---|---|---|
| HF 官方 + 本地代理（端口按你环境） | **~13.6 MB/s** | ✅ 最快，推荐 |
| hf-mirror 直连 | ~7.3 MB/s | 可用 |
| hf-mirror 16 路并发 | **0 MB/s**（限流） | ❌ 别用 |

### 3.2 ⚠️ 口径警告（必须说清）

上面三行**不能严格横比**：
- sushi KLD 用自己的 `sushi kld` 工具、7186 positions、first-EOS 截断、特定 prompt 集、原版 BF16 教师；
- GGUF 那组是 87 个 4096-token 窗口、还是 **uncensored 改版**（用的是 Uncensored 改版，非本方案采用的 Unsloth UD-Q4_K_XL 原版）。
- 测试集/模型版本/工具全不同，数字只可作量级参考。**社区共识：KLD 是量化损失主指标，但必须同题同条件比。**

### 3.3 能确定的与不能确定的

✅ **能确定**：
- 两者都是 4-bit 档，top-1 一致率 90%+ 量级，**没有证据显示换 STQ 会降智**。
- STQ-4bpw 体积 18.4G vs GGUF 35G（n-gram 表处理机制不同）。
- 换引擎后上下文从 llama.cpp 实测 196K 稳 / 262K 崩 → sushi 官方表 48GB 上 1M/1M（8-bit/4-bit KV，需 `--qwen-gdn 16`）。

❌ **不能确定**：
- 「STQ 比 GGUF 质量更优」——没有同题同条件的实验，不能写进部署方案当结论。
- 「完全等价」——量化算法不同，极端任务（严格 schema、复杂 tool calling）可能有差异。

### 3.4 坐实办法：装好后同题 A/B

**（2026-12-06 07:00 已执行，见《Sushi实测报告》§二）** 4 题（质数筛 / FastAPI / 网关架构 / 深层取值）同条件（temp 0.3 / reasoning_effort=low），sushi stock 壳 vs llama UD-Q4_K_XL GGUF 各跑一遍，逐条读答案：

- **正确性/完整度打平，无降智证据**：① 质数筛两者几乎一字不差；② FastAPI 都完整（各有所长）；④ 深层取值都正确。
- **速度**：llama 热态 ~56 t/s；sushi stock 壳 on-demand 稳态 ~38–49 t/s（首问含冷载偏慢）、常驻热态 ~80 t/s。STQ 与 GGUF 是「质量不降、速度口径不同」的 trade-off。
- **判据坑**：两处 `content` 为空是 `max_tokens` 被 `reasoning_content` 吃光的假象（非降智），加大预算重跑即完整。

**回填到部署方案 §三 结论**：STQ-4bpw 相对 GGUF **不降智**，可当助理模型；但「强推」需谨慎——shell 模式 on-demand 速度低于 llama 热态，loop2 质量更高但慢 6×。给读者的口径：**llama.cpp 默认推荐（稳+快+国内直连），sushi 进阶（要 loop/1M/更快热态 decode 才换），壳模式治内存占用**。

1. 选 20–50 条贴近真实用途的题（产品方案、前后端代码、架构设计、测试用例、运维脚本）。
2. 温度设 0，两边各跑一遍，逐条对答案。
3. 代码题跑编译/单测统计通过率，不靠"读起来像不像"。
4. 结果写回本文档 §3.3，再决定部署方案里能不能写"强推"。

---

## 4. 双路线部署结构

**llama.cpp 路线完整保留**（已验证、有实测、文章已写，服务 8000）：
- 给不愿意用 sushi 的读者、给需要回滚的场景、给长文写作（不想要 loop 开销）的场景。

**sushi 路线作为进阶**（等实测跑通再补完整方案和实测数据，服务 12345）：
- 给要 loop 涨代码/Agent 分、要 1M 上下文塞代码库、要更快 decode 的场景。
- 两套不能同时常驻（48GB 装不下两份 35B），按需错峰切换。

---

## 5. 数据来源

- 刘聪 NLP 公众号两篇（2026-12-04 / 12-06）；第二篇正文经搜狗快照还原。
- `jasontitus/loopedqwen` README / `runs/qwen4_35b_v41/SCORECARD_QWEN4_35B.md` / `docs/SUSHI_QWEN4_35B.md`（GitHub API，2026-12-05）。
- `beamivalice/sushi` README / `docs/usage-loop.md` / `blog/qwen4-35b-loop.md` / `docs/quality-kld.md` / `docs/qwen4-kld.md`（GitHub API，2026-12-05）。
- HF `AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF` 模型卡（2026-12-05 抓取）。
- `ggml-org/llama.cpp` issues/PR 搜索 API（2026-12-05）。

> 外部项目与榜单会随时间变（2026-12 观测值），引用前实查。
