---
permalink: /
title: 本地部署 Qwen4-35B-A3B 完整指南（Mac / Apple Silicon）
---

# 本地部署 Qwen4-35B-A3B

在 Mac / Apple Silicon 上把 Qwen4-35B-A3B 跑起来的**实战教程**：splash / llama.cpp / sushi / Ollama 四条引擎路线、196K 与 1M 上下文实测、MoE + MTP 部署、量化档位与完整踩坑记录。附带一个**不下权重、只算内存账**的上下文估算工具。本机数字全部来自实测（48GB 统一内存），引擎版本会迭代、用前实查。

## 四条路线速览

| 路线 | 上下文 | 一句话 |
|---|---|---|
| splash | 原生 1M（实测 500K） | Qwen4 特化：165 t/s 单请求、真合批、loop 不掉速，Qwen 家族优先 |
| llama.cpp | 196K（封顶） | 快、稳、国内直连，日常主力 |
| sushi | 默认 384K、可顶 1M | 要整库塞进上下文或 loop 深推理才用 |
| Ollama | 默认档日常够用 | 两条命令最省心，长上下文保守 |

## 快速导航

- [README（完整指南与脚本清单）](https://github.com/sif-king/qwen4-35b-a3b-deployment)
- [部署与验证方案](https://github.com/sif-king/qwen4-35b-a3b-deployment/blob/main/部署与验证方案.md)
- [实测数据与主流模型对比](https://github.com/sif-king/qwen4-35b-a3b-deployment/blob/main/实测数据与主流模型对比.md)
- [Splash 实测报告](https://github.com/sif-king/qwen4-35b-a3b-deployment/blob/main/Splash实测报告.md)
- [Sushi 实测报告](https://github.com/sif-king/qwen4-35b-a3b-deployment/blob/main/Sushi实测报告.md)
- [AI 可读导航 llms.txt](llms.txt)