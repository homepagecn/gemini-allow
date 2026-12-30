import Cocoa
import ApplicationServices
import SystemConfiguration
import Darwin

// gemini-allow:
//   1. 当前会话属于本机且有「允许」确认按钮 → 直接点掉（非本机任务自动跳过）
//   2. 当前没有，但会话列表里有带红旗（"需要注意"）的本机会话 → 自动跳进去轮询等待渲染并点掉
// 全程只做 AXPress：不移动鼠标、不改系统焦点、不发键盘事件。
// 停止：touch ~/.gemini-allow.STOP   日志：~/Library/Logs/gemini-allow.log

if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
    print("""
    gemini-allow - Auto-approver daemon for Google Gemini macOS App

    Usage:
      gemini-allow [options]

    Options:
      --probe       Probe Gemini UI elements, current/remote computer state, flagged sessions, and allow buttons, then exit.
      -h, --help    Show this help message.

    Control:
      Pause:   touch ~/.gemini-allow.STOP
      Resume:  rm ~/.gemini-allow.STOP
      Logs:    tail -f ~/Library/Logs/gemini-allow.log
      Config:  ~/.gemini-allow.conf
    """)
    exit(0)
}

let targetBundleIds = ["com.google.GeminiMacOS", "com.google.GeminiMacOS.launcher"]
let home = NSHomeDirectory()
let stopPath = home + "/.gemini-allow.STOP"
let logPath = home + "/Library/Logs/gemini-allow.log"
let waitMarkerPath = "/tmp/gemini-allow.wait"
let promptMarkerPath = "/tmp/gemini-allow.prompted"
let isLaunchd = (ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != nil) || (getppid() == 1)
let probe = CommandLine.arguments.contains("--probe")

// 默认值，实际从 ~/.gemini-allow.conf 读取；改配置不必重编译。支持用 `|` 分隔多个匹配特征。
var allowNeedleRaw = "允许，键盘快捷键为 Command Return|允许一次，键盘快捷键为 Command Return|继续，键盘快捷键为 Command Return|Allow，键盘快捷键为 Command Return|Allow, keyboard shortcut Command Return|Allow once, keyboard shortcut Command Return|Continue, keyboard shortcut Command Return"
var flagNeedleRaw = "需要注意|Needs attention|需要處理"
var sessionRetrySec = 60
var remoteSkipSec = 1800
var switchWaitMs = 800
var heartbeatTicks = 25
var onlyCurrentComputer = true
var returnToPreviousSession = true
var configuredComputerName = ""
let confPath = home + "/.gemini-allow.conf"
if let conf = try? String(contentsOfFile: confPath, encoding: .utf8) {
    for raw in conf.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        let parts = line.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { continue }
        let key = parts[0].trimmingCharacters(in: .whitespaces)
        let val = String(parts[1]).trimmingCharacters(in: .whitespaces)
        switch key {
            case "ALLOW_NEEDLE" where !val.isEmpty: allowNeedleRaw = val
            case "FLAG_NEEDLE" where !val.isEmpty: flagNeedleRaw = val
            case "SESSION_RETRY_SEC": if let n = Int(val), n > 0 { sessionRetrySec = n }
            case "REMOTE_SKIP_SEC": if let n = Int(val), n > 0 { remoteSkipSec = n }
            case "SWITCH_WAIT_MS": if let n = Int(val), n >= 0 { switchWaitMs = n }
            case "HEARTBEAT_TICKS": if let n = Int(val), n > 0 { heartbeatTicks = n }
            case "ONLY_CURRENT_COMPUTER":
                onlyCurrentComputer = !["0", "false", "no", "off"].contains(val.lowercased())
            case "RETURN_TO_PREVIOUS_SESSION":
                returnToPreviousSession = !["0", "false", "no", "off"].contains(val.lowercased())
            case "COMPUTER_NAME" where !val.isEmpty:
                configuredComputerName = val
            default: break
        }
    }
}

let quoteTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’「」『』"))
func normalizeDeviceName(_ raw: String) -> String {
    return raw.trimmingCharacters(in: quoteTrimSet)
        .replacingOccurrences(of: "’", with: "'")
        .replacingOccurrences(of: "‘", with: "'")
}

