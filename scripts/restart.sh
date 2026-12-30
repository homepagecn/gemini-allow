#!/usr/bin/env bash
# 更新源码后重建并重启当前用户的 gemini-allow。保留配置和暂停状态。
set -euo pipefail

fail() {
    echo "重启失败：$*" >&2
    exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "用法：./scripts/restart.sh [--no-build]"
    echo "默认从当前仓库编译、签名并重启。仅修改配置时用 --no-build 直接重启已安装的程序。"
    exit 0
fi
[[ $# == 0 || ( $# == 1 && $1 == --no-build ) ]] || fail "不支持的参数，请用 --help 查看用法。"
[[ $(uname -s) == Darwin ]] || fail "仅支持 macOS。"
uid_num=$(id -u)
[[ $uid_num != 0 ]] || fail "请使用登录桌面的用户运行，无需 sudo。"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
domain="gui/$uid_num"
service="$domain/local.gemini-allow"
plist="$HOME/Library/LaunchAgents/local.gemini-allow.plist"
bin_dir="$HOME/.local/bin"
[[ -f "$plist" ]] || fail "尚未安装 LaunchAgent，请先运行 $script_dir/install.sh"

# 编译或签名失败时保留原进程。build.sh 在签名成功后才替换已安装的程序。
if [[ $# == 0 ]]; then
    "$script_dir/build.sh" "$bin_dir" || fail "构建失败，未重启服务。"
fi
[[ -x "$bin_dir/gemini-allow" ]] || fail "找不到已安装的程序，请去掉 --no-build 后重试。"

service_pid() {
    awk '$1 == "pid" && $2 == "=" {print $3; exit}' <<< "$1"
}

old_pid=""
if state=$(launchctl print "$service" 2>/dev/null); then
    old_pid=$(service_pid "$state")
    launchctl kickstart -k "$service" || fail "launchd 无法重启 $service"
else
    status=$?
    [[ $status == 113 ]] || fail "无法查询 ${service}（launchctl 返回 ${status}）。"
    # 已安装但未加载时，RunAtLoad 会在 bootstrap 后自动启动程序。
    launchctl bootstrap "$domain" "$plist" || fail "无法加载 $plist"
fi

for ((i=0; i<50; i++)); do
    state=$(launchctl print "$service") || fail "无法核实服务状态。"
    pid=$(service_pid "$state")
    if [[ $pid =~ ^[1-9][0-9]*$ && $pid != "$old_pid" ]] &&
        grep -Eq '^[[:space:]]*state = running$' <<< "$state"; then
        echo "gemini-allow 已重启（PID ${pid}）。"
        if [[ -e "$HOME/.gemini-allow.STOP" ]]; then
            echo "监控仍处于暂停状态。恢复监控请运行 rm -f ~/.gemini-allow.STOP"
        fi
        exit 0
    fi
    sleep 0.2
done
fail "未确认新进程运行，请查看 ~/Library/Logs/gemini-allow.stderr.log"
