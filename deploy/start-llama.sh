#!/usr/bin/env bash
# llama-server 启动脚本（Mac / Metal，OpenAI 兼容端点）—— 默认档为 Qwen4-35B-A3B
# 参数依据见《部署与验证方案》第三节 + 踩坑预警 ①-⑧
# 用法：./start-llama.sh [思考|非思考]
#   思考模式（默认，写代码/Agent）  采样 temp1.0 top_p0.95
#   非思考模式（日常快问快答）      --reasoning off + temp0.7 top_p0.8 presence1.5
#
# ▸ 换模型 / 换端点 = 覆盖这些环境变量（不设即用 35B 默认值，行为不变）：
#     MAIN_GGUF  主权重文件名（多分片填 shard1；单文件 GGUF 填该文件）
#     MM_GGUF    视觉投影文件名；纯文本模型设 MM_GGUF=none 跳过 --mmproj 省内存
#     MTP_SPEC   MTP 投机深度；不支持 MTP 的模型设 MTP_SPEC=none 关掉投机解码
#     LAZY_MODE  n-gram SSD offload；无 n-gram 表的模型可设 LAZY_MODE=off
#     PORT       端口（多模型并跑各用不同端口）
#     CTX        上下文档位（默认 200704；实测阶梯 131K 贴地 / 196K 可稳跑 / 262K 崩，见 bench/ctx_sweep.sh）
#     SLEEP_IDLE_SECONDS  闲置多少秒后 server 进入 sleep 卸载模型省内存（默认 -1=关闭纯常驻；如要 keep-alive 设 1800=30min）
#   例：纯文本模型 qwen4-27B：
#     MAIN_GGUF=qwen4-27b-q4_K_XL.gguf MM_GGUF=none PORT=8001 bash deploy/start-llama.sh 思考
set -uo pipefail

# 仓库根（脚本在 deploy/ 下，向上一级；clone 即用，无需改路径）
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WEIGHTS="$ROOT/deploy/weights"

# 权重/端点旋钮：默认 = 35B 现状（不设环境变量行为完全不变）；换模型只改这几个值
MAIN_GGUF="${MAIN_GGUF:-Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf}"
MM_GGUF="${MM_GGUF:-mmproj-BF16.gguf}"
MTP_SPEC="${MTP_SPEC:-2}"            # MTP 投机深度；none=关投机（无 MTP 头的模型用）
LAZY_MODE="${LAZY_MODE:-on}"          # n-gram SSD offload；无 n-gram 表的模型可设 off
# 引擎自动发现：LLAMA_BIN 环境变量 > 仓内最新 llama-b* 预编译目录 > bin/ 自编译目录
# （build 号会随引擎迭代涨，这里不钉死版本号；用前实查 GitHub releases 最新 build）
LLAMA_BIN="${LLAMA_BIN:-}"
if [ -z "$LLAMA_BIN" ]; then
  LLAMA_BIN="$(ls -d "$ROOT"/llama-b*/llama-server 2>/dev/null | sort -r | head -1)"
  [ -n "$LLAMA_BIN" ] && [ -x "$LLAMA_BIN" ] || LLAMA_BIN="$ROOT/bin/llama-server"
fi
[ -x "$LLAMA_BIN" ] || { echo "找不到 llama-server，先下载解压预编译包（见 README 第二节），或设 LLAMA_BIN 指向自编译产物"; exit 1; }
[ -f "$WEIGHTS/$MAIN_GGUF" ] || { echo "缺主权重 $MAIN_GGUF（在 $WEIGHTS 下），先跑 download.sh 或设 MAIN_GGUF=<你的分片文件名>"; exit 1; }

