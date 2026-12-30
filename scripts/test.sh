#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# 多文件编译时 Swift 要求顶层入口名为 main.swift。测试入口不启动守护进程。
cp "$ROOT_DIR/sources/gemini-allow.swift" "$work/main.swift"
xcrun swiftc -swift-version 5 -warnings-as-errors -D TESTING \
    "$work/main.swift" "$ROOT_DIR/tests/SessionTests.swift" -o "$work/tests"
"$work/tests"

"$ROOT_DIR/tests/switch-service.sh"
"$ROOT_DIR/tests/restart-service.sh"
