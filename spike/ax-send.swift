import AppKit
import ApplicationServices
import Foundation

guard AXIsProcessTrusted() else {
    fputs("[ax-send] ERROR: AXIsProcessTrusted() == false。请在系统设置 -> 隐私与安全性 -> 辅助功能 中授权当前终端/宿主应用。\n", stderr)
    exit(2)
}

let bundleID = "com.google.GeminiMacOS"
guard let geminiApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
    fputs("[ax-send] ERROR: 未找到运行中的 Gemini 桌面端 (\(bundleID))。\n", stderr)
    exit(1)
}

let pid = geminiApp.processIdentifier
let appEl = AXUIElementCreateApplication(pid)

func axAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, attr as CFString, &val)
    if err == .success { return val }
    return nil
}

func axString(_ el: AXUIElement, _ attr: String) -> String {
    guard let val = axAttr(el, attr) else { return "" }
    if let s = val as? String { return s }
    return "\(val)"
}

func axBool(_ el: AXUIElement, _ attr: String) -> Bool {
    guard let val = axAttr(el, attr) else { return false }
    if let b = val as? Bool { return b }
    if let n = val as? NSNumber { return n.boolValue }
    return false
}

func axSettable(_ el: AXUIElement, _ attr: String) -> Bool {
    var settable = DarwinBoolean(false)
    let err = AXUIElementIsAttributeSettable(el, attr as CFString, &settable)
    return err == .success && settable.boolValue
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    let err = AXUIElementCopyActionNames(el, &names)
    if err == .success, let arr = names as? [String] {
        return arr
    }
    return []
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    guard let val = axAttr(el, kAXChildrenAttribute), let arr = val as? [AXUIElement] else {
        return []
    }
    return arr
}

func axErrorName(_ err: AXError) -> String {
    switch err {
    case .success: return "success(0)"
    case .failure: return "failure(\(err.rawValue))"
    case .illegalArgument: return "illegalArgument(\(err.rawValue))"
    case .invalidUIElement: return "invalidUIElement(\(err.rawValue))"
    case .invalidUIElementObserver: return "invalidUIElementObserver(\(err.rawValue))"
    case .cannotComplete: return "cannotComplete(\(err.rawValue))"
    case .attributeUnsupported: return "attributeUnsupported(\(err.rawValue))"
    case .actionUnsupported: return "actionUnsupported(\(err.rawValue))"
    case .notificationUnsupported: return "notificationUnsupported(\(err.rawValue))"
    case .notImplemented: return "notImplemented(\(err.rawValue))"
    case .notificationAlreadyRegistered: return "notificationAlreadyRegistered(\(err.rawValue))"
    case .notificationNotRegistered: return "notificationNotRegistered(\(err.rawValue))"
    case .apiDisabled: return "apiDisabled(\(err.rawValue))"
    case .noValue: return "noValue(\(err.rawValue))"
    case .parameterizedAttributeUnsupported: return "parameterizedAttributeUnsupported(\(err.rawValue))"
    case .notEnoughPrecision: return "notEnoughPrecision(\(err.rawValue))"
    @unknown default: return "unknown(\(err.rawValue))"
    }
}

func sanitize(_ s: String, limit: Int = 60) -> String {
    let flat = s
        .replacingOccurrences(of: "\r", with: "\\r")
        .replacingOccurrences(of: "\n", with: "\\n")
    if flat.count <= limit { return flat }
    return String(flat.prefix(limit)) + "…"
}

struct NodeRef {
    let element: AXUIElement
    let path: String
    let role: String
    let desc: String
    let title: String
    let ident: String
}

let busyKeywords = ["停止回答", "停止生成", "停止回應", "Stop generating", "Stop response", "Stop"]
let busyIdKeywords = ["stop_button", "stopButton", "stop_generating", "stopGenerating", "stop_response", "stopResponse"]
let newChatKeywords = ["发起新对话", "新对话", "發起新對話", "New chat"]
let inputDescKeywords = ["分配任务", "接下来做什么", "输入 @", "输入提示", "輸入提示", "Enter a prompt", "Ask Gemini", "问问 Gemini"]
let sendKeywords = ["发送", "Send", "傳送", "提交", "Submit"]
let sendIdKeywords = ["send_button", "sendButton", "submit_button", "submitButton"]
let folderKeywords = ["文件夹", "Folder", "資料夾"]

let keyO: CGKeyCode = 31
let keyPeriod: CGKeyCode = 47
let keyEsc: CGKeyCode = 53

func frontmostBundle() -> String {
    return NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
}

func postKey(pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags, label: String) -> Bool {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
        print("[ax-send] key=\(label) err=create_cgevent_failed focus=\(frontmostBundle())")
        return false
    }
    down.flags = flags
    up.flags = flags
    down.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.05)
    up.postToPid(pid)
    print("[ax-send] key=\(label) ok code=\(keyCode) flags=\(flags.rawValue) focus=\(frontmostBundle())")
    return true
}

