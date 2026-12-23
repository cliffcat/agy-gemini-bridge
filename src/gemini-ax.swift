import AppKit
import ApplicationServices
import Foundation

// 诊断日志统一走 stderr（带 cmd 与时间戳），stdout 严格只输出单个 JSON 对象
var currentCmd = "init"

func logErr(_ msg: String) {
    let clean = msg
        .replacingOccurrences(of: "\r", with: "\\r")
        .replacingOccurrences(of: "\n", with: "\\n")
    fputs("[gemini-ax][\(currentCmd)] \(clean)\n", stderr)
}

func emitJSON(_ dict: [String: Any], exitCode: Int32 = 0) -> Never {
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        print("{\"ok\":false,\"code\":\"json_encode_error\"}")
    }
    exit(exitCode)
}

let bundleID = "com.google.GeminiMacOS"

func frontmostBundle() -> String {
    return NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
}

func axErrorName(_ err: AXError) -> String {
    switch err {
    case .success: return "success(0)"
    case .failure: return "failure(\(err.rawValue))"
    case .illegalArgument: return "illegalArgument(\(err.rawValue))"
    case .invalidUIElement: return "invalidUIElement(\(err.rawValue))"
    case .cannotComplete: return "cannotComplete(\(err.rawValue))"
    case .attributeUnsupported: return "attributeUnsupported(\(err.rawValue))"
    case .actionUnsupported: return "actionUnsupported(\(err.rawValue))"
    case .apiDisabled: return "apiDisabled(\(err.rawValue))"
    case .noValue: return "noValue(\(err.rawValue))"
    default: return "axError(\(err.rawValue))"
    }
}

func axAttrResult(_ el: AXUIElement, _ attr: String) -> (CFTypeRef?, AXError) {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, attr as CFString, &val)
    return (err == .success ? val : nil, err)
}

func axAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    return axAttrResult(el, attr).0
}

func axStringResult(_ el: AXUIElement, _ attr: String) -> (String, AXError) {
    let (val, err) = axAttrResult(el, attr)
    guard err == .success, let v = val else { return ("", err) }
    if let s = v as? String { return (s, .success) }
    return ("\(v)", .success)
}

func axString(_ el: AXUIElement, _ attr: String) -> String {
    return axStringResult(el, attr).0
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
    if err == .success, let arr = names as? [String] { return arr }
    return []
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    guard let val = axAttr(el, kAXChildrenAttribute), let arr = val as? [AXUIElement] else { return [] }
    return arr
}

func tildePath(for absPath: String) -> String {
    let home = NSHomeDirectory()
    if absPath == home { return "~" }
    if absPath.hasPrefix(home + "/") {
        return "~" + String(absPath.dropFirst(home.count))
    }
    return absPath
}

func isSafePrefix(_ raw: String) -> Bool {
    guard !raw.isEmpty, raw.count <= 96 else { return false }
    if raw.contains("..") || raw.contains("/") || raw.contains("\\") { return false }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    return raw.unicodeScalars.allSatisfy { allowed.contains($0) }
}

func hasLeadingSuffixMatch(in text: String, expected: String) -> Bool {
    if expected.count <= 64 {
        return text.contains(expected)
    }
    let head = String(expected.prefix(40))
    let tail = String(expected.suffix(20))
    return text.contains(head) && text.contains(tail)
}

