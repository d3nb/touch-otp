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

let reverseKeyMap: [UInt32: String] = {
    var m: [UInt32: String] = [:]
    for (name, code) in keyMap {
        m[code] = name
    }
    return m
}()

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

func formatKeyCombo(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String? {
    let flags = modifiers.intersection([.command, .control, .option, .shift])
    // Require at least one non-shift modifier (Cmd / Ctrl / Opt) so Shift+letter typing is never hijacked
    let hasPrimary = flags.contains(.command) || flags.contains(.control) || flags.contains(.option)
    guard hasPrimary, let keyName = reverseKeyMap[UInt32(keyCode)] else { return nil }

    var parts: [String] = []
    if flags.contains(.command) { parts.append("cmd") }
    if flags.contains(.control) { parts.append("ctrl") }
    if flags.contains(.option) { parts.append("opt") }
    if flags.contains(.shift) { parts.append("shift") }
    parts.append(keyName)
    return parts.joined(separator: "+")
}

func displayHotkey(_ raw: String) -> String {
    guard let spec = parseHotkey(raw) else { return raw }
    var symbols: [String] = []
    if (spec.modifiers & UInt32(controlKey)) != 0 { symbols.append("⌃") }
    if (spec.modifiers & UInt32(optionKey)) != 0 { symbols.append("⌥") }
    if (spec.modifiers & UInt32(shiftKey)) != 0 { symbols.append("⇧") }
    if (spec.modifiers & UInt32(cmdKey)) != 0 { symbols.append("⌘") }
    let keyName = reverseKeyMap[spec.keyCode] ?? raw
    let prettyKey: String
    switch keyName {
    case "space": prettyKey = "Space"
    case "return": prettyKey = "⏎"
    case "tab": prettyKey = "⇥"
    case "escape": prettyKey = "Esc"
    default: prettyKey = keyName.uppercased()
    }
    symbols.append(prettyKey)
    return symbols.joined(separator: " ")
}

struct HotkeyConfig {
    var key: String
    var autoPaste: Bool
}

func hotkeyConfigPath() -> String {
    return (configDir() as NSString).appendingPathComponent("hotkey.json")
}

func loadHotkeyConfig(fallbackKey: String, fallbackAutoPaste: Bool) -> HotkeyConfig {
    let path = hotkeyConfigPath()
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return HotkeyConfig(key: fallbackKey, autoPaste: fallbackAutoPaste)
    }
    let key = (obj["key"] as? String).flatMap { parseHotkey($0) != nil ? $0 : nil } ?? fallbackKey
    let autoPaste = (obj["auto_paste"] as? Bool) ?? fallbackAutoPaste
    return HotkeyConfig(key: key, autoPaste: autoPaste)
}

func saveHotkeyConfig(_ cfg: HotkeyConfig) {
    let dir = configDir()
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = hotkeyConfigPath()
    let payload: [String: Any] = [
        "key": cfg.key,
        "auto_paste": cfg.autoPaste,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
        return
    }
    let tmp = path + ".tmp.\(ProcessInfo.processInfo.processIdentifier)"
    try? data.write(to: URL(fileURLWithPath: tmp), options: .atomic)
    chmod(tmp, 0o600)
    _ = rename(tmp, path)
}

