import AppKit
import ApplicationServices
import Carbon
import Darwin
import Foundation

// touch-otp-hotkey: Native macOS global hotkey daemon & Spotlight/Raycast-style floating search palette.
// - Uses Carbon RegisterEventHotKey (zero Accessibility / Input Monitoring permissions for copy-only mode).
// - Optional auto-paste: when Accessibility permission is granted and the previously focused element
//   is an empty editable text field (e.g. a browser OTP input), automatically pastes via Cmd+V after Touch ID.
// - Reads only the secret-free ~/.config/touch-otp/index.json to display & search accounts instantly.
// - On selection, delegates Touch ID decryption + clipboard copy to `touch-otp get <alias> --wait --copy --meta`.

// MARK: - Hotkey Parsing

struct HotkeySpec {
    let raw: String
    let keyCode: UInt32
    let modifiers: UInt32
}

let keyMap: [String: UInt32] = [
    "a": UInt32(kVK_ANSI_A), "b": UInt32(kVK_ANSI_B), "c": UInt32(kVK_ANSI_C),
    "d": UInt32(kVK_ANSI_D), "e": UInt32(kVK_ANSI_E), "f": UInt32(kVK_ANSI_F),
    "g": UInt32(kVK_ANSI_G), "h": UInt32(kVK_ANSI_H), "i": UInt32(kVK_ANSI_I),
    "j": UInt32(kVK_ANSI_J), "k": UInt32(kVK_ANSI_K), "l": UInt32(kVK_ANSI_L),
    "m": UInt32(kVK_ANSI_M), "n": UInt32(kVK_ANSI_N), "o": UInt32(kVK_ANSI_O),
    "p": UInt32(kVK_ANSI_P), "q": UInt32(kVK_ANSI_Q), "r": UInt32(kVK_ANSI_R),
    "s": UInt32(kVK_ANSI_S), "t": UInt32(kVK_ANSI_T), "u": UInt32(kVK_ANSI_U),
    "v": UInt32(kVK_ANSI_V), "w": UInt32(kVK_ANSI_W), "x": UInt32(kVK_ANSI_X),
    "y": UInt32(kVK_ANSI_Y), "z": UInt32(kVK_ANSI_Z),
    "0": UInt32(kVK_ANSI_0), "1": UInt32(kVK_ANSI_1), "2": UInt32(kVK_ANSI_2),
    "3": UInt32(kVK_ANSI_3), "4": UInt32(kVK_ANSI_4), "5": UInt32(kVK_ANSI_5),
    "6": UInt32(kVK_ANSI_6), "7": UInt32(kVK_ANSI_7), "8": UInt32(kVK_ANSI_8),
    "9": UInt32(kVK_ANSI_9),
    "f1": UInt32(kVK_F1), "f2": UInt32(kVK_F2), "f3": UInt32(kVK_F3),
    "f4": UInt32(kVK_F4), "f5": UInt32(kVK_F5), "f6": UInt32(kVK_F6),
    "f7": UInt32(kVK_F7), "f8": UInt32(kVK_F8), "f9": UInt32(kVK_F9),
    "f10": UInt32(kVK_F10), "f11": UInt32(kVK_F11), "f12": UInt32(kVK_F12),
    "space": UInt32(kVK_Space), "return": UInt32(kVK_Return),
    "tab": UInt32(kVK_Tab), "escape": UInt32(kVK_Escape),
    "-": UInt32(kVK_ANSI_Minus), "=": UInt32(kVK_ANSI_Equal),
    "[": UInt32(kVK_ANSI_LeftBracket), "]": UInt32(kVK_ANSI_RightBracket),
    "\\": UInt32(kVK_ANSI_Backslash), ";": UInt32(kVK_ANSI_Semicolon),
    "'": UInt32(kVK_ANSI_Quote), ",": UInt32(kVK_ANSI_Comma),
    ".": UInt32(kVK_ANSI_Period), "/": UInt32(kVK_ANSI_Slash),
    "`": UInt32(kVK_ANSI_Grave)
]

func parseHotkey(_ raw: String) -> HotkeySpec? {
    let parts = raw.lowercased()
        .split(separator: "+")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    guard parts.count >= 2 else { return nil }

    var mods: UInt32 = 0
    var keyCode: UInt32? = nil

    for part in parts {
        switch part {
        case "cmd", "command", "super":
            mods |= UInt32(cmdKey)
        case "shift":
            mods |= UInt32(shiftKey)
        case "opt", "option", "alt":
            mods |= UInt32(optionKey)
        case "ctrl", "control":
            mods |= UInt32(controlKey)
        default:
            guard keyCode == nil, let code = keyMap[part] else { return nil }
            keyCode = code
        }
    }

    guard mods != 0, let code = keyCode else { return nil }
    return HotkeySpec(raw: raw, keyCode: code, modifiers: mods)
}

// MARK: - Index Data & Context Matching

struct OTPEntry {
    let alias: String
    let issuer: String
    let account: String
    let note: String
    let tags: [String]
    let domains: [String]
    let pinned: Bool
    var score: Int = 0
    var isRecommended: Bool = false

    init(
        alias: String,
        issuer: String,
        account: String,
        note: String,
        tags: [String],
        domains: [String],
        pinned: Bool = false,
        score: Int = 0,
        isRecommended: Bool = false
    ) {
        self.alias = alias
        self.issuer = issuer
        self.account = account
        self.note = note
        self.tags = tags
        self.domains = domains
        self.pinned = pinned
        self.score = score
        self.isRecommended = isRecommended
    }

    var searchBlob: String {
        ([alias, issuer, account, note] + tags + domains).joined(separator: " ").lowercased()
    }

    var primaryTag: String {
        tags.first ?? ""
    }

    var subtitle: String {
        var parts: [String] = []
        if !issuer.isEmpty { parts.append(issuer) }
        if !account.isEmpty { parts.append(account) }
        if !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}

func configDir() -> String {
    if let override = ProcessInfo.processInfo.environment["TOUCH_OTP_DIR"], !override.isEmpty {
        return override
    }
    return (NSHomeDirectory() as NSString).appendingPathComponent(".config/touch-otp")
}

func loadIndexEntries() -> [OTPEntry] {
    let path = (configDir() as NSString).appendingPathComponent("index.json")
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
        return []
    }
    var entries: [OTPEntry] = []
    for (alias, meta) in raw {
        let issuer = (meta["issuer"] as? String) ?? ""
        let account = (meta["account"] as? String) ?? ""
        let note = (meta["note"] as? String) ?? ""
        let tags = (meta["tags"] as? [String]) ?? []
        let domains = (meta["domains"] as? [String]) ?? []
        let pinned = (meta["pinned"] as? Bool) ?? false
        entries.append(OTPEntry(alias: alias, issuer: issuer, account: account, note: note, tags: tags, domains: domains, pinned: pinned))
    }
    return entries.sorted { $0.alias.lowercased() < $1.alias.lowercased() }
}

