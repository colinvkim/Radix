// radix-ax: drive one macOS app process through the Accessibility API.
// Built and invoked by `radix-verify ax ...`; it always targets the PID that
// radix-verify launched (RADIX_PID), never an app looked up by name.

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("radix-ax: \(message)\n".utf8))
    exit(code)
}

guard let pidText = ProcessInfo.processInfo.environment["RADIX_PID"], let pid = pid_t(pidText) else {
    fail("RADIX_PID is not set; run through radix-verify")
}
guard AXIsProcessTrusted() else {
    fail("this terminal is not trusted for Accessibility (System Settings > Privacy & Security > Accessibility)")
}

/// Background is the default: AX actions, and keys posted to this PID only.
/// Foreground mode (real mouse, system-wide keys, bringing the app to the front)
/// is enabled only by `radix-verify ax --foreground`, after the user agreed.
let foreground = ProcessInfo.processInfo.environment["RADIX_FOREGROUND"] == "1"

func requireForeground(_ command: String) {
    guard foreground else {
        fail("'\(command)' takes over the user's screen (real mouse/keyboard or focus). Ask the user for permission, then rerun as: radix-verify ax --foreground \(command) ...", code: 4)
    }
}

let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 5)

// MARK: - Attribute access

func attr(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String? {
    guard let value = attr(element, name) else { return nil }
    if let text = value as? String { return text.isEmpty ? nil : text }
    if let number = value as? NSNumber { return number.stringValue }
    if let text = (value as? NSAttributedString)?.string { return text.isEmpty ? nil : text }
    return nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    (attr(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let posValue = attr(element, kAXPositionAttribute), let sizeValue = attr(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(posValue as! AXValue, .cgPoint, &point)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    return CGRect(origin: point, size: size)
}

func actions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return (names as? [String]) ?? []
}

struct Info {
    let element: AXUIElement
    let role: String
    let subrole: String?
    let title: String?
    let desc: String?
    let value: String?
    let identifier: String?
    let help: String?
    let enabled: Bool?
    let selected: Bool?
    let focused: Bool?

    init(_ element: AXUIElement) {
        self.element = element
        role = string(element, kAXRoleAttribute) ?? "?"
        subrole = string(element, kAXSubroleAttribute)
        title = string(element, kAXTitleAttribute)
        desc = string(element, kAXDescriptionAttribute)
        // The disk map describes its value in words instead of having a plain one.
        let rawValue = string(element, kAXValueAttribute) ?? string(element, kAXValueDescriptionAttribute)
        value = rawValue.map { $0.count > 160 ? String($0.prefix(160)) + "…" : $0 }
        identifier = string(element, kAXIdentifierAttribute)
        help = string(element, kAXHelpAttribute)
        enabled = (attr(element, kAXEnabledAttribute) as? NSNumber)?.boolValue
        selected = (attr(element, kAXSelectedAttribute) as? NSNumber)?.boolValue
        focused = (attr(element, kAXFocusedAttribute) as? NSNumber)?.boolValue
    }

    /// Every human-facing handle an element exposes; `name=` matches any of them exactly.
    var names: [String] { [title, desc, value, identifier, help].compactMap { $0 } }

    var line: String {
        var parts = [subrole.map { "\(role)[\($0)]" } ?? role]
        if let title { parts.append("title=\(quote(title))") }
        if let desc { parts.append("desc=\(quote(desc))") }
        if let value { parts.append("value=\(quote(value))") }
        if let identifier { parts.append("id=\(quote(identifier))") }
        if let help { parts.append("help=\(quote(help))") }
        if enabled == false { parts.append("disabled") }
        if selected == true { parts.append("selected") }
        if focused == true { parts.append("focused") }
        if let rect = frame(element) {
            parts.append("@\(Int(rect.midX)),\(Int(rect.midY)) \(Int(rect.width))x\(Int(rect.height))")
        }
        return parts.joined(separator: " ")
    }
}

func quote(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\n", with: "\\n") + "\""
}

// MARK: - Queries

/// A query is a list of `key=value` terms, all of which must hold:
///   role=AXButton  subrole=AXSearchField  name=<exact title|desc|value|id|help>
///   contains=<case-insensitive substring of any of those>  title= desc= value= id=
///   in=<exact name of an ancestor (window, sheet, group, table)>
struct Query {
    var terms: [(String, String)] = []
    var nth = 1

    init(_ args: [String]) {
        for arg in args {
            guard let eq = arg.firstIndex(of: "=") else { fail("query term must be key=value: \(arg)") }
            let key = String(arg[..<eq])
            let value = String(arg[arg.index(after: eq)...])
            if key == "nth" { nth = Int(value) ?? 1 } else { terms.append((key, value)) }
        }
        if terms.isEmpty { fail("empty query") }
    }

    func matches(_ info: Info, ancestors: [Info]) -> Bool {
        terms.allSatisfy { key, wanted in
            switch key {
            case "role": return info.role == wanted
            case "subrole": return info.subrole == wanted
            case "name": return info.names.contains(wanted)
            case "title": return info.title == wanted
            case "desc": return info.desc == wanted
            case "value": return info.value == wanted
            case "id": return info.identifier == wanted
            case "contains": return info.names.contains { $0.localizedCaseInsensitiveContains(wanted) }
            case "in": return ancestors.contains { $0.names.contains(wanted) }
            default: fail("unknown query key: \(key)")
            }
        }
    }
}

func windows() -> [AXUIElement] {
    (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
}

func walk(_ roots: [AXUIElement], maxDepth: Int = 60, visit: (Info, [Info], Int) -> Bool) {
    var budget = 20000
    func recurse(_ element: AXUIElement, _ ancestors: [Info], _ depth: Int) -> Bool {
        budget -= 1
        if budget < 0 { return false }
        let info = Info(element)
        if !visit(info, ancestors, depth) { return false }
        if depth >= maxDepth { return true }
        for child in children(element) where !recurse(child, ancestors + [info], depth + 1) { return false }
        return true
    }
    for root in roots where !recurse(root, [], 0) { return }
}

func findAll(_ query: Query) -> [Info] {
    var found: [Info] = []
    walk(windows()) { info, ancestors, _ in
        if query.matches(info, ancestors: ancestors) { found.append(info) }
        return true
    }
    return found
}

func findOne(_ query: Query, timeout: Double = 0) -> Info {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        let found = findAll(query)
        if found.count >= query.nth { return found[query.nth - 1] }
        if Date() >= deadline { break }
        usleep(200_000)
    } while true
    fail("no element matches \(query.terms.map { "\($0.0)=\($0.1)" }.joined(separator: " ")) (nth=\(query.nth))", code: 2)
}

// MARK: - Input

func activate() {
    guard let running = NSRunningApplication(processIdentifier: pid) else { fail("process \(pid) is not running") }
    // CLI processes may not activate other apps (cooperative activation); AX may.
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    running.activate()
    let deadline = Date().addingTimeInterval(3)
    while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid && Date() < deadline { usleep(100_000) }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        fail("could not bring pid \(pid) to the front")
    }
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
    "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
    "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
    "p": 35, "l": 37, "j": 38, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

/// Foreground: the system-wide HID stream (goes to the frontmost app).
/// Background: posted to this PID only; the user's frontmost app never sees it.
func deliver(_ event: CGEvent) {
    if foreground { event.post(tap: .cghidEventTap) } else { event.postToPid(pid) }
}

func postKey(_ combo: String) {
    var flags: CGEventFlags = []
    var keyName = ""
    for part in combo.lowercased().split(separator: "+").map(String.init) {
        switch part {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "opt", "option", "alt": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: keyName = part
        }
    }
    guard let code = keyCodes[keyName] else { fail("unknown key: \(keyName)") }
    let source = CGEventSource(stateID: foreground ? .hidSystemState : .privateState)
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)!
        event.flags = flags
        deliver(event)
        usleep(20_000)
    }
}

func click(at point: CGPoint, count: Int, right: Bool = false) {
    let source = CGEventSource(stateID: .hidSystemState)
    let (downType, upType, button): (CGEventType, CGEventType, CGMouseButton) =
        right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
    CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button)?
        .post(tap: .cghidEventTap)
    usleep(80_000)
    for clickIndex in 1...count {
        for type in [downType, upType] {
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)!
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            event.post(tap: .cghidEventTap)
            usleep(30_000)
        }
    }
}