let detectedComputerName = ((SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "")
    .trimmingCharacters(in: .whitespacesAndNewlines)
let localComputerName = configuredComputerName.isEmpty ? detectedComputerName : configuredComputerName
let normalizedLocalComputer = normalizeDeviceName(localComputerName)

let allowNeedles = allowNeedleRaw.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
let flagNeedles = flagNeedleRaw.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

// 这些词一律不点，优先级高于 allowNeedles。
let denyWords = [
    "拒绝", "不允许", "取消", "删除", "安装", "以后再说",
    "Don't Allow", "Don’t Allow", "Deny", "Cancel", "Delete", "Install", "Not now",
    "密码", "Password", "Keychain", "钥匙串", "设置", "Settings"
]

// 新版不再把快捷键读进 AXDescription。沿用配置中的动作范围，避免重新启用用户删掉的动作。
let shortActions = ["允许", "允许一次", "继续", "Allow", "Allow once", "Continue"]
let shortcutSuffixes = ["，键盘快捷键为 Command Return", ", keyboard shortcut Command Return"]
let configuredActions = Set(shortActions.filter { action in
    allowNeedles.contains(action) || shortcutSuffixes.contains { allowNeedles.contains(action + $0) }
})
let legacyNeedles = allowNeedles.filter { !shortActions.contains($0) }

func buttonName(_ el: AXUIElement) -> String {
    let title = str(el, "AXTitle").trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? str(el, "AXDescription").trimmingCharacters(in: .whitespacesAndNewlines) : title
}

func isApprovalButton(_ el: AXUIElement, name: String, siblings: [AXUIElement]) -> Bool {
    let isShort = configuredActions.contains(name)
    guard isShort || legacyNeedles.contains(where: { name.contains($0) }),
          !denyWords.contains(where: { name.localizedCaseInsensitiveContains($0) }),
          (attr(el, "AXEnabled") as? Bool) != false else { return false }
    if !isShort { return true }

    // Gemini 也会把 Markdown 正文暴露为 AXButton。短标签必须与标识、同一容器里的拒绝按钮同时吻合。
    guard str(el, "AXIdentifier") == "tab_stop_" + name else { return false }
    return siblings.contains { peer in
        let id = str(peer, "AXIdentifier")
        guard ["tab_stop_拒绝", "tab_stop_Deny", "tab_stop_Reject"].contains(id),
              str(peer, "AXRole") == "AXButton" else { return false }
        return id == "tab_stop_" + buttonName(peer)
    }
}

let fmt = ISO8601DateFormatter()
func rotateLogIfNeeded() {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: logPath),
          let size = attrs[.size] as? NSNumber,
          size.int64Value > 5_000_000 else { return }
    let backupPath = logPath + ".1"
    try? FileManager.default.removeItem(atPath: backupPath)
    try? FileManager.default.moveItem(atPath: logPath, toPath: backupPath)
}

func log(_ msg: String) {
    let line = "\(fmt.string(from: Date())) \(msg)\n"
    print(line, terminator: "")
    fflush(stdout)
    guard let d = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: logPath), let fh = FileHandle(forWritingAtPath: logPath) {
        fh.seekToEndOfFile()
        fh.write(d)
        fh.closeFile()
    } else {
        try? d.write(to: URL(fileURLWithPath: logPath))
    }
}

func restartSelf(after seconds: TimeInterval) -> Never {
    Thread.sleep(forTimeInterval: seconds)
    if isLaunchd {
        // 交由 launchd KeepAlive 拉起全新 PID，避免同进程内 AXIsProcessTrusted() 缓存死锁
        exit(1)
    } else {
        let exe = CommandLine.arguments[0]
        var cArgs = CommandLine.arguments.map { strdup($0) }
        cArgs.append(nil)
        execv(exe, &cArgs)
        exit(1)
    }
}

func attrWithError(_ el: AXUIElement, _ key: String) -> (CFTypeRef?, AXError) {
    var v: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, key as CFString, &v)
    return (err == .success ? v : nil, err)
}

