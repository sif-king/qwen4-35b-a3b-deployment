#!/usr/bin/env bash
# 用完即卸：卸载 35B、保留 router 壳（壳继续 0 权重常驻，随时再调）
# 用法：bash deploy/unload-qwen4.sh [端口]   # 默认 8000
set -uo pipefail
PORT="${1:-8000}"
URL="http://127.0.0.1:${PORT}"
MID="Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002"

# 壳在吗
if ! curl --noproxy '*' -s -o /dev/null -m 3 "${URL}/health"; then
  echo "❌ 端口 ${PORT} 无 router 壳（health 不通），无模型可卸。先 bash deploy/start-router.sh ${PORT}"
  exit 1
fi

echo "=== 卸载 35B（保留 router 壳）==="
echo "  卸前: $(curl --noproxy '*' -s -m 5 "${URL}/v1/models" 2>/dev/null | python3 -c "
import json,sys
try:
  d=json.load(sys.stdin)
  for m in d.get('data',[]):
    if 'Qwen4-35B' in m.get('id',''): print('  ',m.get('id'),'→',m.get('status',{}).get('value'))
except: print('  (未知)')
" 2>/dev/null)"
# router 原生 /models/unload，参数名是 model（实测：用 id 会报 'model is not found'）
RESP=$(curl --noproxy '*' -s -m 10 -X POST "${URL}/models/unload" -H 'Content-Type: application/json' -d "{\"model\":\"$MID\"}")
echo "  卸载响应: ${RESP}"
# 轮询确认 unloaded（卸载是异步的，~1-2s）
for i in $(seq 1 10); do
  ST=$(curl --noproxy '*' -s -m 5 "${URL}/v1/models" 2>/dev/null | python3 -c "
import json,sys
try:
  d=json.load(sys.stdin)
  for m in d.get('data',[]):
    if m.get('id')=='$MID': print(m.get('status',{}).get('value'))
except: print('?')
" 2>/dev/null)
  [ "$ST" = "unloaded" ] && { echo "  ✅ 已卸载（unloaded），壳保留。再调模型时按需重载（~3.2s）。"; exit 0; }
  sleep 1
done
echo "  ⚠️ 仍为 ${ST}，可再查 ${URL}/v1/models"
