import AppKit
import ApplicationServices
import Foundation

// 检查辅助功能权限；未授权直接退出，不尝试任何绕过手段
guard AXIsProcessTrusted() else {
    fputs("[ax-dump] ERROR: AXIsProcessTrusted() == false。请在系统设置 -> 隐私与安全性 -> 辅助功能 中授权当前终端/宿主应用。\n", stderr)
    exit(2)
}

let bundleID = "com.google.GeminiMacOS"
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
guard let geminiApp = apps.first else {
    fputs("[ax-dump] ERROR: 未找到运行中的 Gemini 桌面端 (\(bundleID))。\n", stderr)
    exit(1)
}

let pid = geminiApp.processIdentifier
let appEl = AXUIElementCreateApplication(pid)

// 可选参数：输出路径与 --app-root（从应用根节点 + AXFocusedUIElement 遍历，用于探测弹出菜单）
let args = Array(CommandLine.arguments.dropFirst())
let useAppRoot = args.contains("--app-root")
let outPath: String = {
    if let p = args.first(where: { !$0.hasPrefix("-") }) {
        return p
    }
    return "spike/out/ax-tree.txt"
}()

let maxDepth = 25
let maxNodes = 3000
let timeoutSec: TimeInterval = 20.0
let startTime = Date()

var totalNodes = 0
var timedOut = false
var nodeLimitHit = false
var lines: [String] = []
var inputCandidates: [String] = []
var buttonCandidates: [String] = []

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

func axFrame(_ el: AXUIElement) -> String {
    var pos = CGPoint.zero
    var size = CGSize.zero
    var hasPos = false
    var hasSize = false

    if let pVal = axAttr(el, kAXPositionAttribute), CFGetTypeID(pVal) == AXValueGetTypeID() {
        hasPos = AXValueGetValue(pVal as! AXValue, .cgPoint, &pos)
    }
    if let sVal = axAttr(el, kAXSizeAttribute), CFGetTypeID(sVal) == AXValueGetTypeID() {
        hasSize = AXValueGetValue(sVal as! AXValue, .cgSize, &size)
    }
    if hasPos && hasSize {
        return String(format: "(%.0f,%.0f %.0fx%.0f)", pos.x, pos.y, size.width, size.height)
    }
    return "(n/a)"
}

func sanitize(_ s: String, limit: Int = 40) -> String {
    let flat = s
        .replacingOccurrences(of: "\r", with: "\\r")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\t", with: "\\t")
    if flat.count <= limit { return flat }
    return String(flat.prefix(limit)) + "…"
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    guard let val = axAttr(el, kAXChildrenAttribute), let arr = val as? [AXUIElement] else {
        return []
    }
    return arr
}

let inputKeywords = ["输入提示", "Enter a prompt", "Ask Gemini", "輸入提示"]
let buttonKeywords = ["发送", "Send", "傳送", "停止", "Stop", "新对话", "New chat", "发起新对话", "發起新對話"]

func matchesAny(_ haystack: String, _ keywords: [String]) -> Bool {
    let lower = haystack.lowercased()
    for kw in keywords {
        if lower.contains(kw.lowercased()) {
            return true
        }
    }
    return false
}

