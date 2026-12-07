#!/usr/bin/env bash
# 一键挂 launchd：router 壳开机自启 + 崩溃自动拉起（KeepAlive）。
# 用法：bash deploy/install-launchd.sh [端口]   # 默认 8000
# 会：① 停掉任何手动起的 8000 实例 ② 生成 ~/Library/LaunchAgents/com.user.qwen4-router.plist
#      ③ bootstrap 进 launchd ④ 验证 8000 由 launchd 接管、35B 仍 on-demand。
# 引擎 build 号会涨 → plist 指向 deploy/launchd-serve.sh（内部动态解析最新 llama-b*/llama-server），
#   不钉死 b 号（配置纪律：会变的值不写死）。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${1:-8000}"
LABEL="com.user.qwen4-router"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOGS="$ROOT/deploy/logs"
SERVE="$ROOT/deploy/launchd-serve.sh"
UID_NUM="$(id -u)"

command -v launchctl >/dev/null || { echo "❌ 找不到 launchctl（非 macOS?）"; exit 1; }
[ -f "$SERVE" ] || { echo "❌ 缺 $SERVE（先确认仓完整）"; exit 1; }

echo "=== 1. 停掉手动起的 ${PORT} 实例（若存在）==="
# 预置 OLDPID=""：受限沙箱里 lsof 可能受限/无输出（见 TROUBLESHOOTING ⑩/⑫），
# set -u 下若命令替换异常中断，未预置就会 unbound。预置后空=无手动实例，直接交给 launchd。
OLDPID=""
OLDPID="$(lsof -nP -iTCP:${PORT} -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print $2}')" || OLDPID=""
if [ -n "$OLDPID" ]; then kill "$OLDPID" 2>/dev/null && echo "  已 SIGTERM 手动实例 PID=$OLDPID（launchd 会另起一个）" || echo "  $OLDPID 不在"; sleep 2; fi

echo "=== 2. 准备日志目录 + 生成 plist ==="
mkdir -p "$LOGS"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${SERVE}</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PORT</key><string>${PORT}</string>
        <key>PATH</key><string>/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>WorkingDirectory</key><string>${ROOT}</string>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>5</integer>
    <key>StandardOutPath</key><string>${LOGS}/llama-router.out.log</string>
    <key>StandardErrorPath</key><string>${LOGS}/llama-router.err.log</string>
</dict>
</plist>
PLIST
echo "  plist 已写: $PLIST"

echo "=== 3. 接入 launchd（先 bootout 旧的避免重复）==="
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 1
if ! launchctl bootstrap "gui/${UID_NUM}" "$PLIST" 2>/tmp/q4_bootstrap.err; then
  echo "  ❌ bootstrap 失败:"; cat /tmp/q4_bootstrap.err; exit 1
fi
launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
echo "  ✅ 已 bootstrap + enable"

echo "=== 4. 等 8000 由 launchd 起、探活 ==="
for i in $(seq 1 30); do
  curl --noproxy '*' -s -o /dev/null -m 3 "http://127.0.0.1:${PORT}/health" 2>/dev/null && { echo "  ✅ ${i} 次后 ${PORT} /health 200"; break; }
  sleep 1
done
curl --noproxy '*' -s -o /dev/null -m 3 "http://127.0.0.1:${PORT}/health" 2>/dev/null || { echo "  ⚠️ 探活未过，看日志: tail -30 ${LOGS}/llama-router.err.log"; exit 1; }

echo "=== 5. 确认由 launchd 管（launchctl print 应能看到 label）==="
launchctl print "gui/${UID_NUM}/${LABEL}" 2>/dev/null | grep -iE "state|pid" | head -4 || echo "  (launchctl print 不可用，以 health 为准)"

echo
echo "✅ 完成。router 壳已挂 launchd：开机自启 + 崩溃自动拉起。"
echo "   现在 8000 是 0 权重壳态（35B 未加载），请求进来才 on-demand 拉 35B。"
echo "   卸载：bash deploy/uninstall-launchd.sh"
