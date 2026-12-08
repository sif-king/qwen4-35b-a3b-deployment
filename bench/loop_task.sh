#!/usr/bin/env bash
# 「打字快 ≠ 干活快」对照（48GB M5 Pro / splash 12346）：
# 参照 Y8Y 4090 实测揭示的盲区——decode 速度（t/s）高的配置，真实任务完成时间未必更短
# （对方 MTP 4.59s 完成、11 次工具零无效；DFlash2 7.33s、15 次含 2 次无效）。
# 本脚本把一个【固定代码修复任务】跑 N 轮，记录 总完成时长 + 是否真修对 + token 数，
# 作为「任务完成时长」指标基线。做 loop A/B 时：当前 loop 档跑一遍 → 手动重启 splash
# 换 loop 档 → 再跑一遍 → 比两次的「完成时长 + 修对率」，而不是比 t/s。
#
# 用法：
#   bash bench/loop_task.sh [N] [标签]        # N 默认 3，标签默认 auto（结果按标签归档）
#   例：bash bench/loop_task.sh 3 loop-t2     # loop-t2 档跑 3 轮
#       bash bench/loop_task.sh 3 no-loop     # 关 loop 重启后再跑 3 轮，标签 no-loop
#   SPLASH_API（默认 12346）；QUIZ_EFFORT 不影响（此任务不考检索，用 low 即可）
#
# 判据：跨标签比「平均每轮完成时长」+「修对率」。修对=输出含正确改法的关键符号。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
API="${SPLASH_API:-http://127.0.0.1:12346/v1}"
N="${1:-3}"; TAG="${2:-auto}"
unexport HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy 2>/dev/null

[ -f "$ROOT/README.md" ] || { echo "在错误目录跑（找不到仓根）"; exit 1; }

# 固定任务：一个有 off-by-one 的求和函数，要求定位并修复。正确答案必须把 < 改 <=。
TASK='下面这段 Python 想求 1..n 的和，但结果一直少算最后一项。请定位 bug 并给出修复后的完整函数（含 def 行）：
def rsum(n):
    total = 0
    i = 1
    while i < n:
        total += i
        i += 1
    return total
只输出修复后的函数和一句话说明。'

code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' "$API/models" 2>/dev/null || echo 000)
[ "$code" = "200" ] || { echo "splash 不在线（$API/models → $code）"; exit 1; }

echo "=== 任务完成时长对照：标签「${TAG}」 × ${N} 轮 ==="
rows=()
for r in $(seq 1 "$N"); do
  out=$(python3 - "$API" "$TAG" "$r" "$TASK" <<'PY'
import json, sys, time, urllib.request
api, tag, rnd, task = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
body = json.dumps({"model":"local/qwen4-splash","max_tokens":500,
  "reasoning_effort":"low",
  "messages":[{"role":"user","content":task}]}).encode()
t0=time.time()
d=json.loads(urllib.request.urlopen(urllib.request.Request(
    api+"/chat/completions",data=body,headers={"Content-Type":"application/json"}),timeout=600).read())
dt=time.time()-t0
a=d.get("choices",[{}])[0].get("message",{}).get("content","")
u=d.get("usage",{})
# 修对的关键特征＝循环条件改成了「i <= n」（漏项修复的核心）。只看这一点，
# 不受模型解释文字里残留 "i < n"（"把 i < n 改为…"）干扰。
fixed = ("i <= n" in a) or ("i<=n" in a)
print(f"{dt}\t{fixed}\t{u.get('prompt_tokens',0)}\t{u.get('completion_tokens',0)}\t{a.strip()[:80]!r}")
PY
  )
  read -a f <<< "$out"
  dt="${f[0]}"; fixed="${f[1]}"; pt="${f[2]}"; ct="${f[3]}"
  status="✅修对"; [ "$fixed" = "True" ] || status="❌未修对"
  rows+=("轮${r}  ${dt}s  ${status}  prompt=${pt} completion=${ct}")
  echo "  轮${r}  ${dt}s  ${status}"
done

# 汇总
echo "──── 标签「${TAG}」汇总（${N} 轮）────"
for line in "${rows[@]}"; do echo "  $line"; done
python3 - "${rows[@]}" <<'PY'
import sys, statistics
vals=[]
for l in sys.argv[1:]:
    s=l.split()[1]
    try: vals.append(float(s))
    except: pass
if vals:
    print(f"  平均完成时长 {statistics.mean(vals):.2f}s（n={len(vals)}）· 修对率 {sum(1 for l in sys.argv[1:] if '修对' in l and '未' not in l)}/{len(vals)}")
    print(f"  → A/B 时：换 loop 档重启再跑一遍，比两标签的「平均完成时长 + 修对率」，别比 t/s。")
PY
echo "（工具调用次数/无效调用需接真 agent harness，本基线未含——见《部署与验证方案》§15.4 说明）"
