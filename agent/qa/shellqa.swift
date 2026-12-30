// Drives a running Browser build for the shell checks in agent/qa/README.md.
//
// `agent/qa/qa` builds this into agent/output/qa/ and runs it against the process whose id is in
// $QA_PID. Accessibility commands and keys never move the pointer. The `burst` command posts real
// pointer events at the HID tap, only while the target is the frontmost application, and stops when
// someone else moves the pointer.

import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

/// What a burst of real input undoes when it ends, however it ends.
nonisolated(unsafe) var afterBurst: () -> Void = {}

func fail(_ message: String) -> Never {
    afterBurst()
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard let pidText = ProcessInfo.processInfo.environment["QA_PID"], let pid = pid_t(pidText) else {
    fail("set QA_PID to the Browser process id")
}
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 5)

// MARK: Accessibility

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func text(_ element: AXUIElement, _ name: String) -> String? {
    guard let value = attribute(element, name) else { return nil }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
        let size = attribute(element, kAXSizeAttribute)
    else { return nil }
    var point = CGPoint.zero
    var extent = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: point, size: extent)
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func actions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    AXUIElementCopyActionNames(element, &names)
    return (names as? [String] ?? []).map { name in
        // Custom actions arrive as a long description; keep the readable name.
        name.split(separator: "\n").first { $0.hasPrefix("Name:") }.map { String($0.dropFirst(5)) } ?? name
    }
}

