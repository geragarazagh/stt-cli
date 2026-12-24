// The keys of STT's CLI edition: what the windowed STT's Settings window (window.swift there) held besides the window
// itself. The recording key and the cancel key, read from the same settings (key, mods, cancelKey, cancelMods), set by
// `stt-cli key` / `stt-cli cancel-key` instead of the window's key buttons, with the window's own checks.
//
// - The key is heard by the session event tap (entry.swift, KeyTap) once Accessibility is granted. Until then a Carbon
//   RegisterEventHotKey stands in, as in the windowed STT: it needs no permission, but macOS 26 never hands it
//   Option-Command-Space (stt.md, «Lessons»), so with the default key nothing works there before the grant. It stands in over a
//   password field too, where the tap is deaf (heard, below).
// - A key is stored as a virtual key code, a physical key, so it works in every layout; it is named and parsed in the
//   Latin layout (⌘K, not ⌘Л), as the window showed it.

import AppKit
import Carbon.HIToolbox

struct Shortcut: Equatable, Sendable {
    var key: Int    // virtual key code
    var mods: Int   // Carbon modifiers: cmdKey, optionKey, controlKey, shiftKey
}

let defaultShortcut = Shortcut(key: kVK_Space, mods: cmdKey | optionKey)
let defaultCancel = Shortcut(key: kVK_Escape, mods: cmdKey)

let functionKeys: [Int: String] = [
    kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
    kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
    kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"]

private let namedKeys: [Int: String] = [
    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
    kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ForwardDelete: "⌦", kVK_Delete: "⌫", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Escape: "Esc"]

// Words a person types for the named keys (any case). The symbols themselves are taken too.
private let keyWords: [String: Int] = [
    "space": kVK_Space, "esc": kVK_Escape, "escape": kVK_Escape, "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab,
    "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "left": kVK_LeftArrow,
    "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow, "home": kVK_Home, "end": kVK_End,
    "pageup": kVK_PageUp, "pagedown": kVK_PageDown]

private let modWords: [String: Int] = [
    "cmd": cmdKey, "command": cmdKey, "⌘": cmdKey, "opt": optionKey, "option": optionKey, "alt": optionKey, "⌥": optionKey,
    "ctrl": controlKey, "control": controlKey, "⌃": controlKey, "shift": shiftKey, "⇧": shiftKey]

// The Latin character of a key, whatever layout is on.
func keyName(_ key: Int) -> String {
    if let name = functionKeys[key] ?? namedKeys[key] { return name }
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "?" }
    let data = unsafeBitCast(raw, to: CFData.self)
    let layout = unsafeBitCast(CFDataGetBytePtr(data), to: UnsafePointer<UCKeyboardLayout>.self)
    var dead: UInt32 = 0, count = 0
    var chars = [UniChar](repeating: 0, count: 4)
    UCKeyTranslate(layout, UInt16(key), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                   OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &count, &chars)
    return String(utf16CodeUnits: chars, count: count).uppercased()
}

// ⌥⌘Space: the way the window's key button showed it, macOS's order of modifiers.
func title(_ s: Shortcut) -> String {
    (s.mods & controlKey != 0 ? "⌃" : "") + (s.mods & optionKey != 0 ? "⌥" : "")
        + (s.mods & shiftKey != 0 ? "⇧" : "") + (s.mods & cmdKey != 0 ? "⌘" : "") + keyName(s.key)
}

