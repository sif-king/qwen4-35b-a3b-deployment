#!/usr/bin/env bash
# ensure-qwen4.sh — 幂等地确保 35B（Qwen4-35B-A3B）服务在 :PORT 可用。
# 用法：「agent 在调用 35B 之前」或「人」执行。逻辑：探测 /health → 通=READY；不通=给出拉起指令。
#
# ⚠️ 沙箱特性（重要，见 TROUBLESHOOTING ⑩）：
#   真正「拉起并保活到本会话结束」必须由【调用方】以「被追踪的后台任务」运行 start-llama.sh。
#   脚本内部若用 `&` 起子进程再退出，会被沙箱 SIGKILL 撕掉。所以本脚本只做【探测 + 指令】，
#   不含 `&`；拉起动作交给调用方（agent 用后台任务 / 人在持久终端）执行。
#
# 退出码：0 = 已就绪（可直接调 35B）；42 = 未运行（调用方需后台拉起后轮询）。
set -uo pipefail
PORT="${PORT:-8000}"
URL="http://127.0.0.1:${PORT}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 探测用 --noproxy '*'（强制豁免所有主机）：本机 shell 有 HTTP_PROXY 指向 127.0.0.1 透明代理，
# 若用 --noproxy localhost 只能豁免 hostname "localhost"，URL 里的 127.0.0.1 没被豁免 → 漏进代理 →
# 无服务端口会返回代理的 502（误判成「在」）。用 '*' 后：有服务=200、无服务=000，判定可靠。
if curl -s -o /dev/null -m 3 --noproxy '*' "${URL}/health"; then
  echo "READY: 35B 服务已在 ${URL}（health=200），可直接调用。"
  exit 0
fi

echo "DOWN: ${URL} 未运行。拉起方式（调用方执行）："
echo "  1) 后台拉起（被追踪任务）:  bash ${ROOT}/deploy/start-llama.sh 思考"
echo "  2) 轮询直到就绪:            while ! curl -s -o /dev/null -m 3 --noproxy '*' ${URL}/health; do sleep 2; done"
echo "     （实测冷启 ~2.4s 到监听、~1s 出首字；给 60s 兜底超时）"
exit 42
