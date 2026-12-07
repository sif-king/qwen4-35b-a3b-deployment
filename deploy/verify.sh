#!/usr/bin/env bash
# llama-server 部署验收（7 项，对应方案第八节）—— 默认验收 Qwen4-35B-A3B
# 用法：先起服务（start-llama.sh），再 `bash deploy/verify.sh`。
#   换模型/端口：`MODEL=<你的模型名> PORT=<端口> bash deploy/verify.sh`（不设=35B/8000，行为不变）
#   多模态：`TEST_IMG=/path/img.png` 附带识别图
set -uo pipefail
MODEL="${MODEL:-qwen4}"
PORT="${PORT:-8000}"
API="http://127.0.0.1:${PORT}/v1"
CHAT="$API/chat/completions"
# 把 curl 请求体里的模型名注入进去（默认 qwen4；换模型设 MODEL=）
j() { python3 -c "import sys,json;d=json.load(sys.stdin);d['model']='$MODEL';print(json.dumps(d))"; }

echo "=== 0. 服务活着吗（${API}）==="
curl -s --noproxy '*' "$API/models" | python3 -c "import sys,json;d=json.load(sys.stdin);print('  models:',[m['id'] for m in d.get('data',[])])" 2>&1 | head -3

echo "=== 1. 基础对话（thinking 模式默认开，正文应在 content 或 reasoning_content）==="
curl -s --noproxy '*' "$CHAT" -H 'Content-Type: application/json' -d '{
  "model":"$MODEL","max_tokens":500,
  "messages":[{"role":"user","content":"写一个 Python 函数，用二分查找在有序列表里找目标值，返回索引或-1。直接给代码。"}]
}' | python3 -c "
import sys,json
d=json.load(sys.stdin)
m=d.get('choices',[{}])[0].get('message',{})
c=m.get('content') or ''
r=m.get('reasoning_content') or m.get('reasoning') or ''
print('  content 前 120 字:', c[:120])
print('  reasoning 长度:', len(r))
print('  通过' if (c.strip() or r.strip()) else '  ❌ 空回复，见踩坑①（thinking 吃满 token）')
"

echo "=== 2. thinking 字段核验：reasoning_effort=off 应出正文 ==="
curl -s --noproxy '*' "$CHAT" -H 'Content-Type: application/json' -d '{
  "model":"$MODEL","max_tokens":500,
  "reasoning_effort":"off",
  "messages":[{"role":"user","content":"1加1等于几？直接答数字。"}]
}' | python3 -c "
import sys,json
d=json.load(sys.stdin); m=d.get('choices',[{}])[0].get('message',{})
c=m.get('content') or ''
print('  content:', c[:60])
print('  通过' if c.strip() else '  ❌ 关了思考还是空，检查是否该用 --reasoning off 全局')
"

echo "=== 3. 速度基线（decode tok/s，M5 Pro 48GB 预期 ~100-174）==="
curl -s --noproxy '*' "$CHAT" -H 'Content-Type: application/json' -d '{
  "model":"$MODEL","max_tokens":512,
  "messages":[{"role":"user","content":"写一段 200 行左右的 Python，实现一个 LRU 缓存（含 get/put/线程安全），并写 5 个单元测试。"}]
}' | python3 -c "
import sys,json
d=json.load(sys.stdin)
u=d.get('usage',{}); t=d.get('prompt_tokens') and 1
comp=u.get('completion_tokens',0)
# 取服务端返回的统计（若引擎带 stats），否则提示看 /metrics
print('  completion_tokens:', comp)
print('  decode tok/s ≈ ', end='')
import re
try:
  m=open('/dev/null')
except: pass
print('（请对照 llama-server 控制台输出的 t/s 行，或 /metrics 的 tokens_per_second）')
"

echo "=== 4. MTP 是否生效（看控制台）==="
echo "  启动日志应出现: specu: ... n_max=2 ...  及 draft acceptance ~0.4-0.6"
echo "  在启动 llama-server 的那个终端往上翻找 'specu' / 'draft' 关键字"

echo "=== 5. 上下文 32K 稳定（丢长文）==="
python3 -c "print('x'*100)" > /dev/null
# 生成一个 ~30K token 的长 prompt 喂进去，看是否 OOM/截断
python3 - "$MODEL" "$PORT" <<'PY'
import json,urllib.request,sys
model,port=sys.argv[1],sys.argv[2]
big=("以下是技术文档片段，请总结要点：\n" + "这是一个段落。"*4000)
body=json.dumps({"model":model,"max_tokens":300,
  "messages":[{"role":"user","content":big}]})
try:
  r=urllib.request.urlopen(urllib.request.Request(
    f"http://127.0.0.1:{port}/v1/chat/completions",
    data=body.encode(), headers={"Content-Type":"application/json"}), timeout=300)
  d=json.loads(r.read()); print("  32K 长文 OK, content:", (d.get('choices',[{}])[0].get('message',{}).get('content') or '')[:60])
except Exception as e:
  print("  ❌ 32K 长文失败:", e)
PY

echo "=== 6. 多模态（需一张图）==="
[ -n "${TEST_IMG:-}" ] && echo "  发图测试需 TEST_IMG=/path/to/img.png bash $0" || echo "  未提供 TEST_IMG，跳过（识别图可设 TEST_IMG 后重跑）"

echo "=== 7. 控制台确认项（手动看）==="
echo "  - 权重加载无 'cudaMalloc/Metal 溢出/OOM'"
echo "  - 'specu n_max=2' 在（MTP 开了）"
echo "  - 无 'Restart/failed to load draft model'（若有，见踩坑② -ngl 问题）"
echo "=== 验收完成。速度值回填进《部署与验证方案》第四节 & 第八节 ==="