func isHTTPURLString(_ raw: String?) -> String? {
    guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    let low = s.lowercased()
    guard low.hasPrefix("http://") || low.hasPrefix("https://") else { return nil }
    return s
}

func axURLAttribute(_ el: AXUIElement, _ attr: String) -> String? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref else {
        return nil
    }
    if let u = val as? URL { return isHTTPURLString(u.absoluteString) }
    if let s = val as? String { return isHTTPURLString(s) }
    return nil
}

func axElementAttribute(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
          let val = ref, CFGetTypeID(val) == AXUIElementGetTypeID() else {
        return nil
    }
    return (val as! AXUIElement)
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
          let arr = ref as? [AnyObject] else {
        return []
    }
    return arr.compactMap { item in
        CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
    }
}

// Reads active web page URL directly via Accessibility (works for ALL Chromium/WebKit/Firefox browsers
// including custom Chromium apps without needing per-browser AppleScript whitelists).
func detectURLFromAX(pid: pid_t, focusedElement: AXUIElement?) -> String {
    guard AXIsProcessTrusted() else { return "" }

    // 1) Fast path: walk up AXParent from focused element to AXWebArea / AXWindow (<1ms)
    var cur = focusedElement
    var hops = 0
    while let el = cur, hops < 16 {
        if let u = axURLAttribute(el, "AXURL") ?? axURLAttribute(el, kAXDocumentAttribute) {
            return u
        }
        cur = axElementAttribute(el, kAXParentAttribute)
        hops += 1
    }

    // 2) Fallback: inspect AXFocusedWindow's AXDocument / shallow BFS for AXWebArea -> AXURL
    let appEl = AXUIElementCreateApplication(pid)
    guard let win = axElementAttribute(appEl, kAXFocusedWindowAttribute) else { return "" }
    if let u = axURLAttribute(win, kAXDocumentAttribute) ?? axURLAttribute(win, "AXURL") {
        return u
    }

    var queue: [(AXUIElement, Int)] = [(win, 0)]
    var visited = 0
    while !queue.isEmpty && visited < 48 {
        let (node, depth) = queue.removeFirst()
        visited += 1
        if depth > 0 {
            let role = axStringAttribute(node, kAXRoleAttribute)
            if role == "AXWebArea" {
                if let u = axURLAttribute(node, "AXURL") ?? axURLAttribute(node, kAXDocumentAttribute) {
                    return u
                }
            }
        }
        if depth < 5 {
            for child in axChildren(node).prefix(12) {
                queue.append((child, depth + 1))
            }
        }
    }
    return ""
}

func detectFrontBrowserURL(frontApp: NSRunningApplication?, focusedElement: AXUIElement? = nil) -> String {
    guard let app = frontApp else { return "" }

    // Prefer universal Accessibility URL detection when granted (supports all browsers, zero AppleScript prompt)
    let axURL = detectURLFromAX(pid: app.processIdentifier, focusedElement: focusedElement)
    if !axURL.isEmpty {
        return axURL
    }

    let bid = app.bundleIdentifier ?? ""
    let chromiumMap: [String: String] = [
        "com.google.Chrome": "Google Chrome",
        "com.brave.Browser": "Brave Browser",
        "company.thebrowser.Browser": "Arc",
        "com.microsoft.edgemac": "Microsoft Edge",
        "org.chromium.Chromium": "Chromium",
    ]
    var script: String? = nil
    if bid == "com.apple.Safari" {
        script = "tell application \"Safari\" to if (count of windows) > 0 then return URL of current tab of front window"
    } else if let appName = chromiumMap[bid] {
        script = "tell application \"\(appName)\" to if (count of windows) > 0 then return URL of active tab of front window"
    }
    guard let appleScript = script else { return "" }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", appleScript]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = Pipe()
    do {
        try proc.run()
        let deadline = Date().addingTimeInterval(0.25)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if proc.isRunning {
            proc.terminate()
            return ""
        }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        return ""
    }
}

func rankEntries(_ entries: [OTPEntry], context: String) -> ([OTPEntry], String) {
    let ctx = context.lowercased()
    var host = ""
    if let url = URL(string: context), let h = url.host?.lowercased() {
        host = h
    }
    let stopwords: Set<String> = ["http", "https", "www", "com", "cn", "net", "org", "io", "app", "login", "signin", "auth", "sso", "console", "account", "portal"]
    let ctxTokens = Set(
        ctx.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !stopwords.contains($0) }
    )

    var ranked = entries
    for i in 0..<ranked.count {
        var score = 0
        let e = ranked[i]
        if !host.isEmpty {
            for d in e.domains {
                let dl = d.lowercased()
                if host == dl || host.hasSuffix("." + dl) {
                    score += 120
                    break
                }
            }
        }
        if !ctx.isEmpty {
            let issuerL = e.issuer.lowercased()
            if issuerL.count >= 3 && ctx.contains(issuerL) {
                score += 45
            }
            let aliasTokens = e.alias.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }
            for t in aliasTokens where ctxTokens.contains(t) {
                score += 15
            }
            let noteL = e.note.lowercased()
            for t in ctxTokens where t.count >= 3 && noteL.contains(t) {
                score += 10
            }
        }
        ranked[i].score = score
        ranked[i].isRecommended = false
    }

    ranked.sort {
        if $0.score != $1.score { return $0.score > $1.score }
        if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
        return $0.alias.lowercased() < $1.alias.lowercased()
    }

    if let top = ranked.first, top.score >= 40 {
        let secondScore = ranked.count > 1 ? ranked[1].score : 0
        if top.score > secondScore {
            ranked[0].isRecommended = true
        }
    }
    return (ranked, host)
}