func isTaskModeToggle(_ n: NodeRef) -> Bool {
    guard n.role == "AXRadioButton" || n.role == "AXButton" || n.role == "AXCheckBox" else { return false }
    if n.ident.contains("sidebar") || n.ident.contains("code-widget") { return false }
    if n.ident == "chat-input-mode-assign" { return true }
    let d = n.desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return d == "任务" || t == "任务" || d == "Task" || t == "Task" || d == "任務" || t == "任務"
}

func isFolderButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" || n.role == "AXMenuButton" || n.role == "AXPopUpButton" else { return false }
    if n.ident.contains("sidebar") || n.ident.contains("code-widget") { return false }
    return matchesKeyword(n.desc, folderKeywords) || matchesKeyword(n.title, folderKeywords)
}

func checkTaskModeActive(win: AXUIElement) -> (active: Bool, inputDesc: String, hasFolderBtn: Bool, folderBtn: NodeRef?) {
    let nodes = collectNodes(root: win, skipHistoryRows: true)
    let input = findComposerInput(nodes: nodes)
    let inputDesc = input?.desc ?? ""
    let folderBtn = nodes.first(where: isFolderButton)
    let hasAtHint = inputDesc.contains("@") || inputDesc.contains("分配任务")
    let hasFolderBtn = (folderBtn != nil)
    return (hasAtHint || hasFolderBtn, inputDesc, hasFolderBtn, folderBtn)
}

func isBlankNewChat(win: AXUIElement) -> (blank: Bool, winTitle: String, inputDesc: String, hasScrubber: Bool) {
    let nodes = collectNodes(root: win, skipHistoryRows: true)
    let winTitle = axString(win, kAXTitleAttribute)
    let inputDesc = findComposerInput(nodes: nodes)?.desc ?? ""
    let hasScrubber = nodes.contains { $0.ident == "chat.turnNavigationScrubber" }
    let blank = !hasScrubber && (inputDesc.contains("问问 Gemini") || inputDesc.contains("@") || inputDesc.contains("分配任务") || inputDesc.contains("Ask Gemini"))
    return (blank, winTitle, inputDesc, hasScrubber)
}

// 在不跳过 AXRow/AXOutline/AXTable 的前提下，完整遍历某个子树（用于读取 AXMenu 条目）
func collectSubtreeFull(root: AXUIElement, maxDepth: Int = 20, maxNodes: Int = 1500, timeoutSec: TimeInterval = 8.0) -> [NodeRef] {
    var result: [NodeRef] = []
    let deadline = Date().addingTimeInterval(timeoutSec)

    func walk(_ el: AXUIElement, path: String, depth: Int) {
        if Date() >= deadline || result.count >= maxNodes { return }
        result.append(NodeRef(
            element: el,
            path: path,
            role: axString(el, kAXRoleAttribute),
            desc: axString(el, kAXDescriptionAttribute),
            title: axString(el, kAXTitleAttribute),
            ident: axString(el, kAXIdentifierAttribute)
        ))
        if depth >= maxDepth { return }
        let children = axChildren(el)
        for (idx, c) in children.enumerated() {
            if Date() >= deadline || result.count >= maxNodes { break }
            walk(c, path: "\(path).\(idx)", depth: depth + 1)
        }
    }
    walk(root, path: "menu", depth: 0)
    return result
}

func findOpenFolderMenu(win: AXUIElement) -> AXUIElement? {
    let nodes = collectNodes(root: win, skipHistoryRows: true)
    return nodes.first(where: { $0.role == "AXMenu" })?.element
}

func openFolderMenu(win: AXUIElement, focusBefore: String) -> AXUIElement? {
    if let existing = findOpenFolderMenu(win: win) {
        print("[ax-send] folder_menu=already_open")
        return existing
    }
    let check = checkTaskModeActive(win: win)
    guard let folderBtn = check.folderBtn else {
        print("[ax-send] folder_btn_not_found input_desc=\"\(sanitize(check.inputDesc))\"")
        return nil
    }
    let err = AXUIElementPerformAction(folderBtn.element, kAXPressAction as CFString)
    // 实测 Gemini 原生 AXMenu 在弹出时 AXPress 可能返回 cannotComplete(-25204)，因此无论返回码都检查菜单是否实际打开
    print("[ax-send] folder_btn_press path=\(folderBtn.path) role=\(folderBtn.role) desc=\"\(sanitize(folderBtn.desc))\" err=\(axErrorName(err))")
    Thread.sleep(forTimeInterval: 0.8)
    _ = logFocusStep("open_folder_menu", focusBefore: focusBefore)
    if let winAfter = getMainWindow(), let menu = findOpenFolderMenu(win: winAfter) {
        print("[ax-send] folder_menu=opened")
        return menu
    }
    print("[ax-send] folder_menu=not_found_after_press")
    return nil
}

func tildePath(for absPath: String) -> String {
    let home = NSHomeDirectory()
    if absPath == home { return "~" }
    if absPath.hasPrefix(home + "/") {
        return "~" + String(absPath.dropFirst(home.count))
    }
    return absPath
}

