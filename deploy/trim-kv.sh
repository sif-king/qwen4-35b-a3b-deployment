#!/usr/bin/env bash
# trim-kv.sh — splash KV 磁盘缓存清理 + 自动触发（不重启电脑版）
# 首版 2026-12-18。配套说明见仓内《KV磁盘缓存与trim-kv说明.md》。
#
# 背景：splash 把 1M 上下文的 KV 状态溢出写到系统临时目录 $TMPDIR/splash-cache-*，
#   上限 = 启动参数 --max-cache-disk（本机 80G）。用一阵会涨到 80~90G，把磁盘顶满，
#   这就是「重启后余 110G、用几次本地模型又掉回 20G」的那 ~90G。重启电脑 = 清 T/ 临时目录 +
#   重建 swap；本脚本做等价的事：杀 native 引擎 → 删旧缓存 → launchd 自动拉起新引擎(~15s)。
#
# 两层进程架构（关键）：Python HTTP 层常驻，native 引擎被杀后自动重拉。
#   在飞请求实测可存活（代价=付一次冷 prefill），但超长请求有客户端超时风险 → 默认带「空闲门」。
#
# 用法（端口可用 env SPLASH_PORT 覆盖，默认 12346；macOS 数据卷 /System/Volumes/Data）：
#   bash trim-kv.sh                 # 手动：等空闲(最多 600s)再清；忙则跳过不杀
#   bash trim-kv.sh --force         # 手动：不等空闲直接清（有在飞任务时慎用）
#   bash trim-kv.sh --check         # 只报状态（缓存大小/忙闲/可回收量），不执行
#   bash trim-kv.sh --min 40        # 缓存 <40G 时不杀引擎直接退出（减少无谓重启）
#   bash trim-kv.sh --auto          # 自动触发用：磁盘健康则直接退出；紧张才清（三层门）
#                                   #   空闲门等待可用 SPLASH_TRIM_WAIT_MAX 覆盖（自动触发注入 1800s）
#
# 安全边界：只删 splash-cache-*（可再生 KV，无用户数据），不碰权重/其他临时文件。
set -u
PORT="${SPLASH_PORT:-12346}"
DATAVOL="/System/Volumes/Data"
WAIT_MAX="${SPLASH_TRIM_WAIT_MAX:-600}"  # 空闲门等待上限（秒，env 可覆盖；自动触发任务由 plist 注入 1800）
MIN_CACHE=""      # 手动 --min 的阈值（G）
AUTO_MIN_FREE="${SPLASH_TRIM_MIN_FREE:-40}"   # 数据卷可用低于此值才动手（G，launchd 可用 env 覆盖）
AUTO_MIN_CACHE="${SPLASH_TRIM_MIN_CACHE:-20}" # 缓存低于此值不值得杀引擎（G，同上）

MODE=run
while [ $# -gt 0 ]; do
  case "$1" in
    --force) MODE=force ;;
    --check) MODE=check ;;
    --auto)  MODE=auto ;;
    --min)   shift; MIN_CACHE="${1:-}"; [ -n "$MIN_CACHE" ] || { echo "--min 需要一个数值（G）"; exit 2; } ;;
    -*) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

# T 目录动态检测（不写死：getconf 优先，lsof 兜底；随用户/机器变）
TDIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)"
if [ -z "$TDIR" ] || [ ! -d "$TDIR" ]; then
  TDIR="$(lsof -p "$(pgrep -f 'engine/splash serve-native' | head -1)" 2>/dev/null \
    | grep -oE '/private/var/folders/[^ ]+/T/' | head -1)"
fi
[ -n "$TDIR" ] || { echo "[trim-kv] 找不到 T 目录（getconf 与 lsof 都失败）"; exit 2; }

cache_bytes() { ls -l "$TDIR"/splash-cache-* 2>/dev/null | awk '{s+=$7} END{print s+0}'; }
GB() { awk -v b="$(cache_bytes)" 'BEGIN{ if (b<1073741824) printf "0"; else printf "%.1f", b/1073741824 }'; }
CACHE_GB=$(GB)

# 已删未还句柄（lsof +L0：硬链接数=0 即「文件名已删但进程仍持有 inode」，块未归还 APFS）。
# 2026-12-19 实测定档：引擎低负载自回收会 unlink 掉 splash-cache-* 但**不关句柄**，
# 93G 块卡在进程里 → avail 起不来，只有 kill 引擎才解（这就是「重启能释放空间」的精确机制）。
# 注意：+L1 只列「硬链接=1 的存活文件」，已删文件是 0，必须用 +L0。
held_bytes() {
  local p; p=$(pgrep -f 'engine/splash serve-native' | head -1)
  [ -n "$p" ] || { printf '0'; return; }
  LC_ALL=C lsof +L0 -p "$p" 2>/dev/null | awk 'FNR>1 && /splash-cache/ && $7+0>0 {s+=$7} END{print s+0}'
}
HELD_GB=$(awk -v b="$(held_bytes)" 'BEGIN{ if (b<1073741824) printf "0"; else printf "%.1f", b/1073741824 }')
# 有效占用 = 落盘文件与已删未还句柄取大（两者可并存）
EFF_GB=$(awk -v a="$CACHE_GB" -v b="$HELD_GB" 'BEGIN{print (a>b)?a:b}')