func filterEntries(_ entries: [OTPEntry], query: String) -> [OTPEntry] {
    let tokens = query.lowercased()
        .split(whereSeparator: { $0.isWhitespace })
        .map(String.init)
    if tokens.isEmpty { return entries }

    var matched: [(OTPEntry, Int)] = []
    for e in entries {
        let blob = e.searchBlob
        let aliasL = e.alias.lowercased()
        let issuerL = e.issuer.lowercased()
        var ok = true
        var qScore = e.score
        for tok in tokens {
            if !blob.contains(tok) {
                ok = false
                break
            }
            if aliasL == tok { qScore += 200 }
            else if aliasL.hasPrefix(tok) { qScore += 90 }
            else if aliasL.contains(tok) { qScore += 50 }
            else if issuerL.contains(tok) { qScore += 35 }
            else { qScore += 15 }
        }
        if ok {
            matched.append((e, qScore))
        }
    }
    matched.sort {
        if $0.1 != $1.1 { return $0.1 > $1.1 }
        if $0.0.alias.count != $1.0.alias.count { return $0.0.alias.count < $1.0.alias.count }
        if $0.0.pinned != $1.0.pinned { return $0.0.pinned && !$1.0.pinned }
        return $0.0.alias.lowercased() < $1.0.alias.lowercased()
    }
    return matched.map { $0.0 }
}

// MARK: - Optional Auto-Paste (Accessibility Empty TextField Detection)

func isEmptyEditableTextField(
    role: String?,
    subrole: String?,
    value: String?,
    placeholder: String?,
    isEditable: Bool,
    isEnabled: Bool,
    numberOfCharacters: Int? = nil
) -> Bool {
    guard isEnabled, isEditable else { return false }
    let allowedRoles: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]
    let allowedSubroles: Set<String> = ["AXSecureTextField", "AXSearchField"]
    let roleOK = (role.map { allowedRoles.contains($0) } ?? false) ||
                 (subrole.map { allowedSubroles.contains($0) } ?? false)
    guard roleOK else { return false }

    let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
        if let ph = placeholder {
            let phTrimmed = ph.trimmingCharacters(in: .whitespacesAndNewlines)
            if !phTrimmed.isEmpty && trimmed == phTrimmed {
                return true
            }
        }
        return false
    }
    // Guard against AXSecureTextField hiding non-empty text as nil/empty AXValue while reporting char count > 0
    if let n = numberOfCharacters, n > 0 {
        return false
    }
    return true
}

func isContainerAXRole(_ role: String?) -> Bool {
    guard let r = role, !r.isEmpty else { return true }
    let containerRoles: Set<String> = [
        "AXWindow", "AXWebArea", "AXGroup", "AXScrollArea",
        "AXSplitGroup", "AXTabGroup", "AXApplication", "AXUnknown",
        "AXSheet", "AXToolbar", "AXLayoutArea"
    ]
    return containerRoles.contains(r)
}

func axStringAttribute(_ el: AXUIElement, _ attr: String) -> String? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref else {
        return nil
    }
    if let s = val as? String { return s }
    if let n = val as? NSNumber { return n.stringValue }
    return nil
}

func axIntAttribute(_ el: AXUIElement, _ attr: String) -> Int? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref else {
        return nil
    }
    if let n = val as? NSNumber { return n.intValue }
    return nil
}

func axOptionalBoolAttribute(_ el: AXUIElement, _ attr: String) -> Bool? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref else {
        return nil
    }
    if let b = val as? Bool { return b }
    if let n = val as? NSNumber { return n.boolValue }
    return nil
}

func axBoolAttribute(_ el: AXUIElement, _ attr: String, defaultValue: Bool) -> Bool {
    return axOptionalBoolAttribute(el, attr) ?? defaultValue
}

func axAttributeIsSettable(_ el: AXUIElement, _ attr: String) -> Bool {
    var settable: DarwinBoolean = false
    guard AXUIElementIsAttributeSettable(el, attr as CFString, &settable) == .success else {
        return false
    }
    return settable.boolValue
}

func queryFocusedAXElement(appEl: AXUIElement, pid: pid_t) -> AXUIElement? {
    var focusedRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
       let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
        return (ref as! AXUIElement)
    }
    let sysWide = AXUIElementCreateSystemWide()
    var sysRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &sysRef) == .success,
       let ref = sysRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
        let el = ref as! AXUIElement
        var elPid: pid_t = -1
        if AXUIElementGetPid(el, &elPid) == .success && elPid == pid {
            return el
        }
    }
    return nil
}

enum FocusInspectionState {
    case emptyInput
    case coldUnknown
    case notInput
}

struct FocusInspectionResult {
    let state: FocusInspectionState
    let element: AXUIElement?
}

func resolveFocusedAXElement(pid: pid_t) -> AXUIElement? {
    let appEl = AXUIElementCreateApplication(pid)
    var el = queryFocusedAXElement(appEl: appEl, pid: pid)
    let initialRole = el.flatMap { axStringAttribute($0, kAXRoleAttribute) }

    // Chromium/Electron browsers lazily construct their web accessibility tree only after
    // AXEnhancedUserInterface or AXManualAccessibility is enabled on the application element.
    // Cold-start initialization across IPC can take ~200-400ms; warm calls return immediately (<2ms).
    if el == nil || isContainerAXRole(initialRole) {
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.035)
            if let next = queryFocusedAXElement(appEl: appEl, pid: pid) {
                el = next
                let nextRole = axStringAttribute(next, kAXRoleAttribute)
                if !isContainerAXRole(nextRole) {
                    return next
                }
            }
        }
    }
    return el
}

