import Cocoa
import ApplicationServices

// 使用当前测试进程作为不透明的元素占位符。所有侧栏读写均来自内存快照。
func runTests() {
    var checks = 0
    func check(_ value: Bool, _ message: String) {
        precondition(value, message)
        checks += 1
    }

    // 按真实 AXGroup 的控件顺序回放，不进行实际点击。
    func group(_ labels: [String]) -> ApprovalGroup {
        var result = ApprovalGroup()
        for name in labels {
            result.inspect(role: "AXButton", text: name, id: "tab_stop_" + name)
        }
        return result
    }
    func decision(_ name: String, _ peers: ApprovalGroup, id: String? = nil, enabled: Bool = true,
                  network: Bool = allowChatRemoteNetwork, actions: Set<String> = configuredActions,
                  automatic: Bool = autoApproveAll) -> ApprovalDecision {
        approvalDecision(name: name, id: id ?? "tab_stop_" + name, enabled: enabled,
                         group: peers, actions: actions, remoteNetworkAllowed: network, automatic: automatic)
    }
    let chat = "在此对话中允许"
    let labels = ["不允许", "允许一次", chat]
    let chatGroup = group(labels)
    check(labels.filter { decision($0, chatGroup) == .press } == [chat], "真实三按钮卡片只点对话授权")
    let oldGroup = group(["拒绝", "允许", chat])
    check(decision("允许", oldGroup) == .ignore && decision(chat, oldGroup) == .press, "对话授权优先于普通允许")
    check(decision("允许", group(["拒绝", "允许"])) == .press, "原有普通卡片仍可用")
    let folder = group(["取消", "允许"])
    check(decision("允许", folder) == .manual(.cancelAllow), "文件夹访问卡需要手动处理")
    check(decision("允许", folder, network: false) == .manual(.cancelAllow), "远程联网选项不改变文件夹访问权限")
    check(decision("允许", folder, id: "markdown") == .ignore, "同名正文不报告为授权卡")
    check(decision("Allow", group(["Cancel", "Allow"])) == .manual(.cancelAllow), "识别英文取消和允许")
    check(decision("允许，键盘快捷键为 Command Return", folder, id: "tab_stop_允许") == .manual(.cancelAllow),
          "旧版快捷键不绕过取消卡片的手动确认")
    check(decision("允许一次", group(["不允许", "允许一次"])) == .ignore, "不扩大普通卡片的匹配条件")
    check(decision(chat, chatGroup, actions: ["允许一次"]) == .ignore, "尊重自定义动作列表")
    check(decision(chat, chatGroup, id: "markdown") == .ignore, "正文同名不点击")
    check(decision(chat, chatGroup, enabled: false) == .ignore, "禁用按钮不点击")
    check(decision(chat, group([chat])) == .ignore, "缺少同组否定按钮不点击")
    var invalid = group([chat])
    invalid.inspect(role: "AXStaticText", text: "不允许", id: "tab_stop_不允许")
    invalid.inspect(role: "AXButton", text: "不允许", id: "tab_stop_拒绝")
    check(decision(chat, invalid) == .ignore, "否定按钮必须同时匹配角色、文字和标识")
    check(decision("始终允许，键盘快捷键为 Command Return", oldGroup) == .ignore, "不允许永久授权")
    check(decision("说明：在此对话中允许，键盘快捷键为 Command Return", ApprovalGroup()) == .ignore,
          "不以旧版快捷键子串误认对话授权")
    check(decision("允许，键盘快捷键为 Command Return", ApprovalGroup()) == .press, "普通旧版快捷键仍可用")
    for (deny, allow) in [("Don’t allow", "Allow for this chat"), ("不允許", "在這個對話中允許"), ("不允許", "允許此對話使用")] {
        check(decision(allow, group([deny, allow])) == .press, "匹配本地化对话授权 \(allow)")
    }
    var networkGroup = chatGroup
    networkGroup.inspect(role: "AXHeading", text: "Let Gemini run this task on a remote computer with network access?")
    check(!autoApproveAll && onlyCurrentComputer && allowChatRemoteNetwork, "无配置时仅限本机，默认开启远程联网对话授权，关闭全自动")
    check(decision(chat, networkGroup) == .press, "默认批准本机会话的远程联网对话授权")
    check(labels.allSatisfy { decision($0, networkGroup, actions: ["允许一次"]) != .press },
          "旧动作列表未启用对话授权时不点击联网卡片")
    applyConfiguration("ALLOW_CHAT_REMOTE_NETWORK=0")
    check(onlyCurrentComputer && decision(chat, networkGroup) == .manual(.remoteNetwork), "保留旧配置的手动联网确认")
    check(decision("允许一次", networkGroup) == .ignore, "不能绕过远程联网提示改点允许一次")
    check(decision(chat, chatGroup) == .press, "关闭远程联网授权不影响本机权限卡")

    applyConfiguration("AUTO_APPROVE_ALL=1")
    check(decision(chat, networkGroup) == .press && decision("允许", folder) == .press,
          "显式开启全自动时覆盖单独的联网设置并处理文件夹卡片")

    // 将三个开关都设为默认值的反面，避免内置默认值掩盖模板缺项。
    let defaultActions = allowNeedleRaw
    applyConfiguration("ONLY_CURRENT_COMPUTER=0")
    let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("config/gemini-allow.conf.example")
    guard let example = try? String(contentsOf: template, encoding: .utf8) else {
        preconditionFailure("无法读取安装模板 \(template.path)")
    }
    applyConfiguration(example)
    check(!autoApproveAll && onlyCurrentComputer && allowChatRemoteNetwork, "安装模板与内置授权范围一致")
    check(allowNeedleRaw == defaultActions, "安装模板与内置动作列表一致")
    check(decision(chat, networkGroup) == .press, "安装模板开启远程联网对话授权")
    var loading = group(["允许一次", "拒绝"])
    loading.inspect(role: "AXStaticText", text: "允许 Gemini 在可联网的远程电脑上运行任务吗？")
    check(decision("允许一次", loading) == .manual(.remoteNetwork), "远程联网卡片尚在加载时不点击普通按钮")

    // 按真实卡片顺序回放，旧配置只有普通允许动作。全自动模式仍需同组反向按钮及正确标识。
    for (buttons, expected) in [
        (["取消", "允许"], ["允许"]),
        (["Allow", "Cancel"], ["Allow"]),
        (["取消", "允許"], ["允許"]),
        (["不允许", "允许一次"], ["允许一次"]),
        (["允许", "允许一次", "拒绝", "始终允许"], ["允许一次"]),
        (["允许", "拒绝", chat, "允许一次"], [chat]),
        (["Allow for this chat", "Don’t allow", "Allow once"], ["Allow for this chat"]),
        (["继续", "拒绝"], ["继续"]),
        (["继续", "取消"], []),
        (["允许", "允许一次"], []),
        (["拒绝", "始终允许", "安装", "删除"], [])
    ] {
        let peers = group(buttons)
        let chosen = buttons.filter { decision($0, peers, actions: ["允许"], automatic: true) == .press }
        check(chosen == expected, "全自动模式选择错误 \(buttons) -> \(chosen)")
    }
    check(labels.filter { decision($0, networkGroup, automatic: true) == .press } == [chat],
          "全自动模式只选一次远程联网授权")
    check(decision("允许一次", loading, automatic: true) == .press, "仅提供单次授权时也能继续")
    check(decision("允许", folder, id: "markdown", automatic: true) == .ignore, "全自动不点击同名正文")
    check(decision("允许", folder, enabled: false, automatic: true) == .ignore, "全自动跳过禁用按钮")
    check(decision("允许", group(["允许"]), automatic: true) == .ignore, "全自动不点击孤立的短标签")
    check(decision("允许，键盘快捷键为 Command Return", ApprovalGroup(), id: "", automatic: true) == .press,
          "全自动兼容旧版快捷键")
    check(decision("允许，键盘快捷键为 Command Return", folder, id: "markdown", automatic: true) == .ignore,
          "全自动不以快捷键绕过新版标识校验")
    check(decision("请点击允许，键盘快捷键为 Command Return", ApprovalGroup(), id: "", automatic: true) == .ignore,
          "全自动不匹配正文中的快捷键子串")
    check(decision("允许，键盘快捷键为 Command Return", ApprovalGroup(), id: "markdown", automatic: true) == .ignore,
          "有正文标识的同名文本不能回退到旧版匹配")

    let local = "Dev's iMac"
    var device = DeviceScope.unmarked
    check(device.mayApprove, "无设备标识的普通会话")
    device.observe(nil, local: local)
    for (role, text, placeholder) in [
        ("AXTextArea", "接下来做什么？", ""),
        ("AXTextField", "不应读取的输入", ""),
        ("AXStaticText", "接下来做什么？", ""),
        ("AXStaticText", "What’s next?", ""),
        ("AXStaticText", "输入任务", "输入任务"),
        ("AXStaticText", "请输入下一条指令", ""),
        ("AXButton", "发送", ""),
        ("AXGroup", "输入框", ""),
        ("AXStaticText", "多行\n消息", "")
    ] {
        device.observeChipPeer(role: role, text: text, placeholder: placeholder, local: local)
        check(device == .unresolved && !device.mayApprove, "不应缓存或放行无效标签 \(role)")
    }
    device.observeChipPeer(role: "AXStaticText", text: "“dev’s iMac”", placeholder: "", local: local)
    check(device == .local && device.mayApprove, "本机名中的大小写和弯引号")
    device.observeChipPeer(role: "AXStaticText", text: "接下来做什么？", placeholder: "", local: local)
    check(device == .local, "输入提示不能覆盖本机名")
    device.observeChipPeer(role: "AXButton", text: "已连接到另一台 Mac", placeholder: "", local: local)
    check(device == .remote("另一台 Mac") && !device.mayApprove, "远程证据优先")
    device.observe(local, local: local)
    check(device == .remote("另一台 Mac"), "后续本机名不可覆盖远程证据")
    device = .unmarked
    device.observe(parseRemoteBadgeSummary("Dev’s iMac，在线"), local: local)
    check(device == .local, "顶栏状态中同名本机")
    device.observe(parseRemoteBadgeSummary("Other, Last online: yesterday"), local: local)
    check(device == .remote("Other"), "离线徽章")
    device = .unmarked
    device.observeChipPeer(role: "AXStaticText", text: "另一个人的iMac", placeholder: "", local: local)
    check(device == .remote("另一个人的iMac"), "远程设备标签")
    device = .unmarked
    device.observe("Other", local: "")
    check(!device.mayApprove, "无法获取本机名时拦截设备会话")
    device.updateAfterJump(.unmarked)
    check(!device.mayApprove, "设备标记短暂消失不能放行")
    device.updateAfterJump(.local)
    check(device.mayApprove, "归属确认后允许本机操作")
    device.updateAfterJump(.remote("Office"))
    device.updateAfterJump(.unmarked)
    check(!device.mayApprove, "不放行已确认的远程会话")

    let element = AXUIElementCreateApplication(getpid())
    // 主窗口可读、Mini Chat 未获授权。下一轮必须继续读取主窗口，且不反复请求被拒的进程。
    var access = WindowAccess()
    let start = Date(timeIntervalSince1970: 1000)
    guard case .launcherDenied = access.read(launcherBundleID, at: start, query: { (nil, .apiDisabled) }) else {
        preconditionFailure("Mini Chat 被拒不能导致整个服务重启")
    }
    let main = access.read(geminiBundleID, at: start.addingTimeInterval(1)) { ([element] as CFArray, .success) }
    guard case let .windows(wins) = main else { preconditionFailure("必须继续扫描主窗口") }
    check(wins.count == 1, "主窗口不受 Mini Chat 权限影响")
    let cooling = access.read(launcherBundleID, at: start.addingTimeInterval(59)) {
        preconditionFailure("冷却中不应重复查询 Mini Chat")
    }
    guard case let .windows(skipped) = cooling else { preconditionFailure("冷却期间不重复报告拒绝") }
    check(skipped.isEmpty, "跳过未授权的辅助进程")
    let recovered = access.read(launcherBundleID, at: start.addingTimeInterval(60)) { ([element] as CFArray, .success) }
    guard case let .windows(mini) = recovered else { preconditionFailure("Mini Chat 授权后恢复读取") }
    check(mini.count == 1, "冷却后重新探测 Mini Chat")
    guard case .geminiDenied = access.read(geminiBundleID, at: start, query: { (nil, .apiDisabled) }) else {
        preconditionFailure("主程序被拒仍需明确提示授权")
    }
    func item(_ id: String, _ title: String, selected: Bool = false, row: Bool = false) -> SidebarSession {
        SidebarSession(el: element, outline: element, name: title,
                       rawID: id.isEmpty ? "" : "sidebar.conversation." + id,
                       buttonSelected: selected, rowSelected: row)
    }
    let source = item("A", "原会话", selected: true)
    let target = item("B", "“目标”，需要注意")
    let before = WindowScan(sidebarSessions: [source, target])
    let after = WindowScan(sidebarSessions: [item("A", "原会话，进行中"), item("B", "已选择：新标题")])
    let userChanged = WindowScan(sidebarSessions: [item("C", "用户选择", selected: true), target])
    let rowOnly = WindowScan(sidebarSessions: [source, item("B", target.title, row: true)])
    check(after.confirms(target), "用 ID 识别改名或红旗消失的目标")
    check(!rowOnly.confirms(target), "行高亮不能替代会话选中")
    check(!WindowScan(sidebarSessions: [source, item("B", "目标", selected: true)]).confirms(target), "选中项冲突")
    check(!WindowScan(sidebarSessions: [item("C", target.title, selected: true)]).confirms(target), "拒绝同名不同 ID")
    let legacy = item("", target.title)
    let legacyAfter = item("", "“目标”，进行中", row: true)
    check(WindowScan(sidebarSessions: [legacyAfter]).confirms(legacy), "旧版标题状态发生变化")
    check(!WindowScan(sidebarSessions: [legacyAfter, legacy]).confirms(legacy), "旧版同名会话不应猜测")

    func simulate(_ snapshots: [WindowScan], expected: [SwitchMethod], success: Bool,
                  restoring: Bool = false, destination: SidebarSession? = nil) {
        let to = destination ?? (restoring ? source : target)
        var actions: [SwitchMethod] = []
        let ok = navigate(to: to, from: restoring ? target : source, restoring: restoring, read: {
            snapshots[min(actions.count, snapshots.count - 1)]
        }, perform: { fresh, method in
            check(fresh.key == to.key, "操作对象必须是目标")
            check(fresh.title == snapshots[min(actions.count, snapshots.count - 1)].uniqueSession(to)?.title,
                  "重试必须重新定位")
            actions.append(method)
        })
        check(ok == success, "必须根据选中状态判断结果")
        check(actions == expected, "操作序列不正确 \(actions)")
    }
    // 无论 AXPress 的原始返回码是什么，动作结果只由随后的选中状态决定。
    simulate([before, after], expected: [.press], success: true)
    let renamed = WindowScan(sidebarSessions: [item("B", "改名，要求处理，需要注意"), source])
    simulate([before, renamed, after], expected: [.press, .press], success: true)
    simulate([before, before, rowOnly, after], expected: [.press, .press, .selectRow], success: true)
    simulate([before, rowOnly], expected: [.press, .press, .selectRow], success: false)
    simulate([before, userChanged], expected: [.press], success: false)
    simulate([before, WindowScan()], expected: [.press], success: false)
    simulate([WindowScan(sidebarSessions: [source, item("B", "目标")])], expected: [], success: false)
    simulate([after, after, before], expected: [.press, .press], success: true, restoring: true)
    simulate([userChanged], expected: [], success: false, restoring: true)
    simulate([WindowScan(sidebarSessions: [source, legacy])], expected: [.press, .press],
             success: false, destination: legacy)
    simulate([WindowScan(sidebarSessions: [source, legacy, legacy])], expected: [], success: false, destination: legacy)

    // 模拟确认卡片的渐进渲染，不对真实窗口发出 AXPress。
    let card = [(element, "允许")]
    let pending = WindowScan(allowButtons: card, device: .unresolved)
    let remote = WindowScan(allowButtons: card, device: .remote("Other"))
    let ready = WindowScan(allowButtons: card, device: .local)
    func verifyPoll(_ frames: [WindowScan?], expected: JumpResult, clicks: Int, succeeds: Bool = true) {
        var index = 0
        var attempts = 0
        let result = checkAfterJump(scan: { _ in
            defer { index += 1 }
            return frames[min(index, frames.count - 1)]
        }, approve: { _ in
            attempts += 1
            return succeeds
        })
        check(result == expected, "跳转后的处理结果不符 \(result)")
        check(attempts == clicks, "跳转后的确认次数不符 \(attempts)")
    }
    verifyPoll([WindowScan(), ready], expected: .pressed, clicks: 1)
    verifyPoll([pending, ready], expected: .pressed, clicks: 1)
    verifyPoll([pending, WindowScan(allowButtons: card)], expected: .missed("设备归属未确认"), clicks: 0)
    verifyPoll([pending, remote, ready], expected: .remote("Other"), clicks: 0)
    verifyPoll([WindowScan(allowButtons: [(element, chat)], manualReason: .remoteNetwork)],
               expected: .missed("远程联网授权需手动确认"), clicks: 0)
    verifyPoll([WindowScan(allowButtons: card, manualReason: .cancelAllow), ready],
               expected: .missed("「取消 / 允许」卡片需手动确认"), clicks: 0)
    let folderButtons = ["取消", "允许"].filter { decision($0, folder, automatic: true) == .press }.map { (element, $0) }
    verifyPoll([WindowScan(allowButtons: folderButtons, device: .local)], expected: .pressed, clicks: 1)
    verifyPoll([WindowScan(allowButtons: folderButtons, device: .remote("Other"))], expected: .remote("Other"), clicks: 0)
    verifyPoll([WindowScan(allowButtons: folderButtons, device: .unresolved)],
               expected: .missed("设备归属未确认"), clicks: 0)
    verifyPoll([WindowScan(allowButtons: [(element, chat)], device: .remote("Other"))],
               expected: .remote("Other"), clicks: 0)
    verifyPoll([WindowScan(allowButtons: [(element, chat)], device: .local)], expected: .pressed, clicks: 1)
    // 开启本机会话的远程联网授权后，设备归属仍须独立判断。
    let networkButtons = labels.filter { decision($0, networkGroup) == .press }
    check(networkButtons == [chat], "远程联网卡仅选择对话授权")
    let networkCard = networkButtons.map { (element, $0) }
    verifyPoll([WindowScan(allowButtons: networkCard, device: .local)], expected: .pressed, clicks: 1)
    verifyPoll([WindowScan(allowButtons: networkCard, device: .unmarked)], expected: .pressed, clicks: 1)
    verifyPoll([WindowScan(allowButtons: networkCard, device: .remote("Other"))],
               expected: .remote("Other"), clicks: 0)
    verifyPoll([WindowScan(allowButtons: networkCard, device: .unresolved)],
               expected: .missed("设备归属未确认"), clicks: 0)
    verifyPoll([WindowScan(), nil, ready], expected: .interrupted, clicks: 0)
    verifyPoll([WindowScan()], expected: .missed("未发现允许按钮"), clicks: 0)
    verifyPoll([ready, WindowScan()], expected: .missed("未确认按钮点击成功"), clicks: 1, succeeds: false)

    // 模拟连续三次未命中，再让同一会话的红旗消失并在 300 秒内重新出现。
    var retries = SessionRetries()
    func next(_ scan: WindowScan, _ seconds: TimeInterval) -> String? {
        retries.observe(scan)
        return retries.next(in: scan, remote: [:], at: start.addingTimeInterval(seconds))?.key
    }
    for (offset, delay) in [(0.0, 60.0), (60.0, 120.0), (180.0, 300.0)] {
        check(next(before, offset) == target.key, "持续带旗到期后重新检查")
        let wait = retries.miss(target, flagCleared: false, at: start.addingTimeInterval(offset))
        check(wait == delay, "连续未命中应按配置退避")
        check(next(renamed, offset + delay - 1) == nil, "带旗状态下改名不取消冷却")
    }
    let other = item("D", target.title)
    let otherWindow = WindowScan(sidebarSessions: [item("D", "目标")])
    retries.observe(WindowScan())
    retries.observe(otherWindow)
    check(next(before, 479) == nil, "不可见或另一窗口的同名会话不能清除冷却")
    check(next(WindowScan(sidebarSessions: [target, other]), 479) == other.key, "冷却只影响目标 ID")
    retries.observe(after)
    check(next(before, 479) == target.key, "红旗消失后同 ID 的下一条待办不应等待")
    check(retries.miss(target, flagCleared: false, at: start.addingTimeInterval(479)) == 60, "新待办应从首次未命中开始")
    retries.reset(target)
    check(next(before, 480) == target.key, "当前会话批准后清除旧冷却")

    // 回放旧故障：确认按钮已消失，跳转后扫描仍返回未命中，侧栏显示已继续运行。
    let selectedFlag = WindowScan(sidebarSessions: [item("B", target.title, selected: true)])
    let running = WindowScan(sidebarSessions: [item("B", "“目标”，进行中", selected: true)])
    var cleared = false
    var frames = [selectedFlag, running, selectedFlag, selectedFlag]
    let result = checkAfterJump(scan: { _ in
        let frame = frames.removeFirst()
        if frame.flagCleared(for: target) { cleared = true }
        return frame
    }, approve: { _ in preconditionFailure("不能点击不存在的按钮") })
    check(result == .missed("未发现允许按钮"), "红旗消失不能冒充点击成功")
    check(retries.miss(target, flagCleared: cleared, at: start) == nil, "同轮红旗曾消失，不累计未命中")
    check(next(before, 1) == target.key, "切回前已有新红旗时，下一轮立即检查")
    check(!WindowScan().flagCleared(for: target), "目标不可见不表示已清除")
    check(!WindowScan(sidebarSessions: [legacy, legacyAfter]).flagCleared(for: legacy), "同名歧义不清除")
    check(WindowScan(sidebarSessions: [legacyAfter]).flagCleared(for: legacy), "唯一旧版标题可识别状态切换")
    let remoteCache = [target.key: RemoteSessionEntry(device: "Other", detectedAt: start)]
    check(retries.next(in: before, remote: remoteCache, at: start.addingTimeInterval(1)) == nil,
          "红旗重现不能绕过远程设备静默期")
    check(retries.next(in: before, remote: remoteCache, at: start.addingTimeInterval(1800))?.key == target.key,
          "远程静默期结束后再复查")
    print("通过 \(checks) 项断言，覆盖设备识别、跳转重试、选中验证、确认、切回和冷却。")
}