MODE="${1:-思考}"
PORT="${PORT:-8000}"
# 上下文档位：默认 200704（196K，48GB 可稳跑、不崩；冷 prefill 较慢、free 贴地）。
# 三档实测（2026-12-04，48GB + UD-Q4_K_XL，单槽位，预填探针「冷」口径、喂入量永远比窗口小一截）：
#   131072（131K）实际喂入 76207 tok 冷 prefill 98.7s ≈772 t/s、free 7%（快、保守档）
#   200704（196K）实际喂入 161758 tok 冷 prefill 358.6s ≈451 t/s（约 6 分钟，喂到窗口 200704 的 81%）、不崩、free 10%（默认档，更大但 prefill 慢）
#   262144（262K）Metal 显存分配失败直接 abort 崩 —— 别开
# 说明：满窗冷 prefill 只有在你一次塞满整个窗口时才发生；日常对话不会满窗，decode 速度各档相同（~56 t/s）。
# 要更大上下文用默认 200704；要又快又有余量降 CTX=131072。越长越吃 KV，上限以 bench/ctx_sweep.sh 实测为准。
CTX="${CTX:-200704}"
# 闲置自动 sleep（对标 Ollama KEEP_ALIVE 的半卸载版）：闲置 N 秒后 server 释放 GPU 显存 + 降功耗，
# 模型 mmap 冷页交给 macOS 自然换出；-1=关闭（纯常驻，本仓默认）。
# ⚠️ 默认 -1（纯常驻）= 不设环境变量时行为与改动前完全一致；本脚本是「常驻权重」模式。
# 「平时 0 权重待机、要用才加载」请走 router 壳 deploy/start-router.sh（冷载 ~3.7s，见部署方案 §5.7）。
# 注意：这是「sleep」非「模型彻底卸载」——进程不退、mmap 句柄保留，下次调用从 swap/SSD 换回。
SLEEP_IDLE_SECONDS="${SLEEP_IDLE_SECONDS:--1}"

# 主模型：多分片填第一个分片，llama.cpp 自动找后续分片；纯文本/无 MTP 模型按需关 mmproj/MTP
COMMON=(
  -m "$WEIGHTS/$MAIN_GGUF"
  -fa on --jinja                            # Flash Attention + 模型自带 Jinja 模板（多模态必需）
  -c "$CTX"                                 # 上下文档位（默认 200704=196K，CTX=xxx 可覆盖；实测阶梯见 bench/ctx_sweep.sh）
  --load-mode mmap --lazy-mode "$LAZY_MODE" # mmap 加载；LAZY_MODE=on 把 n-gram 表 offload 到 SSD
  --parallel 1                             # 单槽位：默认 4 槽每槽各占一份 KV（4× 内存），自用单实例省 3/4 KV（2026-12-04 实测 free 5%→53%）
  --host 127.0.0.1 --port "$PORT"
  --metrics
  --sleep-idle-seconds "$SLEEP_IDLE_SECONDS"  # 闲置 N 秒后 sleep 卸载模型（SLEEP_IDLE_SECONDS，-1=关闭常驻）
)
# 视觉投影：纯文本模型 MM_GGUF=none 时跳过（省内存）
if [ "$MM_GGUF" != "none" ] && [ -f "$WEIGHTS/$MM_GGUF" ]; then
  COMMON+=(--mmproj "$WEIGHTS/$MM_GGUF")
elif [ "$MM_GGUF" != "none" ]; then
  echo "  ⚠️  未找到视觉投影 $MM_GGUF，本次跳过 --mmproj（识别图需补上或设 MM_GGUF=none）"
fi
# MTP 投机解码：全在显存时 2 最快（见踩坑③）；无 MTP 头模型 MTP_SPEC=none 关闭
if [ "$MTP_SPEC" != "none" ]; then
  COMMON+=(--spec-type draft-mtp --spec-draft-n-max "$MTP_SPEC")
fi

if [ "$MODE" = "思考" ]; then
  SAMPLING=(--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0)
else
  SAMPLING=(--reasoning off --temp 0.7 --top-p 0.8 --top-k 20 --presence-penalty 1.5)
fi

echo "=== 启动 llama-server（$MODE 模式，端口 ${PORT}，主权重 ${MAIN_GGUF}）==="
echo "  旋钮: MM_GGUF=$MM_GGUF MTP_SPEC=$MTP_SPEC LAZY_MODE=$LAZY_MODE CTX=$CTX SLEEP_IDLE_SECONDS=$SLEEP_IDLE_SECONDS"
echo "  注意：不写 -ngl，让引擎自动显存适配（见踩坑②）"
# 清代理变量，避免本地探测被透明代理拦（3.8 经验）
env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
  "$LLAMA_BIN" "${COMMON[@]}" "${SAMPLING[@]}"