func inspectFocusedInput(pid: pid_t, bundleId: String? = nil, logContext: String? = nil) -> FocusInspectionResult {
    let trusted = AXIsProcessTrusted()
    guard trusted else {
        if let ctx = logContext {
            fputs("touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=false -> auto_paste=false\n", stderr)
        }
        return FocusInspectionResult(state: .notInput, element: nil)
    }
    guard let focusedEl = resolveFocusedAXElement(pid: pid) else {
        if let ctx = logContext {
            fputs("touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=true focused=none -> state=cold_unknown\n", stderr)
        }
        return FocusInspectionResult(state: .coldUnknown, element: nil)
    }

    let role = axStringAttribute(focusedEl, kAXRoleAttribute)
    let subrole = axStringAttribute(focusedEl, kAXSubroleAttribute)
    let value = axStringAttribute(focusedEl, kAXValueAttribute)
    let placeholder = axStringAttribute(focusedEl, kAXPlaceholderValueAttribute)
    let numChars = axIntAttribute(focusedEl, kAXNumberOfCharactersAttribute)
    let isEnabled = axBoolAttribute(focusedEl, kAXEnabledAttribute, defaultValue: true)

    let isEditable: Bool
    if axOptionalBoolAttribute(focusedEl, "AXReadOnly") == true {
        isEditable = false
    } else if let explicitEditable = axOptionalBoolAttribute(focusedEl, "AXEditable") {
        isEditable = explicitEditable
    } else {
        isEditable = axAttributeIsSettable(focusedEl, kAXValueAttribute) ||
                     axAttributeIsSettable(focusedEl, kAXSelectedTextAttribute)
    }

    let result = isEmptyEditableTextField(
        role: role,
        subrole: subrole,
        value: value,
        placeholder: placeholder,
        isEditable: isEditable,
        isEnabled: isEnabled,
        numberOfCharacters: numChars
    )
    let state: FocusInspectionState = result ? .emptyInput : .notInput
    if let ctx = logContext {
        fputs(
            "touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=true role=\(role ?? "nil") subrole=\(subrole ?? "nil") editable=\(isEditable) enabled=\(isEnabled) chars=\(numChars.map(String.init) ?? "nil") -> auto_paste=\(result)\n",
            stderr
        )
    }
    return FocusInspectionResult(state: state, element: focusedEl)
}

func writeRuntimeState(autoPasteEnabled: Bool) {
    let dir = configDir()
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = (dir as NSString).appendingPathComponent("hotkey-state.json")
    let payload: [String: Any] = [
        "pid": Int(ProcessInfo.processInfo.processIdentifier),
        "accessibility_trusted": AXIsProcessTrusted(),
        "auto_paste_enabled": autoPasteEnabled,
        "updated_at": Int(Date().timeIntervalSince1970),
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
        return
    }
    let tmp = path + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
    try? data.write(to: URL(fileURLWithPath: tmp), options: .atomic)
    chmod(tmp, 0o600)
    _ = rename(tmp, path)
}

func postCmdV() -> Bool {
    guard AXIsProcessTrusted(),
          let src = CGEventSource(stateID: .hidSystemState),
          let keyDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
        return false
    }
    keyDown.flags = .maskCommand
    keyUp.flags = .maskCommand
    keyDown.post(tap: .cghidEventTap)
    keyUp.post(tap: .cghidEventTap)
    return true
}

// MARK: - Running touch-otp get via PTY (human interactive session)

func runGetAndCopy(
    cliPath: String,
    alias: String,
    previousApp: NSRunningApplication? = nil,
    shouldAutoPaste: Bool = false,
    onFinish: (() -> Void)? = nil
) {
    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            if let onFinish = onFinish {
                DispatchQueue.main.async { onFinish() }
            }
        }
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            fputs("touch-otp-hotkey: openpty failed\n", stderr)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cliPath)
        proc.arguments = ["get", alias, "--wait", "--copy", "--meta"]
        var env = ProcessInfo.processInfo.environment
        let home = env["HOME"] ?? NSHomeDirectory()
        let basePath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(basePath)"
        env.removeValue(forKey: "TOUCH_OTP_AGENT_MODE")
        proc.environment = env

        let stdinHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinHandle
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        defer {
            if masterFD >= 0 { close(masterFD) }
        }

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            fputs("touch-otp-hotkey: failed to run \(cliPath): \(error)\n", stderr)
            return
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        if proc.terminationStatus == 0 {
            var remaining = 30
            if let obj = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
               let rem = obj["remaining"] as? Int {
                remaining = rem
            }

            var pasted = false
            if shouldAutoPaste, let targetApp = previousApp,
               targetApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                DispatchQueue.main.sync {
                    _ = targetApp.activate(options: [])
                }
                Thread.sleep(forTimeInterval: 0.16)

                var frontPID: pid_t = -1
                DispatchQueue.main.sync {
                    frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                }
                if frontPID == targetApp.processIdentifier &&
                   inspectFocusedInput(pid: targetApp.processIdentifier, bundleId: targetApp.bundleIdentifier, logContext: "post-auth").state == .emptyInput {
                    pasted = postCmdV()
                }
            }

            if pasted {
                sendNotification(
                    title: "touch-otp · \(alias)",
                    body: "验证码已自动填入并复制（有效期 \(remaining)s）"
                )
            } else {
                sendNotification(
                    title: "touch-otp · \(alias)",
                    body: "验证码已复制到剪贴板（有效期 \(remaining)s），直接 Cmd+V 粘贴"
                )
            }
        } else {
            let errText = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !errText.isEmpty && !errText.lowercased().contains("cancel") {
                sendNotification(title: "touch-otp · 取消或失败", body: errText.components(separatedBy: "\n").last ?? "Touch ID 未通过")
            }
        }
    }
}

func sendNotification(title: String, body: String) {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    let script = "display notification \"\(esc(body))\" with title \"\(esc(title))\""
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", script]
    proc.standardOutput = Pipe()
    proc.standardError = Pipe()
    try? proc.run()
}

// MARK: - Styled Components

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class TagBadgeView: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 0.75

        label.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(tag: String) {
        if tag.isEmpty {
            isHidden = true
            return
        }
        isHidden = false
        label.stringValue = tag

        let color = badgeColor(for: tag)
        label.textColor = color
        layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        layer?.borderColor = color.withAlphaComponent(0.32).cgColor
    }

    private func badgeColor(for tag: String) -> NSColor {
        let lower = tag.lowercased()
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if lower == "personal" {
            return isDark ? NSColor(calibratedRed: 0.30, green: 0.85, blue: 0.48, alpha: 1.0) : .systemGreen
        }
        if lower.hasSuffix("-org") || lower.contains("root") || lower.contains("admin") {
            return isDark ? NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.25, alpha: 1.0) : .systemOrange
        }
        let darkPalette: [NSColor] = [
            NSColor(calibratedRed: 0.42, green: 0.76, blue: 1.0, alpha: 1.0),
            NSColor(calibratedRed: 0.35, green: 0.84, blue: 0.88, alpha: 1.0),
            NSColor(calibratedRed: 0.62, green: 0.65, blue: 1.0, alpha: 1.0),
            NSColor(calibratedRed: 0.78, green: 0.56, blue: 1.0, alpha: 1.0),
        ]
        let lightPalette: [NSColor] = [.systemBlue, .systemTeal, .systemIndigo, .systemPurple]
        let palette = isDark ? darkPalette : lightPalette
        let hash = lower.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

