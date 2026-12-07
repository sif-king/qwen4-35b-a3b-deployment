#!/usr/bin/env bash
# router 壳启动脚本（Mac / Metal，OpenAI 兼容端点）—— 平时 0 权重常驻，按需加载 35B
# 设计（2026-12-05 实测，见 bench/sleep_idle_baseline.txt）：
#   - 壳本身 0 模型常驻、内存极小，只解决「调模型随时调得通」
#   - 35B 按需加载：冷载 ~3.7s / 卸载后重载 ~3.2s（快，故不需 30min 常驻）
#   - 用完调 deploy/unload-qwen4.sh 卸 35B、留壳
# 用法：bash deploy/start-router.sh [端口]   # 默认 8000
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${1:-8000}"
URL="http://127.0.0.1:${PORT}"
PRESET="$ROOT/deploy/router-preset.ini"
WEIGHTS="$ROOT/deploy/weights"

# 幂等：端口已有服务（health=200）就不重复拉，避免端口冲突
if curl --noproxy '*' -s -o /dev/null -m 3 "${URL}/health"; then
  echo "✅ 端口 ${PORT} 已有服务（health=200），跳过拉起。"
  echo "   当前 35B 状态：$(curl --noproxy '*' -s -m 5 "${URL}/v1/models" 2>/dev/null | python3 -c "
import json,sys
try:
  d=json.load(sys.stdin)
  for m in d.get('data',[]):
    if 'Qwen4-35B' in m.get('id',''): print('  ',m.get('id'),'→',m.get('status',{}).get('value'))
except: print('  (未知)')
" 2>/dev/null)"
  exit 0
fi

# 引擎自动发现（同 start-llama.sh：不钉死版本号）
LLAMA_BIN="${LLAMA_BIN:-}"
if [ -z "$LLAMA_BIN" ]; then
  LLAMA_BIN="$(ls -d "$ROOT"/llama-b*/llama-server 2>/dev/null | sort -r | head -1)"
  [ -n "$LLAMA_BIN" ] && [ -x "$LLAMA_BIN" ] || LLAMA_BIN="$ROOT/bin/llama-server"
fi
[ -x "$LLAMA_BIN" ] || { echo "找不到 llama-server，先解压预编译包（见 README 第二节），或设 LLAMA_BIN"; exit 1; }
[ -f "$PRESET" ]   || { echo "缺 preset $PRESET（先建 router-preset.ini）"; exit 1; }
[ -d "$WEIGHTS" ]  || { echo "缺权重目录 $WEIGHTS，先跑 deploy/download.sh"; exit 1; }

echo "=== 启动 router 壳（端口 ${PORT}，0 模型常驻，按需加载 35B）==="
echo "  preset: $PRESET"
echo "  旋钮: MODELS_MAX=1（同时只驻 1 个模型，用完可 unload）"
# 清代理变量，避免本地探测被透明代理拦（3.8 经验）
env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
  "$LLAMA_BIN" --models-dir "$WEIGHTS" --models-preset "$PRESET" \
  --models-max 1 --host 127.0.0.1 --port "$PORT" --metrics