// «opt+cmd+space», «⌥⌘Space», «ctrl-shift-f5», «cmd+esc», «esc». Letters and digits by the Latin layout (entry.swift,
// keyCode(of:)). nil: not a key.
func parseShortcut(_ raw: String) -> Shortcut? {
    var s = raw.trimmingCharacters(in: .whitespaces)
    var mods = 0
    // Leading symbols, as the key is printed.
    while let c = s.first, let m = modWords[String(c)] { mods |= m; s.removeFirst() }
    var parts = s.split(whereSeparator: { $0 == "+" || $0 == "-" || $0 == " " }).map { String($0) }
    if s.hasSuffix("+") || s.hasSuffix("-") { parts.append(String(s.last!)) }   // cmd++ means the plus key
    guard let last = parts.popLast() else { return nil }
    for p in parts { guard let m = modWords[p.lowercased()] else { return nil }; mods |= m }
    let word = last.lowercased()
    if let k = keyWords[word] { return Shortcut(key: k, mods: mods) }
    if let k = namedKeys.first(where: { $0.value.lowercased() == word })?.key { return Shortcut(key: k, mods: mods) }
    if let k = functionKeys.first(where: { $0.value.lowercased() == word })?.key { return Shortcut(key: k, mods: mods) }
    guard last.count == 1 else { return nil }
    let k = keyCode(of: word)
    // A sign typed with Shift is pressed with it: cmd++ is ⇧⌘=. A digit is its key whatever the layout has there (French).
    if last.first?.isNumber != true, keyName(k).lowercased() != word { mods |= shiftKey }
    // keyCode(of:) falls back to V when the layout has no such character.
    guard k != kVK_ANSI_V || word == "v" else { return nil }
    return Shortcut(key: k, mods: mods)
}

// Keys macOS lists as its own. Most never reach the app; the ones that do are named as a conflict.
func takenByMacOS(_ s: Shortcut) -> Bool {
    var list: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&list) == noErr, let all = list?.takeRetainedValue() as? [[String: Any]] else { return false }
    let mask = cmdKey | optionKey | controlKey | shiftKey
    return all.contains {
        ($0[kHISymbolicHotKeyEnabled] as? Bool) == true && ($0[kHISymbolicHotKeyCode] as? Int) == s.key
            && (($0[kHISymbolicHotKeyModifiers] as? Int) ?? -1) & mask == s.mods
    }
}

/// Shortcuts most apps live by (⌘C, ⌘Z, ⇧⌘S): taken for the recording key they would stop working everywhere.
func usedByApps(_ s: Shortcut) -> Bool {
    guard s.mods == cmdKey || s.mods == cmdKey | shiftKey else { return false }
    return s.key == kVK_Return || "CVXZASQWNOPFTHM,`".contains(keyName(s.key))
}

// Carbon's handler is a C function and can capture nothing.
private var onHotKey: ((UInt32, Bool, TimeInterval, Bool) -> Void)?   // which key, down or up, when, whether Secure Input was on
private let mainKey: UInt32 = 1, cancelsKey: UInt32 = 2

@MainActor final class Keys {
    var shortcut: Shortcut { didSet { onChange?() } }
    var cancelKey: Shortcut { didSet { onChange?() } }
    var tapOwnsKeys = false   // the event tap hears the keys (Accessibility granted); the Carbon key counts only where it is deaf (heard)
    var onChange: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private let pressed: (TimeInterval) -> Void, released: ((TimeInterval) -> Void)?
    var cancelPressed: (() -> Void)?