final class HotkeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private let hotKeyID = EventHotKeyID(signature: OSType(0x544F5450), id: 1) // 'TOTP'
    private(set) var currentKey: String = ""

    func register(keyCombo: String) -> Result<HotkeySpec, NSError> {
        guard let spec = parseHotkey(keyCombo) else {
            return .failure(NSError(domain: "touch-otp", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效的快捷键组合：\(keyCombo)"]))
        }
        let prevKey = currentKey
        unregister()

        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            spec.keyCode,
            spec.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let validRef = ref {
            hotKeyRef = validRef
            currentKey = spec.raw
            return .success(spec)
        }
        // Roll back to previous working hotkey if new combo conflicts
        if !prevKey.isEmpty, let prevSpec = parseHotkey(prevKey) {
            var rollbackRef: EventHotKeyRef?
            if RegisterEventHotKey(prevSpec.keyCode, prevSpec.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &rollbackRef) == noErr {
                hotKeyRef = rollbackRef
                currentKey = prevKey
            }
        }
        return .failure(NSError(domain: "touch-otp", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "快捷键冲突或无法注册（OSStatus \(status)）"]))
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    func resume() {
        guard hotKeyRef == nil, !currentKey.isEmpty else { return }
        _ = register(keyCombo: currentKey)
    }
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
    let allowedRoles: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]
    let allowedSubroles: Set<String> = ["AXSecureTextField", "AXSearchField"]

    // Fast short-circuit: skip remaining AX IPC roundtrips immediately for non-text controls
    let roleMatch = role.map { allowedRoles.contains($0) } ?? false
    let subrole: String? = roleMatch ? nil : axStringAttribute(focusedEl, kAXSubroleAttribute)
    let subroleMatch = subrole.map { allowedSubroles.contains($0) } ?? false
    guard roleMatch || subroleMatch else {
        if let ctx = logContext {
            fputs(
                "touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=true role=\(role ?? "nil") subrole=\(subrole ?? "nil") -> auto_paste=false\n",
                stderr
            )
        }
        return FocusInspectionResult(state: .notInput, element: focusedEl)
    }

    let isEnabled = axBoolAttribute(focusedEl, kAXEnabledAttribute, defaultValue: true)
    guard isEnabled else {
        if let ctx = logContext {
            fputs("touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=true role=\(role ?? "nil") enabled=false -> auto_paste=false\n", stderr)
        }
        return FocusInspectionResult(state: .notInput, element: focusedEl)
    }

    // Fast editability check: AXValue settable is true on 99% of inputs in 1 IPC
    let isEditable: Bool
    if axAttributeIsSettable(focusedEl, kAXValueAttribute) || axAttributeIsSettable(focusedEl, kAXSelectedTextAttribute) {
        isEditable = true
    } else if axOptionalBoolAttribute(focusedEl, "AXReadOnly") == true {
        isEditable = false
    } else {
        isEditable = axOptionalBoolAttribute(focusedEl, "AXEditable") ?? false
    }
    guard isEditable else {
        if let ctx = logContext {
            fputs("touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=true role=\(role ?? "nil") editable=false -> auto_paste=false\n", stderr)
        }
        return FocusInspectionResult(state: .notInput, element: focusedEl)
    }

    // Lazy emptiness check: skip Placeholder & NumberOfCharacters IPCs when AXValue is already ""
    let value = axStringAttribute(focusedEl, kAXValueAttribute)
    var placeholder: String? = nil
    var numChars: Int? = nil
    if value == nil {
        numChars = axIntAttribute(focusedEl, kAXNumberOfCharactersAttribute)
    } else if !(value!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
        placeholder = axStringAttribute(focusedEl, kAXPlaceholderValueAttribute)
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
            "touch-otp-hotkey: \(ctx) app=\(bundleId ?? "unknown") trusted=true role=\(role ?? "nil") editable=true chars=\(numChars.map(String.init) ?? (value?.count).map(String.init) ?? "nil") -> auto_paste=\(result)\n",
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
        // Auto-paste completes in <100ms, so only wait for next TOTP window when <=1s remains (avoids silent 5s stalls)
        let minRem = shouldAutoPaste ? "2" : "4"
        proc.arguments = ["get", alias, "--wait", "--min-remaining", minRem, "--copy", "--meta"]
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

            let postAuthStart = CFAbsoluteTimeGetCurrent()
            var pasted = false
            if shouldAutoPaste, let targetApp = previousApp,
               targetApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                var frontPID: pid_t = -1
                DispatchQueue.main.sync {
                    frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                    if frontPID != targetApp.processIdentifier {
                        _ = targetApp.activate(options: [])
                    }
                }
                if frontPID != targetApp.processIdentifier {
                    for _ in 0..<10 {
                        Thread.sleep(forTimeInterval: 0.015)
                        DispatchQueue.main.sync {
                            frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                        }
                        if frontPID == targetApp.processIdentifier {
                            break
                        }
                    }
                }
                if frontPID == targetApp.processIdentifier &&
                   inspectFocusedInput(pid: targetApp.processIdentifier, bundleId: targetApp.bundleIdentifier, logContext: "post-auth").state == .emptyInput {
                    pasted = postCmdV()
                }
                let postMs = Int((CFAbsoluteTimeGetCurrent() - postAuthStart) * 1000)
                fputs("touch-otp-hotkey: post-auth done pasted=\(pasted) paste_ms=\(postMs) remaining=\(remaining)s\n", stderr)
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
    var onOpenSettings: (() -> Void)?
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    private func handleShortcutEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Match physical comma key (kVK_ANSI_Comma) so Cmd+, works under both English and Chinese IME
        if mods == .command && (event.keyCode == UInt16(kVK_ANSI_Comma) || event.charactersIgnoringModifiers == ",") {
            if let handler = onOpenSettings {
                handler()
                return true
            }
        }
        if mods.isEmpty && event.keyCode == UInt16(kVK_Escape) {
            if let handler = onEscape {
                handler()
                return true
            }
        }
        return false
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && handleShortcutEvent(event) {
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleShortcutEvent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleShortcutEvent(event) { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let handler = onEscape {
            handler()
        } else {
            super.cancelOperation(sender)
        }
    }
}

final class DynamicVisualEffectView: NSVisualEffectView {
    var onAppearanceChanged: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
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

        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = badgeColor(for: tag, isDark: isDark)
        label.textColor = color
        appearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.withAlphaComponent(isDark ? 0.16 : 0.12).cgColor
            layer?.borderColor = color.withAlphaComponent(isDark ? 0.34 : 0.28).cgColor
        }
    }

    private func badgeColor(for tag: String, isDark: Bool) -> NSColor {
        let lower = tag.lowercased()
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
        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        appearance.performAsCurrentDrawingAppearance {
            if isSelected {
                if isDark {
                    card.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
                    card.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
                } else {
                    card.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.13).cgColor
                    card.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.34).cgColor
                }
            } else {
                card.layer?.backgroundColor = NSColor.clear.cgColor
                card.layer?.borderColor = NSColor.clear.cgColor
            }
        }
    }
}

