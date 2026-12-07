#!/usr/bin/env bash
# check-memory.sh — 不下权重、不加载模型，先算一遍「我这台机器大概能开多大上下文」
#
# 用法：
#   ./check-memory.sh              # 默认按 UD-Q4_K_XL 算
#   ./check-memory.sh q3           # 换量化档：q3 / q4kxl / q5 / q8
#
# ⚠️ 这是**估算**，锚点是 48GB / UD-Q4_K_XL 的实测档位（README 第七节）。
#    最终能不能稳跑，用 bench/ctx_sweep.sh 实测确认——它才是金标准。
set -uo pipefail

QUANT="${1:-q4kxl}"

# 权重占用（GB）：W_TOTAL=纯权重，W_RES=常驻（含运行时开销，实测口径）
case "$QUANT" in
  q3)    W_TOTAL=18; W_RES=21 ;;
  q4kxl) W_TOTAL=22; W_RES=24.7 ;;
  q5)    W_TOTAL=26; W_RES=29 ;;
  q8)    W_TOTAL=38; W_RES=41 ;;
  *)     echo "未知量化档：$QUANT（可选 q3 / q4kxl / q5 / q8）"; exit 1 ;;
esac

MEM_BYTES=$(sysctl -n hw.memsize 2>/dev/null) || { echo "读不到 hw.memsize（本脚本只支持 macOS）"; exit 1; }
MEM_GB=$(( MEM_BYTES / 1073741824 ))
CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "Apple Silicon")

echo "════════════════════════════════════════════"
echo " 本机：${CHIP}"
echo " 内存：${MEM_GB} GB 统一内存"
echo " 量化：${QUANT}（权重约 ${W_TOTAL}GB，常驻约 ${W_RES}GB 含运行时开销）"
echo "════════════════════════════════════════════"
echo

# 上下文预算 = 总内存 − 权重常驻 − 系统余量（15%，至少 3GB）
BUDGET=$(awk -v m="$MEM_GB" -v w="$W_RES" 'BEGIN{
  sys = m * 0.15; if (sys < 3) sys = 3;
  b = m - w - sys; if (b < 0) b = 0;
  printf "%.1f", b
}')

if awk -v b="$BUDGET" 'BEGIN{exit !(b < 1)}'; then
  echo "❌ 这台机器跑不动 $(echo "$QUANT") 档。"
  echo "   权重常驻就要 ${W_RES}GB，本机只有 ${MEM_GB}GB。"
  echo "   换更小的量化档（q3 约 21GB 常驻）再试，或换小模型。"
  exit 0
fi

echo "留给上下文的预算：约 ${BUDGET} GB"
echo

# 档位建议：以「48GB / q4kxl → 196K 可稳、262K 崩」为锚点按预算线性折算
TIER=""; CTX=""; NOTE=""
if awk -v b="$BUDGET" 'BEGIN{exit !(b >= 16)}'; then
  TIER="196K（-c 200704）"; CTX=200704
  NOTE="48GB 本机实测可稳跑（默认档）；再往上是 262K，实测会因 Metal 显存分配失败崩掉"
elif awk -v b="$BUDGET" 'BEGIN{exit !(b >= 10.7)}'; then
  TIER="131K（-c 131072）"; CTX=131072
  NOTE="低于 48GB 的稳妥选择；48GB 实测此档 free 仅 7%，偏紧但能稳"
elif awk -v b="$BUDGET" 'BEGIN{exit !(b >= 5.4)}'; then
  TIER="65K（-c 65536）"; CTX=65536
  NOTE="留足余量的保守档，长文档场景够用"
elif awk -v b="$BUDGET" 'BEGIN{exit !(b >= 2.6)}'; then
  TIER="32K（-c 32768）"; CTX=32768
  NOTE="勉强能开，日常短上下文可用；别指望长文档"
else
  TIER="不建议开长上下文"; CTX=0
  NOTE="预算太小，先按默认档跑，或换 q3 量化"
fi

echo "▶ 建议上下文档位：${TIER}"
echo "  ${NOTE}"
echo

if [ "$CTX" -gt 0 ]; then
  # 预填耗时：实测 451 t/s（196K 冷）～847 t/s（65K），取 600 t/s 粗估，给区间
  awk -v c="$CTX" 'BEGIN{
    slow = c / 450 / 60; fast = c / 850 / 60;
    printf "▶ 预计预填耗时（首次读材料，一次性）：约 %.0f–%.0f 分钟\n", fast, slow
    printf "  （实测口径：196K 档 161758 tok / 358.6s ≈ 451 t/s 冷预填；65K 档 ≈ 847 t/s）\n"
  }'
  echo "▶ 生成速度不受上下文档位影响：约 56 token/秒（decode 512 tok，含 MTP）"
fi

echo
echo "────────────────────────────────────────────"
echo "以上是按实测锚点线性折算的**估算**，不是实测值。"
echo "确认本机真实上限，跑：bash bench/ctx_sweep.sh（会加载模型，逐档验证）"
echo "────────────────────────────────────────────"