func dumpNode(_ el: AXUIElement, path: String, depth: Int) {
    if Date().timeIntervalSince(startTime) >= timeoutSec {
        timedOut = true
        return
    }
    if totalNodes >= maxNodes {
        nodeLimitHit = true
        return
    }
    totalNodes += 1

    let role = axString(el, kAXRoleAttribute)
    let subrole = axString(el, kAXSubroleAttribute)
    let desc = axString(el, kAXDescriptionAttribute)
    let title = axString(el, kAXTitleAttribute)
    let ident = axString(el, kAXIdentifierAttribute)
    let placeholder = axString(el, "AXPlaceholderValue")
    let rawValue = axString(el, kAXValueAttribute)
    let valuePreview = sanitize(rawValue, limit: 40)
    let frame = axFrame(el)
    let valueSettable = axSettable(el, kAXValueAttribute)
    let selTextSettable = axSettable(el, kAXSelectedTextAttribute)
    let actions = axActions(el).joined(separator: ",")

    let indent = String(repeating: "  ", count: min(depth, 20))
    let line = "\(indent)[\(path)] role=\(role) subrole=\(subrole) desc=\"\(sanitize(desc, limit: 60))\" title=\"\(sanitize(title, limit: 60))\" id=\"\(sanitize(ident, limit: 60))\" ph=\"\(sanitize(placeholder, limit: 60))\" val=\"\(valuePreview)\" frame=\(frame) setVal=\(valueSettable) setSel=\(selTextSettable) actions=[\(actions)]"
    lines.append(line)

    let combinedText = "\(desc) | \(title) | \(placeholder) | \(ident)"
    if role == "AXTextArea" || role == "AXTextField" || matchesAny(combinedText, inputKeywords) {
        inputCandidates.append("[\(path)] role=\(role) subrole=\(subrole) desc=\"\(sanitize(desc, limit: 60))\" title=\"\(sanitize(title, limit: 60))\" id=\"\(sanitize(ident, limit: 60))\" ph=\"\(sanitize(placeholder, limit: 60))\" val=\"\(valuePreview)\" frame=\(frame) setVal=\(valueSettable) setSel=\(selTextSettable) actions=[\(actions)]")
    }
    if (role == "AXButton" || role == "AXMenuButton" || role == "AXLink" || actions.contains("AXPress"))
        && matchesAny(combinedText, buttonKeywords) {
        buttonCandidates.append("[\(path)] role=\(role) desc=\"\(sanitize(desc, limit: 60))\" title=\"\(sanitize(title, limit: 60))\" id=\"\(sanitize(ident, limit: 60))\" frame=\(frame) actions=[\(actions)]")
    }

    if depth >= maxDepth {
        return
    }

    let children = axChildren(el)
    for (idx, child) in children.enumerated() {
        if timedOut || nodeLimitHit { break }
        dumpNode(child, path: "\(path).\(idx)", depth: depth + 1)
    }
}

print("[ax-dump] pid=\(pid) bundle=\(bundleID) frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")

// 读取窗口列表
var windows: [AXUIElement] = []
if let wVal = axAttr(appEl, kAXWindowsAttribute), let wArr = wVal as? [AXUIElement] {
    windows = wArr
}
print("[ax-dump] windows=\(windows.count)")

if useAppRoot {
    lines.append("=== FocusedUIElement ===")
    if let focused = axAttr(appEl, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
        dumpNode(focused as! AXUIElement, path: "focused", depth: 0)
    } else {
        lines.append("(none)")
    }
    lines.append("=== AppRoot ===")
    dumpNode(appEl, path: "app", depth: 0)
    if timedOut {
        print("[ax-dump] timeout at depth<=25 nodes=\(totalNodes) scope=app-root")
    }
    if nodeLimitHit {
        print("[ax-dump] node_limit_hit nodes=\(totalNodes) scope=app-root")
    }
} else {
    for (wIdx, win) in windows.enumerated() {
        let wTitle = axString(win, kAXTitleAttribute)
        let minimized = axAttr(win, kAXMinimizedAttribute) as? Bool ?? false
        let isMain = axAttr(win, kAXMainAttribute) as? Bool ?? false
        lines.append("=== Window \(wIdx) title=\"\(sanitize(wTitle, limit: 80))\" minimized=\(minimized) main=\(isMain) ===")
        dumpNode(win, path: "w\(wIdx)", depth: 0)
        if timedOut {
            print("[ax-dump] timeout at depth<=25 nodes=\(totalNodes) window=\(wIdx)")
            break
        }
        if nodeLimitHit {
            print("[ax-dump] node_limit_hit nodes=\(totalNodes) window=\(wIdx)")
            break
        }
    }
}

let elapsed = Date().timeIntervalSince(startTime)
lines.append("=== Summary: nodes=\(totalNodes) elapsed=\(String(format: "%.3f", elapsed))s timedOut=\(timedOut) nodeLimitHit=\(nodeLimitHit) ===")

// 确保父目录存在并写入文件
let outURL = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try lines.joined(separator: "\n").appending("\n").write(to: outURL, atomically: true, encoding: .utf8)

print("[ax-dump] wrote \(outPath) nodes=\(totalNodes) elapsed=\(String(format: "%.3f", elapsed))s timedOut=\(timedOut) nodeLimitHit=\(nodeLimitHit)")
print("=== 候选输入框 (\(inputCandidates.count)) ===")
for c in inputCandidates {
    print("  \(c)")
}
print("=== 候选按钮 (\(buttonCandidates.count)) ===")
for c in buttonCandidates {
    print("  \(c)")
}
