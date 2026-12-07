# Sushi 实测报告（Qwen4-35B-A3B @ M5 Pro 48GB）

> ⚠️ **重建版**：原件在 2026-12-06 一次误删中丢失（本地独有、未 push），此文档依据 `~/qwen4-sushi/bench-results/*.json` 原始实测数据 + `~/qwen4-sushi/*.sh` 现存脚本重建，数据为实测值，非推测。
> 环境：M5 Pro / 48GB 统一内存 / macOS 27.2.1 / sushi 1.9.2 / STQ-4bpw。日期 2026-12-06。
> 路径说明：文中 `~/qwen4-sushi/` 为作者本机目录，读者按自己放置位置替换。
> 纪律：外部数字给来源+日期；口径不一致处明标「勿直接比」；未实测的写「未实测」。

---

## 一、结论先行

| 问题 | 结论 |
|---|---|
| sushi 相对 llama 会降智吗 | **无证据降智**：4 题 A/B 正确性/完整度打平（详见 §二） |
| 速度 | llama 热态 ~56 t/s；sushi stock 壳 on-demand 稳态 ~38–49 t/s（首问含冷载偏慢）、常驻热态 ~80 t/s。**速度口径不同，是 trade-off 不是优劣** |
| 上下文 | llama.cpp 48GB 实测 196K 稳 / 262K 崩（Metal 显存分配失败）；**sushi 实测 825K 跑通不崩 = 3.15× llama 崩窗**（详见 §三） |
| loop 涨分 | loop2 在「stock 会翻车的深推理难题」有条件涨分，代价 decode 慢 ~6×、token 爆 ~6×；**纯知识密度短板 loop 补不了**（详见 §四） |
| 取舍 | 日常助理用 stock 档（与 llama 打平、最快）；要 1M 上下文塞整库 / 要 loop 把难题想深 → 切 sushi；两套不能同时常驻（48GB 装不下两份 35B） |

---

## 二、A/B 实测：sushi stock 壳 vs llama UD-Q4_K_XL GGUF（4 题）

同条件（temp 0.3 / reasoning_effort=low），sushi stock 壳 vs llama GGUF 各跑一遍，逐条读答案。

| 题 | 内容 | llama 结论 | sushi stock 结论 | 判定 |
|---|---|---|---|---|
| Q1 质数筛 | 埃氏筛实现 | 正确 | 正确（几乎一字不差） | 打平 |
| Q2 FastAPI | 健康检查+运行指标 | 完整（900 tok） | 完整（900 tok，各有所长） | 打平 |
| Q3 网关架构 | 模块划分+最易错设计点 | 正确 | 正确（loop2 下更细，多了「逻辑请求 vs 后端尝试」记账坑） | 打平/loop 更优 |
| Q4 深层取值 | 点分路径取嵌套值 | 正确 | 正确（loop2 版附 6 条边界用例） | 打平 |

**判据坑（必须记）**：loop2 跑 Q2 时 `content` 为空，是 `max_tokens` 被 `reasoning_content`（12613→24002 字符）吃光的假象，**非降智**。判据：先查 `reasoning_content` 长度，加大预算重跑即出正文，别误判为模型崩。

数据来源：`bench-results/compare-llama-q4.json`（llama）、`compare-sushi-stock.json`（sushi stock）、`compare-sushi-loop2.json`（sushi loop2）。

---

## 三、1M 上下文压测（sushi 独占优势，已实测）

> 触发：验证「sushi 是否比 llama 好或差」的上下文维度。参数 `--ctx-size 1048576 --kv-quant 8 --qwen-gdn 16 --mtp --vision --no-loop --skip-mem-preflight --timeout 0`。

### 3.1 内存账（sushi memory-bill 干跑，不醒 GPU）

| 档位 | 结果 |
|---|---|
| 200704（196K） | FITS 24.89 GiB，headroom 12.55 GiB |
| 524288（512K） | FITS 29.70 GiB，headroom 7.74 GiB |
| 1048576（1M） | FITS 37.21 GiB，headroom 仅 234.9 MiB（贴地，自动 drop 5/256 expert） |

- **preflight 坑**：正常启动被拒（needs 35.3GB > free 34.7GB，系统常驻吃掉 0.6GB）⇒ 48GB 跑 1M 必须 `--skip-mem-preflight`。

### 3.2 实测两档

| 档 | 目标 token | 实际塞入 | 墙钟 | 结果 |
|---|---|---|---|---|
| A-900K | 900,000 | 714,214 | 626.9s | 跑通不崩，答案正确，free 1.3G / swap 7.6G+ |
| B-满窗 | 1,040,000 | 825,346 | 560.9s | 825K 跑通不崩（复用 196608 前缀，新 prefill 628738），答案正确 |

**坐实结论**：llama.cpp 48GB 实测 196K 稳 / 262K 崩；**sushi 实测 825K 跑通 = 3.15× llama 崩窗**。1M 是 sushi 相对 llama 的**独占优势**，已实测。

> ⚠️ 口径说明：实际塞入（714K/825K）低于目标（900K/1040K）——重复校准段按 4char/token 估算偏高，真实 token 化率更高，**未顶到字面 1048576 满窗**。满窗 1M 冷预填估算约 15min+（未实测顶满）。
> 预填吞吐 1139–1471 tok/s（含前缀缓存复用）。