final class OTPRowView: NSTableCellView {
    private let card = NSView()
    private let starIcon = NSImageView()
    private let aliasLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let tagBadge = TagBadgeView()
    private let enterHint = NSTextField(labelWithString: "⏎ Touch ID")
    private var aliasLeadingToCard: NSLayoutConstraint!
    private var aliasLeadingToStar: NSLayoutConstraint!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.borderWidth = 1
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        starIcon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "star.fill", accessibilityDescription: "Recommended") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            starIcon.image = img.withSymbolConfiguration(cfg)
            starIcon.contentTintColor = .systemYellow
        }
        card.addSubview(starIcon)

        aliasLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        aliasLabel.textColor = .labelColor
        aliasLabel.lineBreakMode = .byTruncatingTail
        aliasLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(aliasLabel)

        subtitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(subtitleLabel)

        tagBadge.translatesAutoresizingMaskIntoConstraints = false
        tagBadge.setContentHuggingPriority(.required, for: .horizontal)
        tagBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        card.addSubview(tagBadge)

        enterHint.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        enterHint.textColor = .secondaryLabelColor
        enterHint.translatesAutoresizingMaskIntoConstraints = false
        enterHint.setContentHuggingPriority(.required, for: .horizontal)
        enterHint.setContentCompressionResistancePriority(.required, for: .horizontal)
        card.addSubview(enterHint)

        aliasLeadingToCard = aliasLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12)
        aliasLeadingToStar = aliasLabel.leadingAnchor.constraint(equalTo: starIcon.trailingAnchor, constant: 6)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            card.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),

            starIcon.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            starIcon.centerYAnchor.constraint(equalTo: aliasLabel.centerYAnchor),
            starIcon.widthAnchor.constraint(equalToConstant: 13),
            starIcon.heightAnchor.constraint(equalToConstant: 13),

            aliasLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),

            tagBadge.leadingAnchor.constraint(equalTo: aliasLabel.trailingAnchor, constant: 8),
            tagBadge.centerYAnchor.constraint(equalTo: aliasLabel.centerYAnchor),
            tagBadge.trailingAnchor.constraint(lessThanOrEqualTo: enterHint.leadingAnchor, constant: -8),

            enterHint.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            enterHint.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            subtitleLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: enterHint.leadingAnchor, constant: -10),
            subtitleLabel.topAnchor.constraint(equalTo: aliasLabel.bottomAnchor, constant: 3),
            subtitleLabel.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -7),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(entry: OTPEntry, isSelected: Bool) {
        aliasLabel.stringValue = entry.alias
        subtitleLabel.stringValue = entry.subtitle
        tagBadge.configure(tag: entry.primaryTag)

        starIcon.isHidden = !entry.isRecommended
        aliasLeadingToCard.isActive = !entry.isRecommended
        aliasLeadingToStar.isActive = entry.isRecommended

        enterHint.isHidden = !isSelected
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isSelected {
            if isDark {
                card.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
                card.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
            } else {
                card.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
                card.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor
            }
        } else {
            card.layer?.backgroundColor = NSColor.clear.cgColor
            card.layer?.borderColor = NSColor.clear.cgColor
        }
    }
}

// MARK: - Search Palette Controller

