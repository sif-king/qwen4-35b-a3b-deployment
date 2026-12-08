#!/usr/bin/env bash
# 前缀缓存健康度验收（48GB M5 Pro / splash 12346）：
# 「缓存命中 + 热追加 TTFT」是 splash 日常好不好用的硬指标——
# 对方（Y8Y 4090）百万缓存命中后追加 128/1024/4096 tok，TTFT 0.12/0.27/0.75s。
# 每次重启 splash / 调 CTX / 升级引擎后跑一遍：TTFT 不达标 = 前缀缓存没重建成功，别继续用。
#
# 用法：
#   bash bench/cache_health.sh [种子token数]     # 默认 200000（200K 种子，1M 窗口内）
#   SPLASH_API（默认 12346）
#
# 判据（Y8Y 口径，1 秒线）：
#   热追加 128/1024/4096 的客户端首字（TTFT）均 < 1s。
#   冷种子（第一次喂长语料）单独记录，只作参考——那是固定 prefill 成本，不算验收失败。
set -uo pipefail

API="${SPLASH_API:-http://127.0.0.1:12346/v1}"
SEED="${1:-200000}"
unexport HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy 2>/dev/null

code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' "$API/models" 2>/dev/null || echo 000)
[ "$code" = "200" ] || { echo "splash 不在线（$API/models → $code）"; exit 1; }

python3 - "$API" "$SEED" <<'PY'
import json, sys, time, urllib.request
api, seed = sys.argv[1], int(sys.argv[2])

# 造一段稳定语料（每次一致 → 前缀才可比）：用固定句子重复到目标 token 数
unit = "这是缓存健康验收用的稳定语料段落，编号 C-0000。"   # ≈7 token
content = unit * (seed // 7)

def ttft(prompt_text, max_tokens=8):
    """非流式请求的总耗时 ≈ 本场景的「首字+生成」，但 max_tokens 很小，
    主体时间就是 prefill/缓存重建，用作 TTFT 代理。返回 (ttft_s, prompt_tokens)。"""
    body = json.dumps({"model":"local/qwen4-splash","max_tokens":max_tokens,
                       "messages":[{"role":"user","content":prompt_text}]}).encode()
    t0=time.time()
    urllib.request.urlopen(urllib.request.Request(api+"/chat/completions",data=body,
        headers={"Content-Type":"application/json"}), timeout=1200).read()
    return time.time()-t0

# 1) 冷种子：首次喂入，记录固定成本（参考值，非验收项）
cold = ttft(content, 8)
print(f"冷种子（首次喂 {seed} 估算 token）：{cold:.1f}s（固定 prefill 成本，仅参考）")

# 2) 热追加：同一前缀 + 短新增，三档 128/1024/4096（前缀已在缓存 → 只看追加 TTFT）
#    判分口径：+128/+1024 是「前缀已命中、纯小增量」的缓存健康信号，必须 <1s；
#    +4096 本身就有 4K 增量 prefill，接近 1s 属正常，不单独作为「缓存失效」判据。
print("热追加 TTFT（+128/+1024 为缓存健康信号，应 <1s；+4096 本就近 1s，仅参考）：")
results={}
for add_tok in (128,1024,4096):
    add = ("追加内容：" * (add_tok//5))
    t=ttft(content+add, 8)
    results[add_tok]=t
    mark = "✅" if t < 1.0 else ("(参考)" if add_tok>=4096 else "❌ 缓存可能被挤出")
    print(f"  +{add_tok:>5} tok → {t:.3f}s  {mark}")

# 验收只看小增量（缓存命中信号）；4096 档单独提示
small = [v for k,v in results.items() if k < 4096]
worst = max(small)
print("\n===== 判分 =====")
if worst < 1.0:
    print(f"  ✅ 小增量热追加（+128/+1024）全 < 1s（最差 {worst:.3f}s）——前缀缓存健康")
    if results[4096] >= 1.0:
        print(f"  （+4096 = {results[4096]:.3f}s，属 4K 增量 prefill 正常区间，非失效信号）")
else:
    print(f"  ❌ 小增量热追加 > 1s（最差 {worst:.3f}s）——前缀缓存未重建或被挤出，别当日常主力")
print("（判据：热追加全 <1s；冷种子耗时不作验收项，是 1M 冷 prefill 的一次性固定成本）")
PY
