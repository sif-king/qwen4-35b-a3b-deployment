#!/usr/bin/env bash
# launchd 专用：前台常驻起 router 壳（0 权重，按需加载 35B）。
# 给 ~/Library/LaunchAgents/com.user.qwen4-router.plist 的 ProgramArguments 用。
# ⚠️ 与 start-router.sh 的区别：本脚本【无幂等探测、纯前台常驻】——launchd 的 KeepAlive
#    需要它一直活着；若复用 start-router.sh 的"端口占用就 exit 0"会被 KeepAlive 反复拉起成死循环。
# 引擎 build 号会涨 → 动态解析仓内最新 llama-b*/llama-server，不钉死（配置纪律：会变的值不写死）。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${PORT:-8000}"
WEIGHTS="$ROOT/deploy/weights"
PRESET="$ROOT/deploy/router-preset.ini"

# 动态解析引擎（不写死 b 号）：仓内最新 llama-b* 预编译目录 > bin/ 自编译
LLAMA_BIN="${LLAMA_BIN:-}"
if [ -z "$LLAMA_BIN" ]; then
  LLAMA_BIN="$(ls -d "$ROOT"/llama-b*/llama-server 2>/dev/null | sort -r | head -1)"
  [ -n "$LLAMA_BIN" ] && [ -x "$LLAMA_BIN" ] || LLAMA_BIN="$ROOT/bin/llama-server"
fi
[ -x "$LLAMA_BIN" ] || { echo "[launchd-serve] 找不到 llama-server：$LLAMA_BIN" >&2; exit 1; }
[ -f "$PRESET" ]  || { echo "[launchd-serve] 缺 preset：$PRESET" >&2; exit 1; }
[ -d "$WEIGHTS" ] || { echo "[launchd-serve] 缺权重目录 $WEIGHTS（先跑 deploy/download.sh）" >&2; exit 1; }

echo "[launchd-serve] $(date '+%F %T') 起 router 壳：engine=$(basename "$(dirname "$LLAMA_BIN")") port=$PORT"
# 前台常驻（exec 替换 shell，成为 launchd 直接管的那个进程；崩溃=非 0 退出→KeepAlive 拉回）
exec env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
  "$LLAMA_BIN" --models-dir "$WEIGHTS" --models-preset "$PRESET" \
  --models-max 1 --host 127.0.0.1 --port "$PORT" --metrics