func windows() -> [AXUIElement] {
    attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func describe(_ element: AXUIElement) -> String {
    var parts = [text(element, kAXRoleAttribute) ?? "?"]
    if let subrole = text(element, kAXSubroleAttribute) { parts.append("(\(subrole))") }
    if let identifier = text(element, kAXIdentifierAttribute) { parts.append("#\(identifier)") }
    for (key, name) in [
        ("title", kAXTitleAttribute), ("label", kAXDescriptionAttribute), ("value", kAXValueAttribute),
        ("help", kAXHelpAttribute),
    ] {
        if let value = text(element, name), !value.isEmpty {
            parts.append("\(key)=\"\(value.prefix(160).replacingOccurrences(of: "\n", with: "\\n"))\"")
        }
    }
    for (key, name) in [
        ("selected", kAXSelectedAttribute), ("focused", kAXFocusedAttribute),
        ("expanded", kAXExpandedAttribute),
    ] {
        if (attribute(element, name) as? Bool) == true { parts.append(key) }
    }
    if (attribute(element, kAXEnabledAttribute) as? Bool) == false { parts.append("disabled") }
    if let rect = frame(element) {
        parts.append("[\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))]")
    }
    let names = actions(element).map { $0.replacingOccurrences(of: "AX", with: "") }
    if !names.isEmpty { parts.append("{\(names.joined(separator: ","))}") }
    return parts.joined(separator: " ")
}

func dump(_ element: AXUIElement, depth: Int, limit: Int) {
    print(String(repeating: "  ", count: depth) + describe(element))
    guard depth < limit else { return }
    for child in children(element) { dump(child, depth: depth + 1, limit: limit) }
}

func walk(_ element: AXUIElement, _ visit: (AXUIElement) -> Bool) -> Bool {
    if visit(element) { return true }
    for child in children(element) where walk(child, visit) { return true }
    return false
}

/// The first element with this identifier, in window order. `w2/tab-1` looks only in the second window.
func find(_ query: String) -> AXUIElement? {
    var identifier = query
    var roots = windows()
    if let slash = query.firstIndex(of: "/"), query.hasPrefix("w"),
        let index = Int(query[query.index(after: query.startIndex)..<slash])
    {
        identifier = String(query[query.index(after: slash)...])
        roots = roots.indices.contains(index - 1) ? [roots[index - 1]] : []
    }
    // `t:Long/tab-1` looks only in windows whose title starts so: window order changes with focus.
    if query.hasPrefix("t:"), let slash = query.firstIndex(of: "/") {
        let title = String(query[query.index(query.startIndex, offsetBy: 2)..<slash])
        identifier = String(query[query.index(after: slash)...])
        roots = windows().filter { text($0, kAXTitleAttribute)?.hasPrefix(title) == true }
    }
    // `console-filter:AXTextField` takes the element of that role where several share the identifier.
    var role: String?
    if let colon = identifier.lastIndex(of: ":"),
        identifier[identifier.index(after: colon)...].hasPrefix("AX")
    {
        role = String(identifier[identifier.index(after: colon)...])
        identifier = String(identifier[..<colon])
    }
    var found: AXUIElement?
    for root in roots {
        if walk(
            root,
            { element in
                guard text(element, kAXIdentifierAttribute) == identifier else { return false }
                if let role, text(element, kAXRoleAttribute) != role { return false }
                found = element
                return true
            }
        ) {
            break
        }
    }
    return found
}

/// The element, waiting up to two seconds for it: a busy application answers late.
func require(_ query: String) -> AXUIElement {
    for attempt in 0..<10 {
        if let element = find(query) { return element }
        if attempt < 9 { usleep(200_000) }
    }
    fail("no element \(query)")
}

// MARK: Events

/// NSWorkspace updates its cached front application on the main run loop.
/// Drain pending changes before deciding where to send input or restore focus.
func frontApplication() -> NSRunningApplication? {
    CFRunLoopRunInMode(.defaultMode, 0, false)
    return NSWorkspace.shared.frontmostApplication
}

func isFrontmost(_ targetPid: pid_t) -> Bool {
    frontApplication()?.processIdentifier == targetPid
}

func isFrontmost() -> Bool { isFrontmost(pid) }

/// Bring a process to the front. A background tool may not activate another application directly,
/// so try accessibility first, then AppKit, and finally System Events (needed on macOS 15+).
func bringToFront(_ targetPid: pid_t) {
    let target = AXUIElementCreateApplication(targetPid)
    AXUIElementSetAttributeValue(target, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    for _ in 0..<10 where !isFrontmost(targetPid) { usleep(25_000) }
    if !isFrontmost(targetPid) {
        NSRunningApplication(processIdentifier: targetPid)?.activate(options: [.activateAllWindows])
        for _ in 0..<10 where !isFrontmost(targetPid) { usleep(25_000) }
    }
    if !isFrontmost(targetPid) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = [
            "-e",
            "tell application \"System Events\" to set frontmost of (first process whose unix id is \(targetPid)) to true",
        ]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        // A permission prompt can outlive the burst. Bound the fallback itself
        // so it cannot take focus long after the caller gives up.
        do { try task.run() } catch { return }
        for _ in 0..<20 {
            if isFrontmost(targetPid) { break }
            usleep(50_000)
        }
        if task.isRunning { task.terminate() }
    }
}

/// Bring the target to the front.
func activate() { bringToFront(pid) }

func requireFront() {
    if !isFrontmost() { activate() }
    guard isFrontmost() else { fail("ABORT: Browser is not the frontmost application") }
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24,
    "9": 25,
    "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
    "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "left": 123, "right": 124, "down": 125,
    "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117,
]

func flags(_ names: [Substring]) -> CGEventFlags {
    var result = CGEventFlags()
    for name in names {
        switch name {
        case "cmd": result.insert(.maskCommand)
        case "shift": result.insert(.maskShift)
        case "alt", "opt": result.insert(.maskAlternate)
        case "ctrl": result.insert(.maskControl)
        default: fail("unknown modifier \(name)")
        }
    }
    return result
}

let source = CGEventSource(stateID: .combinedSessionState)

/// Post a key combination such as `cmd+alt+j` to the target process only.
func key(_ combo: String) {
    let parts = combo.lowercased().split(separator: "+")
    guard let name = parts.last, let code = keyCodes[String(name)] else { fail("unknown key \(combo)") }
    var modifiers = flags(Array(parts.dropLast()))
    if (123...126).contains(Int(code)) { modifiers.insert([.maskNumericPad, .maskSecondaryFn]) }
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)!
        event.flags = modifiers
        event.postToPid(pid)
        usleep(15_000)
    }
}

