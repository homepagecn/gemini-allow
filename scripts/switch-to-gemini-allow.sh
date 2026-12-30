#!/usr/bin/env bash
# 在当前登录的 macOS 用户下切换自动确认服务。
set -euo pipefail

fail() {
    echo "切换失败：$*" >&2
    exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "用法：./scripts/switch-to-gemini-allow.sh"
    echo "停用 GeminiAutoConsent，启动或恢复 gemini-allow。未安装时调用 install.sh。"
    exit 0
fi
[[ $# == 0 ]] || fail "不支持参数，请使用 --help 查看用法。"
[[ $(uname -s) == Darwin ]] || fail "仅支持 macOS。"
uid_num=$(id -u)
[[ "$uid_num" != 0 ]] || fail "请使用登录桌面的用户运行，无需 sudo。"
domain="gui/$uid_num"
old="$domain/local.gemini.autoconsent"
new="$domain/local.gemini-allow"
bin="$HOME/.local/bin/gemini-allow"
plist="$HOME/Library/LaunchAgents/local.gemini-allow.plist"
stop="$HOME/.gemini-allow.STOP"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# launchctl print 对未加载的服务返回 113。不要将权限错误等当作已停止。
loaded() {
    local status
    launchctl print "$1" >/dev/null 2>&1 && return 0
    status=$?
    [[ $status == 113 ]] || fail "无法查询 $1（launchctl 返回 $status）。"
    return 1
}

# 兼顾手动启动的应用和命令行版本。只按当前用户与可执行文件名匹配，不搜索命令参数。
old_pids() {
    ps -axww -o uid=,pid=,comm= | awk -v uid="$uid_num" '
        $1 == uid && $2 > 1 {
            pid = $2
            sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "")
            if ($0 ~ /(^|\/)(GeminiAutoConsent|gemini-autoconsent)$/) print pid
        }'
}

echo "==> 停用 GeminiAutoConsent 和登录自启"
launchctl disable "$old"
if loaded "$old"; then
    launchctl bootout "$old"
fi
pids=$(old_pids)
for pid in $pids; do
    kill -TERM "$pid" 2>/dev/null || true  # bootout 后进程可能刚刚退出
done
for ((i=0; i<25; i++)); do
    pids=$(old_pids)
    if [[ -z "$pids" ]] && ! loaded "$old"; then break; fi
    sleep 0.2
done
[[ $i -lt 25 ]] || fail "GeminiAutoConsent 仍在运行，已中止启动步骤以免重复点击。"

echo "==> 启动 gemini-allow 并启用登录自启"
launchctl enable "$new"
if [[ ! -x "$bin" || ! -f "$plist" ]]; then
    echo "安装文件不完整，正在运行 install.sh"
    "$script_dir/install.sh"
fi
if ! loaded "$new"; then
    launchctl bootstrap "$domain" "$plist"
fi
# 不使用 -k，重复执行时保留运行中进程的会话状态。
launchctl kickstart "$new"
if [[ -f "$stop" ]]; then
    rm "$stop"
fi
[[ ! -e "$stop" ]] || fail "无法清除暂停标记 $stop。"

for ((i=0; i<25; i++)); do
    state=$(launchctl print "$new")
    if grep -Eq '^[[:space:]]*state = running$' <<< "$state"; then
        "$bin" --probe >/dev/null || fail "服务已启动，但探测失败。请检查辅助功能授权和 ~/Library/Logs/gemini-allow.log。"
        echo "切换完成。GeminiAutoConsent 已停用，gemini-allow 正在运行。"
        exit 0
    fi
    sleep 0.2
done
fail "gemini-allow 未进入运行状态，请查看 ~/Library/Logs/gemini-allow.stderr.log。"