func hover(at point: CGPoint) {
    CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
}

// MARK: - Menus

func pressMenu(_ path: [String]) {
    guard let menuBar = attr(app, kAXMenuBarAttribute) as! AXUIElement? else { fail("no menu bar") }
    var container: AXUIElement = menuBar
    for (index, title) in path.enumerated() {
        let items = menuItems(container)
        guard let item = items.first(where: { string($0, kAXTitleAttribute) == title }) else {
            let available = items.compactMap { string($0, kAXTitleAttribute) }
            fail("menu item \(quote(title)) not found; available: \(available.map(quote).joined(separator: ", "))", code: 2)
        }
        if index == path.count - 1 {
            if (attr(item, kAXEnabledAttribute) as? NSNumber)?.boolValue == false {
                fail("menu item \(quote(title)) is disabled", code: 3)
            }
            AXUIElementPerformAction(item, kAXPressAction as CFString)
            return
        }
        container = item
    }
}

/// Menu bar items and menu items hold their entries inside a child AXMenu.
func menuItems(_ container: AXUIElement) -> [AXUIElement] {
    let direct = children(container)
    if string(container, kAXRoleAttribute) == kAXMenuBarRole as String { return direct }
    return direct.flatMap { child in
        string(child, kAXRoleAttribute) == kAXMenuRole as String ? children(child) : [child]
    }
}