func stripPinnedSuffix(_ desc: String) -> String {
    var s = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let suffixes = [
        "，进行中", "，進行中", ", in progress", ", In progress",
        "，已固定", "，已釘選", ", pinned", ", Pinned"
    ]
    var changed = true
    while changed && !s.isEmpty {
        changed = false
        for suf in suffixes where s.hasSuffix(suf) {
            s = String(s.dropLast(suf.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            changed = true
            break
        }
        if (s.hasPrefix("“") && s.hasSuffix("”") && s.count >= 2)
            || (s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2) {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            changed = true
        }
    }
    return s
}

func stripWindowTitlePrefix(_ title: String) -> String {
    if title.hasPrefix("Gemini - ") {
        return String(title.dropFirst("Gemini - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return title.trimmingCharacters(in: .whitespacesAndNewlines)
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
let inputDescKeywords = [
    "分配任务", "接下来做什么", "输入 @", "输入提示", "輸入提示", "问问 Gemini", "問問 Gemini",
    "Assign a task", "What's next", "Enter a prompt", "Ask Gemini", "Type @"
]
let sendKeywords = ["发送", "Send", "傳送", "提交", "Submit"]
let sendIdKeywords = ["send_button", "sendButton", "submit_button", "submitButton"]
let folderKeywords = ["文件夹", "Folder", "資料夾"]
let shareScreenKeywords = ["共享屏幕", "共享螢幕", "分享螢幕", "Share screen"]
let systemNoticeKeywords = [
    "已为本次任务备份关联文件夹",
    "已為本次任務備份關聯資料夾",
    "Backed up files in connected folder",
    "Gemini 是一款 AI 工具",
    "Gemini 是一款 AI",
    "Gemini is AI and can make mistakes",
    "Gemini can make mistakes"
]

let keyO: CGKeyCode = 31
let keyPeriod: CGKeyCode = 47
let keyEsc: CGKeyCode = 53
let keyRightBracket: CGKeyCode = 30

func matchesKeyword(_ text: String, _ keywords: [String]) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !t.isEmpty else { return false }
    for kw in keywords {
        let k = kw.lowercased()
        if k == "stop" || k == "send" {
            if t == k || t.hasPrefix(k + " ") || t.hasSuffix(" " + k) { return true }
        } else if t.contains(k) {
            return true
        }
    }
    return false
}

func isSystemNotice(_ text: String) -> Bool {
    return systemNoticeKeywords.contains(where: { text.contains($0) })
}

func isBusyButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    if n.ident.contains("code-widget") || n.ident.contains("sidebar.conversation") || n.ident.hasPrefix("tab_stop_") {
        return false
    }
    let idLower = n.ident.lowercased()
    for idKw in busyIdKeywords where idLower.contains(idKw.lowercased()) { return true }
    return matchesKeyword(n.desc, busyKeywords) || matchesKeyword(n.title, busyKeywords)
}

// 一条已完成的 AI 回复行会带点赞/点踩/复制操作栏；历史被折叠的行控件虽在但 frame 为 0x0，这里只看是否存在。
func rowHasReplyControls(_ nodes: [NodeRef]) -> Bool {
    return nodes.contains { n in
        n.role == "AXButton" && (n.ident == "thumb-up-unselected" || n.ident == "thumb-down-unselected" || n.ident == "copy-button")
    }
}

func rowHasStoppedNotice(_ nodes: [NodeRef]) -> Bool {
    return nodes.contains { n in
        if n.role == "AXButton" && (n.desc == "已停止" || n.desc == "Stopped") { return true }
        if n.role == "AXStaticText" {
            let v = axString(n.element, kAXValueAttribute)
            return v.contains("你已让系统停止回答") || v.contains("你已讓系統停止回答")
        }
        return false
    }
}

// 与 extractLastReply 相同的行内容判定：跳过空行与系统提示行（info / 备份文件夹提示等）
func rowHasReplyContent(_ nodes: [NodeRef]) -> Bool {
    for n in nodes {
        if n.role == "AXTextArea" && !axSettable(n.element, kAXValueAttribute) {
            let v = axString(n.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty && !isSystemNotice(v) { return true }
        } else if n.role == "AXStaticText" {
            let v = axString(n.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty && v != "info" && !isSystemNotice(v) { return true }
        } else if n.role == "AXHeading" {
            return true
        }
    }
    return false
}

// Gemini UI 偶发卡住：回复其实早已生成完（最后一条 AI 回复行已出现操作栏或停止提示），
// 但底部停止按钮/侧边栏转圈不消失，导致 status 永远报 busy。此时以内容区完成信号为准。
func isBusyOverrideByFinishedReply(win: AXUIElement) -> Bool {
    guard let group = findLastContentScrollGroup(win: win) else { return false }
    let rows = axChildren(group).filter { axString($0, kAXRoleAttribute) == "AXRow" }
    for row in rows.reversed() {
        let rowNodes = collectSubtreeFull(root: row, scope: "busyRow", maxDepth: 10, maxNodes: 200, timeoutSec: 2.0)
        if rowNodes.isEmpty { continue }
        // 最新一条是用户消息 → 本轮还没回复，不能算完成
        if isUserMessageRow(rowNodes) { return false }
        if !rowHasReplyContent(rowNodes) && !rowHasStoppedNotice(rowNodes) { continue }
        return rowHasReplyControls(rowNodes) || rowHasStoppedNotice(rowNodes)
    }
    return false
}

// 统一忙/闲判定：停止按钮存在且最后一条 AI 回复尚未出现完成标志才算忙
func isWindowBusy(win: AXUIElement, nodes: [NodeRef]) -> Bool {
    guard let hit = nodes.first(where: isBusyButton) else { return false }
    if isBusyOverrideByFinishedReply(win: win) {
        logErr("busy_override reason=last_reply_finished button=\"\(hit.desc)\"")
        return false
    }
    return true
}

func isNewChatButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    if n.ident.contains("sidebar.conversation") { return false }
    return matchesKeyword(n.desc, newChatKeywords) || matchesKeyword(n.title, newChatKeywords)
}

func isSendButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    if n.ident.contains("code-widget") || n.ident.contains("sidebar.conversation") || n.ident == "mic_button" {
        return false
    }
    let idLower = n.ident.lowercased()
    for idKw in sendIdKeywords where idLower.contains(idKw.lowercased()) { return true }
    return matchesKeyword(n.desc, sendKeywords) || matchesKeyword(n.title, sendKeywords)
}

func isTaskModeToggle(_ n: NodeRef) -> Bool {
    guard n.role == "AXRadioButton" || n.role == "AXButton" || n.role == "AXCheckBox" else { return false }
    if n.ident.contains("sidebar") || n.ident.contains("code-widget") { return false }
    if n.ident == "chat-input-mode-assign" { return true }
    let d = n.desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return d == "任务" || t == "任务" || d == "Task" || t == "Task" || d == "任務" || t == "任務"
}

func isChatModeToggle(_ n: NodeRef) -> Bool {
    guard n.role == "AXRadioButton" || n.role == "AXButton" || n.role == "AXCheckBox" else { return false }
    if n.ident.contains("sidebar") || n.ident.contains("code-widget") { return false }
    if n.ident == "chat-input-mode-ask" { return true }
    let d = n.desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return d == "对话" || t == "对话" || d == "Ask" || t == "Ask" || d == "Chat" || t == "Chat" || d == "對話" || t == "對話"
}

func isFolderButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" || n.role == "AXMenuButton" || n.role == "AXPopUpButton" else { return false }
    if n.ident.contains("sidebar") || n.ident.contains("code-widget") { return false }
    return matchesKeyword(n.desc, folderKeywords) || matchesKeyword(n.title, folderKeywords)
}

func isRemoveButton(_ n: NodeRef) -> Bool {
    guard n.role == "AXButton" else { return false }
    if n.ident.contains("sidebar") || n.ident.contains("code-widget") { return false }
    let d = n.desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return d == "移除" || t == "移除" || d.lowercased() == "remove" || t.lowercased() == "remove"
}

func isAddNewFolderItem(_ item: NodeRef) -> Bool {
    if item.ident == "performAction" { return true }
    let combo = "\(item.desc) \(item.title)"
    return combo.contains("添加新文件夹") || combo.contains("新增資料夾") || combo.lowercased().contains("add new folder")
}

func hasModalSheetOrDialog(appEl: AXUIElement) -> Bool {
    guard let wVal = axAttr(appEl, kAXWindowsAttribute), let windows = wVal as? [AXUIElement] else { return false }
    for w in windows {
        let wt = axString(w, kAXTitleAttribute)
        if wt == "保存" || wt == "Save" || wt == "打开" || wt == "Open" {
            return true
        }
        if let sheets = axAttr(w, "AXSheets") as? [AXUIElement], !sheets.isEmpty {
            return true
        }
    }
    return false
}

func postKey(pid: pid_t, appEl: AXUIElement, keyCode: CGKeyCode, flags: CGEventFlags, label: String) -> Bool {
    if hasModalSheetOrDialog(appEl: appEl) {
        logErr("key=\(label) skipped=modal_sheet_present")
        return false
    }
    // 使用私有事件源，避免混入用户物理按住的修饰键状态
    let source = CGEventSource(stateID: .privateState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
        logErr("key=\(label) err=create_cgevent_failed focus=\(frontmostBundle())")
        return false
    }
    down.flags = flags
    up.flags = flags
    down.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.05)
    up.postToPid(pid)
    logErr("key=\(label) ok code=\(keyCode) flags=\(flags.rawValue) focus=\(frontmostBundle())")
    return true
}

func getMainWindow(appEl: AXUIElement) -> AXUIElement? {
    let (wVal, err) = axAttrResult(appEl, kAXWindowsAttribute)
    guard err == .success, let windows = wVal as? [AXUIElement], !windows.isEmpty else {
        if err != .success { logErr("get_windows err=\(axErrorName(err))") }
        return nil
    }
    return windows.first(where: { axBool($0, kAXMainAttribute) && axString($0, kAXTitleAttribute) != "保存" && axString($0, kAXTitleAttribute) != "Save" })
        ?? windows.first(where: { axString($0, kAXTitleAttribute).contains("Gemini") })
        ?? windows[0]
}

// 轻量遍历：跳过 AXOutline/AXTable/AXRow，保留输入框 AXScrollArea；超时或截断必打 stderr 告警
func collectNodes(root: AXUIElement, scope: String = "window", maxDepth: Int = 18, maxNodes: Int = 1200, timeoutSec: TimeInterval = 8.0) -> [NodeRef] {
    var result: [NodeRef] = []
    let start = Date()
    let deadline = start.addingTimeInterval(timeoutSec)
    var timedOut = false
    var capped = false

    func walk(_ el: AXUIElement, path: String, depth: Int) {
        if Date() >= deadline { timedOut = true; return }
        if result.count >= maxNodes { capped = true; return }
        let role = axString(el, kAXRoleAttribute)
        result.append(NodeRef(
            element: el,
            path: path,
            role: role,
            desc: axString(el, kAXDescriptionAttribute),
            title: axString(el, kAXTitleAttribute),
            ident: axString(el, kAXIdentifierAttribute)
        ))
        if depth >= maxDepth { return }
        if role == "AXOutline" || role == "AXTable" || role == "AXRow" { return }
        if role == "AXScrollArea" {
            for (idx, c) in axChildren(el).enumerated() {
                if timedOut || capped { break }
                let cRole = axString(c, kAXRoleAttribute)
                if cRole == "AXOutline" || cRole == "AXTable" || cRole == "AXRow" { continue }
                walk(c, path: "\(path).\(idx)", depth: depth + 1)
            }
            return
        }
        for (idx, c) in axChildren(el).enumerated() {
            if timedOut || capped { break }
            walk(c, path: "\(path).\(idx)", depth: depth + 1)
        }
    }
    walk(root, path: "w0", depth: 0)
    if timedOut || capped {
        let elapsed = String(format: "%.2f", Date().timeIntervalSince(start))
        logErr("collectNodes_truncated scope=\(scope) nodes=\(result.count) maxNodes=\(maxNodes) timedOut=\(timedOut) capped=\(capped) elapsed=\(elapsed)s")
    }
    return result
}

func collectSubtreeFullWithMeta(root: AXUIElement, scope: String = "sub", maxDepth: Int = 20, maxNodes: Int = 1500, timeoutSec: TimeInterval = 8.0) -> (nodes: [NodeRef], truncated: Bool) {
    var result: [NodeRef] = []
    let start = Date()
    let deadline = start.addingTimeInterval(timeoutSec)
    var timedOut = false
    var capped = false

    func walk(_ el: AXUIElement, path: String, depth: Int) {
        if Date() >= deadline { timedOut = true; return }
        if result.count >= maxNodes { capped = true; return }
        result.append(NodeRef(
            element: el,
            path: path,
            role: axString(el, kAXRoleAttribute),
            desc: axString(el, kAXDescriptionAttribute),
            title: axString(el, kAXTitleAttribute),
            ident: axString(el, kAXIdentifierAttribute)
        ))
        if depth >= maxDepth { return }
        for (idx, c) in axChildren(el).enumerated() {
            if timedOut || capped { break }
            walk(c, path: "\(path).\(idx)", depth: depth + 1)
        }
    }
    walk(root, path: scope, depth: 0)
    if timedOut || capped {
        let elapsed = String(format: "%.2f", Date().timeIntervalSince(start))
        logErr("collectSubtree_truncated scope=\(scope) nodes=\(result.count) maxNodes=\(maxNodes) timedOut=\(timedOut) capped=\(capped) elapsed=\(elapsed)s")
    }
    return (result, timedOut || capped)
}

func collectSubtreeFull(root: AXUIElement, scope: String = "sub", maxDepth: Int = 20, maxNodes: Int = 1500, timeoutSec: TimeInterval = 8.0) -> [NodeRef] {
    return collectSubtreeFullWithMeta(root: root, scope: scope, maxDepth: maxDepth, maxNodes: maxNodes, timeoutSec: timeoutSec).nodes
}

func collectStaticTexts(of el: AXUIElement) -> [String] {
    var texts: [String] = []
    for child in axChildren(el) where axString(child, kAXRoleAttribute) == "AXStaticText" {
        let v = axString(child, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty { texts.append(v) }
    }
    return texts
}

func findComposerInput(nodes: [NodeRef]) -> NodeRef? {
    // 严格只匹配真正的聊天输入框（AXTextArea 且匹配提示词关键词，绝不退化到 AXTextField 或搜索框）
    let textAreas = nodes.filter { n in
        guard n.role == "AXTextArea" else { return false }
        let d = n.desc.lowercased()
        let p = axString(n.element, "AXPlaceholderValue").lowercased()
        if d.contains("搜索") || d.contains("search") || p.contains("搜索") || p.contains("search") {
            return false
        }
        return axSettable(n.element, kAXValueAttribute) || axSettable(n.element, kAXSelectedTextAttribute)
    }
    return textAreas.first(where: {
        matchesKeyword($0.desc, inputDescKeywords) || matchesKeyword($0.title, inputDescKeywords)
    })
}

func findInputGroupButtons(win: AXUIElement, existingNodes: [NodeRef]? = nil) -> [NodeRef] {
    let nodes = existingNodes ?? collectNodes(root: win, scope: "inputGroup")
    guard let ta = findComposerInput(nodes: nodes) else { return [] }
    guard let scrollArea = axAttr(ta.element, kAXParentAttribute), CFGetTypeID(scrollArea) == AXUIElementGetTypeID(),
          let group = axAttr(scrollArea as! AXUIElement, kAXParentAttribute), CFGetTypeID(group) == AXUIElementGetTypeID() else {
        return []
    }
    var btns: [NodeRef] = []
    for (i, c) in axChildren(group as! AXUIElement).enumerated() {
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
    return btns
}

// 识别输入区已挂载的文件夹/附加芯片节点（位于「移除」和「共享屏幕」之间）
func attachedChipNodes(in groupBtns: [NodeRef]) -> [NodeRef] {
    guard let removeIdx = groupBtns.firstIndex(where: isRemoveButton) else { return [] }
    var chips: [NodeRef] = []
    for i in (removeIdx + 1)..<groupBtns.count {
        let b = groupBtns[i]
        let label = b.desc.trimmingCharacters(in: .whitespacesAndNewlines)
        if matchesKeyword(label, shareScreenKeywords) || b.ident == "tab_stop_model_selector" || b.ident == "mic_button" || b.ident == "send_button" || b.ident == "stop_button" {
            break
        }
        if !label.isEmpty { chips.append(b) }
    }
    return chips
}

func attachedChips(in groupBtns: [NodeRef]) -> [String] {
    return attachedChipNodes(in: groupBtns).map { $0.desc.trimmingCharacters(in: .whitespacesAndNewlines) }
}

func detectMode(nodes: [NodeRef], groupBtns: [NodeRef]) -> String {
    let inputDesc = findComposerInput(nodes: nodes)?.desc ?? ""
    if inputDesc.contains("分配任务") || inputDesc.contains("接下来做什么") || inputDesc.contains("@") || inputDesc.contains("Assign a task") || inputDesc.contains("What's next") {
        return "task"
    }
    if nodes.contains(where: isFolderButton) || groupBtns.contains(where: isRemoveButton) {
        return "task"
    }
    if inputDesc.contains("问问 Gemini") || inputDesc.contains("問問 Gemini") || inputDesc.contains("Ask Gemini") {
        return "chat"
    }
    return "unknown"
}

func findSidebarOutline(win: AXUIElement) -> AXUIElement? {
    func walk(_ el: AXUIElement, depth: Int) -> AXUIElement? {
        if depth > 10 { return nil }
        let r = axString(el, kAXRoleAttribute)
        if r == "AXOutline" { return el }
        if r == "AXTable" || r == "AXRow" { return nil }
        for c in axChildren(el) {
            if let hit = walk(c, depth: depth + 1) { return hit }
        }
        return nil
    }
    return walk(win, depth: 0)
}

struct ConvItem {
    let id: String
    let fullId: String
    let desc: String
    let pinned: Bool
    let element: AXUIElement
}

// 一次遍历 AXOutline 同时收集对话与笔记本，避免重复扫描
func listSidebarItems(win: AXUIElement, maxConvs: Int = 80, maxNotebooks: Int = 40) -> (convs: [ConvItem], notebooks: [ConvItem]) {
    guard let outline = findSidebarOutline(win: win) else { return ([], []) }
    var convs: [ConvItem] = []
    var notebooks: [ConvItem] = []
    let nodes = collectSubtreeFull(root: outline, scope: "sidebar", maxDepth: 6, maxNodes: 1200, timeoutSec: 6.0)
    for n in nodes where n.role == "AXButton" {
        if n.ident.hasPrefix("sidebar.conversation."), convs.count < maxConvs {
            let shortId = String(n.ident.dropFirst("sidebar.conversation.".count))
            let pinned = n.desc.contains("已固定") || n.desc.contains("已釘選") || n.desc.lowercased().contains("pinned")
            convs.append(ConvItem(id: shortId, fullId: n.ident, desc: n.desc, pinned: pinned, element: n.element))
        } else if n.ident.hasPrefix("notebooks/"), notebooks.count < maxNotebooks {
            notebooks.append(ConvItem(id: n.ident, fullId: n.ident, desc: n.desc, pinned: false, element: n.element))
        }
        if convs.count >= maxConvs && notebooks.count >= maxNotebooks { break }
    }
    return (convs, notebooks)
}

func findLastContentScrollGroup(win: AXUIElement) -> AXUIElement? {
    var contentScroll: AXUIElement? = nil
    var maxRowsCount = 0
    func findScroll(_ el: AXUIElement, depth: Int) {
        if depth > 8 { return }
        let r = axString(el, kAXRoleAttribute)
        if r == "AXOutline" { return }
        if r == "AXScrollArea" {
            let children = axChildren(el)
            if let g = children.first, axString(g, kAXRoleAttribute) == "AXGroup" {
                let rowCount = axChildren(g).filter { axString($0, kAXRoleAttribute) == "AXRow" }.count
                if rowCount > maxRowsCount {
                    maxRowsCount = rowCount
                    contentScroll = g
                }
            }
            return
        }
        for c in axChildren(el) { findScroll(c, depth: depth + 1) }
    }
    findScroll(win, depth: 0)
    return contentScroll
}

func isUserMessageRow(_ nodes: [NodeRef]) -> Bool {
    // Gemini 用户消息行特征：带 userMessage 标识，或只包含 AXHeading 且无回复操作按钮/正文 TextArea
    if nodes.contains(where: { $0.ident.contains("userMessage") }) { return true }
    let hasHeading = nodes.contains(where: { $0.role == "AXHeading" })
    let hasReplyControls = nodes.contains(where: {
        $0.ident == "thumb-up-unselected" || $0.ident == "thumb-down-unselected" || $0.ident == "copy-button"
            || $0.ident.hasPrefix("tab_stop_rich_image_card_")
            || ($0.role == "AXTextArea" && !axSettable($0.element, kAXValueAttribute))
    })
    return hasHeading && !hasReplyControls
}

func findLatestImageCards(win: AXUIElement) -> [AXUIElement] {
    guard let group = findLastContentScrollGroup(win: win) else { return [] }
    let rows = axChildren(group).filter { axString($0, kAXRoleAttribute) == "AXRow" }
    for row in rows.reversed() {
        let nodes = collectSubtreeFull(root: row, scope: "imgRow", maxDepth: 10, maxNodes: 200, timeoutSec: 2.0)
        if isUserMessageRow(nodes) { continue }
        let cards = nodes.filter { $0.role == "AXButton" && $0.ident.hasPrefix("tab_stop_rich_image_card_") }.map { $0.element }
        if !cards.isEmpty { return cards }
    }
    return []
}

func backupPasteboard(_ pb: NSPasteboard) -> (snapshot: [[(NSPasteboard.PasteboardType, Data)]], wasEmpty: Bool) {
    guard let items = pb.pasteboardItems, !items.isEmpty else {
        return ([], true)
    }
    var snapshot: [[(NSPasteboard.PasteboardType, Data)]] = []
    for item in items {
        var entries: [(NSPasteboard.PasteboardType, Data)] = []
        for t in item.types {
            if let d = item.data(forType: t) { entries.append((t, d)) }
        }
        if !entries.isEmpty { snapshot.append(entries) }
    }
    return (snapshot, false)
}

func restorePasteboard(_ pb: NSPasteboard, backup: (snapshot: [[(NSPasteboard.PasteboardType, Data)]], wasEmpty: Bool), expectedChangeCount: Int?) {
    // 若期间用户并发复制了新内容，绝不覆盖
    if let expected = expectedChangeCount, pb.changeCount != expected {
        logErr("restore_pasteboard_skipped=concurrent_change expected=\(expected) actual=\(pb.changeCount)")
        return
    }
    if backup.wasEmpty {
        pb.clearContents()
        return
    }
    guard !backup.snapshot.isEmpty else {
        logErr("restore_pasteboard_skipped=non_data_backup")
        return
    }
    pb.clearContents()
    let restored: [NSPasteboardItem] = backup.snapshot.map { entries in
        let item = NSPasteboardItem()
        for (t, d) in entries { item.setData(d, forType: t) }
        return item
    }
    pb.writeObjects(restored)
}

func convSummary(_ c: ConvItem) -> [String: Any] {
    return ["id": c.id, "desc": c.desc, "pinned": c.pinned]
}

// 抓取当前窗口主内容区最后一条 AI 回复正文（排除用户消息行与系统提示，保留多段与短回复）
func extractLastReply(win: AXUIElement) -> String {
    guard let group = findLastContentScrollGroup(win: win) else { return "" }
    let rows = axChildren(group).filter { axString($0, kAXRoleAttribute) == "AXRow" }
    for row in rows.reversed() {
        let nodes = collectSubtreeFull(root: row, scope: "replyRow", maxDepth: 10, maxNodes: 250, timeoutSec: 2.0)
        if isUserMessageRow(nodes) { continue }
        var textAreaTexts: [String] = []
        var staticTexts: [String] = []
        for n in nodes {
            if n.role == "AXTextArea" && !axSettable(n.element, kAXValueAttribute) {
                let v = axString(n.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && !isSystemNotice(v) {
                    textAreaTexts.append(v)
                }
            } else if n.role == "AXStaticText" {
                let v = axString(n.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && !isSystemNotice(v) && v != "info" {
                    staticTexts.append(v)
                }
            }
        }
        // 优先只取正文 AXTextArea（避免混入卡片文件名/时间戳），无 TextArea 时拼接 AXStaticText
        let parts = !textAreaTexts.isEmpty ? textAreaTexts : staticTexts
        if !parts.isEmpty {
            return parts.joined(separator: "\n")
        }
    }
    return ""
}

func parseFlags(_ args: [String]) -> (cmd: String, flags: [String: String], multiFlags: [String: [String]]) {
    guard let cmd = args.first else { return ("", [:], [:]) }
    var flags: [String: String] = [:]
    var multiFlags: [String: [String]] = [:]
    var i = 1
    while i < args.count {
        let k = args[i]
        if k.hasPrefix("--") {
            let body = String(k.dropFirst(2))
            if let eqIdx = body.firstIndex(of: "=") {
                let name = String(body[..<eqIdx])
                let val = String(body[body.index(after: eqIdx)...])
                flags[name] = val
                multiFlags[name, default: []].append(val)
                i += 1
            } else if i + 1 < args.count {
                let val = args[i + 1]
                flags[body] = val
                multiFlags[body, default: []].append(val)
                i += 2
            } else {
                flags[body] = "true"
                multiFlags[body, default: []].append("true")
                i += 1
            }
        } else {
            i += 1
        }
    }
    return (cmd, flags, multiFlags)
}

func requireEnv() -> (pid: pid_t, appEl: AXUIElement, win: AXUIElement) {
    guard AXIsProcessTrusted() else {
        logErr("AXIsProcessTrusted() == false")
        emitJSON([
            "ok": false,
            "code": "ax_not_trusted",
            "message": "辅助功能未授权。请在系统设置 -> 隐私与安全性 -> 辅助功能 中授权宿主应用。"
        ], exitCode: 2)
    }
    guard let geminiApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
        emitJSON([
            "ok": false,
            "code": "gemini_not_running",
            "message": "未找到运行中的 Gemini 桌面端 (com.google.GeminiMacOS)。"
        ], exitCode: 1)
    }
    let pid = geminiApp.processIdentifier
    let appEl = AXUIElementCreateApplication(pid)
    // 设置单次 AX IPC 超时，避免 Gemini 卡顿导致整个 helper 无限挂起
    let timeoutErr = AXUIElementSetMessagingTimeout(appEl, 2.5)
    if timeoutErr != .success {
        logErr("set_messaging_timeout err=\(axErrorName(timeoutErr))")
    }
    guard let win = getMainWindow(appEl: appEl) else {
        emitJSON([
            "ok": false,
            "code": "no_window",
            "message": "Gemini 桌面端未打开窗口。"
        ], exitCode: 1)
    }
    return (pid, appEl, win)
}

func isBlankChatState(appEl: AXUIElement) -> Bool {
    guard let win = getMainWindow(appEl: appEl) else { return false }
    let nodes = collectNodes(root: win, scope: "blankCheck")
    let title = stripWindowTitlePrefix(axString(win, kAXTitleAttribute))
    let hasComposer = findComposerInput(nodes: nodes) != nil
    let hasScrubber = nodes.contains(where: { $0.ident == "chat.turnNavigationScrubber" })
    let blankTitle = title.isEmpty || title == "新对话" || title == "新對話" || title.lowercased() == "new chat"
    return hasComposer && !hasScrubber && blankTitle
}

func pollCondition(attempts: Int = 10, interval: TimeInterval = 0.2, _ check: () -> Bool) -> Bool {
    for _ in 0..<attempts {
        if check() { return true }
        Thread.sleep(forTimeInterval: interval)
    }
    return false
}

func openNewChat(pid: pid_t, appEl: AXUIElement, focusBefore: String, stolen: inout Bool) -> (ok: Bool, method: String) {
    if let win = getMainWindow(appEl: appEl) {
        let nodes = collectNodes(root: win, scope: "newChat")
        if let btn = nodes.first(where: isNewChatButton) {
            let err = AXUIElementPerformAction(btn.element, kAXPressAction as CFString)
            logErr("new_chat_press path=\(btn.path) err=\(axErrorName(err))")
            let ok = pollCondition(attempts: 10, interval: 0.2) { isBlankChatState(appEl: appEl) }
            if frontmostBundle() != focusBefore { stolen = true }
            if ok { return (true, "AXPress") }
            logErr("new_chat_axpress_not_blank title=\(getMainWindow(appEl: appEl).map { axString($0, kAXTitleAttribute) } ?? "")")
        }
    }
    let posted = postKey(pid: pid, appEl: appEl, keyCode: keyO, flags: [.maskCommand, .maskShift], label: "cmd+shift+O")
    let ok = posted && pollCondition(attempts: 10, interval: 0.2) { isBlankChatState(appEl: appEl) }
    if frontmostBundle() != focusBefore { stolen = true }
    logErr("new_chat_key ok=\(ok) posted=\(posted)")
    return (ok, posted ? "key:cmd+shift+O" : "failed")
}

func checkMode(appEl: AXUIElement) -> (mode: String, inputDesc: String, hasFolderBtn: Bool) {
    guard let win = getMainWindow(appEl: appEl) else { return ("unknown", "", false) }
    let nodes = collectNodes(root: win, scope: "checkMode")
    let groupBtns = findInputGroupButtons(win: win, existingNodes: nodes)
    let inputDesc = findComposerInput(nodes: nodes)?.desc ?? ""
    return (detectMode(nodes: nodes, groupBtns: groupBtns), inputDesc, nodes.contains(where: isFolderButton))
}

func switchMode(target: String, pid: pid_t, appEl: AXUIElement, focusBefore: String, stolen: inout Bool) -> (ok: Bool, method: String, inputDesc: String) {
    let pre = checkMode(appEl: appEl)
    if pre.mode == target {
        return (true, "already_active", pre.inputDesc)
    }
    if let win = getMainWindow(appEl: appEl) {
        let nodes = collectNodes(root: win, scope: "switchMode")
        let matcher: (NodeRef) -> Bool = target == "task" ? isTaskModeToggle : isChatModeToggle
        if let toggle = nodes.first(where: matcher) {
            let err = AXUIElementPerformAction(toggle.element, kAXPressAction as CFString)
            logErr("mode_toggle_press target=\(target) path=\(toggle.path) err=\(axErrorName(err))")
            let ok = pollCondition(attempts: 10, interval: 0.2) { checkMode(appEl: appEl).mode == target }
            if frontmostBundle() != focusBefore { stolen = true }
            if ok {
                return (true, "AXPress", checkMode(appEl: appEl).inputDesc)
            }
        }
    }
    // AX 按钮未生效再发 Cmd+.（先再次确认当前确实不是目标模式，避免反转）
    let recheck = checkMode(appEl: appEl)
    if recheck.mode == target {
        return (true, "AXPress_delayed", recheck.inputDesc)
    }
    let posted = postKey(pid: pid, appEl: appEl, keyCode: keyPeriod, flags: [.maskCommand], label: "cmd+.")
    let ok = posted && pollCondition(attempts: 10, interval: 0.2) { checkMode(appEl: appEl).mode == target }
    if frontmostBundle() != focusBefore { stolen = true }
    let finalCheck = checkMode(appEl: appEl)
    logErr("mode_key target=\(target) posted=\(posted) ok=\(ok) finalMode=\(finalCheck.mode)")
    return (ok, posted ? "key:cmd+." : "failed", finalCheck.inputDesc)
}

func findModelSelectorButton(win: AXUIElement, existingNodes: [NodeRef]? = nil) -> NodeRef? {
    let nodes = existingNodes ?? collectNodes(root: win, scope: "modelBtn")
    return nodes.first(where: { $0.role == "AXButton" && $0.ident == "tab_stop_model_selector" })
}

func currentModelName(from desc: String) -> String {
    let clean = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    if let comma = clean.firstIndex(of: "，") {
        return String(clean[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let comma = clean.firstIndex(of: ",") {
        return String(clean[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return clean
}

// 按 Cmd+Shift+] 循环切模型兜底（实测 Pro 账号会自动跳过带锁的第 3 款：氦 <-> Neon，零弹窗零抢焦点）
func fallbackCycleModelByShortcut(targetTier: String, knownNames: [String], pid: pid_t, appEl: AXUIElement, focusBefore: String, stolen: inout Bool) -> (ok: Bool, name: String, method: String) {
    // 只有知道目标档位名称或能读到模型选择器文案变化时，才安全使用循环切换
    let expectedName: String = {
        switch targetTier {
        case "fast": return knownNames.indices.contains(0) ? knownNames[0] : ""
        case "deep": return knownNames.indices.contains(1) ? knownNames[1] : ""
        case "complex": return knownNames.indices.contains(2) ? knownNames[2] : ""
        default: return ""
        }
    }()
    guard !expectedName.isEmpty else {
        logErr("model_shortcut_skipped reason=unknown_target_name tier=\(targetTier)")
        return (false, "", "skipped:shortcut_no_target_name")
    }
    var curName = getMainWindow(appEl: appEl).flatMap { findModelSelectorButton(win: $0) }.map { currentModelName(from: $0.desc) } ?? ""
    if curName == expectedName {
        return (true, curName, "already_selected")
    }
    for step in 1...3 {
        guard postKey(pid: pid, appEl: appEl, keyCode: keyRightBracket, flags: [.maskCommand, .maskShift], label: "cmd+shift+]") else {
            return (false, curName, "skipped:shortcut_blocked")
        }
        let prev = curName
        _ = pollCondition(attempts: 8, interval: 0.15) {
            guard let wNow = getMainWindow(appEl: appEl),
                  let btn = findModelSelectorButton(win: wNow) else { return false }
            let n = currentModelName(from: btn.desc)
            if !n.isEmpty && n != prev {
                curName = n
                return true
            }
            return false
        }
        if frontmostBundle() != focusBefore { stolen = true }
        if hasModalSheetOrDialog(appEl: appEl) {
            logErr("model_shortcut_modal_detected step=\(step)")
            return (false, curName, "failed:modal_detected")
        }
        if curName == expectedName {
            logErr("model_switched_by_shortcut tier=\(targetTier) step=\(step) name=\"\(curName)\"")
            return (true, curName, "key:cmd+shift+]:\(step)")
        }
    }
    logErr("model_shortcut_exhausted tier=\(targetTier) expected=\"\(expectedName)\" cur=\"\(curName)\"")
    return (false, curName, "skipped:shortcut_not_matched")
}

// 按档位切换模型：fast -> 0，deep -> 1，complex -> 2（未传 allowComplex 时硬封顶为 deep，绝不盲点第 3 款带锁项）
// 策略：AXPopover 精确选下标优先，失败时回退后台快捷键 Cmd+Shift+] 循环切换
func selectModel(tier rawTier: String, allowComplex: Bool, pid: pid_t, appEl: AXUIElement, focusBefore: String, stolen: inout Bool) -> (tier: String, name: String, method: String, downgraded: Bool) {
    let normalized = rawTier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if normalized.isEmpty || normalized == "keep" {
        let curName = getMainWindow(appEl: appEl).flatMap { findModelSelectorButton(win: $0) }.map { currentModelName(from: $0.desc) } ?? ""
        return ("keep", curName, "keep", false)
    }
    var targetTier = normalized
    var downgraded = false
    if targetTier == "complex" && !allowComplex {
        logErr("model_downgrade requested=complex effective=deep reason=complex_disabled")
        targetTier = "deep"
        downgraded = true
    }
    let targetIdx: Int
    switch targetTier {
    case "fast": targetIdx = 0
    case "deep": targetIdx = 1
    case "complex": targetIdx = 2
    default:
        logErr("model_switch_skipped invalid_tier=\(rawTier)")
        return (rawTier, "", "skipped:invalid_tier", false)
    }

    guard let win = getMainWindow(appEl: appEl),
          let selBtn = findModelSelectorButton(win: win) else {
        logErr("model_switch_skipped reason=selector_not_found")
        return (targetTier, "", "skipped:selector_not_found", downgraded)
    }
    let prevDesc = selBtn.desc
    let prevName = currentModelName(from: prevDesc)

    let pressErr = AXUIElementPerformAction(selBtn.element, kAXPressAction as CFString)
    logErr("model_selector_press tier=\(targetTier) prev=\"\(prevName)\" err=\(axErrorName(pressErr))")
    if pressErr != .success {
        let fb = fallbackCycleModelByShortcut(targetTier: targetTier, knownNames: [], pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        return (targetTier, fb.name.isEmpty ? prevName : fb.name, fb.ok ? fb.method : "skipped:selector_press_failed", downgraded)
    }

    var optionButtons: [AXUIElement] = []
    _ = pollCondition(attempts: 8, interval: 0.15) {
        guard let wNow = getMainWindow(appEl: appEl),
              let btnNow = findModelSelectorButton(win: wNow),
              let pop = axChildren(btnNow.element).first(where: { axString($0, kAXRoleAttribute) == "AXPopover" }),
              let grp = axChildren(pop).first(where: { axString($0, kAXRoleAttribute) == "AXGroup" }) else {
            return false
        }
        let btns = axChildren(grp).filter { axString($0, kAXRoleAttribute) == "AXButton" }
        guard btns.count >= 2 else { return false }
        optionButtons = btns
        return true
    }
    if frontmostBundle() != focusBefore { stolen = true }

    guard !optionButtons.isEmpty else {
        _ = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc_close_model_popover")
        logErr("model_switch_skipped reason=popover_not_opened")
        return (targetTier, prevName, "skipped:popover_not_opened", downgraded)
    }

    // 提取每项末尾代号（如 "日常帮助、氦" -> "氦"），供 AXPress 失败时快捷键兜底精确校验
    let knownNames: [String] = optionButtons.map { btn in
        let d = axString(btn, kAXDescriptionAttribute)
        if let sep = d.lastIndex(of: "、") {
            return String(d[d.index(after: sep)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return d.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    guard targetIdx < optionButtons.count else {
        _ = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc_close_model_popover")
        logErr("model_switch_skipped reason=option_index_out_of_range idx=\(targetIdx) count=\(optionButtons.count)")
        return (targetTier, prevName, "skipped:index_out_of_range", downgraded)
    }

    let optEl = optionButtons[targetIdx]
    let optDesc = axString(optEl, kAXDescriptionAttribute)
    let isSelected = axBool(optEl, kAXSelectedAttribute)
    if isSelected {
        _ = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc_model_already_selected")
        logErr("model_already_selected tier=\(targetTier) idx=\(targetIdx) opt=\"\(optDesc)\"")
        return (targetTier, prevName, "already_selected", downgraded)
    }

    let optErr = AXUIElementPerformAction(optEl, kAXPressAction as CFString)
    logErr("model_option_press tier=\(targetTier) idx=\(targetIdx) opt=\"\(optDesc)\" err=\(axErrorName(optErr))")
    if optErr != .success {
        _ = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc_model_press_failed")
        let fb = fallbackCycleModelByShortcut(targetTier: targetTier, knownNames: knownNames, pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        return (targetTier, fb.name.isEmpty ? prevName : fb.name, fb.ok ? fb.method : "skipped:option_press_failed", downgraded)
    }

    var afterName = prevName
    let changed = pollCondition(attempts: 8, interval: 0.15) {
        if hasModalSheetOrDialog(appEl: appEl) { return false }
        guard let wAfter = getMainWindow(appEl: appEl),
              let btnAfter = findModelSelectorButton(win: wAfter) else { return false }
        let cur = currentModelName(from: btnAfter.desc)
        if !cur.isEmpty && cur != prevName {
            afterName = cur
            return true
        }
        return false
    }
    if hasModalSheetOrDialog(appEl: appEl) {
        logErr("model_switch_modal_detected tier=\(targetTier) aborting")
        return (targetTier, prevName, "failed:modal_detected", downgraded)
    }
    if frontmostBundle() != focusBefore { stolen = true }
    if !changed {
        let fb = fallbackCycleModelByShortcut(targetTier: targetTier, knownNames: knownNames, pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        if fb.ok {
            return (targetTier, fb.name, fb.method, downgraded)
        }
        logErr("model_switch_not_confirmed tier=\(targetTier) prev=\"\(prevName)\" opt=\"\(optDesc)\"")
        return (targetTier, afterName, "skipped:not_confirmed", downgraded)
    }
    logErr("model_switched tier=\(targetTier) from=\"\(prevName)\" to=\"\(afterName)\" downgraded=\(downgraded)")
    return (targetTier, afterName, "AXPress:\(targetIdx)", downgraded)
}

func isFolderAXMenu(_ menu: AXUIElement) -> Bool {
    let items = collectSubtreeFull(root: menu, scope: "menuCheck", maxDepth: 12, maxNodes: 800, timeoutSec: 3.0)
    return items.contains { n in
        if n.role == "AXMenuItem" && isAddNewFolderItem(n) { return true }
        if n.role == "AXTextField" {
            let p = axString(n.element, "AXPlaceholderValue")
            if p.contains("搜索文件夹") || p.contains("搜尋資料夾") || p.lowercased().contains("search folder") { return true }
        }
        return false
    }
}

struct NormalizedFolderTarget {
    let raw: String
    let std: String
    let real: String
    let acceptedPaths: Set<String>
    let base: String
    let realBase: String
}

struct FolderMenuEntry {
    let node: NodeRef
    let candidates: [String]
    let isSelected: Bool
    let displayPath: String
    let fingerprint: String
}

func normalizeFolderTargets(_ rawList: [String]) -> (ok: Bool, targets: [NormalizedFolderTarget], message: String) {
    var targets: [NormalizedFolderTarget] = []
    var seenReal = Set<String>()
    for raw in rawList {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else {
            return (false, [], "folder 必须为绝对路径: \(raw)")
        }
        let std = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let real = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
        if seenReal.contains(real) { continue }
        seenReal.insert(real)
        let accepted: Set<String> = [std, tildePath(for: std), real, tildePath(for: real)]
        let base = URL(fileURLWithPath: std).lastPathComponent
        let realBase = URL(fileURLWithPath: real).lastPathComponent
        targets.append(NormalizedFolderTarget(raw: trimmed, std: std, real: real, acceptedPaths: accepted, base: base, realBase: realBase))
    }
    guard !targets.isEmpty else {
        return (false, [], "至少需要提供一个有效 folder 路径")
    }
    return (true, targets, "")
}

func findFolderChipButton(in groupBtns: [NodeRef]) -> NodeRef? {
    return attachedChipNodes(in: groupBtns).first
}

func openFolderMenu(pid: pid_t, appEl: AXUIElement, focusBefore: String, stolen: inout Bool) -> (ok: Bool, menu: AXUIElement?, code: String, message: String) {
    guard let win = getMainWindow(appEl: appEl) else {
        return (false, nil, "no_window", "未找到 Gemini 窗口")
    }
    let nodes = collectNodes(root: win, scope: "openFolder")
    let existingMenus = nodes.filter { $0.role == "AXMenu" }
    if let hit = existingMenus.first(where: { isFolderAXMenu($0.element) }) {
        return (true, hit.element, "", "")
    }
    if !existingMenus.isEmpty {
        logErr("unrelated_menu_open count=\(existingMenus.count) sending_esc")
        let escOk = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc_unrelated_menu")
        let closed = escOk && pollCondition(attempts: 6, interval: 0.12) {
            guard let wChk = getMainWindow(appEl: appEl) else { return true }
            return !collectNodes(root: wChk, scope: "waitUnrelatedClosed").contains(where: { $0.role == "AXMenu" })
        }
        if !closed {
            logErr("unrelated_menu_close_failed escOk=\(escOk)")
        }
        if frontmostBundle() != focusBefore { stolen = true }
    }

    guard let wNow = getMainWindow(appEl: appEl) else {
        return (false, nil, "no_window", "未找到 Gemini 窗口")
    }
    let nNow = collectNodes(root: wNow, scope: "folderBtn")
    if let existing = nNow.filter({ $0.role == "AXMenu" }).first(where: { isFolderAXMenu($0.element) }) {
        return (true, existing.element, "", "")
    }
    let groupBtns = findInputGroupButtons(win: wNow, existingNodes: nNow)
    // 未挂载时点「文件夹」按钮；已挂载（单/折叠芯片）时点芯片按钮也会打开同一多选 AXMenu
    guard let triggerBtn = groupBtns.first(where: isFolderButton) ?? findFolderChipButton(in: groupBtns) ?? nNow.first(where: isFolderButton) else {
        return (false, nil, "folder_btn_not_found", "任务模式下未找到「文件夹」按钮或已挂载芯片按钮")
    }
    let err = AXUIElementPerformAction(triggerBtn.element, kAXPressAction as CFString)
    logErr("folder_menu_trigger desc=\"\(triggerBtn.desc)\" path=\(triggerBtn.path) err=\(axErrorName(err))")
    var menuEl: AXUIElement? = nil
    _ = pollCondition(attempts: 8, interval: 0.15) {
        guard let w2 = getMainWindow(appEl: appEl) else { return false }
        let menus = collectNodes(root: w2, scope: "waitMenu").filter { $0.role == "AXMenu" }
        if let m = menus.first(where: { isFolderAXMenu($0.element) }) {
            menuEl = m.element
            return true
        }
        return false
    }
    if frontmostBundle() != focusBefore { stolen = true }
    guard let menu = menuEl else {
        logErr("folder_menu_not_opened trigger=\"\(triggerBtn.desc)\"")
        return (false, nil, "folder_menu_not_opened", "点击「文件夹」/芯片按钮后未检测到文件夹 AXMenu")
    }
    return (true, menu, "", "")
}

func closeFolderMenuIfOpen(pid: pid_t, appEl: AXUIElement, focusBefore: String, stolen: inout Bool) {
    guard let w = getMainWindow(appEl: appEl) else { return }
    if collectNodes(root: w, scope: "closeMenuCheck").contains(where: { $0.role == "AXMenu" }) {
        let escOk = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc_close_folder_menu")
        let closed = escOk && pollCondition(attempts: 5, interval: 0.12) {
            guard let w2 = getMainWindow(appEl: appEl) else { return true }
            return !collectNodes(root: w2, scope: "waitMenuClosed").contains(where: { $0.role == "AXMenu" })
        }
        if !closed {
            logErr("close_folder_menu_failed escOk=\(escOk)")
        }
        if frontmostBundle() != focusBefore { stolen = true }
    }
}

func readFolderMenuSnapshot(menu: AXUIElement) -> (entries: [FolderMenuEntry], seenPaths: [String], truncated: Bool) {
    let meta = collectSubtreeFullWithMeta(root: menu, scope: "folderMenu", maxDepth: 20, maxNodes: 1500, timeoutSec: 8.0)
    var entries: [FolderMenuEntry] = []
    var seenPaths: [String] = []
    for n in meta.nodes where n.role == "AXMenuItem" {
        if isAddNewFolderItem(n) { continue }
        let val = axString(n.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = n.desc.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let childTexts = collectStaticTexts(of: n.element)
        // 过滤无任何路径/名称的分隔线或搜索栏外层项
        if val.isEmpty && desc.isEmpty && title.isEmpty && childTexts.isEmpty { continue }
        var candidates: [String] = []
        if !val.isEmpty { candidates.append(val) }
        candidates.append(contentsOf: childTexts)
        if !desc.isEmpty { candidates.append(desc) }
        if !title.isEmpty { candidates.append(title) }
        let display: String
        if !val.isEmpty {
            display = title.isEmpty ? val : "\(title):\(val)"
        } else if !childTexts.isEmpty {
            display = childTexts.joined(separator: "|")
        } else if !desc.isEmpty || !title.isEmpty {
            display = [title, desc].filter { !$0.isEmpty }.joined(separator: "|")
        } else {
            display = ""
        }
        if !display.isEmpty {
            seenPaths.append(display)
        }
        let fingerprintParts = [val, desc, title, childTexts.joined(separator: "\u{1F}")]
        let fingerprint = fingerprintParts.allSatisfy { $0.isEmpty } ? "" : fingerprintParts.joined(separator: "\u{1E}")
        let isSelected = axBool(n.element, kAXSelectedAttribute)
        entries.append(FolderMenuEntry(node: n, candidates: candidates, isSelected: isSelected, displayPath: display, fingerprint: fingerprint))
    }
    return (entries, seenPaths, meta.truncated)
}

func findEntryMatching(_ target: NormalizedFolderTarget, in entries: [FolderMenuEntry]) -> FolderMenuEntry? {
    return entries.first(where: { entry in
        entry.candidates.contains(where: { !$0.contains("…") && target.acceptedPaths.contains($0) })
    })
}

func entryMatchesAnyTarget(_ entry: FolderMenuEntry, targets: [NormalizedFolderTarget]) -> Bool {
    return targets.contains(where: { t in
        entry.candidates.contains(where: { !$0.contains("…") && t.acceptedPaths.contains($0) })
    })
}

func chipsMatchTargets(chips: [String], targets: [NormalizedFolderTarget]) -> Bool {
    guard !chips.isEmpty else { return false }
    let allowedBases = Set(targets.flatMap { [$0.base, $0.realBase] })
    if targets.count == 1 {
        return chips.count == 1 && allowedBases.contains(chips[0])
    }
    // 实测 Gemini 多选时折叠为单个按钮 "<目录名> +<N-1>"
    if chips.count == 1 {
        let label = chips[0]
        // 若单芯片本身精确等于某个期望目录名（如同时期望 "a" 和 "a +1" 却只挂了后者），不能误判为折叠多选
        if !allowedBases.contains(label),
           let range = label.range(of: " +", options: .backwards) {
            let head = String(label[..<range.lowerBound])
            let tail = String(label[range.upperBound...])
            let isPureDigits = !tail.isEmpty && tail.allSatisfy { $0.isASCII && $0.isNumber }
            if isPureDigits, let extra = Int(tail), extra == targets.count - 1, allowedBases.contains(head) {
                return true
            }
        }
    }
    // 兼容若后续版本改为平铺多芯片：按 target 逐一消费，防止 ["foo", "foo"] 假阳性
    if chips.count == targets.count {
        var remaining = targets
        for chip in chips {
            guard let idx = remaining.firstIndex(where: { chip == $0.base || chip == $0.realBase }) else {
                return false
            }
            remaining.remove(at: idx)
        }
        return remaining.isEmpty
    }
    return false
}

func removeAllChips(appEl: AXUIElement, focusBefore: String, stolen: inout Bool) -> (ok: Bool, code: String, message: String, extra: [String: Any]) {
    var removedCount = 0
    for attempt in 0..<10 {
        guard let win = getMainWindow(appEl: appEl) else {
            return (false, "no_window", "未找到 Gemini 窗口", [:])
        }
        let gBtns = findInputGroupButtons(win: win)
        let chips = attachedChips(in: gBtns)
        if chips.isEmpty && !gBtns.contains(where: isRemoveButton) {
            break
        }
        guard let rem = gBtns.first(where: isRemoveButton) else {
            return (false, "remove_chip_failed", "存在残留芯片 [\(chips.joined(separator: ","))] 但未找到移除按钮", ["attachedFolders": chips])
        }
        let err = AXUIElementPerformAction(rem.element, kAXPressAction as CFString)
        logErr("remove_existing_chip chips=[\(chips.joined(separator: ","))] err=\(axErrorName(err)) attempt=\(attempt)")
        Thread.sleep(forTimeInterval: 0.45)
        if frontmostBundle() != focusBefore { stolen = true }
        if err != .success {
            return (false, "remove_chip_failed", "移除已有文件夹芯片失败: \(axErrorName(err))", ["attachedFolders": chips])
        }
        removedCount += 1
    }
    guard let wCheck = getMainWindow(appEl: appEl) else {
        return (false, "no_window", "移除芯片后未找到 Gemini 窗口", [:])
    }
    let gBtns = findInputGroupButtons(win: wCheck)
    let remain = attachedChips(in: gBtns)
    if !remain.isEmpty || gBtns.contains(where: isRemoveButton) {
        return (false, "remove_chip_failed", "移除 \(removedCount) 次后仍有残留芯片: [\(remain.joined(separator: ","))]", ["attachedFolders": remain])
    }
    return (true, "", "", [:])
}

func ensureFoldersAttached(pid: pid_t, appEl: AXUIElement, targetsRaw: [String], focusBefore: String, stolen: inout Bool) -> (ok: Bool, method: String, code: String, message: String, extra: [String: Any]) {
    let norm = normalizeFolderTargets(targetsRaw)
    guard norm.ok else {
        return (false, "none", "invalid_folder", norm.message, [:])
    }
    let targets = norm.targets
    let targetPaths = targets.map { $0.std }

    // 1. 先打开菜单做全量授权校验：任一目录未授权则直接关闭菜单返回，绝不动已有挂载
    let opened0 = openFolderMenu(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
    guard opened0.ok, let menu0 = opened0.menu else {
        return (false, "none", opened0.code, opened0.message, [:])
    }
    var snap = readFolderMenuSnapshot(menu: menu0)
    if snap.truncated {
        closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        logErr("folder_menu_truncated stage=preflight seenCount=\(snap.seenPaths.count)")
        return (false, "none", "folder_menu_truncated", "读取文件夹菜单时发生截断或超时，已中止以避免误判授权状态", ["requestedFolders": targetPaths, "seenCount": snap.seenPaths.count])
    }
    var missingTargets: [NormalizedFolderTarget] = []
    for t in targets {
        if findEntryMatching(t, in: snap.entries) == nil {
            missingTargets.append(t)
        }
    }
    if !missingTargets.isEmpty {
        closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        let missingAbs = missingTargets.map { $0.std }
        let first = missingTargets[0]
        return (
            false,
            "none",
            "folder_not_authorized",
            "以下目标文件夹未在 Gemini 预授权列表中，已按 Esc 关闭菜单。请手动在任务模式「文件夹 → 添加新文件夹…」中依次授权：\(missingAbs.joined(separator: ", "))",
            [
                "targetAbs": first.std,
                "targetReal": first.real,
                "targetTilde": tildePath(for: first.std),
                "missingFolders": missingAbs,
                "authorizedFolders": snap.seenPaths
            ]
        )
    }

    var keptCount = 0
    var removedExtras = 0
    var addedTargets: [String] = []
    var usedClearFallback = false

    // 2. 只移除不在期望集合里的已选菜单项（优先逐项 toggle 取消，避免误删期望项）
    let initialExtras = snap.entries.filter { $0.isSelected && !entryMatchesAnyTarget($0, targets: targets) }
    keptCount = snap.entries.filter { $0.isSelected && entryMatchesAnyTarget($0, targets: targets) }.count
    if !initialExtras.isEmpty {
        var guardLoop = 0
        var hitCap = true
        while guardLoop < 20 {
            guardLoop += 1
            let mOpen = openFolderMenu(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            guard mOpen.ok, let menuCur = mOpen.menu else {
                return (false, "menu_select", mOpen.code, mOpen.message, ["requestedFolders": targetPaths])
            }
            snap = readFolderMenuSnapshot(menu: menuCur)
            if snap.truncated {
                closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
                logErr("folder_menu_truncated stage=unselect seenCount=\(snap.seenPaths.count)")
                return (false, "menu_select", "folder_menu_truncated", "取消多余文件夹时菜单遍历被截断", ["requestedFolders": targetPaths])
            }
            guard let extraEntry = snap.entries.first(where: { $0.isSelected && !entryMatchesAnyTarget($0, targets: targets) }) else {
                hitCap = false
                break
            }
            if extraEntry.fingerprint.isEmpty {
                logErr("folder_menu_unselect_unsupported reason=empty_fingerprint fallback=remove_all")
                usedClearFallback = true
                hitCap = false
                break
            }
            let actions = axActions(extraEntry.node.element)
            if !actions.contains(kAXPressAction) {
                logErr("folder_menu_unselect_unsupported reason=no_axpress item=\(extraEntry.displayPath)")
                usedClearFallback = true
                hitCap = false
                break
            }
            let pressErr = AXUIElementPerformAction(extraEntry.node.element, kAXPressAction as CFString)
            logErr("folder_unselect_press item=\(extraEntry.displayPath) err=\(axErrorName(pressErr))")
            Thread.sleep(forTimeInterval: 0.35)
            if frontmostBundle() != focusBefore { stolen = true }

            let recheckOpen = openFolderMenu(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            guard recheckOpen.ok, let menuAfter = recheckOpen.menu else {
                logErr("folder_menu_unselect_unsupported reason=reopen_failed code=\(recheckOpen.code)")
                usedClearFallback = true
                hitCap = false
                break
            }
            snap = readFolderMenuSnapshot(menu: menuAfter)
            if snap.truncated {
                closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
                logErr("folder_menu_truncated stage=unselect_recheck seenCount=\(snap.seenPaths.count)")
                return (false, "menu_select", "folder_menu_truncated", "复检取消结果时菜单遍历被截断", ["requestedFolders": targetPaths])
            }
            let stillSelected = snap.entries.contains(where: { $0.isSelected && !$0.fingerprint.isEmpty && $0.fingerprint == extraEntry.fingerprint })
            if stillSelected {
                // AXPress 对已选项未取消勾选，退回点击「移除」清空重挂
                logErr("folder_menu_unselect_unsupported reason=still_selected item=\(extraEntry.displayPath) fallback=remove_all")
                usedClearFallback = true
                hitCap = false
                break
            }
            removedExtras += 1
        }
        if hitCap && !usedClearFallback {
            logErr("folder_menu_unselect_guard_cap limit=20 fallback=remove_all")
            usedClearFallback = true
        }
    }

    if usedClearFallback {
        closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        let cleared = removeAllChips(appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        if !cleared.ok {
            return (false, "remove_failed", cleared.code, cleared.message, cleared.extra)
        }
        keptCount = 0
        snap = (entries: [], seenPaths: snap.seenPaths, truncated: false)
    }

    // 3. 逐个选中尚未挂载的期望目录
    for t in targets {
        let mOpen = openFolderMenu(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        guard mOpen.ok, let menuCur = mOpen.menu else {
            return (false, "menu_select", mOpen.code, mOpen.message, ["targetAbs": t.std, "requestedFolders": targetPaths])
        }
        snap = readFolderMenuSnapshot(menu: menuCur)
        if snap.truncated {
            closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            logErr("folder_menu_truncated stage=select target=\(t.std)")
            return (false, "menu_select", "folder_menu_truncated", "挂载目标目录时菜单遍历被截断: \(t.std)", ["targetAbs": t.std, "requestedFolders": targetPaths])
        }
        guard let hit = findEntryMatching(t, in: snap.entries) else {
            closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            return (false, "none", "folder_not_authorized", "菜单刷新后未找到目标文件夹: \(t.std)", ["targetAbs": t.std, "authorizedFolders": snap.seenPaths])
        }
        if hit.isSelected {
            logErr("folder_already_selected path=\(t.std)")
            continue
        }
        let actions = axActions(hit.node.element)
        guard actions.contains(kAXPressAction) else {
            closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            return (false, "none", "folder_press_unsupported", "菜单项不支持 AXPress: \(actions)", ["path": hit.node.path, "targetAbs": t.std])
        }
        let pressErr = AXUIElementPerformAction(hit.node.element, kAXPressAction as CFString)
        logErr("folder_select_press target=\(t.std) matched=\(hit.displayPath) err=\(axErrorName(pressErr))")
        if frontmostBundle() != focusBefore { stolen = true }
        if pressErr != .success {
            closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            return (false, "menu_select", "folder_select_failed", "选中文件夹菜单项失败: \(axErrorName(pressErr))", ["targetAbs": t.std, "matchedPath": hit.displayPath])
        }
        addedTargets.append(t.std)
        Thread.sleep(forTimeInterval: 0.35)
    }

    // 4. 关闭前/重开只读校验全部期望项均已勾选且无多余项（短轮询容忍 AXSelected 刷新滞后）
    var unselectedTargets: [NormalizedFolderTarget] = []
    var unexpectedSelected: [String] = []
    var verifyTruncated = false
    let verifyOk = pollCondition(attempts: 4, interval: 0.2) {
        let verifyOpen = openFolderMenu(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
        guard verifyOpen.ok, let verifyMenu = verifyOpen.menu else { return false }
        let finalSnap = readFolderMenuSnapshot(menu: verifyMenu)
        if finalSnap.truncated {
            verifyTruncated = true
            return true
        }
        unselectedTargets = targets.filter { t in
            !(findEntryMatching(t, in: finalSnap.entries)?.isSelected ?? false)
        }
        unexpectedSelected = finalSnap.entries.filter { $0.isSelected && !entryMatchesAnyTarget($0, targets: targets) }.map { $0.displayPath }
        return unselectedTargets.isEmpty && unexpectedSelected.isEmpty
    }
    closeFolderMenuIfOpen(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)

    if verifyTruncated {
        logErr("folder_menu_truncated stage=verify requested=\(targetPaths.count)")
        return (false, "menu_select", "folder_menu_truncated", "挂载后复检菜单时遍历被截断", ["requestedFolders": targetPaths])
    }
    if !verifyOk || !unselectedTargets.isEmpty || !unexpectedSelected.isEmpty {
        logErr("folder_verify_mismatch unselected=\(unselectedTargets.map { $0.std }) unexpected=\(unexpectedSelected)")
        return (
            false,
            "menu_select",
            "folder_chip_missing",
            "文件夹挂载校验不一致：未选中=\(unselectedTargets.map { $0.std }), 多余已选=\(unexpectedSelected)",
            [
                "unselectedFolders": unselectedTargets.map { $0.std },
                "unexpectedFolders": unexpectedSelected,
                "requestedFolders": targetPaths
            ]
        )
    }

    var chipsAfter: [String] = []
    let chipOk = pollCondition(attempts: 8, interval: 0.2) {
        guard let wAfter = getMainWindow(appEl: appEl) else { return false }
        chipsAfter = attachedChips(in: findInputGroupButtons(win: wAfter))
        return chipsMatchTargets(chips: chipsAfter, targets: targets)
    }
    if frontmostBundle() != focusBefore { stolen = true }
    if !chipOk {
        return (
            false,
            "menu_select",
            "folder_chip_missing",
            "已校验菜单勾选但输入区芯片不匹配: chips=[\(chipsAfter.joined(separator: ","))] expectedCount=\(targets.count)",
            ["attachedFolders": chipsAfter, "mountedFolders": targetPaths]
        )
    }

    let method = "menu_sync:kept=\(keptCount),added=\(addedTargets.count),removed=\(removedExtras)\(usedClearFallback ? ",fallback_clear" : "")"
    return (
        true,
        method,
        "",
        "",
        [
            "attachedFolders": chipsAfter,
            "mountedFolders": targetPaths,
            "folderCount": targetPaths.count
        ]
    )
}

func writeAndSendPrompt(appEl: AXUIElement, taskId: String, promptText: String, focusBefore: String, stolen: inout Bool) -> (ok: Bool, code: String, message: String, extra: [String: Any]) {
    guard let win = getMainWindow(appEl: appEl) else {
        return (false, "no_window", "发送前未找到窗口", [:])
    }
    let nodes = collectNodes(root: win, scope: "writePrompt")
    guard let inputNode = findComposerInput(nodes: nodes) else {
        return (false, "input_not_found", "未找到可写聊天输入框", [:])
    }

    let useTaskToken = promptText.contains(taskId)
    let verifyMatch: (String) -> Bool = { text in
        useTaskToken ? text.contains(taskId) : hasLeadingSuffixMatch(in: text, expected: promptText)
    }

    var writeMethod = "none"
    var wroteOK = false
    if axSettable(inputNode.element, kAXValueAttribute) {
        let err = AXUIElementSetAttributeValue(inputNode.element, kAXValueAttribute as CFString, promptText as CFTypeRef)
        let (readback, rbErr) = axStringResult(inputNode.element, kAXValueAttribute)
        logErr("set_value err=\(axErrorName(err)) rbErr=\(axErrorName(rbErr)) readback_len=\(readback.count) verified=\(verifyMatch(readback))")
        if err == .success && rbErr == .success && verifyMatch(readback) {
            writeMethod = "AXValue"
            wroteOK = true
        }
    }
    if !wroteOK && axSettable(inputNode.element, kAXSelectedTextAttribute) {
        let err = AXUIElementSetAttributeValue(inputNode.element, kAXSelectedTextAttribute as CFString, promptText as CFTypeRef)
        let (readback, rbErr) = axStringResult(inputNode.element, kAXValueAttribute)
        logErr("set_selected_text err=\(axErrorName(err)) rbErr=\(axErrorName(rbErr)) readback_len=\(readback.count) verified=\(verifyMatch(readback))")
        if err == .success && rbErr == .success && verifyMatch(readback) {
            writeMethod = "AXSelectedText"
            wroteOK = true
        }
    }
    if !wroteOK {
        return (false, "input_write_failed", "输入框写入或读回校验失败 path=\(inputNode.path)", [:])
    }

    // 优先在输入区按钮组内寻找 send_button，未命中再兜底全窗且优先 identifier 匹配
    var sendBtnHit: NodeRef? = nil
    for _ in 0..<10 {
        guard let wNow = getMainWindow(appEl: appEl) else { break }
        let nodesAfter = collectNodes(root: wNow, scope: "findSend")
        let groupBtns = findInputGroupButtons(win: wNow, existingNodes: nodesAfter)
        if let sb = groupBtns.first(where: { sendIdKeywords.contains($0.ident) }) ?? groupBtns.first(where: isSendButton) {
            sendBtnHit = sb
            break
        }
        if let sbGlobal = nodesAfter.first(where: { $0.role == "AXButton" && sendIdKeywords.contains($0.ident) }) {
            sendBtnHit = sbGlobal
            break
        }
        Thread.sleep(forTimeInterval: 0.2)
    }

    guard let sendBtn = sendBtnHit else {
        logErr("send_button_not_found input_path=\(inputNode.path)")
        return (false, "send_failed", "写入后未检测到发送按钮 send_button（已放弃盲发 AXConfirm）", ["writeMethod": writeMethod])
    }
    let sendErr = AXUIElementPerformAction(sendBtn.element, kAXPressAction as CFString)
    logErr("send_press path=\(sendBtn.path) id=\(sendBtn.ident) err=\(axErrorName(sendErr))")
    let sendMethod = "AXPress:\(sendBtn.ident.isEmpty ? sendBtn.path : sendBtn.ident)"
    if sendErr != .success {
        return (false, "send_failed", "点击发送按钮失败: \(axErrorName(sendErr))", ["writeMethod": writeMethod, "sendMethod": sendMethod])
    }

    Thread.sleep(forTimeInterval: 1.0)
    if frontmostBundle() != focusBefore { stolen = true }

    // 重新获取窗口与输入框校验是否已清空（防止旧元素 .invalidUIElement 被误判为已清空）
    var cleared = false
    var postBusy = false
    if let wPost = getMainWindow(appEl: appEl) {
        let postNodes = collectNodes(root: wPost, scope: "postSend")
        postBusy = isWindowBusy(win: wPost, nodes: postNodes)
        if let curInput = findComposerInput(nodes: postNodes) {
            let (rb, rbErr) = axStringResult(curInput.element, kAXValueAttribute)
            if rbErr == .success {
                cleared = !verifyMatch(rb)
            } else {
                logErr("post_send_readback_err=\(axErrorName(rbErr))")
            }
        } else {
            logErr("post_send_composer_missing")
        }
    }

    return (true, "", "", [
        "writeMethod": writeMethod,
        "sendMethod": sendMethod,
        "inputCleared": cleared,
        "busyAfter": postBusy
    ])
}

func normalizeConvId(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("sidebar.conversation.") {
        return String(trimmed.dropFirst("sidebar.conversation.".count))
    }
    return trimmed
}

struct ConvSwitchResult {
    let ok: Bool
    let method: String
    let convId: String
    let rawDesc: String
    let cleanTitle: String
    let code: String
    let message: String
    let extra: [String: Any]
}

func switchToConversation(
    convIdRaw: String,
    appEl: AXUIElement,
    win0: AXUIElement,
    focusBefore: String,
    stolen: inout Bool,
    rejectIfForeignBusy: Bool = false,
    logPrefix: String = "switch"
) -> ConvSwitchResult {
    let convId = normalizeConvId(convIdRaw)
    guard !convId.isEmpty else {
        return ConvSwitchResult(ok: false, method: "", convId: "", rawDesc: "", cleanTitle: "", code: "invalid_args", message: "conversation-id 为空", extra: [:])
    }

    let convs = listSidebarItems(win: win0, maxConvs: 80, maxNotebooks: 0).convs
    guard let targetConv = convs.first(where: { $0.id == convId }) else {
        return ConvSwitchResult(
            ok: false,
            method: "",
            convId: convId,
            rawDesc: "",
            cleanTitle: "",
            code: "conversation_not_found",
            message: "侧边栏中未找到对话 \(convId)。请确认该对话未被删除或折叠在列表底部。",
            extra: ["visibleConversations": convs.prefix(15).map(convSummary)]
        )
    }

    let curTitle = stripWindowTitlePrefix(axString(win0, kAXTitleAttribute))
    let targetCleanDesc = stripPinnedSuffix(targetConv.desc)
    guard !targetCleanDesc.isEmpty else {
        return ConvSwitchResult(
            ok: false,
            method: "",
            convId: convId,
            rawDesc: targetConv.desc,
            cleanTitle: "",
            code: "conversation_select_failed",
            message: "对话 \(convId) 标题为空，拒绝盲切以防误读/误发。",
            extra: [:]
        )
    }

    let win0Nodes = collectNodes(root: win0, scope: "\(logPrefix)Composer")
    let hasComposerNow = findComposerInput(nodes: win0Nodes) != nil
    if hasComposerNow && curTitle == targetCleanDesc {
        logErr("\(logPrefix)_conv=already_selected id=\(convId) title=\"\(curTitle)\"")
        return ConvSwitchResult(ok: true, method: "already_selected", convId: convId, rawDesc: targetConv.desc, cleanTitle: targetCleanDesc, code: "", message: "", extra: [:])
    }

    if rejectIfForeignBusy, isWindowBusy(win: win0, nodes: win0Nodes),
       let busyBtn = win0Nodes.first(where: isBusyButton) {
        logErr("\(logPrefix)_abort_foreign_busy target=\(convId) cur_title=\"\(curTitle)\" busy_btn=\"\(busyBtn.desc)\"")
        return ConvSwitchResult(
            ok: false,
            method: "",
            convId: convId,
            rawDesc: targetConv.desc,
            cleanTitle: targetCleanDesc,
            code: "gemini_busy",
            message: "当前窗口（\(curTitle)）仍在生成回答，拒绝抢切到 \(convId)。",
            extra: ["busyButton": busyBtn.desc, "currentWindowTitle": curTitle]
        )
    }

    var switched = false
    var selectMethod = ""
    if !hasComposerNow {
        logErr("\(logPrefix)_no_composer_on_current_page win_title=\"\(curTitle)\" forcing_switch=true")
    }
    let pressErr = AXUIElementPerformAction(targetConv.element, kAXPressAction as CFString)
    logErr("\(logPrefix)_select_conv_press id=\(convId) err=\(axErrorName(pressErr))")
    if pressErr == .success {
        let ok = pollCondition(attempts: 8, interval: 0.2) {
            guard let wChk = getMainWindow(appEl: appEl) else { return false }
            let tChk = stripWindowTitlePrefix(axString(wChk, kAXTitleAttribute))
            let cChk = findComposerInput(nodes: collectNodes(root: wChk, scope: "\(logPrefix)Chk")) != nil
            return cChk && tChk == targetCleanDesc
        }
        if ok {
            selectMethod = "AXPress"
            switched = true
        } else {
            logErr("\(logPrefix)_press_post_check_failed cur=\(getMainWindow(appEl: appEl).map { axString($0, kAXTitleAttribute) } ?? "") expected=\(targetCleanDesc)")
        }
    }
    if !switched,
       let cell = axAttr(targetConv.element, kAXParentAttribute), CFGetTypeID(cell) == AXUIElementGetTypeID(),
       let row = axAttr(cell as! AXUIElement, kAXParentAttribute), CFGetTypeID(row) == AXUIElementGetTypeID() {
        let rowEl = row as! AXUIElement
        if axSettable(rowEl, kAXSelectedAttribute) {
            let selErr = AXUIElementSetAttributeValue(rowEl, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            logErr("\(logPrefix)_select_conv_row_selected id=\(convId) err=\(axErrorName(selErr))")
            let ok = selErr == .success && pollCondition(attempts: 10, interval: 0.2) {
                guard let wChk = getMainWindow(appEl: appEl) else { return false }
                let tChk = stripWindowTitlePrefix(axString(wChk, kAXTitleAttribute))
                let cChk = findComposerInput(nodes: collectNodes(root: wChk, scope: "\(logPrefix)RowChk")) != nil
                return cChk && tChk == targetCleanDesc
            }
            if ok {
                selectMethod = "AXRow.AXSelected"
                switched = true
            } else {
                logErr("\(logPrefix)_row_post_check_failed cur=\(getMainWindow(appEl: appEl).map { axString($0, kAXTitleAttribute) } ?? "") expected=\(targetCleanDesc)")
            }
        }
    }
    if frontmostBundle() != focusBefore { stolen = true }
    if !switched {
        let afterTitle = getMainWindow(appEl: appEl).map { axString($0, kAXTitleAttribute) } ?? ""
        return ConvSwitchResult(
            ok: false,
            method: "",
            convId: convId,
            rawDesc: targetConv.desc,
            cleanTitle: targetCleanDesc,
            code: "conversation_select_failed",
            message: "切换到对话 \(convId) 失败（当前窗口标题: \(afterTitle)，期望精确匹配: \(targetCleanDesc) 且存在聊天输入框）。",
            extra: ["currentWindowTitle": afterTitle]
        )
    }
    return ConvSwitchResult(ok: true, method: selectMethod, convId: convId, rawDesc: targetConv.desc, cleanTitle: targetCleanDesc, code: "", message: "", extra: [:])
}

struct NotebookSwitchResult {
    let ok: Bool
    let method: String
    let id: String
    let desc: String
    let code: String
    let message: String
    let extra: [String: Any]
}

func switchToNotebook(
    query: String,
    notebooks: [ConvItem],
    appEl: AXUIElement,
    win0: AXUIElement,
    focusBefore: String,
    stolen: inout Bool,
    rejectIfForeignBusy: Bool = false,
    logPrefix: String = "notebook"
) -> NotebookSwitchResult {
    guard let targetNb = notebooks.first(where: { $0.id == query || $0.id == "notebooks/\(query)" })
            ?? notebooks.first(where: { $0.desc.trimmingCharacters(in: .whitespacesAndNewlines) == query }) else {
        return NotebookSwitchResult(
            ok: false,
            method: "",
            id: "",
            desc: "",
            code: "notebook_not_found",
            message: "侧边栏中未找到笔记本: \(query)",
            extra: ["notebooks": notebooks.map { ["id": $0.id, "desc": $0.desc] }]
        )
    }
    let nbClean = targetNb.desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let prevTitle = axString(win0, kAXTitleAttribute)
    let curCleanTitle = stripWindowTitlePrefix(prevTitle)
    let win0Nodes = collectNodes(root: win0, scope: "\(logPrefix)Init")
    let hasComposer0 = findComposerInput(nodes: win0Nodes) != nil
    let hasHeading0 = !nbClean.isEmpty && win0Nodes.contains(where: { $0.role == "AXHeading" && $0.desc.trimmingCharacters(in: .whitespacesAndNewlines) == nbClean })
    let hasSource0 = win0Nodes.contains(where: { $0.role == "AXButton" && ($0.desc.contains("来源") || $0.desc.lowercased().contains("source")) })
    if hasComposer0 && (hasHeading0 || (!nbClean.isEmpty && hasSource0 && curCleanTitle == nbClean)) {
        logErr("\(logPrefix)=already_selected id=\(targetNb.id) desc=\"\(nbClean)\"")
        return NotebookSwitchResult(ok: true, method: "already_selected", id: targetNb.id, desc: targetNb.desc, code: "", message: "", extra: [:])
    }

    if rejectIfForeignBusy, isWindowBusy(win: win0, nodes: win0Nodes),
       let busyBtn = win0Nodes.first(where: isBusyButton) {
        logErr("\(logPrefix)_abort_foreign_busy target=\(targetNb.id) cur_title=\"\(curCleanTitle)\" busy_btn=\"\(busyBtn.desc)\"")
        return NotebookSwitchResult(
            ok: false,
            method: "",
            id: targetNb.id,
            desc: targetNb.desc,
            code: "gemini_busy",
            message: "当前窗口（\(curCleanTitle)）仍在生成回答，拒绝抢切到笔记本 \(targetNb.id)。",
            extra: ["busyButton": busyBtn.desc, "currentWindowTitle": curCleanTitle]
        )
    }

    var switched = false
    var modeMethod = ""
    let pe = AXUIElementPerformAction(targetNb.element, kAXPressAction as CFString)
    logErr("\(logPrefix)_press id=\(targetNb.id) err=\(axErrorName(pe))")
    if pe == .success {
        modeMethod = "AXPress"
        switched = true
    } else if let cell = axAttr(targetNb.element, kAXParentAttribute), CFGetTypeID(cell) == AXUIElementGetTypeID(),
              let row = axAttr(cell as! AXUIElement, kAXParentAttribute), CFGetTypeID(row) == AXUIElementGetTypeID(),
              axSettable(row as! AXUIElement, kAXSelectedAttribute) {
        let se = AXUIElementSetAttributeValue(row as! AXUIElement, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        logErr("\(logPrefix)_row_selected id=\(targetNb.id) err=\(axErrorName(se))")
        if se == .success {
            modeMethod = "AXRow.AXSelected"
            switched = true
        }
    }
    let opened = switched && pollCondition(attempts: 10, interval: 0.25) {
        guard let wNb = getMainWindow(appEl: appEl) else { return false }
        let nNb = collectNodes(root: wNb, scope: "\(logPrefix)Check")
        guard findComposerInput(nodes: nNb) != nil else { return false }
        let hasNbHeading = !nbClean.isEmpty && nNb.contains(where: { $0.role == "AXHeading" && $0.desc.trimmingCharacters(in: .whitespacesAndNewlines) == nbClean })
        let hasSourceBtn = nNb.contains(where: { $0.role == "AXButton" && ($0.desc.contains("来源") || $0.desc.lowercased().contains("source")) })
        let curT = axString(wNb, kAXTitleAttribute)
        return hasNbHeading || (hasSourceBtn && curT != prevTitle)
    }
    if frontmostBundle() != focusBefore { stolen = true }
    guard opened else {
        return NotebookSwitchResult(
            ok: false,
            method: "",
            id: targetNb.id,
            desc: targetNb.desc,
            code: "notebook_open_failed",
            message: "无法打开笔记本 \(targetNb.desc) (\(targetNb.id)) 或未校验到笔记本标题/来源按钮",
            extra: [:]
        )
    }
    return NotebookSwitchResult(ok: true, method: modeMethod, id: targetNb.id, desc: targetNb.desc, code: "", message: "", extra: [:])
}

func resolveTargetWindow(
    flags: [String: String],
    appEl: AXUIElement,
    win0: AXUIElement,
    focusBefore: String,
    stolen: inout Bool,
    logPrefix: String
) -> (ok: Bool, win: AXUIElement, meta: [String: Any]) {
    let reqConv = (flags["conversation-id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let reqNb = (flags["notebook"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !reqConv.isEmpty && !reqNb.isEmpty {
        emitJSON(["ok": false, "code": "invalid_args", "message": "不能同时指定 --conversation-id 与 --notebook"], exitCode: 64)
    }
    if !reqConv.isEmpty {
        let sw = switchToConversation(
            convIdRaw: reqConv,
            appEl: appEl,
            win0: win0,
            focusBefore: focusBefore,
            stolen: &stolen,
            rejectIfForeignBusy: true,
            logPrefix: logPrefix
        )
        if !sw.ok {
            var payload: [String: Any] = [
                "ok": false,
                "code": sw.code,
                "message": sw.message,
                "conversationId": sw.convId,
                "focusBefore": focusBefore,
                "focusAfter": frontmostBundle(),
                "stolen": stolen
            ]
            for (k, v) in sw.extra { payload[k] = v }
            emitJSON(payload, exitCode: sw.code == "gemini_busy" ? 3 : 11)
        }
        let targetWin = getMainWindow(appEl: appEl) ?? win0
        return (true, targetWin, [
            "switched": sw.method != "already_selected",
            "selectMethod": sw.method,
            "conversationId": sw.convId,
            "conversationTitle": sw.rawDesc,
            "stolen": stolen
        ])
    }
    if !reqNb.isEmpty {
        let notebooks = listSidebarItems(win: win0, maxConvs: 0, maxNotebooks: 40).notebooks
        let nbRes = switchToNotebook(
            query: reqNb,
            notebooks: notebooks,
            appEl: appEl,
            win0: win0,
            focusBefore: focusBefore,
            stolen: &stolen,
            rejectIfForeignBusy: true,
            logPrefix: "\(logPrefix)Nb"
        )
        if !nbRes.ok {
            var payload: [String: Any] = [
                "ok": false,
                "code": nbRes.code,
                "message": nbRes.message,
                "notebookQuery": reqNb,
                "focusBefore": focusBefore,
                "focusAfter": frontmostBundle(),
                "stolen": stolen
            ]
            for (k, v) in nbRes.extra { payload[k] = v }
            emitJSON(payload, exitCode: nbRes.code == "gemini_busy" ? 3 : 12)
        }
        let targetWin = getMainWindow(appEl: appEl) ?? win0
        return (true, targetWin, [
            "switched": nbRes.method != "already_selected",
            "selectMethod": nbRes.method,
            "notebook": ["id": nbRes.id, "desc": nbRes.desc],
            "stolen": stolen
        ])
    }
    return (true, win0, [:])
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
let (cmd, flags, multiFlags) = parseFlags(rawArgs)
currentCmd = cmd.isEmpty ? "help" : cmd

switch cmd {
case "status":
    let trusted = AXIsProcessTrusted()
    let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    guard trusted else {
        emitJSON([
            "ok": true,
            "axTrusted": false,
            "geminiRunning": runningApp != nil,
            "pid": runningApp?.processIdentifier as Any,
            "frontmost": frontmostBundle()
        ])
    }
    guard let gemini = runningApp else {
        emitJSON([
            "ok": true,
            "axTrusted": true,
            "geminiRunning": false,
            "frontmost": frontmostBundle()
        ])
    }
    let appEl = AXUIElementCreateApplication(gemini.processIdentifier)
    _ = AXUIElementSetMessagingTimeout(appEl, 2.5)
    guard let win = getMainWindow(appEl: appEl) else {
        emitJSON([
            "ok": true,
            "axTrusted": true,
            "geminiRunning": true,
            "pid": gemini.processIdentifier,
            "hasWindow": false,
            "frontmost": frontmostBundle()
        ])
    }
    let nodes = collectNodes(root: win, scope: "status")
    let groupBtns = findInputGroupButtons(win: win, existingNodes: nodes)
    let busyHit = nodes.first(where: isBusyButton)
    let busyNow = isWindowBusy(win: win, nodes: nodes)
    let sidebar = listSidebarItems(win: win, maxConvs: 30, maxNotebooks: 40)
    let chips = attachedChips(in: groupBtns)
    let modelBtnDesc = findModelSelectorButton(win: win, existingNodes: nodes)?.desc ?? ""
    emitJSON([
        "ok": true,
        "axTrusted": true,
        "geminiRunning": true,
        "pid": gemini.processIdentifier,
        "hasWindow": true,
        "windowTitle": axString(win, kAXTitleAttribute),
        "minimized": axBool(win, kAXMinimizedAttribute),
        "frontmost": frontmostBundle(),
        "busy": busyNow,
        "busyButton": busyNow ? (busyHit?.desc ?? "") : "",
        "busyButtonStuck": busyHit != nil && !busyNow,
        "mode": detectMode(nodes: nodes, groupBtns: groupBtns),
        "model": currentModelName(from: modelBtnDesc),
        "modelButtonDesc": modelBtnDesc,
        "inputDesc": findComposerInput(nodes: nodes)?.desc ?? "",
        "attachedFolders": chips,
        "hasFolderButton": nodes.contains(where: isFolderButton),
        "canOpenFolderMenu": nodes.contains(where: isFolderButton) || findFolderChipButton(in: groupBtns) != nil,
        "topConversations": sidebar.convs.map(convSummary),
        "notebooks": sidebar.notebooks.map { ["id": $0.id, "desc": $0.desc] }
    ])

case "last-reply":
    let (_, appEl, win0) = requireEnv()
    let focusBefore = frontmostBundle()
    var stolen = false
    let resolved = resolveTargetWindow(flags: flags, appEl: appEl, win0: win0, focusBefore: focusBefore, stolen: &stolen, logPrefix: "lastReply")
    let win = resolved.win
    let nodes = collectNodes(root: win, scope: "lastReply")
    let groupBtns = findInputGroupButtons(win: win, existingNodes: nodes)
    let sidebar = listSidebarItems(win: win, maxConvs: 30, maxNotebooks: 0)
    let imgCards = findLatestImageCards(win: win)
    var out: [String: Any] = [
        "ok": true,
        "windowTitle": axString(win, kAXTitleAttribute),
        "busy": isWindowBusy(win: win, nodes: nodes),
        "mode": detectMode(nodes: nodes, groupBtns: groupBtns),
        "lastReply": extractLastReply(win: win),
        "imageCardCount": imgCards.count,
        "topConversations": sidebar.convs.map(convSummary)
    ]
    for (k, v) in resolved.meta { out[k] = v }
    emitJSON(out)

case "save-images":
    guard let outDir = flags["out-dir"], !outDir.isEmpty,
          let prefix = flags["prefix"], isSafePrefix(prefix) else {
        emitJSON(["ok": false, "code": "invalid_args", "message": "缺少或非法 --out-dir / --prefix（prefix 仅允许 [A-Za-z0-9._-] 且不含 ..）"], exitCode: 64)
    }
    let (_, appEl, win0) = requireEnv()
    let focusBefore = frontmostBundle()
    var stolen = false
    let resolved = resolveTargetWindow(flags: flags, appEl: appEl, win0: win0, focusBefore: focusBefore, stolen: &stolen, logPrefix: "saveImages")
    let win = resolved.win
    let cards = findLatestImageCards(win: win)
    if cards.isEmpty {
        var emptyOut: [String: Any] = ["ok": true, "images": [], "count": 0, "failedCount": 0, "focusBefore": focusBefore, "focusAfter": frontmostBundle(), "stolen": stolen]
        for (k, v) in resolved.meta { emptyOut[k] = v }
        emitJSON(emptyOut)
    }
    let fm = FileManager.default
    do {
        try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    } catch {
        emitJSON(["ok": false, "code": "out_dir_error", "message": "创建输出目录失败: \(error.localizedDescription)"], exitCode: 73)
    }

    let pb = NSPasteboard.general
    let backup = backupPasteboard(pb)
    var lastOwnedChangeCount: Int? = nil
    var saved: [[String: Any]] = []
    var errors: [String] = []
    defer {
        restorePasteboard(pb, backup: backup, expectedChangeCount: lastOwnedChangeCount)
    }

    for (idx, card) in cards.enumerated() {
        let actions = axActions(card)
        guard let copyAction = actions.first(where: { $0.contains("复制图片") || $0.contains("複製圖片") || $0.lowercased().contains("copy image") }) else {
            let msg = "idx=\(idx) missing_copy_action actions=\(actions)"
            logErr("save_images \(msg)")
            errors.append(msg)
            continue
        }
        var savedThis = false
        for attempt in 0..<2 {
            let prevCount = pb.changeCount
            let err = AXUIElementPerformAction(card, copyAction as CFString)
            logErr("save_images idx=\(idx) attempt=\(attempt) copy_err=\(axErrorName(err))")
            if err != .success {
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            var changed = false
            for _ in 0..<25 {
                if pb.changeCount != prevCount {
                    changed = true
                    lastOwnedChangeCount = pb.changeCount
                    break
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
            if frontmostBundle() != focusBefore { stolen = true }
            if changed,
               let img = NSImage(pasteboard: pb),
               let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                let filePath = URL(fileURLWithPath: outDir).appendingPathComponent("\(prefix)_img_\(idx).png").path
                do {
                    try png.write(to: URL(fileURLWithPath: filePath))
                    saved.append([
                        "path": filePath,
                        "width": rep.pixelsWide,
                        "height": rep.pixelsHigh,
                        "bytes": png.count
                    ])
                    savedThis = true
                    break
                } catch {
                    let msg = "idx=\(idx) write_failed err=\(error.localizedDescription)"
                    logErr("save_images \(msg)")
                    errors.append(msg)
                }
            } else {
                logErr("save_images idx=\(idx) attempt=\(attempt) pasteboard_read_failed changed=\(changed)")
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
        if !savedThis {
            errors.append("idx=\(idx) exhausted_retries")
        }
    }

    let focusAfter = frontmostBundle()
    if focusAfter != focusBefore { stolen = true }
    let ok = saved.count > 0 || errors.isEmpty
    var saveOut: [String: Any] = [
        "ok": ok,
        "code": ok ? "" : "image_save_failed",
        "count": saved.count,
        "failedCount": errors.count,
        "errors": errors,
        "images": saved
    ]
    for (k, v) in resolved.meta { saveOut[k] = v }
    saveOut["focusBefore"] = focusBefore
    saveOut["focusAfter"] = focusAfter
    saveOut["stolen"] = stolen
    emitJSON(saveOut, exitCode: ok ? 0 : 13)

case "close-menu":
    let (pid, appEl, _) = requireEnv()
    let ok = postKey(pid: pid, appEl: appEl, keyCode: keyEsc, flags: [], label: "esc")
    emitJSON(["ok": ok, "frontmost": frontmostBundle()], exitCode: ok ? 0 : 1)

case "dispatch":
    let mode = (flags["mode"] ?? "task").lowercased()
    guard mode == "task" || mode == "chat" || mode == "image" || mode == "notebook" else {
        emitJSON(["ok": false, "code": "invalid_args", "message": "无效 --mode: \(mode)（仅支持 task | chat | image | notebook）"], exitCode: 64)
    }
    guard let taskId = flags["task-id"], !taskId.isEmpty,
          let promptFile = flags["prompt-file"], !promptFile.isEmpty else {
        emitJSON(["ok": false, "code": "invalid_args", "message": "缺少 --task-id / --prompt-file"], exitCode: 64)
    }
    let folderRaws = (multiFlags["folder"] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    if mode == "task" && folderRaws.isEmpty {
        emitJSON(["ok": false, "code": "invalid_args", "message": "task 模式必须提供至少一个 --folder"], exitCode: 64)
    }
    let notebookQuery = flags["notebook"] ?? ""
    if mode == "notebook" && notebookQuery.isEmpty {
        emitJSON(["ok": false, "code": "invalid_args", "message": "notebook 模式必须提供 --notebook"], exitCode: 64)
    }
    let fm = FileManager.default
    if let attrs = try? fm.attributesOfItem(atPath: promptFile),
       let fSize = attrs[.size] as? Int, fSize > 512 * 1024 {
        emitJSON(["ok": false, "code": "prompt_too_large", "message": "prompt 文件超过 512KB 上限"], exitCode: 65)
    }
    let promptText: String
    do {
        promptText = try String(contentsOfFile: promptFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        emitJSON(["ok": false, "code": "prompt_read_failed", "message": "读取 prompt 文件失败: \(error.localizedDescription)"], exitCode: 65)
    }
    guard !promptText.isEmpty else {
        emitJSON(["ok": false, "code": "empty_prompt", "message": "prompt 内容为空"], exitCode: 64)
    }

    let (pid, appEl, win0) = requireEnv()
    let focusBefore = frontmostBundle()
    var stolen = false

    let initNodes = collectNodes(root: win0, scope: "dispatchInit")
    if isWindowBusy(win: win0, nodes: initNodes), let busyBtn = initNodes.first(where: isBusyButton) {
        emitJSON([
            "ok": false,
            "code": "gemini_busy",
            "message": "Gemini 正在生成回答，无法派单。",
            "busyButton": busyBtn.desc
        ], exitCode: 3)
    }

    let sidebarBefore = listSidebarItems(win: win0, maxConvs: 30, maxNotebooks: 40)
    let beforeIds = sidebarBefore.convs.filter { !$0.pinned }.map { $0.id }
    let beforeIdSet = Set(beforeIds)

    let reuseRaw = (flags["conversation-id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let reuseConvId = normalizeConvId(reuseRaw)
    let reuseExisting = mode != "notebook" && !reuseConvId.isEmpty

    var newChatMethod = "skipped_notebook"
    var modeMethod = "none"
    var folderMethod = "skipped"
    var targetAbs: String? = nil
    var targetFolders: [String] = []
    var selectedNotebook: [String: String]? = nil
    var folderExtra: [String: Any] = [:]
    var beforeLastReply = ""

    if mode == "notebook" {
        let nbRes = switchToNotebook(
            query: notebookQuery,
            notebooks: sidebarBefore.notebooks,
            appEl: appEl,
            win0: win0,
            focusBefore: focusBefore,
            stolen: &stolen,
            rejectIfForeignBusy: false,
            logPrefix: "notebook"
        )
        guard nbRes.ok else {
            var payload: [String: Any] = [
                "ok": false,
                "code": nbRes.code,
                "message": nbRes.message,
                "focusBefore": focusBefore,
                "focusAfter": frontmostBundle(),
                "stolen": stolen
            ]
            for (k, v) in nbRes.extra { payload[k] = v }
            emitJSON(payload, exitCode: 12)
        }
        modeMethod = nbRes.method
        if let wNb = getMainWindow(appEl: appEl) {
            beforeLastReply = extractLastReply(win: wNb)
        }
        selectedNotebook = ["id": nbRes.id, "desc": nbRes.desc]
        folderMethod = "notebook"
    } else {
        if reuseExisting {
            // 复用已有对话：不新开，直接切回目标会话再发新一轮
            let sw = switchToConversation(
                convIdRaw: reuseConvId,
                appEl: appEl,
                win0: win0,
                focusBefore: focusBefore,
                stolen: &stolen,
                rejectIfForeignBusy: false,
                logPrefix: "dispatchReuse"
            )
            guard sw.ok else {
                var payload: [String: Any] = [
                    "ok": false,
                    "code": sw.code,
                    "message": sw.message,
                    "focusBefore": focusBefore,
                    "focusAfter": frontmostBundle(),
                    "stolen": stolen
                ]
                for (k, v) in sw.extra { payload[k] = v }
                emitJSON(payload, exitCode: 11)
            }
            newChatMethod = "reused:\(sw.method)"
            if let wReuse = getMainWindow(appEl: appEl) {
                let reuseNodes = collectNodes(root: wReuse, scope: "dispatchReuseBusy")
                if isWindowBusy(win: wReuse, nodes: reuseNodes),
                   let busyBtn = reuseNodes.first(where: isBusyButton) {
                    emitJSON([
                        "ok": false,
                        "code": "gemini_busy",
                        "message": "目标对话 \(reuseConvId) 仍在生成回答，拒绝续派新任务。",
                        "conversationId": reuseConvId,
                        "busyButton": busyBtn.desc,
                        "focusBefore": focusBefore,
                        "focusAfter": frontmostBundle(),
                        "stolen": stolen
                    ], exitCode: 3)
                }
                beforeLastReply = extractLastReply(win: wReuse)
            }
        } else {
            let nc = openNewChat(pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            newChatMethod = nc.method
            if !nc.ok {
                emitJSON([
                    "ok": false,
                    "code": "new_chat_failed",
                    "message": "未能切换到空白新对话（AX 与 ⌘⇧O 均未校验通过）",
                    "focusBefore": focusBefore,
                    "focusAfter": frontmostBundle(),
                    "stolen": stolen
                ], exitCode: 9)
            }
        }

        if mode == "chat" || mode == "image" {
            let chatRes = switchMode(target: "chat", pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            if !chatRes.ok {
                emitJSON([
                    "ok": false,
                    "code": "chat_mode_failed",
                    "message": "无法切换到普通对话模式 inputDesc=\(chatRes.inputDesc)",
                    "focusBefore": focusBefore,
                    "focusAfter": frontmostBundle(),
                    "stolen": stolen
                ], exitCode: 9)
            }
            modeMethod = chatRes.method
            folderMethod = mode == "image" ? "skipped_image_mode" : "skipped_chat_mode"
        } else {
            let modeRes = switchMode(target: "task", pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
            if !modeRes.ok {
                emitJSON([
                    "ok": false,
                    "code": "task_mode_failed",
                    "message": "无法切换到任务模式 inputDesc=\(modeRes.inputDesc)",
                    "focusBefore": focusBefore,
                    "focusAfter": frontmostBundle(),
                    "stolen": stolen
                ], exitCode: 9)
            }
            modeMethod = modeRes.method

            let folderRes = ensureFoldersAttached(pid: pid, appEl: appEl, targetsRaw: folderRaws, focusBefore: focusBefore, stolen: &stolen)
            if !folderRes.ok {
                var payload: [String: Any] = [
                    "ok": false,
                    "code": folderRes.code,
                    "message": folderRes.message,
                    "focusBefore": focusBefore,
                    "focusAfter": frontmostBundle(),
                    "stolen": stolen
                ]
                for (k, v) in folderRes.extra { payload[k] = v }
                emitJSON(payload, exitCode: folderRes.code == "invalid_folder" ? 64 : (folderRes.code == "folder_not_authorized" ? 8 : 10))
            }
            folderMethod = folderRes.method
            folderExtra = folderRes.extra
            targetFolders = (folderRes.extra["mountedFolders"] as? [String]) ?? folderRaws.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            targetAbs = targetFolders.first
        }
    }

    let modelFlag = flags["model"] ?? "keep"
    let allowComplex = flags["allow-complex"] == "true"
    let modelRes = selectModel(tier: modelFlag, allowComplex: allowComplex, pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)

    let sendRes = writeAndSendPrompt(appEl: appEl, taskId: taskId, promptText: promptText, focusBefore: focusBefore, stolen: &stolen)
    if !sendRes.ok {
        var payload: [String: Any] = [
            "ok": false,
            "code": sendRes.code,
            "message": sendRes.message,
            "focusBefore": focusBefore,
            "focusAfter": frontmostBundle(),
            "stolen": stolen
        ]
        for (k, v) in sendRes.extra { payload[k] = v }
        emitJSON(payload, exitCode: 6)
    }

    var conversationId: String? = nil
    var conversationTitle: String = ""
    if mode != "notebook" {
        if reuseExisting {
            conversationId = reuseConvId
        } else {
            for _ in 0..<3 {
                if let wNow = getMainWindow(appEl: appEl) {
                    let convs = listSidebarItems(win: wNow, maxConvs: 30, maxNotebooks: 0).convs
                    if let fresh = convs.first(where: { !$0.pinned && !beforeIdSet.contains($0.id) }) {
                        conversationId = fresh.id
                        conversationTitle = fresh.desc
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
        if let cid = conversationId, conversationTitle.isEmpty {
            for _ in 0..<3 {
                if let wNow = getMainWindow(appEl: appEl) {
                    let convs = listSidebarItems(win: wNow, maxConvs: 80, maxNotebooks: 0).convs
                    if let cur = convs.first(where: { $0.id == cid }) {
                        conversationTitle = cur.desc
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
        if conversationId == nil {
            logErr("dispatch_conversation_id_not_yet_visible beforeCount=\(beforeIds.count)")
        }
    }

    let focusAfter = frontmostBundle()
    if focusAfter != focusBefore { stolen = true }

    var out: [String: Any] = [
        "ok": true,
        "mode": mode,
        "taskId": taskId,
        "newChatMethod": newChatMethod,
        "taskModeMethod": modeMethod,
        "folderMethod": folderMethod,
        "folder": targetAbs as Any,
        "folders": targetFolders,
        "notebook": selectedNotebook as Any,
        "modelTier": modelRes.tier,
        "modelName": modelRes.name,
        "modelMethod": modelRes.method,
        "modelDowngraded": modelRes.downgraded,
        "conversationId": conversationId as Any,
        "conversationTitle": conversationTitle,
        "beforeConversationIds": beforeIds,
        "beforeLastReply": beforeLastReply,
        "focusBefore": focusBefore,
        "focusAfter": focusAfter,
        "stolen": stolen
    ]
    for (k, v) in sendRes.extra { out[k] = v }
    for (k, v) in folderExtra { out[k] = v }
    emitJSON(out)

case "revise":
    guard let taskId = flags["task-id"], !taskId.isEmpty,
          let convIdRaw = flags["conversation-id"], !convIdRaw.isEmpty,
          let promptFile = flags["prompt-file"], !promptFile.isEmpty else {
        emitJSON(["ok": false, "code": "invalid_args", "message": "缺少 --task-id / --conversation-id / --prompt-file"], exitCode: 64)
    }
    let fm = FileManager.default
    if let attrs = try? fm.attributesOfItem(atPath: promptFile),
       let fSize = attrs[.size] as? Int, fSize > 512 * 1024 {
        emitJSON(["ok": false, "code": "prompt_too_large", "message": "prompt 文件超过 512KB 上限"], exitCode: 65)
    }
    let promptText: String
    do {
        promptText = try String(contentsOfFile: promptFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        emitJSON(["ok": false, "code": "prompt_read_failed", "message": "读取 prompt 文件失败: \(error.localizedDescription)"], exitCode: 65)
    }
    guard !promptText.isEmpty else {
        emitJSON(["ok": false, "code": "empty_prompt", "message": "prompt 内容为空"], exitCode: 64)
    }

    let convId = normalizeConvId(convIdRaw)

    let (pid, appEl, win0) = requireEnv()
    let focusBefore = frontmostBundle()
    var stolen = false

    let reviseInitNodes = collectNodes(root: win0, scope: "reviseInit")
    if isWindowBusy(win: win0, nodes: reviseInitNodes),
       let busyBtn = reviseInitNodes.first(where: isBusyButton) {
        emitJSON([
            "ok": false,
            "code": "gemini_busy",
            "message": "Gemini 正在生成回答，无法发送修改意见。",
            "busyButton": busyBtn.desc,
            "focusBefore": focusBefore,
            "focusAfter": frontmostBundle(),
            "stolen": stolen
        ], exitCode: 3)
    }

    let sw = switchToConversation(
        convIdRaw: convId,
        appEl: appEl,
        win0: win0,
        focusBefore: focusBefore,
        stolen: &stolen,
        rejectIfForeignBusy: false,
        logPrefix: "revise"
    )
    if !sw.ok {
        var payload: [String: Any] = [
            "ok": false,
            "code": sw.code,
            "message": sw.message,
            "focusBefore": focusBefore,
            "focusAfter": frontmostBundle(),
            "stolen": stolen
        ]
        for (k, v) in sw.extra { payload[k] = v }
        emitJSON(payload, exitCode: 11)
    }
    let selectMethod = sw.method
    let targetConvDesc = sw.rawDesc

    var beforeLastReply = ""
    if let wAfter = getMainWindow(appEl: appEl) {
        let reviseAfterNodes = collectNodes(root: wAfter, scope: "reviseBusyAfter")
        if isWindowBusy(win: wAfter, nodes: reviseAfterNodes),
           let busyBtn = reviseAfterNodes.first(where: isBusyButton) {
            emitJSON([
                "ok": false,
                "code": "gemini_busy",
                "message": "目标对话 \(convId) 仍在生成回答。",
                "busyButton": busyBtn.desc,
                "focusBefore": focusBefore,
                "focusAfter": frontmostBundle(),
                "stolen": stolen
            ], exitCode: 3)
        }
        beforeLastReply = extractLastReply(win: wAfter)
    }

    let modelFlag = flags["model"] ?? "keep"
    let allowComplex = flags["allow-complex"] == "true"
    let modelRes = selectModel(tier: modelFlag, allowComplex: allowComplex, pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)

    let sendRes = writeAndSendPrompt(appEl: appEl, taskId: taskId, promptText: promptText, focusBefore: focusBefore, stolen: &stolen)
    if !sendRes.ok {
        var payload: [String: Any] = [
            "ok": false,
            "code": sendRes.code,
            "message": sendRes.message,
            "conversationId": convId,
            "focusBefore": focusBefore,
            "focusAfter": frontmostBundle(),
            "stolen": stolen
        ]
        for (k, v) in sendRes.extra { payload[k] = v }
        emitJSON(payload, exitCode: 6)
    }

    let focusAfter = frontmostBundle()
    if focusAfter != focusBefore { stolen = true }
    var out: [String: Any] = [
        "ok": true,
        "taskId": taskId,
        "conversationId": convId,
        "conversationTitle": targetConvDesc,
        "selectMethod": selectMethod,
        "modelTier": modelRes.tier,
        "modelName": modelRes.name,
        "modelMethod": modelRes.method,
        "modelDowngraded": modelRes.downgraded,
        "beforeLastReply": beforeLastReply,
        "focusBefore": focusBefore,
        "focusAfter": focusAfter,
        "stolen": stolen
    ]
    for (k, v) in sendRes.extra { out[k] = v }
    emitJSON(out)

case "set-model":
    guard let tier = flags["model"], !tier.isEmpty else {
        emitJSON(["ok": false, "code": "invalid_args", "message": "缺少 --model <fast|deep|complex|keep>"], exitCode: 64)
    }
    let (pid, appEl, _) = requireEnv()
    let focusBefore = frontmostBundle()
    var stolen = false
    let allowComplex = flags["allow-complex"] == "true"
    let res = selectModel(tier: tier, allowComplex: allowComplex, pid: pid, appEl: appEl, focusBefore: focusBefore, stolen: &stolen)
    let ok = !res.method.hasPrefix("failed:") && !res.method.hasPrefix("skipped:invalid")
    emitJSON([
        "ok": ok,
        "modelTier": res.tier,
        "modelName": res.name,
        "modelMethod": res.method,
        "modelDowngraded": res.downgraded,
        "focusBefore": focusBefore,
        "focusAfter": frontmostBundle(),
        "stolen": stolen
    ], exitCode: ok ? 0 : 14)

default:
    emitJSON([
        "ok": false,
        "code": "unknown_command",
        "message": "用法: gemini-ax <status|last-reply|save-images|set-model|close-menu|dispatch|revise> [flags]"
    ], exitCode: 64)
}