// MARK: - Native GUI Preferences Panel (Hotkey Recorder & Auto-Paste)

final class SettingsPanelController: NSObject, NSWindowDelegate {
    private let panel: FloatingPanel
    private let hotkeyManager: HotkeyManager?
    private let getConfig: () -> HotkeyConfig
    private let onConfigUpdated: (HotkeyConfig) -> Void
    private let onClosed: () -> Void

    private let shortcutPill = NSTextField(labelWithString: "")
    private let recordButton = NSButton(title: "修改快捷键", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let autoPasteSwitch = NSSwitch()
    private let axStatusLabel = NSTextField(labelWithString: "")
    private var visualView: DynamicVisualEffectView!
    private let div1 = NSView()
    private let div2 = NSView()
    private let pillContainer = NSView()

    private var isRecording = false
    private var keyMonitor: Any?

    init(
        hotkeyManager: HotkeyManager?,
        getConfig: @escaping () -> HotkeyConfig,
        onConfigUpdated: @escaping (HotkeyConfig) -> Void,
        onClosed: @escaping () -> Void
    ) {
        self.hotkeyManager = hotkeyManager
        self.getConfig = getConfig
        self.onConfigUpdated = onConfigUpdated
        self.onClosed = onClosed

        let width: CGFloat = 436
        let height: CGFloat = 252
        panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        buildUI(width: width, height: height)
    }

    private func buildUI(width: CGFloat, height: CGFloat) {
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        panel.onEscape = { [weak self] in
            guard let self = self else { return }
            if self.isRecording {
                self.stopRecording(restoreHotkey: true)
                self.refreshState()
            } else {
                self.close()
                self.onClosed()
            }
        }

        let visual = DynamicVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        visual.material = .popover
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 14
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.onAppearanceChanged = { [weak self] in
            self?.applyThemeColors()
        }
        visualView = visual
        panel.contentView = visual

        // Header
        let gearIcon = NSImageView()
        gearIcon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "Settings") {
            gearIcon.image = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
            gearIcon.contentTintColor = .controlAccentColor
        }
        visual.addSubview(gearIcon)

        let titleLabel = NSTextField(labelWithString: "TouchOTP 快捷键与偏好设置")
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(titleLabel)

        let closeBtn = NSButton(title: "", target: self, action: #selector(closeClicked))
        closeBtn.isBordered = false
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close") {
            closeBtn.image = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular))
            closeBtn.contentTintColor = .secondaryLabelColor
        }
        visual.addSubview(closeBtn)

        div1.wantsLayer = true
        div1.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(div1)

        // Row 1: Hotkey recorder
        let keyTitle = NSTextField(labelWithString: "全局呼出快捷键")
        keyTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        keyTitle.textColor = .labelColor
        keyTitle.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(keyTitle)

        pillContainer.wantsLayer = true
        pillContainer.layer?.cornerRadius = 7
        pillContainer.layer?.borderWidth = 1
        pillContainer.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(pillContainer)

        shortcutPill.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        shortcutPill.textColor = .labelColor
        shortcutPill.alignment = .center
        shortcutPill.translatesAutoresizingMaskIntoConstraints = false
        pillContainer.addSubview(shortcutPill)

        recordButton.bezelStyle = .rounded
        recordButton.target = self
        recordButton.action = #selector(toggleRecording)
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(recordButton)

        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(statusLabel)

        div2.wantsLayer = true
        div2.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(div2)

        // Row 2: Auto-paste toggle
        let apTitle = NSTextField(labelWithString: "空输入框自动填入")
        apTitle.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        apTitle.textColor = .labelColor
        apTitle.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(apTitle)

        let apSub = NSTextField(labelWithString: "仅当原焦点为空白单行输入框时，Touch ID 后自动 Cmd+V")
        apSub.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        apSub.textColor = .secondaryLabelColor
        apSub.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(apSub)

        autoPasteSwitch.target = self
        autoPasteSwitch.action = #selector(autoPasteToggled)
        autoPasteSwitch.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(autoPasteSwitch)

        // Row 3: Accessibility status & open button
        axStatusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        axStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(axStatusLabel)

        let axButton = NSButton(title: "打开辅助功能设置", target: self, action: #selector(openAccessibilitySettings))
        axButton.bezelStyle = .rounded
        axButton.controlSize = .small
        axButton.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(axButton)

        // Footer hint
        let hintLabel = NSTextField(labelWithString: "实时保存至 ~/.config/touch-otp/hotkey.json · 改键无需重启或重新授权")
        hintLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            gearIcon.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            gearIcon.topAnchor.constraint(equalTo: visual.topAnchor, constant: 16),
            gearIcon.widthAnchor.constraint(equalToConstant: 16),
            gearIcon.heightAnchor.constraint(equalToConstant: 16),

            titleLabel.leadingAnchor.constraint(equalTo: gearIcon.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: gearIcon.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -14),
            closeBtn.centerYAnchor.constraint(equalTo: gearIcon.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            div1.topAnchor.constraint(equalTo: gearIcon.bottomAnchor, constant: 14),
            div1.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            div1.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            div1.heightAnchor.constraint(equalToConstant: 1),

            keyTitle.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            keyTitle.topAnchor.constraint(equalTo: div1.bottomAnchor, constant: 18),

            recordButton.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -18),
            recordButton.centerYAnchor.constraint(equalTo: keyTitle.centerYAnchor),

            pillContainer.trailingAnchor.constraint(equalTo: recordButton.leadingAnchor, constant: -10),
            pillContainer.centerYAnchor.constraint(equalTo: keyTitle.centerYAnchor),
            pillContainer.heightAnchor.constraint(equalToConstant: 26),
            pillContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),

            shortcutPill.leadingAnchor.constraint(equalTo: pillContainer.leadingAnchor, constant: 10),
            shortcutPill.trailingAnchor.constraint(equalTo: pillContainer.trailingAnchor, constant: -10),
            shortcutPill.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            statusLabel.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -18),
            statusLabel.topAnchor.constraint(equalTo: keyTitle.bottomAnchor, constant: 8),

            div2.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 14),
            div2.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            div2.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -18),
            div2.heightAnchor.constraint(equalToConstant: 1),

            apTitle.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            apTitle.topAnchor.constraint(equalTo: div2.bottomAnchor, constant: 14),

            apSub.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            apSub.topAnchor.constraint(equalTo: apTitle.bottomAnchor, constant: 3),

            autoPasteSwitch.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -18),
            autoPasteSwitch.centerYAnchor.constraint(equalTo: apTitle.centerYAnchor, constant: 6),

            axStatusLabel.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            axStatusLabel.topAnchor.constraint(equalTo: apSub.bottomAnchor, constant: 14),

            axButton.trailingAnchor.constraint(equalTo: visual.trailingAnchor, constant: -18),
            axButton.centerYAnchor.constraint(equalTo: axStatusLabel.centerYAnchor),

            hintLabel.leadingAnchor.constraint(equalTo: visual.leadingAnchor, constant: 18),
            hintLabel.bottomAnchor.constraint(equalTo: visual.bottomAnchor, constant: -12),
        ])
        applyThemeColors()
    }

    private func applyThemeColors() {
        let appearance = visualView.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        appearance.performAsCurrentDrawingAppearance {
            visualView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.18 : 0.14).cgColor
            div1.layer?.backgroundColor = NSColor.separatorColor.cgColor
            div2.layer?.backgroundColor = NSColor.separatorColor.cgColor
            pillContainer.layer?.borderColor = NSColor.separatorColor.cgColor
            pillContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(isDark ? 0.35 : 0.65).cgColor
        }
    }

    func show(relativeTo parentFrame: NSRect) {
        stopRecording(restoreHotkey: false)
        applyThemeColors()
        refreshState()
        let x = parentFrame.midX - panel.frame.width / 2
        let y = parentFrame.midY - panel.frame.height / 2
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        stopRecording(restoreHotkey: true)
        panel.orderOut(nil)
    }

    private func refreshState() {
        let cfg = getConfig()
        shortcutPill.stringValue = displayHotkey(cfg.key)
        recordButton.title = isRecording ? "按下新快捷键…" : "修改快捷键"
        recordButton.isEnabled = (hotkeyManager != nil)
        if hotkeyManager == nil {
            statusLabel.stringValue = "当前为单次选择模式；运行 touch-otp hotkey install 后可实时改键"
            statusLabel.textColor = .secondaryLabelColor
        } else if !isRecording {
            statusLabel.stringValue = "支持 ⌘ / ⌃ / ⌥ + 字母 / 数字 / F1–F12（例如 ⌘⇧F12、⌃⌥O）"
            statusLabel.textColor = .secondaryLabelColor
        }
        autoPasteSwitch.state = cfg.autoPaste ? .on : .off
        let trusted = AXIsProcessTrusted()
        axStatusLabel.stringValue = trusted ? "● 辅助功能已授权（支持自动填入）" : "● 未授权辅助功能（当前仅复制）"
        axStatusLabel.textColor = trusted ? .systemGreen : .systemOrange
    }

    @objc private func toggleRecording() {
        if isRecording {
            stopRecording(restoreHotkey: true)
            refreshState()
            return
        }
        isRecording = true
        hotkeyManager?.unregister()
        recordButton.title = "按下新快捷键…"
        shortcutPill.stringValue = "等待按键…"
        statusLabel.stringValue = "请直接按下新的组合键，按 Esc 取消"
        statusLabel.textColor = .controlAccentColor

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.isRecording else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == UInt16(kVK_Escape) && mods.isEmpty {
                self.stopRecording(restoreHotkey: true)
                self.refreshState()
                return nil
            }
            guard let combo = formatKeyCombo(keyCode: event.keyCode, modifiers: mods) else {
                self.statusLabel.stringValue = "需包含 ⌘ / ⌃ / ⌥ 修饰键且为支持的按键，请重试或按 Esc 取消"
                self.statusLabel.textColor = .systemOrange
                return nil
            }
            if let mgr = self.hotkeyManager {
                switch mgr.register(keyCombo: combo) {
                case .success:
                    var cfg = self.getConfig()
                    cfg.key = combo
                    saveHotkeyConfig(cfg)
                    self.onConfigUpdated(cfg)
                    self.stopRecording(restoreHotkey: false)
                    self.shortcutPill.stringValue = displayHotkey(combo)
                    self.recordButton.title = "修改快捷键"
                    self.statusLabel.stringValue = "已生效：\(displayHotkey(combo))（\(combo)）"
                    self.statusLabel.textColor = .systemGreen
                    fputs("touch-otp-hotkey: updated hotkey via GUI -> \(combo)\n", stderr)
                case .failure(let err):
                    self.statusLabel.stringValue = err.localizedDescription
                    self.statusLabel.textColor = .systemRed
                }
            }
            return nil
        }
    }

    private func stopRecording(restoreHotkey: Bool) {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
        if isRecording {
            isRecording = false
            if restoreHotkey {
                hotkeyManager?.resume()
            }
        }
    }

    @objc private func autoPasteToggled() {
        var cfg = getConfig()
        cfg.autoPaste = (autoPasteSwitch.state == .on)
        saveHotkeyConfig(cfg)
        onConfigUpdated(cfg)
        writeRuntimeState(autoPasteEnabled: cfg.autoPaste)
        statusLabel.stringValue = cfg.autoPaste ? "已开启空输入框自动填入" : "已切换为仅复制到剪贴板"
        statusLabel.textColor = .secondaryLabelColor
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        let appURL = URL(fileURLWithPath: (configDir() as NSString).appendingPathComponent("TouchOTP.app"))
        if FileManager.default.fileExists(atPath: appURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([appURL])
        }
    }

    @objc private func closeClicked() {
        close()
        onClosed()
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
        onClosed()
    }
}