func collectStaticTexts(of el: AXUIElement) -> [String] {
    var texts: [String] = []
    for child in axChildren(el) {
        let r = axString(child, kAXRoleAttribute)
        if r == "AXStaticText" {
            let v = axString(child, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { texts.append(v) }
        }
    }
    return texts
}

func isAddNewFolderItem(_ item: NodeRef) -> Bool {
    if item.ident == "performAction" { return true }
    let combo = "\(item.desc) \(item.title)"
    return combo.contains("添加新文件夹") || combo.contains("新增資料夾") || combo.lowercased().contains("add new folder")
}

func logFocusStep(_ step: String, focusBefore: String) -> Bool {
    let now = frontmostBundle()
    let stolen = (now != focusBefore)
    print("[ax-send] step=\(step) focus_before=\(focusBefore) focus_now=\(now) stolen=\(stolen)")
    return stolen
}

func openNewChat(focusBefore: String) -> Bool {
    let titleBefore = getMainWindow().map { axString($0, kAXTitleAttribute) } ?? ""
    print("[ax-send] new_chat_start win_title=\"\(sanitize(titleBefore))\"")
    if let win = getMainWindow() {
        let nodes = collectNodes(root: win, skipHistoryRows: true)
        if let newChatBtn = nodes.first(where: isNewChatButton) {
            let err = AXUIElementPerformAction(newChatBtn.element, kAXPressAction as CFString)
            print("[ax-send] new_chat_press path=\(newChatBtn.path) desc=\"\(sanitize(newChatBtn.desc))\" err=\(axErrorName(err))")
            if err == .success {
                Thread.sleep(forTimeInterval: 1.5)
                _ = logFocusStep("new_chat_axpress", focusBefore: focusBefore)
                if let winAfter = getMainWindow() {
                    let st = isBlankNewChat(win: winAfter)
                    print("[ax-send] new_chat_check method=AXPress blank=\(st.blank) win_title=\"\(sanitize(st.winTitle))\" input_desc=\"\(sanitize(st.inputDesc))\" has_scrubber=\(st.hasScrubber)")
                    if st.blank { return true }
                }
            }
        } else {
            print("[ax-send] new_chat_ax_not_found fallback=cmd+shift+O")
        }
    }
    let ok = postKey(pid: pid, keyCode: keyO, flags: [.maskCommand, .maskShift], label: "cmd+shift+O")
    Thread.sleep(forTimeInterval: 1.5)
    _ = logFocusStep("new_chat_key", focusBefore: focusBefore)
    if let winAfter = getMainWindow() {
        let st = isBlankNewChat(win: winAfter)
        print("[ax-send] new_chat_check method=key blank=\(st.blank) win_title=\"\(sanitize(st.winTitle))\" input_desc=\"\(sanitize(st.inputDesc))\" has_scrubber=\(st.hasScrubber)")
        return st.blank
    }
    return ok
}

func switchToTaskMode(focusBefore: String) -> (ok: Bool, method: String, inputDesc: String) {
    guard let win = getMainWindow() else {
        print("[ax-send] task_mode=fail reason=no_window")
        return (false, "none", "")
    }
    // 已经处于任务模式则直接确认
    let pre = checkTaskModeActive(win: win)
    if pre.active {
        print("[ax-send] task_mode=ok method=already_active input_desc=\"\(sanitize(pre.inputDesc))\" has_folder_btn=\(pre.hasFolderBtn)")
        return (true, "already_active", pre.inputDesc)
    }
    let nodes = collectNodes(root: win, skipHistoryRows: true)
    if let toggle = nodes.first(where: isTaskModeToggle) {
        let err = AXUIElementPerformAction(toggle.element, kAXPressAction as CFString)
        print("[ax-send] task_toggle_press path=\(toggle.path) role=\(toggle.role) desc=\"\(sanitize(toggle.desc))\" title=\"\(sanitize(toggle.title))\" err=\(axErrorName(err))")
        Thread.sleep(forTimeInterval: 1.0)
        _ = logFocusStep("task_mode_axpress", focusBefore: focusBefore)
        if let winAfter = getMainWindow() {
            let check = checkTaskModeActive(win: winAfter)
            if check.active {
                print("[ax-send] task_mode=ok method=AXPress input_desc=\"\(sanitize(check.inputDesc))\" has_folder_btn=\(check.hasFolderBtn)")
                return (true, "AXPress", check.inputDesc)
            }
            print("[ax-send] task_mode_axpress_no_effect input_desc=\"\(sanitize(check.inputDesc))\" has_folder_btn=\(check.hasFolderBtn)")
        }
    } else {
        print("[ax-send] task_toggle_not_found fallback=cmd+.")
    }
    // 回退：发送 Cmd+.
    let keyOk = postKey(pid: pid, keyCode: keyPeriod, flags: [.maskCommand], label: "cmd+.")
    Thread.sleep(forTimeInterval: 1.0)
    _ = logFocusStep("task_mode_key", focusBefore: focusBefore)
    if keyOk, let winAfter = getMainWindow() {
        let check = checkTaskModeActive(win: winAfter)
        if check.active {
            print("[ax-send] task_mode=ok method=key input_desc=\"\(sanitize(check.inputDesc))\" has_folder_btn=\(check.hasFolderBtn)")
            return (true, "key", check.inputDesc)
        }
        print("[ax-send] task_mode=fail method=key input_desc=\"\(sanitize(check.inputDesc))\" has_folder_btn=\(check.hasFolderBtn)")
        return (false, "key", check.inputDesc)
    }
    print("[ax-send] task_mode=fail method=key_failed")
    return (false, "none", "")
}

func matchesKeyword(_ text: String, _ keywords: [String]) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !t.isEmpty else { return false }
    for kw in keywords {
        let k = kw.lowercased()
        // 对于短英文词 "stop" / "send"，要求整词或精确匹配，避免误伤其他按钮
        if k == "stop" || k == "send" {
            if t == k || t.hasPrefix(k + " ") || t.hasSuffix(" " + k) {
                return true
            }
        } else if t.contains(k) {
            return true
        }
    }
    return false
}

func isBusyButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    // 排除对话正文中的折叠/下载按钮以及 tab_stop_* 导航标识
    if n.ident.contains("code-widget") || n.ident.contains("sidebar.conversation") || n.ident.hasPrefix("tab_stop_") {
        return false
    }
    let idLower = n.ident.lowercased()
    for idKw in busyIdKeywords {
        if idLower.contains(idKw.lowercased()) {
            return true
        }
    }
    return matchesKeyword(n.desc, busyKeywords) || matchesKeyword(n.title, busyKeywords)
}

func isNewChatButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    if n.ident.contains("sidebar.conversation") { return false }
    return matchesKeyword(n.desc, newChatKeywords) || matchesKeyword(n.title, newChatKeywords)
}

func isSendButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    if n.ident.contains("code-widget") || n.ident.contains("sidebar.conversation") {
        return false
    }
    if n.ident == "mic_button" { return false }
    for idKw in sendIdKeywords {
        if n.ident.lowercased().contains(idKw.lowercased()) {
            return true
        }
    }
    return matchesKeyword(n.desc, sendKeywords) || matchesKeyword(n.title, sendKeywords)
}

func getMainWindow() -> AXUIElement? {
    guard let wVal = axAttr(appEl, kAXWindowsAttribute), let windows = wVal as? [AXUIElement], !windows.isEmpty else {
        return nil
    }
    for w in windows {
        if axBool(w, kAXMainAttribute) { return w }
    }
    return windows[0]
}

// 轻量遍历：跳过 AXOutline 历史对话列表中的子行（仅保留顶层），加快速度并避免误匹配历史标题
func collectNodes(root: AXUIElement, maxDepth: Int = 18, maxNodes: Int = 1200, timeoutSec: TimeInterval = 8.0, skipHistoryRows: Bool = true) -> [NodeRef] {
    var result: [NodeRef] = []
    let deadline = Date().addingTimeInterval(timeoutSec)

    func walk(_ el: AXUIElement, path: String, depth: Int) {
        if Date() >= deadline || result.count >= maxNodes { return }
        let role = axString(el, kAXRoleAttribute)
        let desc = axString(el, kAXDescriptionAttribute)
        let title = axString(el, kAXTitleAttribute)
        let ident = axString(el, kAXIdentifierAttribute)

        result.append(NodeRef(element: el, path: path, role: role, desc: desc, title: title, ident: ident))

        if depth >= maxDepth { return }
        // 跳过历史对话列表与消息正文表行（发送/停止/输入/新建按钮均在侧边栏头部或输入区，不在历史对话正文里）
        if skipHistoryRows && (role == "AXOutline" || role == "AXTable" || role == "AXRow") {
            return
        }
        // 消息内容容器（AXScrollArea -> AXGroup -> AXRow）：不依赖固定路径，避免把对话正文读进来
        if skipHistoryRows && role == "AXScrollArea" {
            let children = axChildren(el)
            for (idx, c) in children.enumerated() {
                if Date() >= deadline || result.count >= maxNodes { break }
                let cRole = axString(c, kAXRoleAttribute)
                if cRole == "AXOutline" || cRole == "AXTable" || cRole == "AXRow" { continue }
                walk(c, path: "\(path).\(idx)", depth: depth + 1)
            }
            return
        }

        let children = axChildren(el)
        for (idx, c) in children.enumerated() {
            if Date() >= deadline || result.count >= maxNodes { break }
            walk(c, path: "\(path).\(idx)", depth: depth + 1)
        }
    }

    walk(root, path: "w0", depth: 0)
    return result
}