func type(_ string: String) {
    for character in string {
        if character == "\n" {
            key("return")
            continue
        }
        let units = Array(String(character).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)!
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.postToPid(pid)
            usleep(8_000)
        }
    }
}

/// Where this tool last put the pointer. Someone else moving it ends the burst.
var lastPosted: CGPoint?
/// The last few places, since the pointer follows a posted event a moment later.
var recentlyPosted: [CGPoint] = []
var buttonDown: CGMouseButton?

func abort(_ reason: String) -> Never {
    if let button = buttonDown, let at = lastPosted {
        let type: CGEventType =
            button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: button)?
            .post(tap: .cghidEventTap)
    }
    fail("ABORT: \(reason)")
}

func mouse(
    _ type: CGEventType,
    _ point: CGPoint,
    button: CGMouseButton = .left,
    flags: CGEventFlags = [],
    clicks: Int64 = 1
) {
    guard isFrontmost() else { abort("Browser lost the front during a pointer burst") }
    if let now = CGEvent(source: nil)?.location {
        if recentlyPosted.isEmpty { recentlyPosted = [now] }
        let near = recentlyPosted.contains { hypot(now.x - $0.x, now.y - $0.y) <= 4 }
        if !near { abort("the pointer was moved by someone else") }
    }
    recentlyPosted = Array((recentlyPosted + [point]).suffix(8))
    lastPosted = point
    switch type {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown: buttonDown = button
    case .leftMouseUp, .rightMouseUp, .otherMouseUp: buttonDown = nil
    default: break
    }
    let event = CGEvent(
        mouseEventSource: source,
        mouseType: type,
        mouseCursorPosition: point,
        mouseButton: button
    )!
    event.flags = flags
    event.setIntegerValueField(.mouseEventClickState, value: clicks)
    event.post(tap: .cghidEventTap)
}

func point(_ argument: String) -> CGPoint {
    let numbers = argument.split(separator: ",").compactMap { Double($0) }
    if numbers.count == 2 { return CGPoint(x: numbers[0], y: numbers[1]) }
    // `id`, `id@0.2,0.5` (fraction of the frame) or `id+10,-4` (offset from the centre).
    var name = argument
    var fraction = CGPoint(x: 0.5, y: 0.5)
    var offset = CGPoint.zero
    if let at = argument.lastIndex(of: "@") {
        let pair = argument[argument.index(after: at)...].split(separator: ",").compactMap { Double($0) }
        guard pair.count == 2 else { fail("bad point \(argument)") }
        fraction = CGPoint(x: pair[0], y: pair[1])
        name = String(argument[..<at])
    } else if let plus = argument.lastIndex(of: "~") {
        let pair = argument[argument.index(after: plus)...].split(separator: ",").compactMap { Double($0) }
        guard pair.count == 2 else { fail("bad point \(argument)") }
        offset = CGPoint(x: pair[0], y: pair[1])
        name = String(argument[..<plus])
    }
    guard let rect = frame(require(name)) else { fail("no frame for \(name)") }
    return CGPoint(
        x: rect.minX + rect.width * fraction.x + offset.x,
        y: rect.minY + rect.height * fraction.y + offset.y
    )
}

func glide(
    from start: CGPoint,
    to end: CGPoint,
    type: CGEventType,
    button: CGMouseButton = .left,
    steps: Int = 24
) {
    for step in 1...steps {
        let t = Double(step) / Double(steps)
        mouse(
            type,
            CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t),
            button: button
        )
        usleep(12_000)
    }
}

