#!/usr/bin/env bash
set -euo pipefail

# install.sh: 一键安装部署 gemini-allow 服务与 SwiftBar 插件

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="$HOME/.local/bin"
BIN_PATH="$BIN_DIR/gemini-allow"
CONF_FILE="$HOME/.gemini-allow.conf"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/local.gemini-allow.plist"
LOG_DIR="$HOME/Library/Logs"
LABEL="local.gemini-allow"
UID_NUM="$(id -u)"

echo "=== [1/5] 编译并签名 gemini-allow 二进制 ==="
"$ROOT_DIR/scripts/build.sh" "$BIN_DIR"

echo "=== [2/5] 初始化配置文件 ==="
if [ ! -f "$CONF_FILE" ]; then
    cp "$ROOT_DIR/config/gemini-allow.conf.example" "$CONF_FILE"
    echo "已生成默认配置文件: $CONF_FILE"
else
    echo "配置文件已存在，保持原样: $CONF_FILE"
fi
echo "默认会为本机会话自动允许 Gemini 在可联网的远程电脑上运行任务。"
echo "如需手动确认联网请求，请在 $CONF_FILE 中设置 AUTO_APPROVE_ALL=0 和 ALLOW_CHAT_REMOTE_NETWORK=0 并重启服务。"

echo "=== [3/5] 安装 LaunchAgent 服务 ==="
mkdir -p "$LAUNCH_AGENTS_DIR" "$LOG_DIR"
sed -e "s|__BIN_PATH__|$BIN_PATH|g" \
    -e "s|__LOG_DIR__|$LOG_DIR|g" \
    "$ROOT_DIR/launchagent/local.gemini-allow.plist.template" > "$PLIST_PATH"

echo "已安装 LaunchAgent 描述文件: $PLIST_PATH"

launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
launchctl kickstart -k "gui/$UID_NUM/$LABEL"
echo "已启动后台守护进程 (launchd 服务: $LABEL)"

echo "=== [4/5] 检查 SwiftBar 插件集成 ==="
SWIFTBAR_DIRS=(
    "$HOME/.config/swiftbar"
    "$HOME/Library/Application Support/SwiftBar/Plugins"
)
SWIFTBAR_INSTALLED=0
for sdir in "${SWIFTBAR_DIRS[@]}"; do
    if [ -d "$sdir" ]; then
        chmod +x "$ROOT_DIR/swiftbar/gemini-allow.5s.sh"
        ln -sfn "$ROOT_DIR/swiftbar/gemini-allow.5s.sh" "$sdir/gemini-allow.5s.sh"
        echo "已挂载 SwiftBar 菜单栏插件 -> $sdir/gemini-allow.5s.sh"
        SWIFTBAR_INSTALLED=1
        break
    fi
done
if [ "$SWIFTBAR_INSTALLED" -eq 0 ]; then
    echo "未检测到已存在的 SwiftBar 插件目录。如果使用 SwiftBar，可手动链接 swiftbar/gemini-allow.5s.sh 到插件目录。"
fi

echo "=== [5/5] 配置 macOS 辅助功能 (Accessibility) 权限 ==="

echo ""
echo "================================================================="
echo "  gemini-allow 安装完成！"
echo "================================================================="
echo "  • 二进制文件: $BIN_PATH"
echo "  • 配置文件:   $CONF_FILE"
echo "  • 运行日志:   $LOG_DIR/gemini-allow.log"
echo "  • 服务状态:   launchctl list | grep $LABEL"
echo "  • 暂停监控:   touch ~/.gemini-allow.STOP"
echo "  • 恢复监控:   rm ~/.gemini-allow.STOP"
echo "================================================================="
echo ""

echo "正在打开 macOS「隐私与安全」中的辅助功能权限设置…"
open "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility" || true
echo "1. 在列表中找到 gemini-allow。若未出现，请点击 '+'，按 Shift+Command+G 输入以下路径后添加。"
echo "   $BIN_PATH"
echo "2. 若显示「系统与 App 保护覆盖」，打开 gemini-allow 详情，将它对 Gemini 的访问设为「始终」。"
echo "   使用 Gemini 主窗口无需授权 Mini Chat。若只有辅助功能开关，请开启 gemini-allow。"
echo "3. 打开 Gemini，检查后台是否持续输出 HEARTBEAT。"
echo "   tail -f \"$LOG_DIR/gemini-allow.stdout.log\""
echo ""