// 专门收集某个 Group/SplitGroup 下的直系/浅层按钮（不跳过输入区）
func findInputAreaParent(win: AXUIElement) -> (AXUIElement, [NodeRef])? {
    let nodes = collectNodes(root: win, skipHistoryRows: true)
    // 找主输入区 group：包含 setVal=true 的 AXTextArea 的父级之上
    if let ta = nodes.first(where: { $0.role == "AXTextArea" && (axSettable($0.element, kAXValueAttribute) || axSettable($0.element, kAXSelectedTextAttribute)) }) {
        // 输入框 path 类似 w0.0.0.2.1.0，上两级 w0.0.0.2 就是主内容区 HostingView
        if let scrollArea = axAttr(ta.element, kAXParentAttribute), CFGetTypeID(scrollArea) == AXUIElementGetTypeID(),
           let group = axAttr(scrollArea as! AXUIElement, kAXParentAttribute), CFGetTypeID(group) == AXUIElementGetTypeID() {
            let groupEl = group as! AXUIElement
            var btns: [NodeRef] = []
            for (i, c) in axChildren(groupEl).enumerated() {
                let r = axString(c, kAXRoleAttribute)
                if r == "AXButton" || r == "AXMenuButton" {
                    btns.append(NodeRef(
                        element: c,
                        path: "inputGroup.\(i)",
                        role: r,
                        desc: axString(c, kAXDescriptionAttribute),
                        title: axString(c, kAXTitleAttribute),
                        ident: axString(c, kAXIdentifierAttribute)
                    ))
                }
            }
            return (groupEl, btns)
        }
    }
    return nil
}

func findComposerInput(nodes: [NodeRef]) -> NodeRef? {
    // 优先命中描述关键词且可写
    let textInputs = nodes.filter { $0.role == "AXTextArea" || $0.role == "AXTextField" }
    if let matched = textInputs.first(where: {
        (matchesKeyword($0.desc, inputDescKeywords) || matchesKeyword($0.title, inputDescKeywords))
            && (axSettable($0.element, kAXValueAttribute) || axSettable($0.element, kAXSelectedTextAttribute))
    }) {
        return matched
    }
    // 退化：任意可写的 AXTextArea/AXTextField
    return textInputs.first(where: {
        axSettable($0.element, kAXValueAttribute) || axSettable($0.element, kAXSelectedTextAttribute)
    })
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--close-menu" {
    let ok = postKey(pid: pid, keyCode: keyEsc, flags: [], label: "esc")
    exit(ok ? 0 : 1)
}

if args.first == "--probe-busy" {
    guard let win = getMainWindow() else {
        print("[ax-send] busy=unknown reason=no_window")
        exit(1)
    }
    let nodes = collectNodes(root: win, skipHistoryRows: true)
    let busyHits = nodes.filter(isBusyButton)
    var extraBtns = ""
    if let (_, btns) = findInputAreaParent(win: win) {
        extraBtns = btns.map { "\($0.ident.isEmpty ? "-" : $0.ident):\(sanitize($0.desc, limit: 24))" }.joined(separator: ",")
    }
    if let hit = busyHits.first {
        print("[ax-send] busy=true hit_path=\(hit.path) role=\(hit.role) desc=\"\(sanitize(hit.desc))\" id=\"\(hit.ident)\" input_btns=[\(extraBtns)]")
    } else {
        print("[ax-send] busy=false nodes=\(nodes.count) input_btns=[\(extraBtns)]")
    }
    exit(0)
}

if args.first == "--open-task-folder-menu" {
    let focusBefore = frontmostBundle()
    guard let win0 = getMainWindow() else {
        fputs("[ax-send] ERROR: 未找到 Gemini 窗口\n", stderr)
        exit(1)
    }
    let initialNodes = collectNodes(root: win0, skipHistoryRows: true)
    if let busyBtn = initialNodes.first(where: isBusyButton) {
        print("[ax-send] busy path=\(busyBtn.path) role=\(busyBtn.role) desc=\"\(sanitize(busyBtn.desc))\" id=\"\(busyBtn.ident)\"")
        exit(3)
    }
    _ = openNewChat(focusBefore: focusBefore)
    let modeRes = switchToTaskMode(focusBefore: focusBefore)
    if !modeRes.ok {
        fputs("[ax-send] ERROR: 任务模式切换失败 input_desc=\"\(sanitize(modeRes.inputDesc))\"\n", stderr)
        exit(9)
    }
    guard let win = getMainWindow() else {
        fputs("[ax-send] ERROR: 切换任务模式后未找到窗口\n", stderr)
        exit(1)
    }
    if openFolderMenu(win: win, focusBefore: focusBefore) == nil {
        exit(10)
    }
    exit(0)
}

// 解析 --task <taskId> <receiptDir> --folder <absPath>
var taskModeFlag = false
var taskIdArg: String? = nil
var receiptDirArg: String? = nil
var folderArg: String? = nil
if args.first == "--task" {
    taskModeFlag = true
    var idx = 1
    var positional: [String] = []
    while idx < args.count {
        if args[idx] == "--folder", idx + 1 < args.count {
            folderArg = args[idx + 1]
            idx += 2
        } else {
            positional.append(args[idx])
            idx += 1
        }
    }
    if positional.count >= 2 {
        taskIdArg = positional[0]
        receiptDirArg = positional[1]
    }
    guard taskIdArg != nil, receiptDirArg != nil, folderArg != nil else {
        fputs("用法: ax-send --task <taskId> <receiptDir> --folder <绝对路径>\n", stderr)
        exit(64)
    }
}

guard taskModeFlag || args.count >= 2 else {
    fputs("用法: ax-send --task <taskId> <receiptDir> --folder <绝对路径> | <taskId> <receiptDir> | --open-task-folder-menu | --close-menu | --probe-busy\n", stderr)
    exit(64)
}