func attr(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
    return attrWithError(el, key).0
}

func str(_ el: AXUIElement, _ key: String) -> String { (attr(el, key) as? String) ?? "" }

func point(_ el: AXUIElement) -> CGPoint? {
    guard let v = attr(el, "AXPosition"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    AXValueGetValue(v as! AXValue, .cgPoint, &p)
    return p
}

func size(_ el: AXUIElement) -> CGSize? {
    guard let v = attr(el, "AXSize"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    AXValueGetValue(v as! AXValue, .cgSize, &s)
    return s
}

struct SidebarSession {
    var el: AXUIElement
    var key: String
    var width: CGFloat
    var explicitPrefix: Bool
}

struct FlaggedSession {
    var el: AXUIElement
    var name: String
    var key: String
    var point: CGPoint
    var selected: Bool
}

struct WindowScan {
    var allowButtons: [(AXUIElement, String)] = []
    var flaggedSessions: [FlaggedSession] = []
    var sidebarSessions: [(el: AXUIElement, key: String)] = []
    var activeSession: SidebarSession? = nil
    var remoteDevice: String? = nil
}

let remoteBadgeHints: Set<String> = [
    "Shows device status and connection details.",
    "显示设备状态和连接详情。",
    "顯示裝置狀態和連線詳細資料。",
    "顯示裝置狀態同連結詳情。"
]
let remoteBadgeOfflineMarkers = [
    ", Last online: ",
    "，上次在线时间：",
    "，最後上線時間：",
    "，上次上線時間："
]
let remoteBadgeStatuses: Set<String> = [
    "Online", "Offline", "Trying to connect…", "Trying to connect...", "Failed to connect",
    "在线", "离线", "正在尝试连接…", "正在尝试连接...", "无法连接",
    "線上", "離線", "正在嘗試連線…", "正在嘗試連線...", "無法連線",
    "上線", "正在嘗試連結…", "正在嘗試連結...", "無法連結"
]
let connectedToPrefixes = ["Connected to ", "已连接到", "已連線至", "已連結", "連接咗 "]
let removeDeviceLabels: Set<String> = ["Remove device", "移除设备", "移除裝置"]
let retryBannerLabels: Set<String> = ["Try again", "重试", "重試"]
let unreachablePrefixes = ["Can’t reach ", "Can't reach ", "无法连接到", "無法連線至", "無法連接"]
let selectedSessionPrefixes = ["Selected: ", "已选择：", "已選取：", "揀選咗："]
let sessionBadgeSuffixes = [
    "，进行中", "，需要注意", "，准备就绪", "，已就绪", "，需要處理", "，進行中",
    ", In progress", ", Needs attention", ", Ready"
]

func baseSessionTitle(_ key: String) -> String {
    for suffix in sessionBadgeSuffixes where key.hasSuffix(suffix) {
        let base = String(key.dropLast(suffix.count)).trimmingCharacters(in: quoteTrimSet)
        if !base.isEmpty { return base }
    }
    return key.trimmingCharacters(in: quoteTrimSet)
}

func isLocalDevice(_ candidate: String) -> Bool {
    let norm = normalizeDeviceName(candidate)
    guard !norm.isEmpty, !normalizedLocalComputer.isEmpty else { return false }
    return norm.caseInsensitiveCompare(normalizedLocalComputer) == .orderedSame
}

func extractDeviceBeforeComma(_ text: String) -> String {
    if let r = text.range(of: "，") {
        return normalizeDeviceName(String(text[..<r.lowerBound]))
    }
    if let r = text.range(of: ", ") {
        return normalizeDeviceName(String(text[..<r.lowerBound]))
    }
    return normalizeDeviceName(text)
}

func parseRemoteBadgeSummary(_ text: String) -> String? {
    guard !text.isEmpty, text.count <= 160 else { return nil }
    for marker in remoteBadgeOfflineMarkers where text.contains(marker) {
        let dev = extractDeviceBeforeComma(text)
        return dev.isEmpty ? "远程设备" : dev
    }
    for sep in ["，", ", "] {
        if let r = text.range(of: sep, options: .backwards) {
            let status = String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if remoteBadgeStatuses.contains(status) {
                let dev = normalizeDeviceName(String(text[..<r.lowerBound]))
                if !dev.isEmpty { return dev }
            }
        }
    }
    return nil
}

func parseConnectedDevice(_ text: String) -> String? {
    for prefix in connectedToPrefixes where text.hasPrefix(prefix) {
        let dev = normalizeDeviceName(String(text.dropFirst(prefix.count)))
        if !dev.isEmpty { return dev }
    }
    return nil
}

func parseSessionIdentity(_ rawName: String, rowSelected: Bool) -> (key: String, selected: Bool, explicitPrefix: Bool) {
    for prefix in selectedSessionPrefixes where rawName.hasPrefix(prefix) {
        let stripped = String(rawName.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty { return (stripped, true, true) }
    }
    return (rawName, rowSelected, false)
}

// 单次遍历收集「允许」按钮、「带旗」会话、当前选中会话与窗口所属设备状态：
// 1. 正文滚动区（AXScrollArea）内仅对 AXButton 读取文本属性，既减少 AX IPC，又彻底避免聊天 Markdown 文本干扰设备识别。
// 2. 侧栏 AXOutline 跳过视口外的离屏 AXRow（若当前选中行已滚出视口则通过 AXSelectedRows 兜底读取）；顶栏/输入栏保留浅层遍历预算。
func scanWindow(_ root: AXUIElement, collectFlags: Bool) -> WindowScan {
    var result = WindowScan()
    var visited = 0
    let winTopY = point(root)?.y
    let offscreenMarker = CGRect(x: 0, y: 0, width: -1, height: -1)

    func recordActiveCandidate(el: AXUIElement, key: String, explicitPrefix: Bool, width: CGFloat) {
        guard width > 40 else { return }
        if let cur = result.activeSession {
            if (explicitPrefix && !cur.explicitPrefix) || (explicitPrefix == cur.explicitPrefix && width > cur.width) {
                result.activeSession = SidebarSession(el: el, key: key, width: width, explicitPrefix: explicitPrefix)
            }
        } else {
            result.activeSession = SidebarSession(el: el, key: key, width: width, explicitPrefix: explicitPrefix)
        }
    }

    func visit(_ el: AXUIElement, _ depth: Int, _ outlineBounds: CGRect?, _ inScroll: Bool, _ rowSelected: Bool, siblings: [AXUIElement]) {
        if depth > 50 || (visited >= 8000 && depth > 8) || visited >= 12000 { return }
        visited += 1
        let role = str(el, "AXRole")

        if role == "AXOutline" {
            if !collectFlags { return }
            let bounds: CGRect
            if let op = point(el), let os = size(el), os.width > 0, os.height > 0 {
                bounds = CGRect(origin: op, size: os)
            } else {
                bounds = offscreenMarker
            }
            if let kids = attr(el, "AXChildren") as? [AXUIElement] {
                for k in kids.prefix(2500) {
                    if visited >= 12000 { break }
                    visit(k, depth + 1, bounds, false, false, siblings: kids)
                }
            }
            if result.activeSession == nil, let selectedRows = attr(el, "AXSelectedRows") as? [AXUIElement] {
                for row in selectedRows.prefix(2) {
                    visit(row, depth + 1, offscreenMarker, false, true, siblings: selectedRows)
                }
            }
            return
        }

        var currentRowSelected = rowSelected
        if role == "AXRow", let bounds = outlineBounds {
            if bounds.width > 0, let rp = point(el), let rs = size(el) {
                if rs.height <= 0 || (rp.y + rs.height) < (bounds.minY - 4) || rp.y > (bounds.maxY + 4) {
                    return
                }
            }
            if !currentRowSelected {
                currentRowSelected = ((attr(el, "AXSelected") as? Bool) == true)
            }
        }

        let nowInScroll = inScroll || (role == "AXScrollArea")
        let isButtonLike = (role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton")

        if isButtonLike {
            let title = str(el, "AXTitle").trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = str(el, "AXDescription").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = title.isEmpty ? desc : title

            if role == "AXButton", !name.isEmpty {
                if isApprovalButton(el, name: name, siblings: siblings) {
                    result.allowButtons.append((el, name))
                } else if collectFlags, outlineBounds != nil {
                    let (key, sel, explicitPrefix) = parseSessionIdentity(name, rowSelected: currentRowSelected)
                    result.sidebarSessions.append((el: el, key: key))
                    let buttonSelected = sel || ((attr(el, "AXSelected") as? Bool) == true)
                    let isFlagged = flagNeedles.contains(where: { name.contains($0) })
                    if isFlagged || buttonSelected {
                        if let s = size(el), s.width > 0, s.height > 0 {
                            if buttonSelected {
                                recordActiveCandidate(el: el, key: key, explicitPrefix: explicitPrefix, width: s.width)
                            }
                            if isFlagged, let p = point(el) {
                                result.flaggedSessions.append(FlaggedSession(el: el, name: name, key: key, point: p, selected: buttonSelected))
                            }
                        }
                    }
                }
            }

            if onlyCurrentComputer, result.remoteDevice == nil, outlineBounds == nil {
                if removeDeviceLabels.contains(name) {
                    for peer in siblings {
                        for cand in [str(peer, "AXValue"), str(peer, "AXTitle"), str(peer, "AXDescription")] {
                            let trimmed = cand.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty || removeDeviceLabels.contains(trimmed) { continue }
                            let dev = normalizeDeviceName(trimmed)
                            if !dev.isEmpty, !normalizedLocalComputer.isEmpty, !isLocalDevice(dev) {
                                result.remoteDevice = dev
                                break
                            }
                        }
                        if result.remoteDevice != nil { break }
                    }
                } else if retryBannerLabels.contains(name) {
                    for peer in siblings {
                        for cand in [str(peer, "AXValue"), str(peer, "AXTitle"), str(peer, "AXDescription")] {
                            let trimmed = cand.trimmingCharacters(in: .whitespacesAndNewlines)
                            for prefix in unreachablePrefixes where trimmed.hasPrefix(prefix) {
                                let dev = normalizeDeviceName(String(trimmed.dropFirst(prefix.count)))
                                if dev.isEmpty || !isLocalDevice(dev) {
                                    result.remoteDevice = dev.isEmpty ? "远程Mac" : dev
                                    break
                                }
                            }
                            if result.remoteDevice != nil { break }
                        }
                        if result.remoteDevice != nil { break }
                    }
                } else if !nowInScroll, name.count <= 160 {
                    let help = str(el, "AXHelp").trimmingCharacters(in: .whitespacesAndNewlines)
                    if remoteBadgeHints.contains(help) {
                        let dev = parseRemoteBadgeSummary(desc) ?? parseRemoteBadgeSummary(title) ?? extractDeviceBeforeComma(name)
                        result.remoteDevice = dev.isEmpty ? "远程设备" : dev
                    } else if let dev = parseConnectedDevice(help) {
                        // ACTIONS_BAR_REMOTE_DEVICE_BADGE_TOOLTIP 仅在非本机的远程设备徽章上出现
                        result.remoteDevice = dev
                    } else if let dev = parseRemoteBadgeSummary(desc) ?? parseRemoteBadgeSummary(title) {
                        result.remoteDevice = dev
                    } else if let dev = parseConnectedDevice(desc) ?? parseConnectedDevice(title),
                              !normalizedLocalComputer.isEmpty, !isLocalDevice(dev) {
                        result.remoteDevice = dev
                    }
                }
            }
        } else if onlyCurrentComputer, result.remoteDevice == nil, outlineBounds == nil, !nowInScroll,
                  role == "AXStaticText" || role == "AXGroup" || role == "AXImage",
                  let wy = winTopY, let ep = point(el), ep.y >= wy - 10, ep.y <= wy + 140 {
            for cand in [str(el, "AXDescription"), str(el, "AXValue"), str(el, "AXTitle")] {
                let trimmed = cand.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                if let dev = parseRemoteBadgeSummary(trimmed) {
                    result.remoteDevice = dev
                    break
                }
                if let dev = parseConnectedDevice(trimmed), !normalizedLocalComputer.isEmpty, !isLocalDevice(dev) {
                    result.remoteDevice = dev
                    break
                }
            }
        }

        if let kids = attr(el, "AXChildren") as? [AXUIElement] {
            for k in kids.prefix(2500) {
                if (visited >= 8000 && depth + 1 > 8) || visited >= 12000 { break }
                visit(k, depth + 1, outlineBounds, nowInScroll, currentRowSelected, siblings: kids)
            }
        }
    }

    visit(root, 0, nil, false, false, siblings: [])
    return result
}

// 防重复点击：同一按钮 1 秒内只点一次。
var lastPress: [String: Date] = [:]
var lastRemoteSkipLog: [String: Date] = [:]
// 带旗会话上次尝试状态（时间和连续未命中次数，避免用量限额等无按钮会话频繁空跳）。
struct SessionAttempt {
    var lastTime: Date
    var missCount: Int
}
struct RemoteSessionEntry {
    var device: String
    var detectedAt: Date
}
var sessionAttempts: [String: SessionAttempt] = [:]
var remoteSessions: [String: RemoteSessionEntry] = [:]

func retryInterval(for missCount: Int) -> TimeInterval {
    let base = TimeInterval(sessionRetrySec)
    if missCount <= 1 { return base }
    if missCount == 2 { return base * 2 }
    return min(base * 5, 300)
}

@discardableResult
func pressButtons(_ buttons: [(AXUIElement, String)], pid: Int32, tag: String) -> Bool {
    var did = false
    for (el, t) in buttons {
        let key = "\(pid)|\(t)"
        if let last = lastPress[key], Date().timeIntervalSince(last) < 1.0 { continue }
        lastPress[key] = Date()
        let err = AXUIElementPerformAction(el, "AXPress" as CFString)
        log("PRESS[\(tag)] [\(t)] -> \(err == .success ? "ok" : "err(\(err.rawValue))")")
        did = true
    }
    return did
}

rotateLogIfNeeded()

// macOS 启动/登录瞬间 TCC 可能尚未就绪，AXIsProcessTrusted() 一旦在同进程返回 false 会被缓存。
// 因此首次遇到 false 时不弹窗、等待 15s 后重启进程重检；二次仍 false 才弹一次系统授权提示。
if !AXIsProcessTrusted() {
    if probe {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        log("WAIT 辅助功能未授权，无法执行 --probe；请在系统设置 > 隐私与安全性 > 辅助功能中勾选")
        exit(1)
    }

    let fm = FileManager.default
    if fm.fileExists(atPath: waitMarkerPath) {
        if !fm.fileExists(atPath: promptMarkerPath) {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            fm.createFile(atPath: promptMarkerPath, contents: nil)
        }
        log("WAIT 辅助功能授权：系统设置 > 隐私与安全性 > 辅助功能，勾选 gemini-allow（将于 30s 后重启重检）")
        restartSelf(after: 30)
    } else {
        fm.createFile(atPath: waitMarkerPath, contents: nil)
        log("WAIT 辅助功能授权尚未就绪（可能是开机 TCC 初始化竞态，将于 15s 后重启进程重检）")
        restartSelf(after: 15)
    }
} else {
    try? FileManager.default.removeItem(atPath: waitMarkerPath)
    try? FileManager.default.removeItem(atPath: promptMarkerPath)
}

func targetApps() -> [NSRunningApplication] {
    var apps: [NSRunningApplication] = []
    for bid in targetBundleIds {
        apps.append(contentsOf: NSRunningApplication.runningApplications(withBundleIdentifier: bid))
    }
    return apps
}

if probe {
    log("PROBE：本机=[\(localComputerName)] 仅限本机=\(onlyCurrentComputer)")
    let t0 = Date()
    for app in targetApps() {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 2.0)
        guard let wins = attr(ax, "AXWindows") as? [AXUIElement] else { continue }
        for (idx, w) in wins.enumerated() {
            let scan = scanWindow(w, collectFlags: true)
            if let remote = scan.remoteDevice {
                log("  🖥️ 窗口#\(idx + 1): 非本机任务（设备=[\(remote)]，自动允许已拦截）")
            } else {
                log("  💻 窗口#\(idx + 1): 本机任务（允许自动批准）")
            }
            if let active = scan.activeSession {
                log("  📌 当前选中会话: \(active.key.prefix(50))")
            }
            for item in scan.flaggedSessions {
                let selTag = item.selected ? " [当前选中]" : ""
                log("  🚩 \(item.name.prefix(50))\(selTag) @(\(Int(item.point.x)),\(Int(item.point.y)))")
            }
            for (_, t) in scan.allowButtons {
                let actionTag = (scan.remoteDevice == nil) ? "✅ 允许按钮" : "⏭️ 非本机跳过按钮"
                log("  \(actionTag): \(t.prefix(50))")
            }
        }
    }
    log(String(format: "PROBE 结束 (%.2fs)", Date().timeIntervalSince(t0)))
    exit(0)
}

log("START computer=[\(localComputerName)] onlyCurrent=\(onlyCurrentComputer) returnPrev=\(returnToPreviousSession) targets=\(targetBundleIds.joined(separator: ",")) retry=\(sessionRetrySec)s remoteSkip=\(remoteSkipSec)s wait=\(switchWaitMs)ms")
var ticks = 0
var paused = false

while true {
    if FileManager.default.fileExists(atPath: stopPath) {
        if !paused { log("PAUSED：STOP 文件存在（删除后自动恢复）"); paused = true }
        Thread.sleep(forTimeInterval: 2)
        continue
    }
    if paused { log("RESUME：STOP 文件已删除"); paused = false }
    autoreleasepool {
        let now = Date()
        if remoteSessions.count > 128 {
            remoteSessions = remoteSessions.filter { now.timeIntervalSince($0.value.detectedAt) < TimeInterval(remoteSkipSec) }
        }
        for app in targetApps() {
            let pid = app.processIdentifier
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 2.0)
            let (winsVal, winErr) = attrWithError(ax, "AXWindows")
            if winErr == .apiDisabled {
                log("WAIT 运行期间辅助功能权限失效（kAXErrorAPIDisabled），将于 15s 后重启进程重检")
                restartSelf(after: 15)
            }
            guard let wins = winsVal as? [AXUIElement] else { continue }
            for w in wins {
                let scan = scanWindow(w, collectFlags: true)

                // 1) 当前会话若属于非当前电脑 → 绝不点击允许按钮，并把当前选中的带旗项记入远程跳过缓存。
                if let remote = scan.remoteDevice {
                    for item in scan.flaggedSessions where item.selected {
                        remoteSessions[item.key] = RemoteSessionEntry(device: remote, detectedAt: now)
                    }
                    if !scan.allowButtons.isEmpty {
                        let skipKey = "\(pid)|\(remote)"
                        if lastRemoteSkipLog[skipKey].map({ now.timeIntervalSince($0) >= 30.0 }) ?? true {
                            lastRemoteSkipLog[skipKey] = now
                            log("SKIP[当前-非本机] 设备=[\(remote)] 本机=[\(localComputerName)] 跳过 \(scan.allowButtons.count) 个按钮")
                        }
                    }
                } else if pressButtons(scan.allowButtons, pid: pid, tag: "当前") {
                    continue
                }

                // 2) 当前无可执行本机按钮 → 从带旗会话中挑选未标记为远程且已过冷却期的一项跳进去检查。
                guard !scan.flaggedSessions.isEmpty else { continue }
                var chosen: FlaggedSession?
                var oldest = now
                for item in scan.flaggedSessions {
                    if item.selected && scan.remoteDevice != nil { continue }
                    if let rem = remoteSessions[item.key],
                       now.timeIntervalSince(rem.detectedAt) < TimeInterval(remoteSkipSec) {
                        continue
                    }
                    if let att = sessionAttempts[item.key] {
                        let cooldown = retryInterval(for: att.missCount)
                        if now.timeIntervalSince(att.lastTime) < cooldown { continue }
                        if att.lastTime < oldest { oldest = att.lastTime; chosen = item }
                    } else {
                        oldest = Date.distantPast
                        chosen = item
                        break
                    }
                }
                guard let target = chosen else { continue }
                let previousSession = (scan.activeSession?.key != target.key) ? scan.activeSession : nil

                log("FLAG 跳转 [\(target.key.prefix(50))]")
                let jr = AXUIElementPerformAction(target.el, "AXPress" as CFString)
                log("  跳转 AXPress -> \(jr == .success ? "ok" : "err(\(jr.rawValue))")")
                guard jr == .success else {
                    let newMiss = (sessionAttempts[target.key]?.missCount ?? 0) + 1
                    sessionAttempts[target.key] = SessionAttempt(lastTime: Date(), missCount: newMiss)
                    continue
                }

                // 3) 渐进等待并重扫该窗口正文与顶栏设备标识；一旦发现是非当前电脑的任务立即终止并缓存跳过。
                let waitDelaysMs: [Int] = [max(switchWaitMs, 400), 700, 900, 1100]
                var hitAfterJump = false
                var skippedRemote: String? = nil
                for delayMs in waitDelaysMs {
                    Thread.sleep(forTimeInterval: TimeInterval(delayMs) / 1000.0)
                    let rescan = scanWindow(w, collectFlags: false)
                    if let remote = rescan.remoteDevice {
                        skippedRemote = remote
                        break
                    }
                    if pressButtons(rescan.allowButtons, pid: pid, tag: "跳转后") {
                        hitAfterJump = true
                        break
                    }
                }

                let restoreTag: String
                if let remote = skippedRemote {
                    remoteSessions[target.key] = RemoteSessionEntry(device: remote, detectedAt: Date())
                    sessionAttempts.removeValue(forKey: target.key)
                    log("SKIP[跳转后-非本机] [\(target.key.prefix(50))] 设备=[\(remote)] 本机=[\(localComputerName)]（\(remoteSkipSec)s 内不再跳转）")
                    restoreTag = "非本机切回"
                } else if hitAfterJump {
                    sessionAttempts.removeValue(forKey: target.key)
                    remoteSessions.removeValue(forKey: target.key)
                    // 留出 300ms 让 Gemini.app 提交确认卡片动作后再切回原会话
                    if returnToPreviousSession, previousSession != nil {
                        Thread.sleep(forTimeInterval: 0.3)
                    }
                    restoreTag = "批准后切回"
                } else {
                    let newMiss = (sessionAttempts[target.key]?.missCount ?? 0) + 1
                    sessionAttempts[target.key] = SessionAttempt(lastTime: Date(), missCount: newMiss)
                    log("  MISS 未发现允许按钮 [\(target.key.prefix(50))]（冷却 \(Int(retryInterval(for: newMiss)))s）")
                    restoreTag = "未命中切回"
                }

                if returnToPreviousSession, let prev = previousSession {
                    var br = AXUIElementPerformAction(prev.el, "AXPress" as CFString)
                    if br != .success {
                        let fallbackScan = scanWindow(w, collectFlags: true)
                        let prevBase = baseSessionTitle(prev.key)
                        if let matched = fallbackScan.sidebarSessions.first(where: { $0.key == prev.key })
                            ?? fallbackScan.sidebarSessions.first(where: { baseSessionTitle($0.key) == prevBase }) {
                            br = AXUIElementPerformAction(matched.el, "AXPress" as CFString)
                        }
                    }
                    log("  BACK[\(restoreTag)] [\(prev.key.prefix(50))] -> \(br == .success ? "ok" : "err(\(br.rawValue))")")
                    if br == .success {
                        Thread.sleep(forTimeInterval: TimeInterval(max(switchWaitMs, 500)) / 1000.0)
                    }
                }
            }
        }
    }
    ticks += 1
    if ticks % heartbeatTicks == 0 { log("HEARTBEAT 运行中") }
    Thread.sleep(forTimeInterval: 0.4)
}