final class PaletteController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
    private let cliPath: String
    private let pickOnceMode: Bool
    private let autoPasteEnabled: Bool

    private var panel: FloatingPanel!
    private var searchField: NSTextField!
    private var countBadge: NSTextField!
    private var tableView: NSTableView!
    private var scrollView: NSScrollView!
    private var footerLeft: NSTextField!
    private var footerRight: NSTextField!
    private var emptyLabel: NSTextField!

    private var allEntries: [OTPEntry] = []
    private var filteredEntries: [OTPEntry] = []
    private var selectedIndex: Int = 0
    private var previousApp: NSRunningApplication?
    private var preShowFocusState: FocusInspectionState = .notInput
    private var isVisible = false

    init(cliPath: String, pickOnceMode: Bool, autoPasteEnabled: Bool = true) {
        self.cliPath = cliPath
        self.pickOnceMode = pickOnceMode
        self.autoPasteEnabled = autoPasteEnabled
        super.init()
        buildUI()
    }

    private func buildUI() {
        let width: CGFloat = 660
        let height: CGFloat = 456

        panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.delegate = self

        let visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        visual.material = .popover
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 16
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
        panel.contentView = visual

        // Header bar
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(header)

        let searchIcon = NSImageView()
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            searchIcon.image = img.withSymbolConfiguration(cfg)
            searchIcon.contentTintColor = .secondaryLabelColor
        }
        header.addSubview(searchIcon)

        searchField = NSTextField()
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 17.5, weight: .regular)
        searchField.textColor = .labelColor
        searchField.placeholderAttributedString = NSAttributedString(
            string: "搜索动态口令（空格分多词，如 git work）...",
            attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: 17, weight: .regular)
            ]
        )
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(searchField)

        countBadge = NSTextField(labelWithString: "")
        countBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        countBadge.textColor = .tertiaryLabelColor
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        countBadge.setContentHuggingPriority(.required, for: .horizontal)
        header.addSubview(countBadge)

        let topDivider = NSView()
        topDivider.wantsLayer = true
        topDivider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(topDivider)

        // Table (.plain style removes macOS inset asymmetry so left/right card margins match)
        tableView = NSTableView()
        if #available(macOS 11.0, *) {
            tableView.style = .plain
        }
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.rowHeight = 56
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("otp"))
        col.width = width
        col.minWidth = width
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowSingleClicked)
        tableView.doubleAction = #selector(rowDoubleClicked)

        scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(scrollView)

        emptyLabel = NSTextField(labelWithString: "没有匹配的动态口令")
        emptyLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(emptyLabel)

        let bottomDivider = NSView()
        bottomDivider.wantsLayer = true
        bottomDivider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(bottomDivider)

        // Footer bar
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(footer)

        let touchIcon = NSImageView()
        touchIcon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "touchid", accessibilityDescription: "Touch ID") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            touchIcon.image = img.withSymbolConfiguration(cfg)
            touchIcon.contentTintColor = .controlAccentColor
        }
        footer.addSubview(touchIcon)

        footerLeft = NSTextField(labelWithString: "Touch ID 硬件保护")
        footerLeft.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        footerLeft.textColor = .secondaryLabelColor
        footerLeft.lineBreakMode = .byTruncatingTail
        footerLeft.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(footerLeft)

        footerRight = NSTextField(labelWithString: "↑↓ 选择  ·  ⏎ Touch ID 取码  ·  Esc 关闭")
        footerRight.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        footerRight.textColor = .tertiaryLabelColor
        footerRight.translatesAutoresizingMaskIntoConstraints = false
        footerRight.setContentHuggingPriority(.required, for: .horizontal)
        footer.addSubview(footerRight)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: visual.topAnchor),
            header.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 56),

            searchIcon.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 18),
            searchIcon.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 20),
            searchIcon.heightAnchor.constraint(equalToConstant: 20),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: countBadge.leadingAnchor, constant: -10),
            searchField.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            countBadge.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -18),
            countBadge.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            topDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),

            footer.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: visual.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 34),

            touchIcon.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            touchIcon.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            touchIcon.widthAnchor.constraint(equalToConstant: 14),
            touchIcon.heightAnchor.constraint(equalToConstant: 14),

            footerLeft.leadingAnchor.constraint(equalTo: touchIcon.trailingAnchor, constant: 6),
            footerLeft.trailingAnchor.constraint(lessThanOrEqualTo: footerRight.leadingAnchor, constant: -10),
            footerLeft.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            footerRight.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            footerRight.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
    }

    func toggle() {
        if isVisible {
            dismiss(restorePreviousApp: true)
        } else {
            show()
        }
    }

    func show() {
        writeRuntimeState(autoPasteEnabled: autoPasteEnabled)
        previousApp = NSWorkspace.shared.frontmostApplication
        var focusedElement: AXUIElement? = nil
        if let prev = previousApp,
           prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            if autoPasteEnabled {
                let focusRes = inspectFocusedInput(
                    pid: prev.processIdentifier,
                    bundleId: prev.bundleIdentifier,
                    logContext: "pre-show"
                )
                preShowFocusState = focusRes.state
                focusedElement = focusRes.element
            } else {
                preShowFocusState = .notInput
                if AXIsProcessTrusted() {
                    focusedElement = queryFocusedAXElement(
                        appEl: AXUIElementCreateApplication(prev.processIdentifier),
                        pid: prev.processIdentifier
                    )
                }
            }
        } else {
            preShowFocusState = .notInput
        }

        let browserURL = detectFrontBrowserURL(frontApp: previousApp, focusedElement: focusedElement)
        let loaded = loadIndexEntries()
        let (ranked, host) = rankEntries(loaded, context: browserURL)
        if !host.isEmpty {
            fputs("touch-otp-hotkey: context host=\(host) recommended=\(ranked.first?.isRecommended == true ? (ranked.first?.alias ?? "none") : "none")\n", stderr)
        }

        allEntries = ranked
        filteredEntries = ranked
        selectedIndex = 0
        searchField.stringValue = ""

        if !host.isEmpty, let first = ranked.first, first.isRecommended {
            footerLeft.stringValue = "已匹配当前页面：\(host)"
        } else {
            footerLeft.stringValue = "touch-otp · Touch ID 硬件保护"
        }
        footerRight.stringValue = (preShowFocusState == .emptyInput)
            ? "↑↓ 选择  ·  ⏎ Touch ID 自动填入  ·  Esc 关闭"
            : "↑↓ 选择  ·  ⏎ Touch ID 复制  ·  Esc 关闭"

        // Dynamic height based on entry count (compact when few entries, scrollable when many)
        let visibleRows = max(3, min(7, filteredEntries.count))
        let panelHeight = CGFloat(56 + 1 + 8 + visibleRows * 56 + 1 + 34)
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            let x = vf.midX - panel.frame.width / 2
            let y = vf.minY + vf.height * 0.62 - panelHeight / 2
            panel.setFrame(NSRect(x: x, y: max(vf.minY + 40, y), width: panel.frame.width, height: panelHeight), display: true)
        }

        refreshList()
        isVisible = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
    }

    private func dismiss(restorePreviousApp: Bool) {
        guard isVisible else { return }
        isVisible = false
        panel.orderOut(nil)
        if restorePreviousApp, let prev = previousApp, prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prev.activate(options: [])
        }
        if pickOnceMode {
            NSApp.terminate(nil)
        }
    }

    private func confirmSelection() {
        guard selectedIndex >= 0 && selectedIndex < filteredEntries.count else { return }
        let alias = filteredEntries[selectedIndex].alias
        let prev = previousApp
        let shouldAutoPaste = autoPasteEnabled && (preShowFocusState == .emptyInput || preShowFocusState == .coldUnknown)
        isVisible = false
        panel.orderOut(nil)
        if let prev = prev, prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prev.activate(options: [])
        }
        runGetAndCopy(
            cliPath: cliPath,
            alias: alias,
            previousApp: prev,
            shouldAutoPaste: shouldAutoPaste
        ) { [weak self] in
            if self?.pickOnceMode == true {
                NSApp.terminate(nil)
            }
        }
    }

    private func refreshList() {
        tableView.reloadData()
        emptyLabel.isHidden = !filteredEntries.isEmpty
        if allEntries.isEmpty {
            countBadge.stringValue = "0"
        } else if filteredEntries.count == allEntries.count {
            countBadge.stringValue = "\(allEntries.count)"
        } else {
            countBadge.stringValue = "\(filteredEntries.count) / \(allEntries.count)"
        }
        if selectedIndex >= filteredEntries.count {
            selectedIndex = max(0, filteredEntries.count - 1)
        }
        if !filteredEntries.isEmpty {
            tableView.scrollRowToVisible(selectedIndex)
        }
    }

    private func moveSelection(delta: Int) {
        guard !filteredEntries.isEmpty else { return }
        let next = (selectedIndex + delta + filteredEntries.count) % filteredEntries.count
        let prev = selectedIndex
        selectedIndex = next
        tableView.reloadData(forRowIndexes: IndexSet([prev, next]), columnIndexes: IndexSet(integer: 0))
        tableView.scrollRowToVisible(selectedIndex)
    }

    // MARK: NSTextFieldDelegate (live search & keyboard navigation)

    func controlTextDidChange(_ obj: Notification) {
        filteredEntries = filterEntries(allEntries, query: searchField.stringValue)
        selectedIndex = 0
        refreshList()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) ||
           commandSelector == #selector(NSResponder.insertTab(_:)) {
            moveSelection(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) ||
           commandSelector == #selector(NSResponder.insertBacktab(_:)) {
            moveSelection(delta: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            confirmSelection()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss(restorePreviousApp: true)
            return true
        }
        return false
    }

    // MARK: NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        dismiss(restorePreviousApp: false)
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredEntries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("OTPRowView")
        let view = (tableView.makeView(withIdentifier: id, owner: self) as? OTPRowView) ?? OTPRowView()
        view.identifier = id
        view.configure(entry: filteredEntries[row], isSelected: row == selectedIndex)
        return view
    }

    @objc private func rowSingleClicked() {
        let row = tableView.clickedRow
        guard row >= 0 && row < filteredEntries.count else { return }
        let prev = selectedIndex
        selectedIndex = row
        tableView.reloadData(forRowIndexes: IndexSet([prev, row]), columnIndexes: IndexSet(integer: 0))
        panel.makeFirstResponder(searchField)
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0 && row < filteredEntries.count else { return }
        selectedIndex = row
        confirmSelection()
    }
}