func windowNumbers() -> [(id: Int, bounds: CGRect, layer: Int, name: String)] {
    let list =
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return list.compactMap { info in
        guard (info[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
            let id = info[kCGWindowNumber as String] as? Int,
            let box = info[kCGWindowBounds as String] as? [String: Double]
        else { return nil }
        let bounds = CGRect(
            x: box["X"] ?? 0,
            y: box["Y"] ?? 0,
            width: box["Width"] ?? 0,
            height: box["Height"] ?? 0
        )
        return (
            id, bounds, info[kCGWindowLayer as String] as? Int ?? 0,
            info[kCGWindowName as String] as? String ?? ""
        )
    }
}

// MARK: Commands

var arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else { fail("usage: shellqa <command> …") }
let command = arguments.removeFirst()

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return value
}

func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

switch command {
case "tree":
    // tree [id] [--depth N]
    let depth = option("--depth").flatMap { Int($0) } ?? 40
    if let query = arguments.first {
        dump(require(query), depth: 0, limit: depth)
    } else {
        for (index, window) in windows().enumerated() {
            print("== window \(index + 1)")
            dump(window, depth: 0, limit: depth)
        }
    }
case "audit":
    // Every element of every window needs a role, a name and an identifier unique in its window.
    // The system's window buttons are left out: they have no identifier by design.
    var problems = 0
    var total = 0
    for (index, window) in windows().enumerated() {
        var seen: [String: Int] = [:]
        func visit(_ element: AXUIElement, isRoot: Bool) {
            let subrole = text(element, kAXSubroleAttribute) ?? ""
            if ["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"].contains(subrole) {
                return
            }
            if !isRoot {
                total += 1
                var missing: [String] = []
                let role = text(element, kAXRoleAttribute) ?? ""
                if role.isEmpty || role == "AXUnknown" { missing.append("role") }
                let names = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { text(element, $0) }
                let value = text(element, kAXValueAttribute) ?? ""
                if names.allSatisfy(\.isEmpty) && !(role == "AXStaticText" && !value.isEmpty) {
                    missing.append("label")
                }
                if let identifier = text(element, kAXIdentifierAttribute), !identifier.isEmpty {
                    seen[identifier, default: 0] += 1
                    if seen[identifier]! > 1 { missing.append("unique identifier") }
                } else {
                    missing.append("identifier")
                }
                if !missing.isEmpty {
                    problems += 1
                    print(
                        "window \(index + 1): no \(missing.joined(separator: ", ")): \(describe(element).prefix(150))"
                    )
                }
            }
            // The parts inside a scroll bar are the system's, like the window buttons.
            if text(element, kAXRoleAttribute) == "AXScrollBar" { return }
            for child in children(element) { visit(child, isRoot: false) }
        }
        visit(window, isRoot: true)
    }
    print("\(total) elements, \(problems) with problems")
case "get":
    print(describe(require(arguments[0])))
case "has":
    exit(find(arguments[0]) == nil ? 1 : 0)
case "wait":
    // wait <id> [--gone] [--seconds N]
    let gone = flag("--gone")
    let seconds = option("--seconds").flatMap { Double($0) } ?? 5
    let deadline = Date().addingTimeInterval(seconds)
    while (find(arguments[0]) == nil) != gone {
        guard Date() < deadline else { fail("timed out waiting for \(arguments[0])") }
        usleep(100_000)
    }
case "press", "act":
    // press <id>; act <id> <action name or custom action title>
    let element = require(arguments[0])
    var name = command == "press" ? kAXPressAction as String : arguments[1]
    if command == "act" {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        let all = names as? [String] ?? []
        guard
            let match = all.first(where: { $0 == name || $0 == "AX" + name || $0.contains("Name:\(name)\n") })
        else {
            fail("no action \(name) on \(arguments[0]); has \(actions(element))")
        }
        name = match
    }
    let result = AXUIElementPerformAction(element, name as CFString)
    if result != .success { fail("action failed: \(result.rawValue)") }
case "set":
    // set <id> <value> [--attribute AXValue]
    let name = option("--attribute") ?? kAXValueAttribute as String
    let element = require(arguments[0])
    let value: AnyObject =
        switch arguments[1] {
        case "true": kCFBooleanTrue
        case "false": kCFBooleanFalse
        default: arguments[1] as CFString
        }
    let result = AXUIElementSetAttributeValue(element, name as CFString, value)
    if result != .success { fail("set failed: \(result.rawValue)") }
case "focus":
    let result = AXUIElementSetAttributeValue(
        require(arguments[0]),
        kAXFocusedAttribute as CFString,
        kCFBooleanTrue
    )
    if result != .success { fail("focus failed: \(result.rawValue)") }
case "focused":
    if let element = attribute(app, kAXFocusedUIElementAttribute) {
        print(describe(element as! AXUIElement))
    } else {
        print("none")
    }
case "menu":
    // menu <Menu> <Item> [<Subitem>]: press an item of the application's menu bar.
    guard var current = attribute(app, kAXMenuBarAttribute).map({ $0 as! AXUIElement }) else {
        fail("no menu bar")
    }
    for title in arguments {
        var next: AXUIElement?
        _ = walk(current) { element in
            guard element != current, text(element, kAXTitleAttribute) == title else { return false }
            next = element
            return true
        }
        guard let next else { fail("no menu item \(title)") }
        current = next
    }
    if flag("--print") {
        print(describe(current))
    } else {
        let result = AXUIElementPerformAction(current, kAXPressAction as CFString)
        if result != .success { fail("menu press failed: \(result.rawValue)") }
    }
case "menus":
    guard let bar = attribute(app, kAXMenuBarAttribute) else { fail("no menu bar") }
    dump(bar as! AXUIElement, depth: 0, limit: 6)
case "key":
    for combo in arguments {
        key(combo)
        usleep(60_000)
    }
case "type":
    type(arguments[0])
case "activate":
    activate()
    print(isFrontmost() ? "front" : "not front")
case "front":
    let front = frontApplication()
    print(front?.localizedName ?? "none", front?.processIdentifier == pid ? "(target)" : "")
case "close-window":
    // close-window <title>: press the close button of the first window with that title.
    guard let window = windows().first(where: { text($0, kAXTitleAttribute) == arguments[0] }),
        let button = attribute(window, kAXCloseButtonAttribute)
    else { fail("no window \(arguments[0])") }
    AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
case "window":
    // window <zoom|minimize|restore|fullscreen|state>: the first window's own controls, through accessibility.
    // A minimized window answers with another subrole, so any window with a title will do.
    guard let window = windows().first(where: { text($0, kAXTitleAttribute)?.isEmpty == false }) else {
        fail("no window")
    }
    func button(_ name: String) -> AXUIElement { attribute(window, name) as! AXUIElement }
    switch arguments[0] {
    case "zoom": AXUIElementPerformAction(button(kAXFullScreenButtonAttribute), "AXZoomWindow" as CFString)
    case "minimize": AXUIElementPerformAction(button(kAXMinimizeButtonAttribute), kAXPressAction as CFString)
    case "restore": AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    case "fullscreen":
        AXUIElementPerformAction(button(kAXFullScreenButtonAttribute), kAXPressAction as CFString)
    default: break
    }
    usleep(200_000)
    let rect = frame(window) ?? .zero
    print(
        "frame=[\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))]",
        "minimized=\(attribute(window, kAXMinimizedAttribute) as? Bool ?? false)",
        "fullscreen=\(attribute(window, "AXFullScreen") as? Bool ?? false)"
    )
case "raise":
    // raise <window index or title>
    let window =
        Int(arguments[0]).map { windows()[$0 - 1] } ?? windows().first {
            text($0, kAXTitleAttribute) == arguments[0]
        }!
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
case "frame":
    // frame <window index> x y w h
    let window = windows()[Int(arguments[0])! - 1]
    let numbers = arguments.dropFirst().compactMap { Double($0) }
    var origin = CGPoint(x: numbers[0], y: numbers[1])
    var size = CGSize(width: numbers[2], height: numbers[3])
    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
case "move":
    // move <point> [--from <point>]: glide the pointer without a button.
    requireFront()
    let end = point(arguments[0])
    let start = option("--from").map(point) ?? CGEvent(source: nil)!.location
    glide(from: start, to: end, type: .mouseMoved, steps: 12)
case "click":
    // click <point> [--button left|right|middle] [--ctrl] [--double]
    requireFront()
    let buttonName = option("--button") ?? "left"
    let modifiers: CGEventFlags =
        flag("--ctrl") ? .maskControl : flag("--cmd") ? .maskCommand : flag("--shift") ? .maskShift : []
    let count: Int64 = flag("--double") ? 2 : 1
    let target = point(arguments[0])
    let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
        buttonName == "right"
        ? (.rightMouseDown, .rightMouseUp, .right)
        : buttonName == "middle"
            ? (.otherMouseDown, .otherMouseUp, .center) : (.leftMouseDown, .leftMouseUp, .left)
    mouse(.mouseMoved, target)
    usleep(60_000)
    for click in 1...count {
        mouse(down, target, button: button, flags: modifiers, clicks: click)
        usleep(40_000)
        mouse(up, target, button: button, flags: modifiers, clicks: click)
        usleep(60_000)
    }
case "drag":
    // drag <from> <to> [--via <point>]… [--hold ms] [--escape] [--keep] [--shot path]
    // --escape presses Escape before releasing; --shot captures the screen while the button is down.
    requireFront()
    var path = [point(arguments[0])]
    var via: [CGPoint] = []
    while let middle = option("--via") { via.append(point(middle)) }
    let hold = option("--hold").flatMap { UInt32($0) } ?? 250
    let escape = flag("--escape")
    let shot = option("--shot")
    path += via + [point(arguments[1])]
    mouse(.mouseMoved, path[0])
    usleep(80_000)
    mouse(.leftMouseDown, path[0])
    usleep(120_000)
    for (start, end) in zip(path, path.dropFirst()) {
        glide(from: start, to: end, type: .leftMouseDragged)
        usleep(120_000)
    }
    usleep(hold * 1000)
    if let shot {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", shot]
        try? task.run()
        task.waitUntilExit()
    }
    if escape {
        let event = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true)!
        event.postToPid(pid)
        usleep(30_000)
        CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false)!.postToPid(pid)
        usleep(200_000)
    }
    mouse(.leftMouseUp, path[path.count - 1])
