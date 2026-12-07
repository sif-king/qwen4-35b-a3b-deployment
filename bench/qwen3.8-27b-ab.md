# Qwen3.8-27B 对照数据（同机，供 Qwen4 代际对比溯源）

> **出处注**：下列 3.8 侧数据摘自作者本地 Qwen3.8 部署仓（**未公开**，2026-09 实测）；Qwen4 侧为本仓 2026-12-04 实测。两代引擎不同（3.8 = Ollama/MLX，Qwen4 = llama.cpp）、量化不同（NVFP4 vs GGUF UD-Q4_K_XL）、任务场景也不同，**只作量级参考，别直接相除比倍数**。本文件只是可追溯摘要，完整 12 题 A/B 明细在 3.8 仓 `A_B实测对比报告.md` / `A_B_summary.csv`。

## 生成速度（MTP 口径）

- **3.8 代码生成基线 ~11.7 tok/s → 开 MTP（`draft_num_predict 3`）实测 ~37.8 tok/s（约 3.9×，无损）**。出处：3.8 仓 `Modelfile` 注释（MTP 投机解码段）+ A/B 汇总表 `A_B_summary.csv` 的 MTP 行（Structured Output 任务 37.86 tok/s）。
- **Qwen4-35B-A3B 本仓实测**：decode 512 tok ≈ 56 t/s（含 MTP `--spec-type draft-mtp --spec-draft-n-max 2`，`reasoning_effort=low`），见《实测数据与主流模型对比》§1.2。
- ⚠️ **口径差**：37.8 是 3.8「代码生成任务」的 decode（MTP draft=3）；56 是 Qwen4「512 tok 生成」的 decode（MTP draft-n-max 2、`reasoning_effort=low`）。任务场景不同，**别直接相除得倍数**。

## 质量对比（官方模型卡口径）

| 指标 | Qwen3.8-27B | Qwen4-35B-A3B |
|---|---|---|
| AA 智能指数 | 20 | 25 |
| DeepSWE（软件工程） | 42.2 | 61.8 |

出处：Qwen4 官方模型卡（Hugging Face / 魔搭，2026-12-04，Apache 2.0），同卡给出 3.8-27B 对照值。

## 上下文上限（同机 48GB）

- **3.8（Ollama 路线）**：262144 档超时/崩，装不下（3.8 仓《性能对比与量化指南》）。
- **Qwen4（llama.cpp 路线）**：196K 可稳跑封顶（实际喂入 161758 tok，为窗口的 81%）、262K Metal 崩，见本仓 TROUBLESHOOTING ⑤。
- 两代结论一致：**48GB 都装不下 262K**，差别在引擎路线。

## 复现说明

3.8 仓未公开（作者本地）。需要完整对照数据时联系作者；本文件仅保留对外可引用的摘要与出处指向。