# Qwen4-35B-A3B on Mac: Local Deployment Guide

A reusable llama.cpp pipeline for running **Qwen4-35B-A3B** locally on macOS / Apple Silicon — download → serve → verify → on-demand load. Every number below is measured on one machine: **M5 Pro / 48GB unified memory**.

> **Why this repo:** most "run a 35B locally" guides stop at `ollama pull`. This one is a full pipeline you can re-point at the next model by changing a few env vars — plus the measured limits that decide whether it actually works on your machine.

## Key facts (measured)

| Item | Result |
|---|---|
| Context window | **196K stable** (llama.cpp default tier) · 262K **crashes** (Metal allocation failure) · up to **1M** via the **splash** route (native 1M; measured stable at 500K, full 1M untested) |
| Generation speed | **~56 tok/s** (decode 512 tok, MTP on, `reasoning_effort=low`) |
| Prefill | 196K of long material ≈ **6 min** (one-time cost, not generation speed) |
| Download vs RAM | weights **~36GB** on disk ≠ **~24.7G** resident (n-gram table stays on SSD) |
| Parameters | 35B MoE core (≈3B active/token) + 20B n-gram embeddings + 2B MTP head ≈ **57B total** |

Measured 2026-12 (llama.cpp b12977 · splash 1.7.7); engine and model iterate, verify before citing.

## Quick start

```bash
bash deploy/download.sh                              # fetch weights
CTX=200704 bash deploy/start-llama.sh 思考            # serve, 196K context (thinking mode)
bash deploy/verify.sh                                # 7 checks in another terminal
```

Want to know how much context *your* machine can actually hold? `bash bench/ctx_sweep.sh` sweeps tiers and reports what survives (it does load the model — expect it to take a while).

## Four routes (pick by your bottleneck)

| Route | Context | Trade-off |
|---|---|---|
| **splash** (Qwen4-specialized) | **native 1M** (measured stable at 500K) | 165 tok/s single-request · 4-way real batching (~62 tok/s total) · loop costs only ~10% speed; Qwen-family first choice; also loads community GGUF |
| **llama.cpp** (daily default) | **196K** | Fast, stable, direct download in China; 262K crashes |
| **sushi** | **384K default**, 1M possible | 0-weight shell + deeper loop reasoning; on-demand ~38–49 tok/s; weights from HF |
| **Ollama** | **default tier only** | Two commands, simplest; its 20B vocabulary table sits in RAM, so raising context hits the ceiling earlier |

Measured on 48GB — don't copy the tiers to a smaller machine.

## What's inside

- `README.md` — main guide (Chinese): TL;DR, route comparison, quant tiers, context sweep, porting to the next model
- `部署与验证方案.md` — full plan incl. model architecture, generation comparison, vllm-metal evaluation
- `实测数据与主流模型对比.md` — all local measurements + pricing/cost math vs cloud
- `TROUBLESHOOTING.md` — 14 documented pitfalls
- `Splash实测报告.md` / `引擎选型卡.md` — the splash route (165 tok/s, native 1M, batching) + engine-routing decision card
- `Sushi实测报告.md` / `Sushi操作手册.md` — the sushi route, measured and operated
- `deploy/` — pipeline scripts · `bench/check-memory.sh` — context-ceiling estimate without downloading weights · `bench/` — measured sweep + cross-generation A/B

## Who this is for

- Apple Silicon (M1–M5), **≥32GB** memory, want a 35B-class MoE with long context and data that never leaves the machine.
- **Not** for Intel Mac / Windows / NVIDIA (NVIDIA goes SGLang/vLLM + NVFP4 — see the extension section in the repo).

## Notes on honesty

Where external benchmarks disagree, this repo says so instead of picking a number (see the AA comparison-group note in `实测数据与主流模型对比.md`). Numbers that drift (engine builds, live leaderboards) carry a date and a "verify before use" note.
