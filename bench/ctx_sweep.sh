#!/usr/bin/env bash
# Qwen4-35B-A3B 上下文档位实测（48GB M5 Pro / UD-Q4_K_XL）
# 目的：不靠猜，实测各上下文档位 ①能不能装下 ②吃掉多少内存 ③长文预填多快，
#       最终给出「本机上限档位」回填进《部署与验证方案》第五节。
#
# 用法：
#   ./ctx_sweep.sh                       # 默认测 32K 65K 131K 196K 262K
#   ./ctx_sweep.sh 131072 262144         # 只测指定的几个档位
#   PREFILL=32768 ./ctx_sweep.sh        # 预填深度提到 32K（默认 8K，越快越好；想贴长文体感再调大）
#   WAIT=480 ./ctx_sweep.sh            # 每档加载超时（默认 300s；首档含冷加载可加大）
#
# 判「装不装得下」的金标准：服务能起、/health=200、预填能出 token。
# 辅证（48GB 是否绷得住）：① KV self size（日志，KV 直接占用）
#   ② memory_pressure 的「free%」（越低越紧，<10% 危险）③ swap 是否上涨。
# 说明：本环境 ps/top 被沙箱限制，故进程级 RSS 读不到；改用系统级
#   memory_pressure（free%）+ sysctl vm.swapusage 作为内存压力信号，反而更贴近
#   「整机能否稳定跑」的真实口径。
set -uo pipefail

# 仓库根（脚本在 bench/ 下，向上一级；clone 即用，无需改路径）
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WEIGHTS="$ROOT/deploy/weights"
# 引擎自动发现（同 start-llama.sh：LLAMA_BIN 环境变量 > 仓内最新 llama-b* 预编译目录）
LLAMA_BIN="${LLAMA_BIN:-}"
if [ -z "$LLAMA_BIN" ]; then
  LLAMA_BIN="$(ls -d "$ROOT"/llama-b*/llama-server 2>/dev/null | sort -r | head -1)"
fi
SHARD1="$WEIGHTS/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
MMPROJ="$WEIGHTS/mmproj-BF16.gguf"
PORT=8100

[ -x "$LLAMA_BIN" ] || { echo "找不到 llama-server：先下载预编译引擎放仓内（llama-bNNNNN/），或设 LLAMA_BIN"; exit 1; }
[ -f "$SHARD1" ]    || { echo "缺权重分片1（先跑 deploy/download.sh 下到齐）"; exit 1; }

# PREFILL = 目标 prompt token 数（预填深度）。每档会自动 cap 到「比该档窗口小 4096」，
# 绝不会超窗；默认 8192（快、任何档都装得下）。想贴近"写长文"体感可 PREFILL=32768。
PREFILL="${PREFILL:-8192}"
WAIT="${WAIT:-300}"             # 每档加载超时秒数
API="http://127.0.0.1:$PORT/v1"

if [ "${#}" -gt 0 ]; then LEVELS=("$@"); else LEVELS=(32768 65536 131072 200704 262144); fi

# 清代理（本地探测防透明代理拦，3.8 经验）
unexport HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy 2>/dev/null

# 读系统内存 free%（memory_pressure 唯一可用的系统级信号）
free_pct(){ memory_pressure -Q 2>/dev/null | grep -oE 'percentage: [0-9]+' | grep -oE '[0-9]+' | head -1; }
# 读 swap 已用（GiB，保留 1 位小数）
swap_gib(){ sysctl -n vm.swapusage 2>/dev/null | grep -oE 'used = [0-9.]+[0-9]' | grep -oE '[0-9.]+' | awk '{printf "%.1f", $1/1024}'; }

echo "=== 上下文扫测：${LEVELS[*]}  |  预填深度=${PREFILL}  |  引擎=${LLAMA_BIN##*/} ==="
echo "基线：free%=$(free_pct || echo ?)  swap=$(swap_gib || echo ?)G"
echo "（每档独立起停服务；总时长≈档数×加载耗时；首档含冷加载最久）"
echo