let taskId = taskIdArg ?? args[0]
let receiptDir = receiptDirArg ?? args[1]
let receiptPath = URL(fileURLWithPath: receiptDir).appendingPathComponent("ask_gemini_\(taskId).done.md").path
let promptText: String
if let folderPath = folderArg {
    let folderName = URL(fileURLWithPath: folderPath).lastPathComponent
    promptText = "在已关联的文件夹 \(folderName) 中创建文件 receipts/ask_gemini_\(taskId).done.md，内容只有一行：OK \(taskId)。可以用你自带的文件写入能力，也可以用已挂载的本地 MCP 文件写入工具（如 write_file），二选一即可。写完只回复 DONE，并简短说明：(1) 本次用了哪种工具；(2) 当前对话环境中是否挂载了本地 MCP 连接器。"
} else {
    promptText = "请调用已挂载的本地 MCP write_file 工具，把文件 \(receiptPath) 写成内容 OK \(taskId)，写完只回复 DONE。"
}

let focusBefore = frontmostBundle()
var anyFocusStolen = false
func checkFocus(_ step: String) {
    if logFocusStep(step, focusBefore: focusBefore) {
        anyFocusStolen = true
    }
}

guard let win0 = getMainWindow() else {
    fputs("[ax-send] ERROR: 未找到 Gemini 窗口\n", stderr)
    exit(1)
}
let minBefore = axBool(win0, kAXMinimizedAttribute)
let mainBefore = axBool(win0, kAXMainAttribute)
let winTitleBefore = axString(win0, kAXTitleAttribute)
print("[ax-send] start taskId=\(taskId) mode=\(taskModeFlag ? "task" : "chat") pid=\(pid) focus_before=\(focusBefore) win_title=\"\(sanitize(winTitleBefore))\" minimized=\(minBefore) main=\(mainBefore)")

// 空闲检测
let initialNodes = collectNodes(root: win0, skipHistoryRows: true)
if let busyBtn = initialNodes.first(where: isBusyButton) {
    print("[ax-send] busy path=\(busyBtn.path) role=\(busyBtn.role) desc=\"\(sanitize(busyBtn.desc))\" id=\"\(busyBtn.ident)\"")
    exit(3)
}
print("[ax-send] idle_check=ok nodes=\(initialNodes.count)")

// 发起新对话
_ = openNewChat(focusBefore: focusBefore)
checkFocus("after_new_chat")

