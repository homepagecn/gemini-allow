#!/usr/bin/env bash
# 隔离用户目录、编译和 launchctl，不干扰正在运行的服务。
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/test home" PATH="$work:$PATH"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/.local/bin"
cp "$root/scripts/restart.sh" "$work/"
cd "$work"
printf '#!/bin/sh\necho 501\n' > id
printf '#!/bin/sh\necho Darwin\n' > uname
printf '#!/bin/sh\nexit 0\n' > sleep
cat > build.sh <<'MOCK'
#!/usr/bin/env bash
set -eu
echo build >> events
[[ $1 == "$HOME/.local/bin" && ! -f build-error ]] || exit 1
touch "$1/gemini-allow"
chmod +x "$1/gemini-allow"
MOCK
cat > launchctl <<'MOCK'
#!/usr/bin/env bash
set -eu
service=gui/501/local.gemini-allow
case "$1" in
    print)
        [[ $2 == "$service" && ! -e query-error ]] || exit 1
        [[ -e pid ]] || exit 113
        echo '  state = running'
        echo "  pid = $(cat pid)" ;;
    kickstart)
        [[ $2 == -k && $3 == "$service" ]] || exit 1
        echo restart >> events
        if [[ ! -e stuck ]]; then echo 202 > pid; fi ;;
    bootstrap)
        [[ $2 == gui/501 && $3 == "$HOME/Library/LaunchAgents/local.gemini-allow.plist" ]] || exit 1
        echo load >> events
        echo 303 > pid ;;
    *) exit 2 ;;
esac
MOCK
chmod +x launchctl id uname sleep build.sh

expect_failure() {
    if ./restart.sh "$@" > output 2>&1; then
        echo "意外重启成功 $*" >&2
        exit 1
    fi
}

: > events
expect_failure --unknown
expect_failure
touch "$HOME/Library/LaunchAgents/local.gemini-allow.plist"
expect_failure --no-build
test ! -s events

echo 101 > pid
echo 'ONLY_CURRENT_COMPUTER=1' > "$HOME/.gemini-allow.conf"
touch "$HOME/.gemini-allow.STOP"
./restart.sh > output
diff -u <(printf 'build\nrestart\n') events
grep -q 'PID 202' output
grep -q '暂停' output
test -f "$HOME/.gemini-allow.STOP"
grep -qx 'ONLY_CURRENT_COMPUTER=1' "$HOME/.gemini-allow.conf"

: > events
rm pid
./restart.sh --no-build > output
test "$(cat events)" = load
grep -q 'PID 303' output

: > events
touch build-error
expect_failure
test "$(cat events)" = build
: > events
touch query-error
expect_failure --no-build
test ! -s events
rm query-error
touch stuck
expect_failure --no-build
test "$(cat events)" = restart
grep -q '未确认新进程' output
echo "重启测试通过（构建顺序、跳过编译、重新加载、保留暂停、缺少安装、构建与查询失败、旧进程未退出）。"