    init(pressed: @escaping (TimeInterval) -> Void, released: @escaping (TimeInterval) -> Void) {
        let d = UserDefaults.standard
        shortcut = d.object(forKey: "key") == nil ? defaultShortcut : Shortcut(key: d.integer(forKey: "key"), mods: d.integer(forKey: "mods"))
        cancelKey = d.object(forKey: "cancelKey") == nil ? defaultCancel : Shortcut(key: d.integer(forKey: "cancelKey"), mods: d.integer(forKey: "cancelMods"))
        self.pressed = pressed; self.released = released
        onHotKey = { [weak self] which, down, at, secure in MainActor.assumeIsolated { self?.heard(which, down, at, secure: secure) } }
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let at = ProcessInfo.processInfo.systemUptime   // when the key moved: the press may still be starting the recording
            let secure = IsSecureEventInputEnabled()
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let which = id.id
            DispatchQueue.main.async { onHotKey?(which, pressed, at, secure) }
            return noErr
        }, 2, &specs, nil, nil)
        if register(shortcut) != noErr { problem = "The recording key \(title(shortcut)) can’t be used: set another with \(cliName) key." }
    }

    var problem: String?

    // With the event tap at work the Carbon keys stand in for it in one place: while the cursor is in a password field (Secure Input)
    // macOS gives a tap no key at all, and a dictation could be neither ended nor cancelled there. A registered hot key comes
    // through (macOS 13.7 and 27.2, 2026-12-24, both keys over a real NSSecureTextField). Everywhere else the tap has taken the press already.
    private var downHere = false
    private func heard(_ which: UInt32, _ down: Bool, _ at: TimeInterval, secure: Bool) {
        guard !tapOwnsKeys || secure || !down && downHere else { return }
        if which == cancelsKey { if down { cancelPressed?() }; return }
        downHere = down
        if down { pressed(at) } else { released?(at) }
    }

    // While a recording runs, and only beside the tap: without Accessibility there is no cancel key, as before.
    private var cancelHotKey: EventHotKeyRef?, cancelHeld: Shortcut?
    func holdCancel(_ s: Shortcut?) {
        guard s != cancelHeld else { return }
        if let cancelHotKey { UnregisterEventHotKey(cancelHotKey) }
        cancelHotKey = nil; cancelHeld = s
        guard let s else { return }
        RegisterEventHotKey(UInt32(s.key), UInt32(s.mods), EventHotKeyID(signature: OSType(0x4B45_5931), id: cancelsKey), GetApplicationEventTarget(), 0, &cancelHotKey)
    }

    @discardableResult func register(_ s: Shortcut) -> OSStatus {
        unregister()
        let id = EventHotKeyID(signature: OSType(0x4B45_5931), id: mainKey)
        return RegisterEventHotKey(UInt32(s.key), UInt32(s.mods), id, GetApplicationEventTarget(), 0, &hotKey)
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }

    // The window's checks, in its words. nil: set.
    func set(_ new: Shortcut, cancel: Bool) -> String? {
        // A plain letter or Shift + letter would stop typing that letter everywhere. F-keys type nothing.
        if new.mods & (cmdKey | optionKey | controlKey) == 0 && functionKeys[new.key] == nil && !(cancel && new.key == kVK_Escape) {
            return "Needs ⌘, ⌥ or ⌃"
        }
        // STT pastes with it, and would hear its own press.
        if new.mods == cmdKey, new.key == keyCode(of: "v") { return "STT pastes with ⌘V" }
        let d = UserDefaults.standard
        if cancel {
            if new == shortcut { return "Already in use" }
            cancelKey = new
            d.set(new.key, forKey: "cancelKey")   // nosemgrep (a shortcut key code in the app's own defaults, not a secret)
            d.set(new.mods, forKey: "cancelMods")
            return nil
        }
        if new == cancelKey { return "Already in use" }
        if usedByApps(new) { return "Apps use this shortcut" }   // the cancel key is taken only while a recording runs
        if !tapOwnsKeys && takenByMacOS(new) { return "Conflicts with macOS" }
        if register(new) != noErr && !tapOwnsKeys { _ = register(shortcut); return "This shortcut can’t be used" }
        shortcut = new
        problem = nil
        d.set(new.key, forKey: "key")   // nosemgrep (a shortcut key code in the app's own defaults, not a secret)
        d.set(new.mods, forKey: "mods")
        return nil
    }
}

// What the windowed STT showed in an alert. With no window it is kept as the last problem, which `stt-cli status` prints,
// and written to standard error (Console, when started by launchd).
@MainActor var lastProblem: (time: Date, text: String)?
@MainActor var earlierProblems: [(time: Date, text: String)] = []   // the nine before it, the newest first

@MainActor func report(_ title: String, _ details: String) {
    let text = details.isEmpty ? title : "\(title): \(details)"
    if let was = lastProblem { earlierProblems = Array(([was] + earlierProblems).prefix(9)) }
    lastProblem = (Date(), text)
    FileHandle.standardError.write(Data("STT: \(text)\n".utf8))
}
