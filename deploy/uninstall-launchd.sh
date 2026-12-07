#!/usr/bin/env bash
# 移除 launchd 常驻（开机自启 + 崩溃拉起）。
# 用法：bash deploy/uninstall-launchd.sh [端口]
# 会：bootout launchd 项 + 删 plist + 停掉它起的 8000。
set -uo pipefail
PORT="${1:-8000}"
LABEL="com.user.qwen4-router"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
UID_NUM="$(id -u)"

echo "=== 1. 从 launchd 移除 $LABEL ==="
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null && echo "  已 bootout" || echo "  (launchd 里没有该项或已移除)"
launchctl disable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true

echo "=== 2. 删除 plist ==="
[ -f "$PLIST" ] && rm -f "$PLIST" && echo "  已删 $PLIST" || echo "  plist 不存在（跳过）"

echo "=== 3. 停掉 ${PORT} 上的 router 壳进程（launchd 已移除，残留进程手动清）==="
PID=""
PID="$(lsof -nP -iTCP:${PORT} -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print $2}')" || PID=""
[ -n "$PID" ] && kill "$PID" 2>/dev/null && echo "  已停 PID=$PID" || echo "  ${PORT} 无监听（或 lsof 受限，用 curl 探活确认）"
sleep 2

echo "=== 4. 复查 ==="
lsof -nP -iTCP:${PORT} -sTCP:LISTEN 2>/dev/null | grep -v "^COMMAND\|^$" && echo "  ⚠️ 仍占" || echo "  ✅ ${PORT} 已释放"
launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1 && echo "  ⚠️ launchd 项仍在" || echo "  ✅ launchd 项已移除"
echo "（保留了 deploy/logs/ 日志与权重；如需彻底清日志：rm -rf 本仓 deploy/logs）"
