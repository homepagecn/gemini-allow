import Cocoa
import ApplicationServices
import SystemConfiguration
import Darwin

// gemini-allow:
//   1. 当前会话属于本机且有「允许」确认按钮 → 直接点掉（非本机任务自动跳过）
//   2. 当前没有，但会话列表里有带红旗（"需要注意"）的本机会话 → 自动跳进去轮询等待渲染并点掉
// 使用辅助功能按钮和侧栏行选择，不移动鼠标、不改系统焦点、不发键盘事件。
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

let geminiBundleID = "com.google.GeminiMacOS"
let launcherBundleID = "com.google.GeminiMacOS.launcher"
let targetBundleIds = [geminiBundleID, launcherBundleID]
let home = NSHomeDirectory()
let stopPath = home + "/.gemini-allow.STOP"
let logPath = home + "/Library/Logs/gemini-allow.log"
let waitMarkerPath = "/tmp/gemini-allow.wait"
let promptMarkerPath = "/tmp/gemini-allow.prompted"
let isLaunchd = (ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != nil) || (getppid() == 1)
let probe = CommandLine.arguments.contains("--probe")

// 默认值，实际从 ~/.gemini-allow.conf 读取；改配置不必重编译。支持用 `|` 分隔多个匹配特征。
var allowNeedleRaw = "在此对话中允许|Allow for this chat|在這個對話中允許|允許此對話使用|允许，键盘快捷键为 Command Return|允许一次，键盘快捷键为 Command Return|继续，键盘快捷键为 Command Return|Allow，键盘快捷键为 Command Return|Allow, keyboard shortcut Command Return|Allow once, keyboard shortcut Command Return|Continue, keyboard shortcut Command Return"
var autoApproveAll = false
var allowChatRemoteNetwork = true
var flagNeedleRaw = "需要注意|Needs attention|需要處理"
var sessionRetrySec = 60
var remoteSkipSec = 1800
var switchWaitMs = 800
var heartbeatTicks = 25
var onlyCurrentComputer = true
var returnToPreviousSession = true
var configuredComputerName = ""
let confPath = home + "/.gemini-allow.conf"
func applyConfiguration(_ conf: String) {
    for raw in conf.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        let parts = line.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { continue }
        let key = parts[0].trimmingCharacters(in: .whitespaces)
        let val = String(parts[1]).trimmingCharacters(in: .whitespaces)
        switch key {
            case "ALLOW_NEEDLE" where !val.isEmpty: allowNeedleRaw = val
            case "AUTO_APPROVE_ALL":
                autoApproveAll = ["1", "true", "yes", "on"].contains(val.lowercased())
            case "ALLOW_CHAT_REMOTE_NETWORK":
                allowChatRemoteNetwork = ["1", "true", "yes", "on"].contains(val.lowercased())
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
#if !TESTING
if let conf = try? String(contentsOfFile: confPath, encoding: .utf8) {
    applyConfiguration(conf)
}
#endif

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
    "密码", "Password", "Keychain", "钥匙串", "设置", "Settings",
    "始终允许", "Always allow", "一律允許", "永遠允許"
]

// 新版不再把快捷键读进 AXDescription。默认沿用配置中的动作范围。
let chatActions = ["在此对话中允许", "Allow for this chat", "在這個對話中允許", "允許此對話使用"]
let approvalPriority = chatActions + ["允许一次", "Allow once", "允許一次", "允许", "Allow", "允許"]
let shortActions = approvalPriority + ["继续", "Continue"]
let shortcutSuffixes = ["，键盘快捷键为 Command Return", ", keyboard shortcut Command Return"]
let configuredActions = Set(shortActions.filter { action in
    allowNeedles.contains(action) || shortcutSuffixes.contains { allowNeedles.contains(action + $0) }
})
let legacyNeedles = allowNeedles.filter { !shortActions.contains($0) }

func actionLabel(_ name: String) -> String {
    guard let suffix = shortcutSuffixes.first(where: name.hasSuffix) else { return name }
    return String(name.dropLast(suffix.count))
}

// 只在同一个容器内比较授权范围，顺序不依赖 Gemini 的控件排列。
struct ApprovalGroup {
    var deny = false
    var dontAllow = false
    var cancel = false
    var labels = Set<String>()
    var remoteNetwork = false

    mutating func inspect(role: String, text: String, id: String = "") {
        if role == "AXButton" {
            let label = actionLabel(text)
            guard id == "tab_stop_" + label else { return }
            if ["拒绝", "拒絕", "Deny", "Reject"].contains(label) { deny = true }
            if ["取消", "Cancel"].contains(label) { cancel = true }
            if ["不允许", "不允許", "Don’t allow", "Don't allow", "Don’t Allow", "Don't Allow"].contains(label) {
                dontAllow = true
            }
            if shortActions.contains(label) { labels.insert(label) }
        } else if role == "AXHeading" || role == "AXStaticText" {
            // 此类提示的标题可能仍为英文，且不一定显示其他 Mac 的设备徽章。
            let remote = ["remote computer", "remote machine", "远程电脑", "远程计算机", "远端电脑", "遠端電腦", "遙距電腦"]
            if remote.contains(where: text.localizedCaseInsensitiveContains) { remoteNetwork = true }
        }
    }
}

func approvalGroup(_ siblings: [AXUIElement]) -> ApprovalGroup {
    var group = ApprovalGroup()
    for peer in siblings {
        let role = str(peer, "AXRole")
        guard role == "AXButton" || role == "AXHeading" || role == "AXStaticText" else { continue }
        let title = str(peer, "AXTitle").trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = str(peer, "AXDescription").trimmingCharacters(in: .whitespacesAndNewlines)
        if role == "AXButton" {
            group.inspect(role: role, text: title.isEmpty ? desc : title, id: str(peer, "AXIdentifier"))
        } else {
            group.inspect(role: role, text: [title, desc, str(peer, "AXValue")].joined(separator: " "))
        }
    }
    return group
}

enum ManualReason: String {
    case remoteNetwork = "远程联网授权需手动确认"
    case cancelAllow = "「取消 / 允许」卡片需手动确认"
}

enum ApprovalDecision: Equatable { case ignore, press, manual(ManualReason) }

// 先筛选文字，只有候选按钮才发起额外的辅助功能查询。
func approvalDecision(name: String, id: @autoclosure () -> String, enabled: @autoclosure () -> Bool,
                      group: @autoclosure () -> ApprovalGroup, actions: Set<String> = configuredActions,
                      remoteNetworkAllowed: Bool = allowChatRemoteNetwork,
                      automatic: Bool = autoApproveAll) -> ApprovalDecision {
    let label = actionLabel(name)
    // 全自动模式按内置动作识别新版卡片，旧配置缺少对话授权时也能选中它。
    // 兼容无标识的旧版快捷键按钮，但不接受正文里的快捷键子串。
    if automatic {
        let legacy = legacyNeedles.contains(name)
        guard shortActions.contains(label) || legacy,
              !denyWords.contains(where: name.localizedCaseInsensitiveContains), enabled() else { return .ignore }
        let peers = group()
        if peers.deny || peers.dontAllow || peers.cancel {
            guard id() == "tab_stop_" + label else { return .ignore }
            let priority = peers.deny ? shortActions : approvalPriority
            return priority.first(where: peers.labels.contains) == label ? .press : .ignore
        }
        return legacy && !chatActions.contains(label) && id().isEmpty ? .press : .ignore
    }
    let isChat = chatActions.contains(label)
    let isShort = actions.contains(name)
    guard (isChat ? actions.contains(label) : isShort || legacyNeedles.contains(where: name.contains)),
          !denyWords.contains(where: name.localizedCaseInsensitiveContains), enabled() else { return .ignore }

    let peers = group()
    if isChat {
        guard id() == "tab_stop_" + label, peers.deny || peers.dontAllow else { return .ignore }
        if peers.remoteNetwork && !remoteNetworkAllowed { return .manual(.remoteNetwork) }
        return .press
    }
    // 即使普通按钮在遍历顺序中排在前面，也不对同一张卡片重复点击。
    if let chat = chatActions.first(where: peers.labels.contains), actions.contains(chat) || peers.remoteNetwork { return .ignore }
    if chatActions.contains(where: name.contains) { return .ignore }
    // 文件夹访问等请求使用“取消”而非“拒绝”。提示用户处理，不放宽自动点击条件。
    if peers.cancel && !peers.deny && ["允许", "Allow"].contains(label) && id() == "tab_stop_" + label {
        return .manual(.cancelAllow)
    }
    if isShort && (id() != "tab_stop_" + name || !peers.deny) { return .ignore }
    // 标题已加载而对话授权按钮尚未出现时，也不能退回到普通“允许”。
    if peers.remoteNetwork { return .manual(.remoteNetwork) }
    return .press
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

// macOS 可以单独授权 Gemini 主程序。可选的 Mini Chat 被拒绝时只暂停查询它。
struct WindowAccess {
    enum Outcome { case windows([AXUIElement]), launcherDenied, geminiDenied }
    private var retryLauncherAt = Date.distantPast

    mutating func read(_ bundleID: String, at now: Date,
                       query: () -> (CFTypeRef?, AXError)) -> Outcome {
        if bundleID == launcherBundleID && now < retryLauncherAt { return .windows([]) }
        let (value, error) = query()
        if error == .apiDisabled {
            guard bundleID == launcherBundleID else { return .geminiDenied }
            retryLauncherAt = now.addingTimeInterval(60)
            return .launcherDenied
        }
        return .windows(value as? [AXUIElement] ?? [])
    }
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
    let el: AXUIElement
    let outline: AXUIElement
    let title: String
    let identifier: String?
    let selected: Bool
    let flagged: Bool

    init(el: AXUIElement, outline: AXUIElement, name: String, rawID: String,
         buttonSelected: Bool, rowSelected: Bool) {
        self.el = el
        self.outline = outline
        let identity = parseSessionIdentity(name)
        title = identity.title
        identifier = rawID.hasPrefix("sidebar.conversation.") ? rawID : nil
        // 新版会话用按钮的选中状态。写入 AXSelectedRows 后仅行高亮不代表正文已切换。
        selected = identity.explicitPrefix || buttonSelected || (identifier == nil && rowSelected)
        flagged = flagNeedles.contains(where: { name.contains($0) })
    }

    // 同一个会话的标题和状态后缀都会变化。旧版没有 ID 时仅允许唯一的标题匹配。
    var key: String { identifier ?? "title:" + baseSessionTitle(title) }
}

struct WindowScan {
    var allowButtons: [(AXUIElement, String)] = []
    var manualReason: ManualReason?
    var sidebarSessions: [SidebarSession] = []
    var device = DeviceScope.unmarked

    var flaggedSessions: [SidebarSession] { sidebarSessions.filter { $0.flagged } }
    var activeSession: SidebarSession? {
        let selected = sidebarSessions.filter { $0.selected }
        let identified = selected.filter { $0.identifier != nil }
        let candidates = identified.isEmpty ? selected : identified
        return candidates.count == 1 ? candidates.first : nil
    }

    func uniqueSession(_ target: SidebarSession) -> SidebarSession? {
        let matches = sidebarSessions.filter { $0.key == target.key }
        return matches.count == 1 ? matches.first : nil
    }

    func confirms(_ target: SidebarSession) -> Bool {
        activeSession?.key == target.key && uniqueSession(target) != nil
    }

    // 侧栏收起、滚出视口和旧版标题重名都不能证明红旗已消失。
    func flagCleared(for target: SidebarSession) -> Bool {
        uniqueSession(target)?.flagged == false
    }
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

// 未显示设备控件的普通本机会话可正常处理。已显示控件却无法读出归属时，暂缓审批，不写入远程缓存。
enum DeviceScope: Equatable {
    case unmarked, unresolved, local, remote(String)

    var mayApprove: Bool { self == .unmarked || self == .local }

    // 同一次跳转的渐进扫描中，设备控件短暂消失不能当作本机证据。
    mutating func updateAfterJump(_ next: DeviceScope) {
        if case .remote = self { return }
        if next != .unmarked { self = next }
    }

    mutating func observe(_ raw: String?, local: String = normalizedLocalComputer) {
        if case .remote = self { return }
        let name = normalizeDeviceName(raw ?? "")
        guard !name.isEmpty, !local.isEmpty, name.count <= 160,
              !name.contains(where: { $0.isNewline }), !name.hasSuffix("?"), !name.hasSuffix("？"),
              !removeDeviceLabels.contains(name) else {
            if self == .unmarked { self = .unresolved }
            return
        }
        self = name.caseInsensitiveCompare(local) == .orderedSame ? .local : .remote(name)
    }

    // 输入框 AXValue 可能包含用户草稿，AXDescription 可能只是“接下来做什么？”。
    // 若“移除设备”与输入区共用容器，不能把任意兄弟节点当成设备标签。
    mutating func observeChipPeer(role: String, text: String, placeholder: String, local: String = normalizedLocalComputer) {
        guard chipLabelRoles.contains(role), !text.isEmpty, text != placeholder else { return }
        let label = normalizeDeviceName(text)
        if let name = parseRemoteBadgeSummary(text) ?? parseConnectedDevice(text) {
            observe(name, local: local)
        } else if label.caseInsensitiveCompare(local) == .orderedSame || macNameSuffixes.contains(where: label.hasSuffix) {
            observe(label, local: local)
        }
    }
}

let chipLabelRoles: Set<String> = ["AXStaticText", "AXButton", "AXGroup", "AXImage"]
let macNameSuffixes = ["Mac", "MacBook", "MacBook Air", "MacBook Pro", "Mac mini", "Mac Pro", "Mac Studio"]

func parseSessionIdentity(_ rawName: String) -> (title: String, explicitPrefix: Bool) {
    for prefix in selectedSessionPrefixes where rawName.hasPrefix(prefix) {
        let stripped = String(rawName.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty { return (stripped, true) }
    }
    return (rawName, false)
}

// 单次遍历收集「允许」按钮、「带旗」会话、当前选中会话与窗口所属设备状态：
// 1. 正文滚动区（AXScrollArea）内仅对 AXButton 读取文本属性，既减少 AX IPC，又彻底避免聊天 Markdown 文本干扰设备识别。
// 2. 侧栏 AXOutline 跳过视口外的离屏 AXRow（若当前选中行已滚出视口则通过 AXSelectedRows 兜底读取）；顶栏/输入栏保留浅层遍历预算。
func scanWindow(_ root: AXUIElement, collectFlags: Bool) -> WindowScan {
    var result = WindowScan()
    var visited = 0
    let winTopY = point(root)?.y
    let offscreenMarker = CGRect(x: 0, y: 0, width: -1, height: -1)

    var currentOutline: AXUIElement?

    func visit(_ el: AXUIElement, _ depth: Int, _ outlineBounds: CGRect?, _ inScroll: Bool, _ rowSelected: Bool, siblings: [AXUIElement]) {
        if depth > 50 || (visited >= 8000 && depth > 8) || visited >= 12000 { return }
        visited += 1
        let role = str(el, "AXRole")

        if role == "AXOutline" {
            if !collectFlags { return }
            let previousOutline = currentOutline
            currentOutline = el
            defer { currentOutline = previousOutline }
            let bounds: CGRect
            if let op = point(el), let os = size(el), os.width > 0, os.height > 0 {
                bounds = CGRect(origin: op, size: os)
            } else {
                bounds = offscreenMarker
            }
            let visible = attr(el, "AXVisibleRows") as? [AXUIElement] ?? []
            let rows = visible.isEmpty ? attr(el, "AXChildren") as? [AXUIElement] : visible
            if let kids = rows {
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
                if let outline = currentOutline {
                    if let s = size(el), s.width > 40, s.height > 0 {
                        result.sidebarSessions.append(SidebarSession(
                            el: el, outline: outline, name: name, rawID: str(el, "AXIdentifier"),
                            buttonSelected: (attr(el, "AXSelected") as? Bool) == true, rowSelected: currentRowSelected))
                    }
                } else {
                    switch approvalDecision(name: name, id: str(el, "AXIdentifier"),
                                            enabled: (attr(el, "AXEnabled") as? Bool) != false,
                                            group: approvalGroup(siblings)) {
                    case .press: result.allowButtons.append((el, name))
                    case let .manual(reason): result.manualReason = reason
                    case .ignore: break
                    }
                }
            }

            if onlyCurrentComputer, outlineBounds == nil {
                if removeDeviceLabels.contains(name) {
                    result.device.observe(nil)
                    for peer in siblings where !CFEqual(peer, el) {
                        let role = str(peer, "AXRole")
                        guard chipLabelRoles.contains(role) else { continue }
                        let placeholder = str(peer, "AXPlaceholderValue").trimmingCharacters(in: .whitespacesAndNewlines)
                        for key in ["AXValue", "AXTitle", "AXDescription"] {
                            let text = str(peer, key).trimmingCharacters(in: .whitespacesAndNewlines)
                            result.device.observeChipPeer(role: role, text: text, placeholder: placeholder)
                        }
                    }
                } else if retryBannerLabels.contains(name) {
                    for peer in siblings where chipLabelRoles.contains(str(peer, "AXRole")) {
                        for key in ["AXValue", "AXTitle", "AXDescription"] {
                            let text = str(peer, key).trimmingCharacters(in: .whitespacesAndNewlines)
                            for prefix in unreachablePrefixes where text.hasPrefix(prefix) {
                                result.device.observe(String(text.dropFirst(prefix.count)))
                            }
                        }
                    }
                } else if !nowInScroll, name.count <= 160 {
                    let help = str(el, "AXHelp").trimmingCharacters(in: .whitespacesAndNewlines)
                    if let dev = parseRemoteBadgeSummary(desc) ?? parseRemoteBadgeSummary(title)
                        ?? parseConnectedDevice(help) ?? parseConnectedDevice(desc) ?? parseConnectedDevice(title) {
                        result.device.observe(dev)
                    } else if remoteBadgeHints.contains(help) {
                        result.device.observe(extractDeviceBeforeComma(name))
                    }
                }
            }
        } else if onlyCurrentComputer, outlineBounds == nil, !nowInScroll,
                  role == "AXStaticText" || role == "AXGroup" || role == "AXImage",
                  let wy = winTopY, let ep = point(el), ep.y >= wy - 10, ep.y <= wy + 140 {
            for key in ["AXDescription", "AXValue", "AXTitle"] {
                let text = str(el, key).trimmingCharacters(in: .whitespacesAndNewlines)
                if let dev = parseRemoteBadgeSummary(text) ?? parseConnectedDevice(text) {
                    result.device.observe(dev)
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
var lastSkipLog: [String: Date] = [:]
// 带旗会话上次尝试状态（时间和连续未命中次数，避免用量限额等无按钮会话频繁空跳）。
struct SessionAttempt {
    var lastTime: Date
    var missCount: Int
}
struct RemoteSessionEntry {
    var device: String
    var detectedAt: Date
}
var remoteSessions: [String: RemoteSessionEntry] = [:]

func retryInterval(for missCount: Int) -> TimeInterval {
    let base = TimeInterval(sessionRetrySec)
    if missCount <= 1 { return base }
    if missCount == 2 { return base * 2 }
    return min(base * 5, 300)
}

// 冷却只属于同一次持续带旗的待办。远程设备的静默记录独立保留。
struct SessionRetries {
    private var attempts: [String: SessionAttempt] = [:]

    mutating func reset(_ item: SidebarSession) {
        attempts.removeValue(forKey: item.key)
    }

    mutating func observe(_ scan: WindowScan) {
        guard !attempts.isEmpty else { return }
        for item in scan.sidebarSessions where !item.flagged && attempts[item.key] != nil {
            if scan.flagCleared(for: item) { reset(item) }
        }
    }

    mutating func miss(_ target: SidebarSession, flagCleared: Bool, at now: Date) -> TimeInterval? {
        if flagCleared {
            reset(target)
            return nil
        }
        let misses = (attempts[target.key]?.missCount ?? 0) + 1
        attempts[target.key] = SessionAttempt(lastTime: now, missCount: misses)
        return retryInterval(for: misses)
    }

    func next(in scan: WindowScan, remote: [String: RemoteSessionEntry], at now: Date) -> SidebarSession? {
        var chosen: SidebarSession?
        var oldest = now
        for item in scan.flaggedSessions where !item.selected {
            if let rem = remote[item.key], now.timeIntervalSince(rem.detectedAt) < TimeInterval(remoteSkipSec) {
                continue
            }
            guard let attempt = attempts[item.key] else { return item }
            if now.timeIntervalSince(attempt.lastTime) >= retryInterval(for: attempt.missCount),
               attempt.lastTime < oldest {
                oldest = attempt.lastTime
                chosen = item
            }
        }
        return chosen
    }
}

enum SwitchMethod: String {
    case press = "AXPress"
    case selectRow = "AXSelectedRows"
}

func switchAction(_ session: SidebarSession, method: SwitchMethod) -> AXError {
    if let id = session.identifier, str(session.el, "AXIdentifier") != id { return .invalidUIElement }
    if method == .press { return AXUIElementPerformAction(session.el, "AXPress" as CFString) }

    // 只选择刚刚匹配的会话按钮所属的行，不能用旧行号（列表可能在重排）。
    var child = session.el
    for _ in 0..<6 {
        guard let parent = attr(child, "AXParent"), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
        let element = parent as! AXUIElement
        if str(child, "AXRole") == "AXRow", CFEqual(element, session.outline) {
            var writable: DarwinBoolean = false
            guard AXUIElementIsAttributeSettable(element, "AXSelectedRows" as CFString, &writable) == .success,
                  writable.boolValue else { return .attributeUnsupported }
            return AXUIElementSetAttributeValue(element, "AXSelectedRows" as CFString, [child] as CFArray)
        }
        child = element
    }
    return .invalidUIElement
}

// AXPress 可能返回失败但界面已切换，也可能返回成功而选中项没有变化。
// 每次操作后都从新快照验证结果，只有仍在原会话时才重试，避免覆盖用户的手动切换。
func navigate(to target: SidebarSession, from source: SidebarSession?, restoring: Bool,
              read: () -> WindowScan, perform: (SidebarSession, SwitchMethod) -> Void) -> Bool {
    var sidebar = read()
    let methods: [SwitchMethod] = [.press, .press, .selectRow]
    for (index, method) in methods.enumerated() {
        if sidebar.confirms(target) { return restoring || index > 0 }
        guard let fresh = sidebar.uniqueSession(target), restoring || fresh.flagged,
              !fresh.selected, method != .selectRow || fresh.identifier != nil else { return false }
        if let source = source {
            guard sidebar.confirms(source) else { return false }
        } else if sidebar.sidebarSessions.contains(where: { $0.selected }) {
            return false
        }
        perform(fresh, method)
        sidebar = read()
    }
    return sidebar.confirms(target)
}

func readSidebar(_ session: SidebarSession, window: AXUIElement) -> WindowScan {
    let sidebar = scanWindow(session.outline, collectFlags: true)
    // 窗口重绘时整个 AXOutline 也可能被替换。
    return sidebar.sidebarSessions.isEmpty ? scanWindow(window, collectFlags: true) : sidebar
}

func switchSession(to target: SidebarSession, from source: SidebarSession?,
                   restoring: Bool = false, read: () -> WindowScan) -> Bool {
    let tag = restoring ? "切回" : "跳转"
    return navigate(to: target, from: source, restoring: restoring, read: {
        if FileManager.default.fileExists(atPath: stopPath) { return WindowScan() }
        return read()
    }, perform: { session, method in
        let err = switchAction(session, method: method)
        let status = err == .success ? "ok" : "err(\(err.rawValue))"
        log("  \(tag) \(method.rawValue) -> \(status)")
        Thread.sleep(forTimeInterval: TimeInterval(max(switchWaitMs, 400)) / 1000)
    })
}

enum JumpResult: Equatable {
    case interrupted, remote(String), pressed, missed(String)
}

// scan 返回 nil 表示当前选中项已改变或无法核实，此时既不审批也不自动切回。
func checkAfterJump(scan: (Int) -> WindowScan?, approve: ([(AXUIElement, String)]) -> Bool) -> JumpResult {
    var device = DeviceScope.unmarked
    var attempted = false
    for delayMs in [0, 700, 900, 1100] {
        guard let current = scan(delayMs) else { return .interrupted }
        device.updateAfterJump(current.device)
        if case let .remote(name) = device { return .remote(name) }
        if let reason = current.manualReason { return .missed(reason.rawValue) }
        guard device.mayApprove, !current.allowButtons.isEmpty else { continue }
        attempted = true
        if approve(current.allowButtons) { return .pressed }
    }
    if device == .unresolved { return .missed("设备归属未确认") }
    return .missed(attempted ? "未确认按钮点击成功" : "未发现允许按钮")
}

@discardableResult
func pressButtons(_ buttons: [(AXUIElement, String)], pid: Int32, tag: String) -> Bool {
    var did = false
    for (el, t) in buttons {
        if FileManager.default.fileExists(atPath: stopPath) { break }
        let key = "\(pid)|\(t)"
        if let last = lastPress[key], Date().timeIntervalSince(last) < 1.0 { continue }
        lastPress[key] = Date()
        let err = AXUIElementPerformAction(el, "AXPress" as CFString)
        log("PRESS[\(tag)] [\(t)] -> \(err == .success ? "ok" : "err(\(err.rawValue))")")
        if err == .success { did = true }
    }
    return did
}

#if TESTING
runTests()
#else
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

var windowAccess = WindowAccess()
func targetWindows() -> [(pid_t, [AXUIElement])] {
    var targets: [(pid_t, [AXUIElement])] = []
    for bid in targetBundleIds {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
            let pid = app.processIdentifier
            let result = windowAccess.read(bid, at: Date()) {
                let ax = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(ax, 2.0)
                return attrWithError(ax, "AXWindows")
            }
            switch result {
            case let .windows(wins):
                targets.append((pid, wins))
            case .launcherDenied:
                log("SKIP[GeminiAppLauncher] Mini Chat 未授权（kAXErrorAPIDisabled），不影响 Gemini 主窗口")
            case .geminiDenied:
                log("WAIT Gemini 主程序拒绝辅助功能访问（kAXErrorAPIDisabled），请将 gemini-allow 对 Gemini 的权限设为「始终」")
                if probe { exit(1) }
                restartSelf(after: 15)
            }
        }
    }
    return targets
}

if probe {
    log("PROBE：本机=[\(localComputerName)] 仅限本机=\(onlyCurrentComputer) 全自动=\(autoApproveAll) 对话内远程联网=\(autoApproveAll || allowChatRemoteNetwork)")
    let t0 = Date()
    for (_, wins) in targetWindows() {
        for (idx, w) in wins.enumerated() {
            let scan = scanWindow(w, collectFlags: true)
            if case let .remote(remote) = scan.device {
                log("  🖥️ 窗口#\(idx + 1): 非本机任务（设备=[\(remote)]，自动允许已拦截）")
            } else if scan.device == .unresolved {
                log("  ⏸ 窗口#\(idx + 1): 设备归属未确认（暂缓自动批准）")
            } else if let reason = scan.manualReason {
                var detail = reason.rawValue
                if reason == .remoteNetwork {
                    detail += allowChatRemoteNetwork ? "（缺少可用的对话授权按钮）" : "（ALLOW_CHAT_REMOTE_NETWORK=0）"
                }
                log("  ⏸ 窗口#\(idx + 1): \(detail)")
            } else {
                log("  💻 窗口#\(idx + 1): 本机任务（允许自动批准）")
            }
            if let active = scan.activeSession {
                log("  📌 当前选中会话: \(active.title.prefix(50))")
            }
            for item in scan.flaggedSessions {
                let selTag = item.selected ? " [当前选中]" : ""
                let location = point(item.el).map { " @(\(Int($0.x)),\(Int($0.y)))" } ?? ""
                log("  🚩 \(item.title.prefix(50))\(selTag)\(location)")
            }
            for (_, t) in scan.allowButtons {
                let actionTag = scan.device.mayApprove && scan.manualReason == nil ? "✅ 允许按钮" : "⏭️ 已拦截按钮"
                log("  \(actionTag): \(t.prefix(50))")
            }
        }
    }
    log(String(format: "PROBE 结束 (%.2fs)", Date().timeIntervalSince(t0)))
    exit(0)
}

log("START computer=[\(localComputerName)] onlyCurrent=\(onlyCurrentComputer) autoApproveAll=\(autoApproveAll) chatRemoteNetwork=\(autoApproveAll || allowChatRemoteNetwork) returnPrev=\(returnToPreviousSession) targets=\(targetBundleIds.joined(separator: ",")) retry=\(sessionRetrySec)s remoteSkip=\(remoteSkipSec)s wait=\(switchWaitMs)ms")
var ticks = 0
var paused = false
var retries = SessionRetries()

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
        for (pid, wins) in targetWindows() {
            for w in wins {
                let scan = scanWindow(w, collectFlags: true)
                // 即使当前没有任何红旗，也要处理已消失的标记。
                retries.observe(scan)

                // 1) 当前会话若属于非当前电脑 → 绝不点击允许按钮，并把当前选中的带旗项记入远程跳过缓存。
                if !scan.device.mayApprove || scan.manualReason != nil {
                    let skip: String
                    if case let .remote(remote) = scan.device {
                        skip = "SKIP[当前-非本机] 设备=[\(remote)]"
                        if let active = scan.activeSession, active.flagged {
                            remoteSessions[active.key] = RemoteSessionEntry(device: remote, detectedAt: now)
                        }
                    } else if let reason = scan.manualReason {
                        skip = "SKIP[当前-\(reason.rawValue)]"
                    } else {
                        skip = "SKIP[当前-设备归属未确认]"
                    }
                    let count = scan.allowButtons.count + (scan.manualReason == nil ? 0 : 1)
                    if count > 0 {
                        let skipKey = "\(pid)|\(skip)"
                        if lastSkipLog[skipKey].map({ now.timeIntervalSince($0) >= 30.0 }) ?? true {
                            lastSkipLog[skipKey] = now
                            log("\(skip) 本机=[\(localComputerName)] 跳过 \(count) 个按钮")
                        }
                    }
                } else if !scan.allowButtons.isEmpty {
                    if pressButtons(scan.allowButtons, pid: pid, tag: "当前"), let active = scan.activeSession {
                        retries.reset(active)
                    }
                    continue
                }

                // 2) 当前无可执行本机按钮 → 从带旗会话中挑选未标记为远程且已过冷却期的一项跳进去检查。
                guard let target = retries.next(in: scan, remote: remoteSessions, at: now) else { continue }
                let previousSession = scan.activeSession

                // 标记可能在跳转或等待审批卡渲染时消失，甚至在切回前已出现下一条待办。
                var flagCleared = false
                func readTargetSidebar() -> WindowScan {
                    let sidebar = readSidebar(target, window: w)
                    retries.observe(sidebar)
                    if sidebar.flagCleared(for: target) { flagCleared = true }
                    return sidebar
                }
                func recordMiss(_ reason: String) {
                    if let cooldown = retries.miss(target, flagCleared: flagCleared, at: Date()) {
                        log("  MISS \(reason) [\(target.title.prefix(50))]（冷却 \(Int(cooldown))s）")
                    } else {
                        log("  CLEAR 红旗已消失 [\(target.title.prefix(50))]（不计入冷却）")
                    }
                }

                log("FLAG 跳转 [\(target.title.prefix(50))]")
                guard switchSession(to: target, from: previousSession, read: readTargetSidebar) else {
                    recordMiss("无法确认跳转")
                    continue
                }
                log("  已核实目标会话选中 [\(target.title.prefix(50))]")

                // 3) 渐进等待并重扫该窗口正文与顶栏设备标识；一旦发现是非当前电脑的任务立即终止并缓存跳过。
                let result = checkAfterJump(scan: { delayMs in
                    Thread.sleep(forTimeInterval: TimeInterval(delayMs) / 1000.0)
                    let rescan = scanWindow(w, collectFlags: false)
                    guard readTargetSidebar().confirms(target) else { return nil }
                    return rescan
                }, approve: { buttons in
                    pressButtons(buttons, pid: pid, tag: "跳转后")
                })

                let restoreTag: String
                switch result {
                case .interrupted:
                    recordMiss("目标不再选中，取消确认和切回")
                    continue
                case let .remote(remote):
                    remoteSessions[target.key] = RemoteSessionEntry(device: remote, detectedAt: Date())
                    retries.reset(target)
                    log("SKIP[跳转后-非本机] [\(target.title.prefix(50))] 设备=[\(remote)] 本机=[\(localComputerName)]（\(remoteSkipSec)s 内不再跳转）")
                    restoreTag = "非本机切回"
                case .pressed:
                    retries.reset(target)
                    remoteSessions.removeValue(forKey: target.key)
                    // 留出 300ms 让 Gemini.app 提交确认卡片动作后再切回原会话
                    if returnToPreviousSession, previousSession != nil {
                        Thread.sleep(forTimeInterval: 0.3)
                    }
                    restoreTag = "批准后切回"
                case let .missed(reason):
                    recordMiss(reason)
                    restoreTag = "未命中切回"
                }

                if returnToPreviousSession, let prev = previousSession {
                    let restored = switchSession(to: prev, from: target, restoring: true) {
                        let sidebar = readSidebar(prev, window: w)
                        retries.observe(sidebar)
                        return sidebar
                    }
                    log("  BACK[\(restoreTag)] [\(prev.title.prefix(50))] -> \(restored ? "ok" : "未确认切回")")
                }
            }
        }
    }
    ticks += 1
    if ticks % heartbeatTicks == 0 { log("HEARTBEAT 运行中") }
    Thread.sleep(forTimeInterval: 0.4)
}
#endif
