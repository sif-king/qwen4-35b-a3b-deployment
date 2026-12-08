#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成开卷题语料：把「大海捞针 / 跨文件拼合 / 证据缺失」三类题埋进一批长文档，
撑到目标 token 数。输出到 bench/longctx_quiz/src/，供 run_quiz.sh 一次性喂给模型。

用法：
  python3 bench/longctx_quiz/gen_sources.py [TARGET_TOKENS]   # 默认 400000（≈400K，splash 1M 窗口内）
  # 目标 token 是估算口径（1 汉字≈1.3 token，英文语料更省），最终以 usage.prompt_tokens 为准。

设计（参照 Y8Y 百万开卷三类题）：
  ① 大海捞针：NEEDLE.fact_line 埋进 deploy-notes.md 中段（远离首尾，防位置偏差）。
  ② 跨文件拼合：RULES 拆三份文档（旧口径 / 新口径 / 审批日志），须跨文档拼出结论。
  ③ 证据缺失：UNKNOWN.ask 的参数【刻意不写入任何文档】，runbook.md 只放同主题诱饵参数。
"""
import sys, os, random, hashlib
sys.path.insert(0, os.path.dirname(__file__))
from quizdata import NEEDLE, RULES, UNKNOWN, FILLER_SEEDS

random.seed(2026)
TARGET = int(sys.argv[1]) if len(sys.argv) > 1 else 400000
OUT = os.path.join(os.path.dirname(__file__), "src")
os.makedirs(OUT, exist_ok=True)

# ── 生成「填充语料」段落（与题目无关的技术性描述，撑上下文）─────────────
def filler_paras(n):
    """n 段填充语料，主题围绕部署/运维，但不含任何题目答案。"""
    paras = []
    for i in range(n):
        p = f"### 第 {i} 节 运维注记\n"
        p += "；".join(random.sample(FILLER_SEEDS, k=5)) + "。\n"
        p += (f"记录编号 R-{i:05d}。本节描述的是常规操作口径，"
              f"与特定参数取值无关；若与专项文档冲突，以专项文档为准。\n")
        paras.append(p)
    return paras

# ── 各文件内容构造 ───────────────────────────────────────────────────
deploy_notes = []
# deploy-notes.md：题目①埋在中段。前面先铺 N 段填充，再埋事实，再铺 N 段。
half = 40
deploy_notes = [f"# 部署与运维笔记（deploy-notes）\n"]
deploy_notes += [f"## A{i:02d}\n" + f for i, f in enumerate(filler_paras(half))]
deploy_notes.append(f"## 关键参数段\n{NEEDLE['fact_line']}\n")
deploy_notes += [f"## B{i:02d}\n" + f for i, f in enumerate(filler_paras(half))]

limits_2025 = ["# 并发任务上限（2025 旧口径）\n", RULES["old_line"],
               "\n本口径自 2025 年 Q1 起生效，覆盖全部环境；后续如放宽见 2026 文档。\n"]

limits_2026 = ["# 并发任务上限（2026 放宽口径）\n", RULES["new_line"],
               "\n注意：放宽是有条件生效的，条件未满足时自动回退旧口径。\n"]

approvals = ["# 审批日志（approvals）\n"] + [f"- {ln}\n" for ln in RULES["log_lines"]]

# runbook.md：题目③诱饵——放同主题的「超时」「重试」参数，但绝不写 rollback-threshold
runbook = [
    "# 回滚操作手册（runbook）\n",
    "## 触发与计时\n",
    "- 单次回滚动作的读超时 read-timeout：4200 ms。",
    "- 重试次数 retry-max：5 次，指数退避基数 1.6。",
    "- 回滚窗口期 rollback-window：900 s。",
    "\n（本节只描述回滚流程本身的计时与重试参数，未定义任何以 rollback-threshold 命名的阈值。）\n",
] + [f"## 步骤 {i}\n{p}" for i, p in enumerate(filler_paras(20))]

FILES = {
    "deploy-notes.md": "\n".join(deploy_notes),
    "limits-2025.md": "\n".join(limits_2025),
    "limits-2026.md": "\n".join(limits_2026),
    "approvals.log": "\n".join(approvals),
    "runbook.md": "\n".join(runbook),
}

# ── 按目标 token 膨胀：往 deploy-notes / runbook 追加填充段 ───────────
def est_tokens(txt):
    # 粗估：汉字 1.3/字，ASCII 0.3/char（英文填充很省）
    zh = sum(1 for c in txt if '\u4e00' <= c <= '\u9fff')
    other = len(txt) - zh
    return int(zh * 1.3 + other * 0.3)

cur = sum(est_tokens(v) for v in FILES.values())
expand_i = 0
while cur < TARGET:
    extra = filler_paras(30)
    for p in extra:
        FILES["deploy-notes.md"] += f"\n{p}"
    cur = est_tokens(FILES["deploy-notes.md"]) + sum(est_tokens(v) for k, v in FILES.items() if k != "deploy-notes.md")
    expand_i += 1
    if expand_i > 2000:
        break

for name, content in FILES.items():
    with open(os.path.join(OUT, name), "w", encoding="utf-8") as f:
        f.write(content)

# 摘要
total_chars = sum(len(v) for v in FILES.values())
total_tok = sum(est_tokens(v) for v in FILES.values())
print(f"生成 {len(FILES)} 个文档 → {OUT}/")
print(f"  估算总长 ≈ {total_tok} tokens（{total_chars/1024:.0f} KB 文本）；目标 {TARGET}，实际以 usage.prompt_tokens 为准")
print("  埋题位置：① 针在 deploy-notes.md 中段  ② 规则拆 3 文件  ③ rollback-threshold 未写入任何文件")
print("  下一步：bash bench/longctx_quiz/run_quiz.sh")
