import Cocoa
import ApplicationServices

// 使用当前测试进程作为不透明的元素占位符。所有侧栏读写均来自内存快照。
func runTests() {
    var checks = 0
    func check(_ value: Bool, _ message: String) {
        precondition(value, message)
        checks += 1
    }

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
    verifyPoll([WindowScan(), nil, ready], expected: .interrupted, clicks: 0)
    verifyPoll([WindowScan()], expected: .missed("未发现允许按钮"), clicks: 0)
    verifyPoll([ready, WindowScan()], expected: .missed("未确认按钮点击成功"), clicks: 1, succeeds: false)
    print("通过 \(checks) 项断言，覆盖设备识别、跳转重试、选中验证、确认和切回。")
}