case "burst":
    // burst [--keep-front] <step>…: one short run of real input, each step one argument:
    //   move P | click P [right|middle] [ctrl|cmd|shift] [double] | down P | to P | up | wheel P N
    //   sleep MS | key COMBO | type TEXT | shot PATH (whole screen) | win PATH [index] (one window)
    //   ax ID (print the element) | press ID (accessibility press)
    // It waits for a still pointer first, stops when someone else moves the pointer or takes the
    // front, and afterwards puts the pointer and the application that was in front back.
    let keepFront = flag("--keep-front")
    // Someone else at work shows as a moving pointer or a change of the application in front.
    var still = 0
    var last = CGEvent(source: nil)!.location
    var front = frontApplication()?.processIdentifier
    for _ in 0..<100 where still < 12 {
        usleep(100_000)
        let now = CGEvent(source: nil)!.location
        let inFront = frontApplication()?.processIdentifier
        still = now == last && inFront == front ? still + 1 : 0
        last = now
        front = inFront
    }
    guard still >= 12 else { fail("BUSY: the pointer or the front application kept changing") }
    let previous = frontApplication()
    let home = CGEvent(source: nil)!.location
    requireFront()
    afterBurst = {
        guard isFrontmost() else { return }
        CGWarpMouseCursorPosition(home)
        if !keepFront, let previous, previous.processIdentifier != pid {
            bringToFront(previous.processIdentifier)
        }
    }
    usleep(150_000)
    func capture(_ arguments: [String]) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = arguments
        try? task.run()
        task.waitUntilExit()
    }
    for step in arguments {
        let words = step.split(separator: " ", maxSplits: 1).map(String.init)
        let rest = words.count > 1 ? words[1] : ""
        let parts = rest.split(separator: " ").map(String.init)
        switch words[0] {
        case "move":
            glide(
                from: lastPosted ?? CGEvent(source: nil)!.location,
                to: point(parts[0]),
                type: .mouseMoved,
                steps: 10
            )
        case "click":
            let target = point(parts[0])
            let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
                parts.contains("right")
                ? (.rightMouseDown, .rightMouseUp, .right)
                : parts.contains("middle")
                    ? (.otherMouseDown, .otherMouseUp, .center) : (.leftMouseDown, .leftMouseUp, .left)
            let modifiers: CGEventFlags =
                parts.contains("ctrl")
                ? .maskControl
                : parts.contains("cmd") ? .maskCommand : parts.contains("shift") ? .maskShift : []
            mouse(.mouseMoved, target)
            usleep(80_000)
            for click in 1...(parts.contains("double") ? 2 : 1) {
                mouse(down, target, button: button, flags: modifiers, clicks: Int64(click))
                usleep(50_000)
                mouse(up, target, button: button, flags: modifiers, clicks: Int64(click))
                usleep(70_000)
            }
        case "down":
            let target = point(parts[0])
            mouse(.mouseMoved, target)
            usleep(80_000)
            mouse(.leftMouseDown, target)
            usleep(120_000)
        case "to":
            glide(from: lastPosted!, to: point(parts[0]), type: .leftMouseDragged, steps: 16)
            usleep(100_000)
        case "up":
            mouse(.leftMouseUp, lastPosted!)
        case "wheel":
            let target = point(parts[0])
            mouse(.mouseMoved, target)
            usleep(60_000)
            let event = CGEvent(
                scrollWheelEvent2Source: source,
                units: .line,
                wheelCount: 1,
                wheel1: Int32(parts[1])!,
                wheel2: 0,
                wheel3: 0
            )!
            event.location = target
            event.post(tap: .cghidEventTap)
        case "sleep":
            // Sleep in slices, so a pointer taken away is noticed before the next step.
            var left = Int(rest)!
            while left > 0 {
                usleep(UInt32(min(left, 100) * 1000))
                left -= 100
                if !isFrontmost() { abort("Browser lost the front during a pointer burst") }
            }
        case "key": key(rest)
        case "type": type(rest)
        case "ax":
            // Print what the tree holds for an identifier now, or for the focused element.
            if rest == "focused" {
                print(
                    "focused:",
                    (attribute(app, kAXFocusedUIElementAttribute).map { describe($0 as! AXUIElement) }
                        ?? "none").prefix(160)
                )
            } else {
                print("\(rest):", (find(rest).map(describe) ?? "none").prefix(200))
            }
        case "press":
            if let element = find(rest) {
                AXUIElementPerformAction(element, kAXPressAction as CFString)
            } else {
                print("\(rest): none")
            }
        case "shot": capture(["-x", rest])
        case "win":
            let index = parts.count > 1 ? Int(parts[1])! - 1 : 0
            let normal = windowNumbers().filter { $0.layer == 0 && $0.bounds.height > 100 }
            if normal.indices.contains(index) {
                capture(["-x", "-o", "-l", String(normal[index].id), parts[0]])
            }
        default: abort("unknown step \(step)")
        }
    }
    if buttonDown != nil { mouse(.leftMouseUp, lastPosted!) }
    afterBurst()