rows=()
for C in "${LEVELS[@]}"; do
  LOG="$ROOT/bench/ctx_${C}.log"
  echo "── 档位 ${C}（$(awk "BEGIN{printf \"%.1fK\", $C/1024}")）──"

  # 1) 后台起服务（与 start-llama.sh 同一套核心参数，只改 -c；端口 8100 避免与正式服务撞）
  env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
    "$LLAMA_BIN" \
    -m "$SHARD1" \
    --mmproj "$MMPROJ" \
    -fa on --jinja \
    -c "$C" \
    --load-mode mmap --lazy-mode on \
    --parallel 1 \
    --spec-type draft-mtp --spec-draft-n-max 2 \
    --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 \
    --host 127.0.0.1 --port "$PORT" --metrics \
    >"$LOG" 2>&1 &
  SRV=$!
  echo "  已起 PID=$SRV，等待 /health（上限 ${WAIT}s）…"

  # 2) 等健康（轮询，别 sleep 死等）
  ok=0; t0=$SECONDS
  while [ $((SECONDS-t0)) -lt "$WAIT" ]; do
    if curl -s --noproxy '*' -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/health" 2>/dev/null | grep -q 200; then
      ok=1; break
    fi
    if ! kill -0 "$SRV" 2>/dev/null; then break; fi   # 服务中途崩了也早退
    sleep 3
  done

  # 3) 捕获「服务在跑」这一刻的系统内存压力（KV 已分配、权重已加载 = 峰值）
  pv=$(free_pct); pv=${pv:-?}
  sv=$(swap_gib); sv=${sv:-?}

  if [ "$ok" -ne 1 ]; then
    echo "  ❌ 加载失败 / 未在 ${WAIT}s 内健康 —— 该档大概率装不下或加载太慢"
    tail -6 "$LOG" | sed 's/^/     /'
    kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
    rows+=("ctx=${C}  load=FAIL  耗时=$((SECONDS-t0))s  free=${pv}%  swap=${sv}G")
    echo; echo "  ▶ 继续下一档…"; echo
    continue
  fi
  load_s=$((SECONDS-t0))
  echo "  已健康（加载 ${load_s}s）  free=${pv}%  swap=${sv}G"

  # 4) 读日志里的 KV self size（内存占用的直接依据）
  kv=$(grep -oE "KV self size[^0-9]*[0-9.]+ ?(MiB|GiB)" "$LOG" | tail -1)
  kv=${kv:-"未捕获"}
  echo "  KV self size: ${kv}"

  # 5) 喂一段「目标 token 数」的长 prompt，测预填 t/s + 是否真能出字
  #    目标 token = min(PREFILL, C-4096)：永远比本档窗口小一截，绝不超窗、绝不挂死。
  #    每个"这是一个段落。"约 5 个 token，用 repeat = target//5 近似凑够目标 token 数。
  prefill_note=$(python3 - "$PREFILL" "$C" "$API" <<'PY'
import json, sys, time, urllib.request
want, C, api = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
target = min(want, C - 4096)                 # 永远比本档窗口小 4096
repeat = max(1, target // 5)                 # "这是一个段落。" ≈ 5 token
content = "这是一个段落。" * repeat
body = json.dumps({"model":"qwen4","max_tokens":16,
  "messages":[{"role":"user","content":content}]})
try:
    t0=time.time()
    r=urllib.request.urlopen(urllib.request.Request(
        api+"/chat/completions", data=body.encode(),
        headers={"Content-Type":"application/json"}), timeout=600)
    d=json.loads(r.read()); dt=time.time()-t0
    u=d.get("usage",{})
    pt=u.get("prompt_tokens",0)
    c=(d.get("choices",[{}])[0].get("message",{}).get("content") or "")[:40]
    pfs=(pt/dt) if dt else 0
    print(f"  预填 prompt={pt} tok（目标≈{target}）/ {dt:.1f}s ≈ {pfs:.0f} t/s，正文:{c or '(空)'}")
except Exception as e:
    print(f"  ❌ 预填失败: {e}")
PY
  )
  echo "  ${prefill_note}"

  # 6) 杀掉本档服务，进下一档
  kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  rows+=("ctx=${C}  load=OK   耗时=${load_s}s  free=${pv}%  swap=${sv}G  KV=[${kv}]")
  echo "  ▶ 已停，继续下一档…"
  echo
done

# 汇总表
echo "===== 汇总（48GB / UD-Q4_K_XL，预填深度 ${PREFILL}）====="
echo "（判据：load=OK 且 free% 不跌到 <10%、swap 未大涨的档，才是能稳定日常用的档）"
echo "基线对照：扫测前 free%=$(free_pct || echo ?)  swap=$(swap_gib || echo ?)G"
echo "──────────────────────────────────────────────"
[ "${#rows[@]}" -gt 0 ] && for line in "${rows[@]}"; do echo "  $line"; done
echo "──────────────────────────────────────────────"
echo "明细日志：bench/ctx_<档位>.log（每档服务启动日志都在里面）"
echo
echo "下一步：把选定的上限档写进 deploy/start-llama.sh 的默认 CTX，并回填《部署与验证方案》第五节。"