// MARK: - Search Palette Controller

final class PaletteController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
    private let cliPath: String
    private let pickOnceMode: Bool
    private let hotkeyManager: HotkeyManager?
    var currentConfig: HotkeyConfig

    private var panel: FloatingPanel!
    private var visualView: DynamicVisualEffectView!
    private let topDivider = NSView()
    private let bottomDivider = NSView()
    private var searchField: NSTextField!
    private var countBadge: NSTextField!
    private var tableView: NSTableView!
    private var scrollView: NSScrollView!
    private var footerLeft: NSTextField!
    private var footerRight: NSTextField!
    private var settingsButton: NSButton!
    private var emptyLabel: NSTextField!
    private var settingsController: SettingsPanelController?

    private var allEntries: [OTPEntry] = []
    private var filteredEntries: [OTPEntry] = []
    private var selectedIndex: Int = 0
    private var previousApp: NSRunningApplication?
    private var preShowFocusState: FocusInspectionState = .notInput
    private var isVisible = false
    private var isSettingsOpen = false

    init(cliPath: String, pickOnceMode: Bool, config: HotkeyConfig, hotkeyManager: HotkeyManager? = nil) {
        self.cliPath = cliPath
        self.pickOnceMode = pickOnceMode
        self.currentConfig = config
        self.hotkeyManager = hotkeyManager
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
        panel.onOpenSettings = { [weak self] in
            self?.openSettings()
        }
        panel.onEscape = { [weak self] in
            self?.dismiss(restorePreviousApp: true)
        }

        let visual = DynamicVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        visual.material = .popover
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 16
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 1
        visual.onAppearanceChanged = { [weak self] in
            self?.applyThemeColors()
            self?.tableView?.reloadData()
        }
        visualView = visual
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

        topDivider.wantsLayer = true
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

        bottomDivider.wantsLayer = true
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

        settingsButton = NSButton(title: "", target: self, action: #selector(openSettings))
        settingsButton.isBordered = false
        settingsButton.toolTip = "快捷键与自动填入设置 (⌘,)"
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            settingsButton.image = img.withSymbolConfiguration(cfg)
            settingsButton.contentTintColor = .secondaryLabelColor
        }
        footer.addSubview(settingsButton)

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

            footerRight.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -10),
            footerRight.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            settingsButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            settingsButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 18),
            settingsButton.heightAnchor.constraint(equalToConstant: 18),
        ])
        applyThemeColors()
    }

    private func applyThemeColors() {
        let appearance = visualView.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        appearance.performAsCurrentDrawingAppearance {
            visualView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.18 : 0.14).cgColor
            topDivider.layer?.backgroundColor = NSColor.separatorColor.cgColor
            bottomDivider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }

    func toggle() {
        if isVisible {
            dismiss(restorePreviousApp: true)
        } else {
            show()
        }
    }

    func show() {
        applyThemeColors()
        writeRuntimeState(autoPasteEnabled: currentConfig.autoPaste)
        previousApp = NSWorkspace.shared.frontmostApplication
        var focusedElement: AXUIElement? = nil
        if let prev = previousApp,
           prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            if currentConfig.autoPaste {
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

    @objc private func openSettings() {
        guard isVisible, !isSettingsOpen else { return }
        isSettingsOpen = true
        if settingsController == nil {
            settingsController = SettingsPanelController(
                hotkeyManager: hotkeyManager,
                getConfig: { [weak self] in
                    self?.currentConfig ?? HotkeyConfig(key: "cmd+shift+f12", autoPaste: true)
                },
                onConfigUpdated: { [weak self] updated in
                    self?.currentConfig = updated
                    self?.updateFooterRightHint()
                },
                onClosed: { [weak self] in
                    guard let self = self else { return }
                    self.isSettingsOpen = false
                    if self.isVisible {
                        self.panel.makeKeyAndOrderFront(nil)
                        self.panel.makeFirstResponder(self.searchField)
                    }
                }
            )
        }
        settingsController?.show(relativeTo: panel.frame)
    }

    private func updateFooterRightHint() {
        footerRight.stringValue = (currentConfig.autoPaste && preShowFocusState == .emptyInput)
            ? "↑↓ 选择  ·  ⏎ Touch ID 自动填入  ·  Esc 关闭"
            : "↑↓ 选择  ·  ⏎ Touch ID 复制  ·  Esc 关闭"
    }

    private func dismiss(restorePreviousApp: Bool) {
        guard isVisible else { return }
        if isSettingsOpen {
            isSettingsOpen = false
            settingsController?.close()
        }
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
        let shouldAutoPaste = currentConfig.autoPaste && (preShowFocusState == .emptyInput || preShowFocusState == .coldUnknown)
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
        if isSettingsOpen { return }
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

    // 6. Hotkey reverse formatter & display symbol tests
    expect(formatKeyCombo(keyCode: UInt16(kVK_F12), modifiers: [.command, .shift]) == "cmd+shift+f12", "format Cmd+Shift+F12")
    expect(formatKeyCombo(keyCode: UInt16(kVK_ANSI_O), modifiers: [.control, .option]) == "ctrl+opt+o", "format Ctrl+Opt+O")
    expect(formatKeyCombo(keyCode: UInt16(kVK_ANSI_A), modifiers: [.shift]) == nil, "reject Shift+A without Cmd/Ctrl/Opt")
    expect(formatKeyCombo(keyCode: UInt16(kVK_F12), modifiers: []) == nil, "reject bare F12 without modifiers")
    expect(displayHotkey("cmd+shift+f12") == "⇧ ⌘ F12", "display cmd+shift+f12 symbols")
    expect(displayHotkey("ctrl+opt+o") == "⌃ ⌥ O", "display ctrl+opt+o symbols")

    print("SWIFT_SELF_TEST_OK (39 assertions passed)")
    exit(0)
}

var sighupSource: DispatchSourceSignal?

if !pickOnce {
    if checkOnly {
        guard let spec = parseHotkey(keyArg) else {
            fputs("touch-otp-hotkey: invalid hotkey '\(keyArg)' (example: cmd+shift+f12 or ctrl+opt+o)\n", stderr)
            exit(1)
        }
        print("OK \(spec.raw) keyCode=\(spec.keyCode) modifiers=\(spec.modifiers)")
        exit(0)
    }

    let initialConfig = loadHotkeyConfig(fallbackKey: keyArg, fallbackAutoPaste: autoPasteEnabled)
    guard parseHotkey(initialConfig.key) != nil else {
        fputs("touch-otp-hotkey: invalid hotkey '\(initialConfig.key)' (example: cmd+shift+f12 or ctrl+opt+o)\n", stderr)
        exit(1)
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let hotkeyManager = HotkeyManager()
    globalPalette = PaletteController(cliPath: execArg, pickOnceMode: false, config: initialConfig, hotkeyManager: hotkeyManager)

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

    switch hotkeyManager.register(keyCombo: initialConfig.key) {
    case .success(let spec):
        writeRuntimeState(autoPasteEnabled: initialConfig.autoPaste)
        let axState = AXIsProcessTrusted() ? "trusted" : "untrusted"
        fputs("touch-otp-hotkey: listening on \(spec.raw) (native search palette, accessibility=\(axState), auto_paste=\(initialConfig.autoPaste))\n", stderr)
    case .failure(let err):
        fputs("touch-otp-hotkey: \(err.localizedDescription) for '\(initialConfig.key)'\n", stderr)
        exit(1)
    }

    // Live-reload ~/.config/touch-otp/hotkey.json on SIGHUP (zero restart, zero recompile)
    signal(SIGHUP, SIG_IGN)
    let sigSrc = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
    sigSrc.setEventHandler {
        let fallbackKey = globalPalette?.currentConfig.key ?? keyArg
        let fallbackAP = globalPalette?.currentConfig.autoPaste ?? autoPasteEnabled
        let reloaded = loadHotkeyConfig(fallbackKey: fallbackKey, fallbackAutoPaste: fallbackAP)
        if reloaded.key != hotkeyManager.currentKey {
            switch hotkeyManager.register(keyCombo: reloaded.key) {
            case .success(let spec):
                fputs("touch-otp-hotkey: reloaded hotkey -> \(spec.raw)\n", stderr)
            case .failure(let err):
                fputs("touch-otp-hotkey: reload hotkey failed: \(err.localizedDescription)\n", stderr)
            }
        }
        globalPalette?.currentConfig = reloaded
        writeRuntimeState(autoPasteEnabled: reloaded.autoPaste)
        fputs("touch-otp-hotkey: reloaded config key=\(reloaded.key) auto_paste=\(reloaded.autoPaste)\n", stderr)
    }
    sigSrc.resume()
    sighupSource = sigSrc

    app.run()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let initialConfig = loadHotkeyConfig(fallbackKey: keyArg, fallbackAutoPaste: autoPasteEnabled)
    globalPalette = PaletteController(cliPath: execArg, pickOnceMode: true, config: initialConfig, hotkeyManager: nil)
    DispatchQueue.main.async {
        globalPalette?.show()
    }
    app.run()
}