// MARK: - Main Entrypoint

var globalPalette: PaletteController?

func hotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    DispatchQueue.main.async {
        globalPalette?.toggle()
    }
    return noErr
}

var keyArg = "cmd+shift+f12"
var execArg = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/touch-otp")
var checkOnly = false
var checkAccessibility = false
var autoPasteEnabled = true
var pickOnce = false
var selfTest = false

var idx = 1
let args = CommandLine.arguments
while idx < args.count {
    switch args[idx] {
    case "--key":
        idx += 1
        if idx < args.count { keyArg = args[idx] }
    case "--exec":
        idx += 1
        if idx < args.count { execArg = args[idx] }
    case "--check":
        checkOnly = true
    case "--check-accessibility":
        checkAccessibility = true
    case "--no-auto-paste":
        autoPasteEnabled = false
    case "--auto-paste":
        autoPasteEnabled = true
    case "--pick-once":
        pickOnce = true
    case "--self-test":
        selfTest = true
    case "-h", "--help":
        print("Usage: touch-otp-hotkey [--key <combo>] [--exec <touch-otp-path>] [--no-auto-paste] [--check] [--check-accessibility] [--pick-once] [--self-test]")
        exit(0)
    default:
        fputs("touch-otp-hotkey: unknown argument: \(args[idx])\n", stderr)
        exit(1)
    }
    idx += 1
}

if checkAccessibility {
    print(AXIsProcessTrusted() ? "GRANTED" : "NOT_GRANTED")
    exit(0)
}

