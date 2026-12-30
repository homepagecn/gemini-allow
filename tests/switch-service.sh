#!/usr/bin/env bash
# 用临时用户目录和模拟命令测试切换顺序，不接触实际 LaunchAgent 或进程。
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/test home"
export PATH="$work:$PATH"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/.local/bin"
cp "$root/scripts/switch-to-gemini-allow.sh" "$work/"
switch="$work/switch-to-gemini-allow.sh"
new="gui/501/local.gemini-allow"
old="gui/501/local.gemini.autoconsent"

# 只在测试副本中调用这些替身，首次安装也不会执行真实的安装程序。
printf '#!/bin/sh\necho 501\n' > "$work/id"
printf '#!/bin/sh\necho Darwin\n' > "$work/uname"
printf '#!/bin/sh\necho "502 123 /other/GeminiAutoConsent"\n' > "$work/ps"
cat > "$work/launchctl" <<'MOCK'
#!/usr/bin/env bash
set -eu
echo "$1 $2" >> "$HOME/events"
case "$1" in
    disable|enable) ;;
    print)
        if [[ $2 == gui/501/local.gemini.autoconsent ]]; then
            [[ ! -f "$HOME/query-error" ]] || exit 1
            [[ -f "$HOME/old" ]] || exit 113
        else
            [[ -f "$HOME/loaded" ]] || exit 113
            echo 'state = running'
        fi ;;
    bootout)
        [[ ! -f "$HOME/stop-error" ]] || exit 1
        rm "$HOME/old" ;;
    bootstrap)
        [[ "$3" == "$HOME/Library/LaunchAgents/local.gemini-allow.plist" ]]
        touch "$HOME/loaded" ;;
    kickstart)
        [[ $2 == gui/501/local.gemini-allow && -f "$HOME/loaded" && ! -f "$HOME/old" ]] ;;
    *) exit 2 ;;
esac
MOCK
cat > "$work/install.sh" <<'MOCK'
#!/usr/bin/env bash
set -eu
echo install >> "$HOME/events"
touch "$HOME/Library/LaunchAgents/local.gemini-allow.plist" "$HOME/loaded"
cat > "$HOME/.local/bin/gemini-allow" <<'BIN'
#!/usr/bin/env bash
set -eu
[[ $1 == --probe && ! -f "$HOME/.gemini-allow.STOP" ]]
echo probe >> "$HOME/events"
[[ ! -f "$HOME/probe-error" ]]
BIN
chmod +x "$HOME/.local/bin/gemini-allow"
MOCK
chmod +x "$work"/{launchctl,id,uname,ps,install.sh}

expect_events() {
    diff -u <(printf '%s\n' "$@") <(grep -v '^print ' "$HOME/events")
    : > "$HOME/events"
}

touch "$HOME/old" "$HOME/.gemini-allow.STOP"
"$switch" >/dev/null
expect_events "disable $old" "bootout $old" "enable $new" install "kickstart $new" probe
"$switch" >/dev/null
expect_events "disable $old" "enable $new" "kickstart $new" probe
rm "$HOME/loaded"
"$switch" >/dev/null
expect_events "disable $old" "enable $new" "bootstrap gui/501" "kickstart $new" probe

touch "$HOME/probe-error"
if "$switch" >/dev/null 2>&1; then exit 1; fi
expect_events "disable $old" "enable $new" "kickstart $new" probe
touch "$HOME/old" "$HOME/stop-error"
if "$switch" >/dev/null 2>&1; then exit 1; fi
expect_events "disable $old" "bootout $old"
touch "$HOME/query-error"
if "$switch" >/dev/null 2>&1; then exit 1; fi
expect_events "disable $old"
echo "服务切换测试通过（安装与恢复、重复执行、重新加载、探测失败、停止失败、状态查询失败）。"