case "wheel":
    // wheel <point> <dy lines>
    requireFront()
    let target = point(arguments[0])
    mouse(.mouseMoved, target)
    usleep(60_000)
    let event = CGEvent(
        scrollWheelEvent2Source: source,
        units: .line,
        wheelCount: 1,
        wheel1: Int32(arguments[1])!,
        wheel2: 0,
        wheel3: 0
    )!
    event.location = target
    event.post(tap: .cghidEventTap)
case "pointer":
    let location = CGEvent(source: nil)!.location
    print("\(Int(location.x)),\(Int(location.y))")
case "windows":
    for window in windowNumbers() {
        print(
            window.id,
            "layer=\(window.layer)",
            "[\(Int(window.bounds.minX)),\(Int(window.bounds.minY)) \(Int(window.bounds.width))x\(Int(window.bounds.height))]",
            window.name
        )
    }
case "shot":
    // shot <path> [--window <n, by front-to-back order of normal windows>] [--screen]
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    if flag("--screen") {
        task.arguments = ["-x", arguments[0]]
    } else {
        let index = (option("--window").flatMap { Int($0) } ?? 1) - 1
        let normal = windowNumbers().filter { $0.layer == 0 && $0.bounds.height > 100 }
        guard normal.indices.contains(index) else { fail("no window to capture") }
        task.arguments = ["-x", "-o", "-l", String(normal[index].id), arguments[0]]
    }
    try task.run()
    task.waitUntilExit()
default:
    fail("unknown command \(command)")
}
