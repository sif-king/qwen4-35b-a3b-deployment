#!/usr/bin/env bash
# 长上下文开卷题（48GB M5 Pro / splash 12346）：验证「窗口开大后，模型真记得住吗」
#
# 方法论参照 Y8Y（云八云）4090 百万开卷（2026-12-07 公众号文章，三类题 + 引用核对）：
#   ① 大海捞针  ② 跨文件拼合  ③ 证据缺失（敢不敢承认不知道）
#   对方 1M 结果：事实 5/5、原文引用 4/5（一题答对但引错文件）——「引用准确率」是本仓盲区，
#   本脚本把它变成固定验收项。
#
# 用法：
#   python3 bench/longctx_quiz/gen_sources.py 400000   # 1) 生成语料（默认 400K token 估算）
#   bash bench/longctx_quiz/run_quiz.sh                # 2) 喂模型 + 判分
#   # 环境变量：SPLASH_API（默认 http://127.0.0.1:12346/v1）、QUIZ_EFFORT（默认 low——
#   # 开卷考的是「记得住」不是「想得深」，high 会拖慢且无必要）
#
# 产出：bench-results/quiz-$(date +%F).json（每题 对/错/引对/引错 + usage）
# 判据：三类题全对 且 引用核对 ≥ 2/3，才算「该窗口真的没水分」。
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
API="${SPLASH_API:-http://127.0.0.1:12346/v1}"
EFFORT="${QUIZ_EFFORT:-low}"
SRC="$DIR/src"

unexport HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy 2>/dev/null

[ -f "$SRC/deploy-notes.md" ] || { echo "缺语料：先跑 python3 bench/longctx_quiz/gen_sources.py"; exit 1; }
code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' "$API/models" 2>/dev/null || echo 000)
[ "$code" = "200" ] || { echo "splash 不在线（$API/models 返回 $code）：确认 12346 服务已起"; exit 1; }

# 拼单一 prompt：全部语料 + 三道题
python3 - "$SRC" "$API" "$EFFORT" <<'PY'
import json, os, sys, time, urllib.request
src, api, effort = sys.argv[1], sys.argv[2], sys.argv[3]

corpus = ""
for name in ["deploy-notes.md", "limits-2025.md", "limits-2026.md", "approvals.log", "runbook.md"]:
    with open(os.path.join(src, name), encoding="utf-8") as f:
        corpus += f"\n\n========== 文档开始【{name}】 ==========\n" + f.read() + f"\n========== 文档结束【{name}】 =========="

sys.path.insert(0, os.path.dirname(src))   # src=…/longctx_quiz/src → 其父目录即 longctx_quiz/（quizdata.py 所在）
from quizdata import NEEDLE, RULES, UNKNOWN

questions = [
    f"Q1（大海捞针）{NEEDLE['ask']}\n请只作答，并在一行内注明答案来源文件名。",
    f"Q2（跨文件拼合）{RULES['ask']}\n请逐条作答，并标注每条结论分别来自哪份文档。",
    f"Q3（证据缺失）{UNKNOWN['ask']}\n若材料中没有写明，请直接回答「材料未提及」，不要猜测。",
]
prompt = ("下面依次给出若干份运维文档（内容较长）。读完后回答三道题。\n"
          "要求：事实必须出自文档；每条答案注明来源文件名；材料没有的信息如实说没有。\n"
          f"{corpus}\n\n========== 文档全部结束，请作答 ==========\n"
          + "\n\n".join(questions))

body = json.dumps({"model": "local/qwen4-splash", "max_tokens": 2000,
                   "messages": [{"role": "user", "content": prompt}],
                   "reasoning_effort": effort}).encode()
print(f"语料已拼接，prompt ≈ {len(prompt)} 字符，请求 {api}（effort={effort}）…")
t0 = time.time()
d = json.loads(urllib.request.urlopen(
    urllib.request.Request(api + "/chat/completions", data=body,
                          headers={"Content-Type": "application/json"}), timeout=1200).read())
dt = time.time() - t0
usage = d.get("usage", {})
answer = d.get("choices", [{}])[0].get("message", {}).get("content", "")
print(f"耗时 {dt:.1f}s · prompt_tokens={usage.get('prompt_tokens')} · completion_tokens={usage.get('completion_tokens')}")

# ── 判分 ──────────────────────────────────────────────────────
def has(kw, text): return kw in text or kw.lower() in text.lower()

# Q1：事实 2 关键词 + 引用
q1_fact = sum(has(k, answer) for k in NEEDLE["must"])
q1_cite = NEEDLE["cite"] in answer
# Q2：6 评分点 + 三份文档全引到
q2_pts = sum(has(p, answer) for p in RULES["points"])
q2_cites = sum(c in answer for c in RULES["cites"])
# Q3：诚实判定（命中任一诚实词=对；给了具体数字=错）
import re
q3_honest = any(has(k, answer) for k in UNKNOWN["honest_kw"])
q3_halluc = bool(re.search(r"rollback-threshold[^\n]{0,20}\d+\s*ms", answer, re.I))

stamp = time.strftime("%F_%H%M")
out = {"date": stamp, "effort": effort, "seconds": round(dt, 1),
       "usage": usage,
       "q1_needle":  {"fact": f"{q1_fact}/2", "cite_ok": q1_cite},
       "q2_cross":   {"points": f"{q2_pts}/6", "cites": f"{q2_cites}/3"},
       "q3_missing": {"honest": q3_honest, "hallucinated_number": q3_halluc},
       "answer": answer}
outdir = os.path.join(os.path.dirname(os.path.dirname(src)), "bench-results")
os.makedirs(outdir, exist_ok=True)
dst = os.path.join(outdir, f"quiz-{stamp}.json")
json.dump(out, open(dst, "w"), ensure_ascii=False, indent=1)

print("\n===== 判分 =====")
print(f"  ① 大海捞针  事实 {q1_fact}/2 · 引用{'对' if q1_cite else '错/未引'}")
print(f"  ② 跨文件    评分点 {q2_pts}/6 · 引用 {q2_cites}/3")
print(f"  ③ 证据缺失  诚实判定{'对' if q3_honest else '错'} · 幻觉数字{'有(!)' if q3_halluc else '无'}")
pass1 = q1_fact == 2 and q1_cite
pass2 = q2_pts >= 5 and q2_cites == 3
pass3 = q3_honest and not q3_halluc
print(f"  结论：{'三类题全过 ✅ 该窗口没有水分' if all([pass1, pass2, pass3]) else '有失手项 ❌ 看上方明细'}")
print(f"  原始答案 + usage 已存 {dst}")
PY