free_g() { df -g "$DATAVOL" | awk 'NR==2{print $4}'; }
FREE_BEFORE=$(free_g)
echo "[trim-kv] T 目录: $TDIR"
echo "[trim-kv] 当前 KV 缓存: ${CACHE_GB}G（其中已删未还句柄 ${HELD_GB}G，有效占用 ${EFF_GB}G）| 数据卷可用: ${FREE_BEFORE}G"

# --- --auto：磁盘余量门（健康则直接退出，launchd 周期调它也不会空转杀引擎）---
if [ "$MODE" = auto ]; then
  if [ "${FREE_BEFORE#}" -ge "$AUTO_MIN_FREE" ]; then
    echo "[trim-kv] 数据卷可用 ${FREE_BEFORE}G ≥ 阈值 ${AUTO_MIN_FREE}G，磁盘健康，跳过"
    exit 0
  fi
  # 磁盘紧张：叠加缓存阈值门（按有效占用 EFF_GB，含已删未还句柄），低于 AUTO_MIN_CACHE 不值得杀引擎
  if [ "$(awk "BEGIN{print (${EFF_GB} < ${AUTO_MIN_CACHE})}")" = "1" ]; then
    echo "[trim-kv] 磁盘紧张(可用 ${FREE_BEFORE}G)但有效缓存仅 ${EFF_GB}G < ${AUTO_MIN_CACHE}G，清了也不解困，跳过"
    exit 0
  fi
  echo "[trim-kv] 磁盘紧张 + 有效缓存 ${EFF_GB}G ≥ ${AUTO_MIN_CACHE}G，进入清理流程"
  # 落到 run 模式（保留空闲门），但把 MIN_CACHE 抬到 AUTO_MIN_CACHE 复用阈值逻辑
  MODE=run; MIN_CACHE="$AUTO_MIN_CACHE"
fi

# --- 阈值门（手动 --min / --auto 复用；按有效占用 EFF_GB，含已删未还句柄）---
if [ -n "$MIN_CACHE" ] && [ "$(awk "BEGIN{print (${EFF_GB} < ${MIN_CACHE})}")" = "1" ]; then
  echo "[trim-kv] 有效缓存 ${EFF_GB}G < 阈值 ${MIN_CACHE}G，无需清理，直接退出"
  exit 0
fi

# --- 空闲门（--check / --force 跳过）---
if [ "$MODE" = run ]; then
  idle=""
  for i in $(seq 1 $((WAIT_MAX/5))); do
    code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 5 \
      -X POST "http://127.0.0.1:$PORT/v1/memory/release" 2>/dev/null)
    case "$code" in
      200) idle=1; break ;;            # 空闲（顺手完成权重卸载，准壳态）
      409) sleep 5 ;;                  # 有在飞请求，等
      *)  idle=1; break ;;             # 引擎没起/接口不可达 → 杀步是 no-op，可安全继续
    esac
  done
  [ -n "$idle" ] || {
    echo "[trim-kv] ${WAIT_MAX}s 内引擎一直忙（有任务在跑），跳过本轮，不杀引擎。"
    echo "[trim-kv] 下次空闲时再跑，或加 --force 强制（会打断在飞请求）。"
    exit 1
  }
  echo "[trim-kv] 引擎空闲，开始清理"
fi
[ "$MODE" = check ] && { echo "[trim-kv] check 模式结束"; exit 0; }

# 1) 杀 native 引擎（先 TERM 后 KILL；Python HTTP 层不动，~15s 自动拉起）
P=$(pgrep -f 'engine/splash serve-native' | head -1)
if [ -n "$P" ]; then
  echo "[trim-kv] 杀引擎 pid=$P"
  kill -TERM "$P" 2>/dev/null; sleep 3
  kill -0 "$P" 2>/dev/null && { kill -9 "$P" 2>/dev/null; echo "[trim-kv] 已 SIGKILL"; sleep 2; }
else
  echo "[trim-kv] 引擎没在跑（launchd 会拉起新的）"
fi

# 2) 删已释放的旧缓存文件
rm -f "$TDIR"/splash-cache-* 2>/dev/null
echo "[trim-kv] 旧 splash-cache-* 已删"

# 3) 等引擎就绪（最多 180s）
for i in $(seq 1 36); do
  NP=$(pgrep -f 'engine/splash serve-native' | head -1)
  if [ -n "$NP" ] && curl --noproxy '*' -s --max-time 3 "http://127.0.0.1:$PORT/ready" 2>/dev/null | grep -qi ready; then
    FREE_AFTER=$(free_g)
    echo "[trim-kv] 新引擎 pid=$NP 就绪（约 $((i*5))s）"
    echo "[trim-kv] 数据卷可用: ${FREE_BEFORE}G → ${FREE_AFTER}G（+$((FREE_AFTER-FREE_BEFORE))G）"
    exit 0
  fi
  sleep 5
done
echo "[trim-kv] warn: 180s 内引擎未就绪，查 ~/qwen4-splash/logs/splash-12346.out.log"
exit 1