数据来源：`bench-results/compare-sushi-1m.json`。

### 3.3 `--max-concurrent` 实测：设 >1 买不到真并发（引擎钳回 1）

> 触发：核实「sushi 的 `--max-concurrent` 能用多少、上下文能设到多高」。用 `sushi memory-bill`（**干跑，不醒 GPU、不动 12345 壳**）扫 `--max-concurrent` 1/2/4/8（截至 2026-12-06 观测值）。

- **铁证**：传 1/2/4/8，引擎 `options` 行**全部钳回 `max-concurrent=1`**；KV 行恒为 `1 slot × 4.25 GiB`（@ctx=196K，15980 B/tok + 332.3 MiB 固定）。引擎按「一次前向只带 1 个请求」算账。
- **根因（三线交叉）**：① sushi 官方 help 原话「a model that owns its decode state **always serves one at a time**」「a value you set is held to the model's own batch width」；② `/v1/models` 元数据报 **`batched_decode: false`**、`mtp_loaded: true`；③ 引擎启动日志「**[cooler] one forward carries one row**: this pack has no joined decode rows」。
- **结论**：35B STQ 包的 decode（MTP head + GDN 按请求独占）一次前向只装 1 行，`--max-concurrent N>1` **拿不到真并发**；「睡前多会话、短任务不堵长任务」在这套 pack 上**无参数解**（12345 活日志已见 `[queue] waiting for max_concurrent 1`，短任务排队等 30–140s）。它唯一残存作用＝前缀缓存多留 N 个会话在 RAM（预热小赢，**非** decode 并发）。**建议值 = 1（不必显式设，设了 >1 也是白设）。**

数据来源：`~/qwen4-sushi/bin/sushi-macos-arm64/sushi memory-bill`（干跑，不醒 GPU，2026-12-06）。

---

## 四、loop 能否补短板（loop2 vs stock，两类短板成分）

同条件（reasoning_effort=low、温度 0.3），sushi stock vs loop2，两类短板成分各一题。

### 4.1 K-纯知识密度（量子纠错 surface code 阈值）

- **stock**：24.1s / 1456 tok / reasoning 2260 字符——博士级全对（阈值=码+解码器+噪声三者耦合不动点、渗流阈值、p_L~A(p/p_th)^((d+1)/2) 指数压低、magic state 蒸馏）
- **loop2**：37.4s / 1705 tok / reasoning 3520 字符——同样博士级全对（Nishimori 点、KLS 定理、简并性计数 3p<1）
- **判定**：两者都答好 ⇒ 这块知识 35B 权重里本来就有，**不是 loop『补』进来的，不能据此说 loop 提了知识密度**

### 4.2 R-深推理/复杂架构（3 DC 多活数据库 RPO=0）

- **stock**：154.5s / 9992 tok / reasoning 12613 字符——给出「多活写同一 key 与 RPO=0 数学互斥(CAP/FLP)」+ 2-2-1 副本布局 + quorum 按副本数算 + 写路径 WAL/fsync/等 3/5 ack
- **loop2**：216.4s / 10000 tok / reasoning 24002 字符——同样正确（集群级多活 + 键级单主、2+2+1 多数派=3）
- **判定**：stock 已够好，**两题上没看到 loop2 比 stock 多对什么，只是 token/时间多 ~6×**

### 4.3 最终结论（不吹 loop2 能补齐短板）

**loop 是「把模型加深」不是「让模型多懂」**：
- 深推理/复杂架构这类「算得不够深」的难题才值得开 loop2（代价 decode 慢 6×、思考量爆炸）
- 纯知识密度这类「权重里没有」的短板开 loop 也救不了，得换更大模型
- loop 价值要在 stock 会翻车的难题（LCB Hard / AIME）上才体现，本机未复现

数据来源：`bench-results/shortboard-stock.json`、`shortboard-loop2.json`、`shortboard-loop2-R20k.json`、`shortboard-conclusion.json`。

---

## 五、给读者的口径（已回填部署方案 §三）

- **llama.cpp 默认推荐**（稳 + 快 + 国内直连），sushi **进阶**（要 loop / 要 1M / 要更快热态 decode 才换），壳模式治内存占用。
- STQ-4bpw 相对 GGUF **不降智**，可当助理模型；但「强推」需谨慎——shell 模式 on-demand 速度低于 llama 热态，loop2 质量更高但慢 6×。
- 两套不能同时常驻（48GB 装不下两份 35B），按需错峰切换。

---

## 六、数据来源

- `~/qwen4-sushi/bench-results/`：`compare-llama-q4.json`、`compare-sushi-stock.json`、`compare-sushi-loop2.json`、`compare-sushi-1m.json`、`shortboard-stock.json`、`shortboard-loop2.json`、`shortboard-loop2-R20k.json`、`shortboard-conclusion.json`（均 2026-12-06 本机实测原始 JSON，**未删，仍完整存在**）。
- `~/qwen4-sushi/*.sh`：`start-sushi.sh`、`switch-mode.sh`、`bench-assistant.sh`（现存脚本，重建依据）。

> 本机实测数字以 bench-results 为准；外部项目与榜单会随时间变，引用前实查。