if selfTest {
    func expect(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("FAIL: \(msg)\n", stderr)
            exit(1)
        }
    }

    // 1. Hotkey parser tests
    let s1 = parseHotkey("cmd+shift+f12")
    expect(s1 != nil && s1!.keyCode == UInt32(kVK_F12) && s1!.modifiers == UInt32(cmdKey | shiftKey), "parse cmd+shift+f12")
    let s2 = parseHotkey("ctrl+opt+o")
    expect(s2 != nil && s2!.keyCode == UInt32(kVK_ANSI_O) && s2!.modifiers == UInt32(controlKey | optionKey), "parse ctrl+opt+o")
    let s3 = parseHotkey("CMD + ALT + Space")
    expect(s3 != nil && s3!.keyCode == UInt32(kVK_Space), "parse case-insensitive with spaces")
    expect(parseHotkey("f12") == nil, "reject key without modifier")
    expect(parseHotkey("cmd+shift") == nil, "reject modifiers without key")
    expect(parseHotkey("cmd+a+b") == nil, "reject multiple non-modifier keys")
    expect(parseHotkey("cmd+nonexistent") == nil, "reject unknown key")
    expect(parseHotkey("") == nil, "reject empty string")

    // 2. Context ranking tests
    let sample = [
        OTPEntry(alias: "work-github", issuer: "GitHub", account: "alice-work", note: "Engineering GitHub", tags: ["Work"], domains: ["github.com"]),
        OTPEntry(alias: "work-org-aws", issuer: "AWS", account: "prod-root", note: "Production root", tags: ["Work-Org"], domains: ["signin.aws.amazon.com"]),
        OTPEntry(alias: "personal-bitwarden", issuer: "Bitwarden", account: "alice@gmail.com", note: "个人密码库", tags: ["Personal"], domains: ["vault.bitwarden.com"]),
    ]
    let (r1, h1) = rankEntries(sample, context: "https://gist.github.com/login")
    expect(h1 == "gist.github.com", "extract subdomain host")
    expect(r1.first?.alias == "work-github" && r1.first?.isRecommended == true, "subdomain recommends work-github")

    let (r2, _) = rankEntries(sample, context: "https://unknown.example.org/login")
    expect(r2.allSatisfy { !$0.isRecommended }, "no recommendation on unrelated domain")

    // 3. Exact multi-token search filtering tests (any order, shorter-alias tiebreak, full-width space, CJK)
    let sampleSearch = [
        OTPEntry(alias: "work-github", issuer: "GitHub", account: "alice-work", note: "Engineering GitHub", tags: ["Work"], domains: ["github.com"]),
        OTPEntry(alias: "work-org-github-root", issuer: "GitHub", account: "org-admin", note: "Org Root GitHub", tags: ["Work-Org"], domains: ["github.com"]),
        OTPEntry(alias: "work-org-aws", issuer: "AWS", account: "prod-root", note: "Production root", tags: ["Work-Org"], domains: ["signin.aws.amazon.com"]),
        OTPEntry(alias: "personal-bitwarden", issuer: "Bitwarden", account: "alice@gmail.com", note: "个人密码库", tags: ["Personal"], domains: ["vault.bitwarden.com"]),
    ]
    let fOrg = filterEntries(sampleSearch, query: "org")
    expect(fOrg.count == 2 && fOrg.allSatisfy { $0.alias.contains("org") }, "substring 'org' matches only Work-Org entries, never personal-bitwarden/gmail")
    let fMultiRev = filterEntries(sampleSearch, query: "git work")
    expect(fMultiRev.count == 2 && fMultiRev[0].alias == "work-github", "reversed multi-keyword 'git work' ranks shorter 'work-github' first")
    let fMulti3 = filterEntries(sampleSearch, query: "org git root")
    expect(fMulti3.count == 1 && fMulti3[0].alias == "work-org-github-root", "3-token query 'org git root' narrows to exact match")
    let fFullWidth = filterEntries(sampleSearch, query: "git\u{3000}work")
    expect(fFullWidth.count == 2 && fFullWidth[0].alias == "work-github", "full-width CJK space splits multi-keyword query")
    let fNoMatch = filterEntries(sampleSearch, query: "git aws")
    expect(fNoMatch.isEmpty, "mutually exclusive tokens 'git aws' return 0 results")
    let fCjk = filterEntries(sampleSearch, query: "密码库")
    expect(fCjk.count == 1 && fCjk[0].alias == "personal-bitwarden", "CJK note search matches personal-bitwarden")
    let fEmpty = filterEntries(sampleSearch, query: "   ")
    expect(fEmpty.count == sampleSearch.count, "empty query returns all entries")

    // 4. Auto-paste empty text field detection tests
    expect(isEmptyEditableTextField(role: "AXTextField", subrole: nil, value: "", placeholder: "6-digit code", isEditable: true, isEnabled: true), "empty editable AXTextField allows auto-paste")
    expect(isEmptyEditableTextField(role: "AXTextField", subrole: "AXSecureTextField", value: "   ", placeholder: nil, isEditable: true, isEnabled: true), "whitespace-only AXSecureTextField allows auto-paste")
    expect(isEmptyEditableTextField(role: "AXTextField", subrole: nil, value: "Enter OTP", placeholder: "Enter OTP", isEditable: true, isEnabled: true), "placeholder-mirrored AXTextField allows auto-paste")
    expect(!isEmptyEditableTextField(role: "AXTextField", subrole: nil, value: "123456", placeholder: nil, isEditable: true, isEnabled: true), "non-empty AXTextField refuses auto-paste")
    expect(!isEmptyEditableTextField(role: "AXTextField", subrole: nil, value: "", placeholder: nil, isEditable: false, isEnabled: true), "read-only AXTextField refuses auto-paste")
    expect(!isEmptyEditableTextField(role: "AXTextField", subrole: nil, value: "", placeholder: nil, isEditable: true, isEnabled: false), "disabled AXTextField refuses auto-paste")
    expect(!isEmptyEditableTextField(role: "AXTextArea", subrole: nil, value: "", placeholder: nil, isEditable: true, isEnabled: true), "multi-line AXTextArea refuses auto-paste (safe in chat/editors)")
    expect(!isEmptyEditableTextField(role: "AXButton", subrole: nil, value: "", placeholder: nil, isEditable: true, isEnabled: true), "non-text AXButton refuses auto-paste")
    expect(!isEmptyEditableTextField(role: "AXTextField", subrole: "AXSecureTextField", value: nil, placeholder: nil, isEditable: true, isEnabled: true, numberOfCharacters: 6), "hidden-value AXSecureTextField with 6 chars refuses auto-paste")
    expect(isEmptyEditableTextField(role: "AXTextField", subrole: "AXSecureTextField", value: nil, placeholder: nil, isEditable: true, isEnabled: true, numberOfCharacters: 0), "empty AXSecureTextField with 0 chars allows auto-paste")
    expect(isContainerAXRole("AXWindow") && isContainerAXRole("AXWebArea") && isContainerAXRole(nil), "container roles trigger browser AX activation")
    expect(!isContainerAXRole("AXTextField") && !isContainerAXRole("AXSearchField"), "text field roles are leaf inputs")

    // 5. HTTP URL helper & pinned tie-breaker tests
    expect(isHTTPURLString("https://ops.example.com/mfa") == "https://ops.example.com/mfa", "accepts https URL")
    expect(isHTTPURLString("file:///tmp/a.html") == nil, "rejects file:// URL")
    let samplePinned = [
        OTPEntry(alias: "a-normal", issuer: "Example", account: "u1", note: "", tags: ["Work"], domains: [], pinned: false),
        OTPEntry(alias: "z-pinned", issuer: "Example", account: "u2", note: "", tags: ["Work"], domains: [], pinned: true),
    ]
    let (rPinned, _) = rankEntries(samplePinned, context: "")
    expect(rPinned.first?.alias == "z-pinned", "pinned entry ranks ahead on tied score")

    print("SWIFT_SELF_TEST_OK (33 assertions passed)")
    exit(0)
}

if !pickOnce {
    guard let spec = parseHotkey(keyArg) else {
        fputs("touch-otp-hotkey: invalid hotkey '\(keyArg)' (example: cmd+shift+f12 or ctrl+opt+o)\n", stderr)
        exit(1)
    }
    if checkOnly {
        print("OK \(spec.raw) keyCode=\(spec.keyCode) modifiers=\(spec.modifiers)")
        exit(0)
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    globalPalette = PaletteController(cliPath: execArg, pickOnceMode: false, autoPasteEnabled: autoPasteEnabled)

    var eventType = EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard),
        eventKind: UInt32(kEventHotKeyPressed)
    )
    var handlerRef: EventHandlerRef?
    let installStatus = InstallEventHandler(
        GetApplicationEventTarget(),
        hotKeyHandler,
        1,
        &eventType,
        nil,
        &handlerRef
    )
    guard installStatus == noErr else {
        fputs("touch-otp-hotkey: InstallEventHandler failed (\(installStatus))\n", stderr)
        exit(1)
    }

    let hotKeyID = EventHotKeyID(signature: OSType(0x544F5450), id: 1) // 'TOTP'
    var hotKeyRef: EventHotKeyRef?
    let regStatus = RegisterEventHotKey(
        spec.keyCode,
        spec.modifiers,
        hotKeyID,
        GetApplicationEventTarget(),
        0,
        &hotKeyRef
    )
    guard regStatus == noErr else {
        fputs("touch-otp-hotkey: RegisterEventHotKey failed (\(regStatus)) for '\(spec.raw)'\n", stderr)
        exit(1)
    }

    writeRuntimeState(autoPasteEnabled: autoPasteEnabled)
    let axState = AXIsProcessTrusted() ? "trusted" : "untrusted"
    fputs("touch-otp-hotkey: listening on \(spec.raw) (native search palette, accessibility=\(axState))\n", stderr)
    app.run()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    globalPalette = PaletteController(cliPath: execArg, pickOnceMode: true, autoPasteEnabled: autoPasteEnabled)
    DispatchQueue.main.async {
        globalPalette?.show()
    }
    app.run()
}