if taskModeFlag, let folderRaw = folderArg {
    let targetAbs = URL(fileURLWithPath: folderRaw).standardizedFileURL.path
    let targetTilde = tildePath(for: targetAbs)
    let targetBase = URL(fileURLWithPath: targetAbs).lastPathComponent

    // 切任务模式
    let modeRes = switchToTaskMode(focusBefore: focusBefore)
    checkFocus("after_task_mode")
    if !modeRes.ok {
        fputs("[ax-send] ERROR: 任务模式切换失败 input_desc=\"\(sanitize(modeRes.inputDesc))\"\n", stderr)
        exit(9)
    }

    // 检查输入区是否已精确挂载目标文件夹芯片（例如新建对话保留了上一轮所选文件夹）
    guard let winTaskPre = getMainWindow() else {
        fputs("[ax-send] ERROR: 切换任务模式后未找到窗口\n", stderr)
        exit(1)
    }
    let preFolderNodes = collectNodes(root: winTaskPre, skipHistoryRows: true)
    let alreadyHasTargetChip = preFolderNodes.contains {
        $0.role == "AXButton" && !$0.ident.contains("sidebar") &&
        ($0.desc.trimmingCharacters(in: .whitespacesAndNewlines) == targetBase ||
         $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == targetBase)
    }

    if alreadyHasTargetChip {
        print("[ax-send] folder_chip=already_attached target=\(targetBase)")
    } else {
        // 打开「文件夹」菜单
        guard let menuEl = openFolderMenu(win: winTaskPre, focusBefore: focusBefore) else {
            fputs("[ax-send] ERROR: 无法打开文件夹菜单\n", stderr)
            exit(10)
        }
        checkFocus("after_open_folder_menu")

        // 完整遍历菜单子树（不跳过行），仅匹配完整路径精确相等且非「添加新文件夹…」的条目
        let menuNodes = collectSubtreeFull(root: menuEl, maxDepth: 20, maxNodes: 1500, timeoutSec: 8.0)
        var seenPaths: [String] = []
        var matchedItem: (node: NodeRef, matchedPath: String)? = nil

        for n in menuNodes where n.role == "AXMenuItem" {
            if isAddNewFolderItem(n) { continue }
            let val = axString(n.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = n.desc.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let childTexts = collectStaticTexts(of: n.element)
            var candidates: [String] = []
            if !val.isEmpty { candidates.append(val) }
            candidates.append(contentsOf: childTexts)
            // 只收集看起来像路径的条目用于日志诊断
            if !val.isEmpty {
                seenPaths.append("\(title):\(val)")
            }
            // 安全边界：绝不做子串或截断匹配，必须完整路径精确等于 abs 或 ~/ 路径
            if let exact = candidates.first(where: { !$0.contains("…") && ($0 == targetAbs || $0 == targetTilde) }) {
                matchedItem = (n, exact)
                break
            }
            if !desc.contains("…") && (desc == targetAbs || desc == targetTilde) {
                matchedItem = (n, desc)
                break
            }
            if !title.contains("…") && (title == targetAbs || title == targetTilde) {
                matchedItem = (n, title)
                break
            }
        }

        guard let hit = matchedItem else {
            print("[ax-send] folder_not_authorized target_abs=\"\(targetAbs)\" target_tilde=\"\(targetTilde)\" menu_items_count=\(seenPaths.count)")
            print("[ax-send] authorized_folders=[\(seenPaths.joined(separator: ", "))]")
            _ = postKey(pid: pid, keyCode: keyEsc, flags: [], label: "esc_close_folder_menu")
            checkFocus("after_esc_close_menu")
            fputs("[ax-send] ERROR: 目标文件夹未在 Gemini 预授权列表中，已关闭菜单。请手动通过「添加新文件夹…」授权 \(targetAbs) 一次。\n", stderr)
            exit(8)
        }

        let itemActions = axActions(hit.node.element)
        print("[ax-send] folder_match path=\(hit.node.path) title=\"\(sanitize(hit.node.title))\" matched=\"\(hit.matchedPath)\" actions=[\(itemActions.joined(separator: ","))]")
        guard itemActions.contains(kAXPressAction) else {
            _ = postKey(pid: pid, keyCode: keyEsc, flags: [], label: "esc_unsupported_press")
            fputs("[ax-send] ERROR: 文件夹菜单项不支持 AXPress path=\(hit.node.path) actions=[\(itemActions.joined(separator: ","))]\n", stderr)
            exit(10)
        }

        let pressErr = AXUIElementPerformAction(hit.node.element, kAXPressAction as CFString)
        print("[ax-send] folder_select_press err=\(axErrorName(pressErr))")
        Thread.sleep(forTimeInterval: 0.8)
        checkFocus("after_folder_select")
        if pressErr != .success {
            fputs("[ax-send] ERROR: 选中文件夹菜单项失败 err=\(axErrorName(pressErr))\n", stderr)
            exit(10)
        }

        // 验证输入区出现文件夹标签（desc/title 含目标文件夹名，或出现「移除」按钮）
        guard let winAfterFolder = getMainWindow() else {
            fputs("[ax-send] ERROR: 选文件夹后未找到窗口\n", stderr)
            exit(1)
        }
        let postFolderNodes = collectNodes(root: winAfterFolder, skipHistoryRows: true)
        let hasTargetChip = postFolderNodes.contains {
            !$0.ident.contains("sidebar") && ($0.desc.contains(targetBase) || $0.title.contains(targetBase))
        }
        let hasRemoveBtn = postFolderNodes.contains {
            $0.role == "AXButton" && ($0.desc == "移除" || $0.title == "移除" || $0.desc.lowercased() == "remove")
        }
        if !hasTargetChip && !hasRemoveBtn {
            let btnSummary = postFolderNodes.filter { $0.role == "AXButton" && !$0.ident.contains("sidebar") }
                .map { "\($0.ident):\(sanitize($0.desc, limit: 24))" }.joined(separator: ", ")
            fputs("[ax-send] ERROR: 未检测到文件夹标签 target=\(targetBase) btns=[\(btnSummary)]\n", stderr)
            exit(10)
        }
        print("[ax-send] folder_chip=ok target=\(targetBase) has_target_chip=\(hasTargetChip) has_remove_btn=\(hasRemoveBtn)")
    }
}

// 重新取窗口与节点
guard let win = getMainWindow() else {
    fputs("[ax-send] ERROR: 准备发送前未找到 Gemini 窗口\n", stderr)
    exit(1)
}
let nodes = collectNodes(root: win, skipHistoryRows: true)
let winTitleAfterNew = axString(win, kAXTitleAttribute)
print("[ax-send] ready_to_send win_title=\"\(sanitize(winTitleAfterNew))\" nodes=\(nodes.count)")

// 检查新对话是否也处于忙态
if let busyBtn = nodes.first(where: isBusyButton) {
    print("[ax-send] busy_after_new_chat path=\(busyBtn.path) desc=\"\(sanitize(busyBtn.desc))\" id=\"\(busyBtn.ident)\"")
    exit(3)
}

// 打印当前输入区按钮快照（发送前）
if let (_, btnsBefore) = findInputAreaParent(win: win) {
    let descList = btnsBefore.map { "\($0.path)(id=\($0.ident),desc=\"\(sanitize($0.desc, limit: 24))\",title=\"\(sanitize($0.title, limit: 24))\")" }.joined(separator: "; ")
    print("[ax-send] input_btns_before=[\(descList)]")
}

guard let inputNode = findComposerInput(nodes: nodes) else {
    fputs("[ax-send] ERROR: 未找到可写输入框 (nodes=\(nodes.count))\n", stderr)
    for n in nodes where n.role == "AXTextArea" || n.role == "AXTextField" {
        fputs("[ax-send] candidate path=\(n.path) role=\(n.role) desc=\"\(sanitize(n.desc))\" setVal=\(axSettable(n.element, kAXValueAttribute)) setSel=\(axSettable(n.element, kAXSelectedTextAttribute))\n", stderr)
    }
    exit(4)
}

let valSettable = axSettable(inputNode.element, kAXValueAttribute)
let selSettable = axSettable(inputNode.element, kAXSelectedTextAttribute)
let inputActions = axActions(inputNode.element)
print("[ax-send] input_found path=\(inputNode.path) role=\(inputNode.role) desc=\"\(sanitize(inputNode.desc))\" setVal=\(valSettable) setSel=\(selSettable) actions=[\(inputActions.joined(separator: ","))]")

// 写入提示词
var writeMethod = "none"
var wroteOK = false
if valSettable {
    let err = AXUIElementSetAttributeValue(inputNode.element, kAXValueAttribute as CFString, promptText as CFTypeRef)
    let readback = axString(inputNode.element, kAXValueAttribute)
    print("[ax-send] set_value err=\(axErrorName(err)) readback_len=\(readback.count) contains_taskId=\(readback.contains(taskId))")
    if err == .success && readback.contains(taskId) {
        writeMethod = "AXValue"
        wroteOK = true
    }
}

if !wroteOK && selSettable {
    // 尝试 AXSelectedText 兜底
    let err = AXUIElementSetAttributeValue(inputNode.element, kAXSelectedTextAttribute as CFString, promptText as CFTypeRef)
    let readback = axString(inputNode.element, kAXValueAttribute)
    print("[ax-send] set_selected_text err=\(axErrorName(err)) readback_len=\(readback.count) contains_taskId=\(readback.contains(taskId))")
    if err == .success && readback.contains(taskId) {
        writeMethod = "AXSelectedText"
        wroteOK = true
    }
}

if !wroteOK {
    let focusNow = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
    fputs("[ax-send] ERROR: 输入框写入/校验失败 path=\(inputNode.path) setVal=\(valSettable) setSel=\(selSettable) focus_before=\(focusBefore) focus_after=\(focusNow)\n", stderr)
    exit(5)
}

print("[ax-send] write_ok method=\(writeMethod)")
Thread.sleep(forTimeInterval: 0.6)

// 重新扫描按钮（因为输入框有文字后发送按钮通常会替换麦克风按钮）
let nodesAfterWrite = collectNodes(root: win, skipHistoryRows: true)
var allButtonsAfter: [NodeRef] = nodesAfterWrite.filter { $0.role == "AXButton" }
if let (_, btnsAfter) = findInputAreaParent(win: win) {
    let descList = btnsAfter.map { "\($0.path)(id=\($0.ident),desc=\"\(sanitize($0.desc, limit: 24))\",title=\"\(sanitize($0.title, limit: 24))\")" }.joined(separator: "; ")
    print("[ax-send] input_btns_after=[\(descList)]")
    // 合并以防遗漏
    allButtonsAfter.append(contentsOf: btnsAfter)
}

var sendMethod = "none"
var sendActionOK = false
if let sendBtn = allButtonsAfter.first(where: isSendButton) {
    let err = AXUIElementPerformAction(sendBtn.element, kAXPressAction as CFString)
    print("[ax-send] send_press path=\(sendBtn.path) id=\"\(sendBtn.ident)\" desc=\"\(sanitize(sendBtn.desc))\" err=\(axErrorName(err))")
    sendMethod = "AXPress:\(sendBtn.path)"
    sendActionOK = (err == .success)
} else {
    print("[ax-send] send_button_not_found trying_AXConfirm actions=[\(inputActions.joined(separator: ","))]")
    let err = AXUIElementPerformAction(inputNode.element, kAXConfirmAction as CFString)
    print("[ax-send] input_confirm path=\(inputNode.path) err=\(axErrorName(err))")
    sendMethod = "AXConfirm:\(inputNode.path)"
    sendActionOK = (err == .success)
}

Thread.sleep(forTimeInterval: 1.0)

// 发送后读回输入框判断是否已清空（仅作观测证据）
let readbackAfterSend = axString(inputNode.element, kAXValueAttribute)
let cleared = !readbackAfterSend.contains(taskId)
// 顺便看有没有出现忙态按钮
let nodesPost = collectNodes(root: win, skipHistoryRows: true)
let postBusy = nodesPost.first(where: isBusyButton)

let focusAfter = frontmostBundle()
let stolen = anyFocusStolen || (focusBefore != focusAfter)

print("[ax-send] post_send send_method=\(sendMethod) send_action_ok=\(sendActionOK) input_cleared=\(cleared) readback_after_len=\(readbackAfterSend.count) busy_after=\(postBusy != nil) busy_desc=\"\(sanitize(postBusy?.desc ?? ""))\"")
print("[ax-send] focus_before=\(focusBefore) focus_after=\(focusAfter) stolen=\(stolen)")

if !sendActionOK {
    fputs("[ax-send] ERROR: 发送动作失败 send_method=\(sendMethod)\n", stderr)
    exit(6)
}
