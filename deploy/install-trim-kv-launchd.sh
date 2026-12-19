#!/usr/bin/env bash
# 一次性：把 trim-kv.sh --auto 挂成 launchd 周期任务（每 5 分钟查一次磁盘健康；健康时 1 秒空转，代价≈0）。
# 为什么 5 分钟而不是 30 分钟（2026-12-19 定档）：引擎持续忙时（跑长任务），30min 间隔 +
#   600s 空闲门永远抓不到空闲窗口，磁盘先顶满、空闲后最长 30min 才清——盲区太长。
#   5min 间隔 + 1800s 空闲门（引擎忙时整轮等 30min，与间隔重叠形成持续盯梢），最坏 ~5min 清一次。
# 用法（在你自己的终端跑，agent 沙箱在 GUI 域 bootstrap 会 I/O error，必须用户终端）：
#   bash install-trim-kv-launchd.sh [trim-kv.sh 路径]
#   （不传路径 = 默认用本仓 deploy/trim-kv.sh；本地独立部署可传 ~/qwen4-splash/trim-kv.sh）
# 卸载：
#   launchctl bootout gui/$(id -u)/com.user.splash-trim-kv
#
# 行为说明（详见仓内《KV磁盘缓存与trim-kv说明.md》）：
#   磁盘健康（可用 ≥ 40G）→ 脚本 1 秒空转退出，不碰引擎；
#   磁盘紧张 + 缓存 ≥ 20G → 等引擎空闲（最多 SPLASH_TRIM_WAIT_MAX，默认 1800s）→ 杀 native 引擎 →
#   删 splash-cache-*（含已删未还句柄形态，见说明文档 §二.2）→
#   引擎宿主 launchd 自动拉起新引擎（~15s 自愈）。全程不需要重启电脑。
# 阈值可用 env 覆盖（不改脚本）：
#   SPLASH_TRIM_MIN_FREE=30 SPLASH_TRIM_MIN_CACHE=15 bash install-trim-kv-launchd.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="com.user.splash-trim-kv"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
MIN_FREE="${SPLASH_TRIM_MIN_FREE:-40}"
MIN_CACHE="${SPLASH_TRIM_MIN_CACHE:-20}"
WAIT_MAX="${SPLASH_TRIM_WAIT_MAX:-1800}"

SCRIPT="${1:-$ROOT/deploy/trim-kv.sh}"
[ -f "$SCRIPT" ] || { echo "缺 $SCRIPT"; exit 1; }
SCRIPT="$(cd "$(dirname "$SCRIPT")" && pwd)/$(basename "$SCRIPT")"   # 转绝对路径
LOGDIR="$(dirname "$SCRIPT")/logs"

# 先停旧任务（幂等）
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true

mkdir -p "$LOGDIR"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT}</string>
    <string>--auto</string>
  </array>
  <key>StartInterval</key><integer>300</integer>
  <key>EnvironmentVariables</key>
  <dict>
    <key>SPLASH_TRIM_MIN_FREE</key><string>${MIN_FREE}</string>
    <key>SPLASH_TRIM_MIN_CACHE</key><string>${MIN_CACHE}</string>
    <key>SPLASH_TRIM_WAIT_MAX</key><string>${WAIT_MAX}</string>
  </dict>
  <key>StandardOutPath</key><string>${LOGDIR}/trim-kv.out.log</string>
  <key>StandardErrorPath</key><string>${LOGDIR}/trim-kv.err.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "==> 已注册 ${LABEL}（每 5 分钟；脚本=${SCRIPT}；余量门 ${MIN_FREE}G / 缓存门 ${MIN_CACHE}G / 空闲等待 ${WAIT_MAX}s）"

# 验收：手动触发一次，确认 launchd 通道能跑通（磁盘健康时秒退）
launchctl kickstart -k "gui/$(id -u)/$LABEL"
sleep 8
echo '--- 首次运行日志 ---'
tail -5 "$LOGDIR/trim-kv.out.log" 2>/dev/null || tail -5 "$LOGDIR/trim-kv.err.log"
launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | grep -E 'state|last exit' | head -4
echo '完成。splash 磁盘缓存从此自动维护，不再依赖重启电脑。'