func dumpMenu(_ container: AXUIElement, depth: Int, maxDepth: Int) {
    for item in menuItems(container) {
        let info = Info(item)
        guard let title = info.title else { continue }
        let enabled = info.enabled == false ? " (disabled)" : ""
        let shortcut = string(item, kAXMenuItemCmdCharAttribute).map { "  ⌘\($0)" } ?? ""
        print(String(repeating: "  ", count: depth) + title + enabled + shortcut)
        if depth < maxDepth { dumpMenu(item, depth: depth + 1, maxDepth: maxDepth) }
    }
}

// MARK: - Commands

var args = Array(CommandLine.arguments.dropFirst())
guard !args.isEmpty else { fail("usage: radix-ax <command> [args]") }
let command = args.removeFirst()

func option(_ name: String) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    let value = args[index + 1]
    args.removeSubrange(index...(index + 1))
    return value
}

switch command {
case "tree":
    let depth = option("--depth").flatMap(Int.init) ?? 60
    let rootQuery = args.isEmpty ? nil : Query(args)
    let roots = rootQuery.map { [findOne($0).element] } ?? windows()
    walk(roots, maxDepth: depth) { info, _, level in
        print(String(repeating: "  ", count: level) + info.line)
        return true
    }

case "find":
    let found = findAll(Query(args))
    for (index, info) in found.enumerated() { print("[\(index + 1)] \(info.line)") }
    if found.isEmpty { exit(2) }

case "wait":
    let timeout = option("--timeout").flatMap(Double.init) ?? 15
    print(findOne(Query(args), timeout: timeout).line)

case "wait-gone":
    let timeout = option("--timeout").flatMap(Double.init) ?? 15
    let query = Query(args)
    let deadline = Date().addingTimeInterval(timeout)
    while !findAll(query).isEmpty {
        if Date() >= deadline { fail("still present after \(timeout)s", code: 2) }
        usleep(200_000)
    }
    print("gone")

case "press":
    let timeout = option("--timeout").flatMap(Double.init) ?? 5
    let info = findOne(Query(args), timeout: timeout)
    let available = actions(info.element)
    let action = available.contains(kAXPressAction as String) ? kAXPressAction as String : available.first
    guard let action else { fail("element has no AX actions; it needs --foreground click: \(info.line)", code: 3) }
    let result = AXUIElementPerformAction(info.element, action as CFString)
    if result == .cannotComplete {
        // The action was delivered but the app didn't reply in time, typically because it is
        // busy presenting a panel or sheet. Confirm the outcome with `wait`.
        print("\(action) sent, no reply (app busy); confirm with wait: \(info.line)")
        exit(0)
    }
    guard result == .success else { fail("\(action) failed (\(result.rawValue)) on \(info.line)", code: 3) }
    print("\(action) \(info.line)")

case "click", "doubleclick", "rightclick", "hover":
    requireForeground(command)
    let timeout = option("--timeout").flatMap(Double.init) ?? 5
    let info = findOne(Query(args), timeout: timeout)
    guard let rect = frame(info.element) else { fail("element has no frame: \(info.line)", code: 3) }
    activate()
    let point = CGPoint(x: rect.midX, y: rect.midY)
    switch command {
    case "hover": hover(at: point)
    case "doubleclick": click(at: point, count: 2)
    case "rightclick": click(at: point, count: 1, right: true)
    default: click(at: point, count: 1)
    }
    print("\(command) \(info.line)")

case "hover-at":
    // Screen point (top-left origin), e.g. inside the chart, which exposes no children.
    requireForeground(command)
    guard args.count == 2, let x = Double(args[0]), let y = Double(args[1]) else { fail("usage: hover-at <x> <y>") }
    activate()
    hover(at: CGPoint(x: x, y: y))
    print("hover-at \(Int(x)),\(Int(y))")

case "rect":
    // x,y,w,h in screen points (top-left origin), for `screencapture -R`.
    let info = findOne(Query(args), timeout: 5)
    guard let rect = frame(info.element) else { fail("element has no frame", code: 3) }
    print("\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))")

case "focus":
    let info = findOne(Query(args), timeout: 5)
    AXUIElementSetAttributeValue(info.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    print("focused \(info.line)")

case "set":
    guard let value = option("--value") else { fail("usage: set <query> --value <text>") }
    let info = findOne(Query(args), timeout: 5)
    AXUIElementSetAttributeValue(info.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let result = AXUIElementSetAttributeValue(info.element, kAXValueAttribute as CFString, value as CFString)
    guard result == .success else { fail("setting AXValue failed (\(result.rawValue)); this field does not accept a value via AX", code: 3) }
    print("set \(Info(info.element).line)")

case "menu":
    guard !args.isEmpty else { fail("usage: menu <Top> <Item> [<Submenu item>]") }
    if foreground { activate() }
    pressMenu(args)
    print("menu \(args.joined(separator: " > "))")

case "menus":
    guard let menuBar = attr(app, kAXMenuBarAttribute) as! AXUIElement? else { fail("no menu bar") }
    dumpMenu(menuBar, depth: 0, maxDepth: Int(args.first ?? "2") ?? 2)

case "key":
    if foreground { activate() }
    for combo in args { postKey(combo); usleep(60_000) }
    print("key \(args.joined(separator: " "))")

case "activate":
    requireForeground(command)
    activate()
    print("frontmost pid \(pid)")

case "select":
    // Select the table/outline row that contains the matched element, without a click.
    let info = findOne(Query(args), timeout: 5)
    var row: AXUIElement? = info.element
    while let current = row, string(current, kAXRoleAttribute) != kAXRowRole as String {
        row = attr(current, kAXParentAttribute).map { $0 as! AXUIElement }
    }
    guard let row else { fail("no AXRow contains \(info.line)", code: 3) }
    var result = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    if result != .success, let table = attr(row, kAXParentAttribute) {
        result = AXUIElementSetAttributeValue(table as! AXUIElement, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
    }
    guard result == .success else { fail("could not select row (\(result.rawValue)); try --foreground click", code: 3) }
    print("selected \(Info(row).line)")

case "frontmost":
    // Who has the user's focus and where the cursor is: proof that background mode stayed out of the way.
    let front = NSWorkspace.shared.frontmostApplication
    let cursor = CGEvent(source: nil)?.location ?? .zero
    print("frontmost=\(quote(front?.localizedName ?? "?")) pid=\(front?.processIdentifier ?? 0) radix=\(front?.processIdentifier == pid ? "front" : "background") cursor=\(Int(cursor.x)),\(Int(cursor.y))")

case "window-ids":
    // On-screen windows of this PID, front to back: "<id> <layer> <title>". The main window prints
    // as "main" because its title is the open folder; sheets, popovers and panels are listed too.
    // Used by `shot` and `doctor`.
    let mainFrame = (attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
        .first { string($0, kAXIdentifierAttribute) == "main" }
        .flatMap(frame)
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for entry in list where (entry[kCGWindowOwnerPID as String] as? pid_t) == pid {
        let bounds = entry[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let height = (bounds["Height"] as? Double) ?? 0
        let layer = entry[kCGWindowLayer as String] as? Int ?? -1
        let name = entry[kCGWindowName as String] as? String ?? ""
        if layer == 0 && name.isEmpty && height <= 40 { continue }
        let isMain = layer == 0 && !name.isEmpty && mainFrame.map {
            CGRect(dictionaryRepresentation: bounds as CFDictionary) == $0
        } == true
        print("\(entry[kCGWindowNumber as String]!) \(layer) \(isMain ? "main" : name)")
    }

case "trusted":
    print("ax-trusted")

default:
    fail("unknown command: \(command)")
}
