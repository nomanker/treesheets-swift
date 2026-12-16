import AppKit
import Carbon.HIToolbox
import Foundation

// MARK: - Keymap Presets (`Classic TreeSheets` vs `MacBook Modern`)

enum KeymapPreset: String, Codable, CaseIterable, Sendable {
    /// Original C++ TreeSheets `v2.24.14` default keybindings (full-size keyboard: `PgUp/PgDn/Home/End/F1-F12/Del`).
    case classic = "classic"
    /// MacBook-ergonomic zero-`Fn` keymap preset: replaces all 43 `PgUp/PgDn/Home/End/F1-F12/Del` bindings
    /// with native macOS combos (`⌘=`/`⌘-` zoom, `⌘D` subgrid, `⌘/` fold, `⌘G` find next, `⌘⇧P` command palette,
    /// `⌥⇧→/←` column width, `⌘⌫`/`⇧⌫` delete).
    case macbookModern = "macbookModern"

    var localizationKey: String {
        switch self {
        case .classic: return "Classic TreeSheets"
        case .macbookModern: return "MacBook Modern (Zero-Fn)"
        }
    }

    var descriptionKey: String {
        switch self {
        case .classic:
            return "Original C++ TreeSheets shortcuts (PgUp/PgDn, F1–F12, Insert/Del)."
        case .macbookModern:
            return "All-2-key MacBook shortcuts: ⌘=/⌘- zoom, ⌘D subgrid, ⌘\\ wrap, ⌘/ fold, ⌥=/⌥- size, ⌥→/← width, ⌘K palette, ⌘P jump."
        }
    }
}

// MARK: - Custom Shortcut Engine (`menus.ts` parity: `R057`, `R058`, `R100`)

enum ShortcutManager {
    private static let specialKeyNames: [String: String] = [
        "ARROWRIGHT": "RIGHT",
        "ARROWLEFT": "LEFT",
        "ARROWUP": "UP",
        "ARROWDOWN": "DOWN",
        "PAGEUP": "PGUP",
        "PAGEDOWN": "PGDN",
        "BACKSPACE": "BACK",
        "ESCAPE": "ESC",
        "DELETE": "DEL",
        "RETURN": "ENTER",
        " ": "SPACE"
    ]

    /// Normalizes a shortcut definition string (`combo(s)` in `menus.ts`, preserving literal `+` key for `R058`!).
    /// Examples:
    /// - `"CTRL+SHIFT++"` -> `"CTRL+SHIFT++"`
    /// - `"+"` -> `"+"`
    /// - `"cmd+opt+f4"` -> `"CTRL+ALT+F4"`
    static func combo(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        let literalPlus = s.hasSuffix("++") || s == "+"
        let prefix = literalPlus ? String(s.dropLast()) : s
        var parts = prefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .split(separator: "+", omittingEmptySubsequences: true)
            .map { token -> String in
                let t = String(token).trimmingCharacters(in: .whitespaces)
                switch t {
                case "CMD", "COMMAND", "META", "CONTROL":
                    return "CTRL"
                case "OPT", "OPTION":
                    return "ALT"
                default:
                    return t
                }
            }

        let keyToken: String
        if literalPlus {
            keyToken = "+"
        } else {
            guard let last = parts.popLast(), !last.isEmpty else { return "" }
            keyToken = specialKeyNames[last] ?? last
        }

        var ordered: [String] = []
        for mod in ["CTRL", "ALT", "SHIFT"] where parts.contains(mod) {
            ordered.append(mod)
        }
        ordered.append(keyToken)
        return ordered.joined(separator: "+")
    }

    /// Computes canonical shortcut string from logical `key` + hardware `physicalCode` (`KeyA`..`KeyZ`, `Digit0`..`Digit9`),
    /// matching `shortcut(e)` in `menus.ts` (including non-Latin / Cyrillic layout command matching `R057`!).
    static func shortcut(
        key rawKey: String,
        physicalCode: String? = nil,
        commandOrControl: Bool = false,
        option: Bool = false,
        shift: Bool = false
    ) -> String {
        var key: String
        if rawKey == " " {
            key = "SPACE"
        } else if let mapped = specialKeyNames[rawKey.uppercased()] {
            key = mapped
        } else {
            key = rawKey.uppercased()
        }

        if let code = physicalCode {
            let isASCIIUpperLetter = (key.count == 1) && (key.unicodeScalars.first.map { $0.value >= 65 && $0.value <= 90 } ?? false)
            if (option || (commandOrControl && !isASCIIUpperLetter)),
               code.count == 4,
               code.hasPrefix("Key"),
               let letter = code.last,
               letter >= "A" && letter <= "Z" {
                key = String(letter)
            }
            if code.count == 6,
               code.hasPrefix("Digit"),
               let digit = code.last,
               digit >= "0" && digit <= "9" {
                // Keep literal `+` when Shift+Equal/Plus produces `+`, otherwise use physical digit for Digit0..Digit9
                if key != "+" {
                    key = String(digit)
                }
            }
            let punctuationByCode: [String: String] = [
                "Period": ".",
                "Comma": ",",
                "Minus": "-",
                "Equal": "=",
                "Slash": "/",
                "Backslash": "\\",
                "BracketLeft": "[",
                "BracketRight": "]"
            ]
            if let punct = punctuationByCode[code] {
                let isKnownASCIIPunct = (
                    key == "." || key == "," || key == "-" || key == "=" || key == "/" || key == "\\"
                    || key == "[" || key == "]" || key == "+"
                )
                if option || (commandOrControl && !isKnownASCIIPunct) {
                    // Preserve literal `+` for `Shift+Equal` (`R058` & MacBook Modern `⌘⇧+` / `⌥⇧+`).
                    if !(code == "Equal" && shift && (key == "+" || key == "±")) {
                        key = punct
                    } else {
                        key = "+"
                    }
                }
            }
        }

        var components: [String] = []
        if commandOrControl { components.append("CTRL") }
        if option { components.append("ALT") }
        if shift { components.append("SHIFT") }
        if !key.isEmpty { components.append(key) }
        return components.joined(separator: "+")
    }

    /// Maps a macOS hardware virtual `keyCode` (`Carbon.HIToolbox` ANSI keycodes) to W3C `KeyboardEvent.code` (`KeyA`..`KeyZ`, `Digit0`..`Digit9`) or special key name.
    static func physicalCode(forMacKeyCode keyCode: UInt16) -> (w3cCode: String?, specialKey: String?) {
        switch Int(keyCode) {
        case kVK_ANSI_A: return ("KeyA", nil)
        case kVK_ANSI_B: return ("KeyB", nil)
        case kVK_ANSI_C: return ("KeyC", nil)
        case kVK_ANSI_D: return ("KeyD", nil)
        case kVK_ANSI_E: return ("KeyE", nil)
        case kVK_ANSI_F: return ("KeyF", nil)
        case kVK_ANSI_G: return ("KeyG", nil)
        case kVK_ANSI_H: return ("KeyH", nil)
        case kVK_ANSI_I: return ("KeyI", nil)
        case kVK_ANSI_J: return ("KeyJ", nil)
        case kVK_ANSI_K: return ("KeyK", nil)
        case kVK_ANSI_L: return ("KeyL", nil)
        case kVK_ANSI_M: return ("KeyM", nil)
        case kVK_ANSI_N: return ("KeyN", nil)
        case kVK_ANSI_O: return ("KeyO", nil)
        case kVK_ANSI_P: return ("KeyP", nil)
        case kVK_ANSI_Q: return ("KeyQ", nil)
        case kVK_ANSI_R: return ("KeyR", nil)
        case kVK_ANSI_S: return ("KeyS", nil)
        case kVK_ANSI_T: return ("KeyT", nil)
        case kVK_ANSI_U: return ("KeyU", nil)
        case kVK_ANSI_V: return ("KeyV", nil)
        case kVK_ANSI_W: return ("KeyW", nil)
        case kVK_ANSI_X: return ("KeyX", nil)
        case kVK_ANSI_Y: return ("KeyY", nil)
        case kVK_ANSI_Z: return ("KeyZ", nil)
        case kVK_ANSI_0: return ("Digit0", nil)
        case kVK_ANSI_1: return ("Digit1", nil)
        case kVK_ANSI_2: return ("Digit2", nil)
        case kVK_ANSI_3: return ("Digit3", nil)
        case kVK_ANSI_4: return ("Digit4", nil)
        case kVK_ANSI_5: return ("Digit5", nil)
        case kVK_ANSI_6: return ("Digit6", nil)
        case kVK_ANSI_7: return ("Digit7", nil)
        case kVK_ANSI_8: return ("Digit8", nil)
        case kVK_ANSI_9: return ("Digit9", nil)
        case kVK_ANSI_Period: return ("Period", nil)
        case kVK_ANSI_Comma: return ("Comma", nil)
        case kVK_ANSI_Minus: return ("Minus", nil)
        case kVK_ANSI_Equal: return ("Equal", nil)
        case kVK_ANSI_Slash: return ("Slash", nil)
        case kVK_ANSI_Backslash: return ("Backslash", nil)
        case kVK_ANSI_LeftBracket: return ("BracketLeft", nil)
        case kVK_ANSI_RightBracket: return ("BracketRight", nil)
        case kVK_ANSI_KeypadPlus: return (nil, "+")
        case kVK_LeftArrow: return (nil, "LEFT")
        case kVK_RightArrow: return (nil, "RIGHT")
        case kVK_UpArrow: return (nil, "UP")
        case kVK_DownArrow: return (nil, "DOWN")
        case kVK_PageUp: return (nil, "PGUP")
        case kVK_PageDown: return (nil, "PGDN")
        case kVK_Home: return (nil, "HOME")
        case kVK_End: return (nil, "END")
        case kVK_Delete: return (nil, "BACK")
        case kVK_ForwardDelete: return (nil, "DEL")
        case kVK_Escape: return (nil, "ESC")
        case kVK_Return, kVK_ANSI_KeypadEnter: return (nil, "ENTER")
        case kVK_Tab: return (nil, "TAB")
        case kVK_Space: return (nil, "SPACE")
        case kVK_F1: return (nil, "F1")
        case kVK_F2: return (nil, "F2")
        case kVK_F3: return (nil, "F3")
        case kVK_F4: return (nil, "F4")
        case kVK_F5: return (nil, "F5")
        case kVK_F6: return (nil, "F6")
        case kVK_F7: return (nil, "F7")
        case kVK_F8: return (nil, "F8")
        case kVK_F9: return (nil, "F9")
        case kVK_F10: return (nil, "F10")
        case kVK_F11: return (nil, "F11")
        case kVK_F12: return (nil, "F12")
        default: return (nil, nil)
        }
    }

    /// Converts a live macOS `NSEvent` into a canonical `CTRL+ALT+SHIFT+KEY` shortcut string (`R057`, `R058`).
    static func shortcut(from event: NSEvent) -> String {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmdOrCtrl = flags.contains(.command) || flags.contains(.control)
        let opt = flags.contains(.option)
        let shift = flags.contains(.shift)

        let (w3cCode, special) = physicalCode(forMacKeyCode: event.keyCode)
        let logicalKey: String
        if let special {
            logicalKey = special
        } else if let chars = event.characters, chars == "+" {
            logicalKey = "+"
        } else if let raw = event.charactersIgnoringModifiers, !raw.isEmpty {
            logicalKey = raw
        } else {
            logicalKey = ""
        }

        return shortcut(
            key: logicalKey,
            physicalCode: w3cCode,
            commandOrControl: cmdOrCtrl,
            option: opt,
            shift: shift
        )
    }

    /// Converts a normalized `combo` string (e.g. `"CTRL+SHIFT+F4"`, `"CTRL+ALT+T"`, `"CTRL+SHIFT++"`) into AppKit `NSMenuItem` `(keyEquivalent, modifiers)`.
    static func menuKeyEquivalent(for normalizedCombo: String) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        let norm = combo(normalizedCombo)
        guard !norm.isEmpty else { return nil }
        let literalPlus = norm.hasSuffix("++") || norm == "+"
        let prefix = literalPlus ? String(norm.dropLast()) : norm
        var parts = prefix.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        let keyToken: String
        if literalPlus {
            keyToken = "+"
        } else {
            guard let popped = parts.popLast() else { return nil }
            keyToken = popped
        }

        var mods: NSEvent.ModifierFlags = []
        if parts.contains("CTRL") { mods.insert(.command) }
        if parts.contains("ALT") { mods.insert(.option) }
        if parts.contains("SHIFT") { mods.insert(.shift) }

        let keyEq: String
        switch keyToken {
        case "LEFT": keyEq = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "RIGHT": keyEq = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case "UP": keyEq = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "DOWN": keyEq = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "PGUP": keyEq = String(UnicodeScalar(NSPageUpFunctionKey)!)
        case "PGDN": keyEq = String(UnicodeScalar(NSPageDownFunctionKey)!)
        case "HOME": keyEq = String(UnicodeScalar(NSHomeFunctionKey)!)
        case "END": keyEq = String(UnicodeScalar(NSEndFunctionKey)!)
        case "INS", "INSERT": keyEq = String(UnicodeScalar(NSInsertFunctionKey)!)
        case "DEL": keyEq = String(UnicodeScalar(NSDeleteFunctionKey)!)
        case "BACK": keyEq = "\u{08}"
        case "ESC": keyEq = "\u{1b}"
        case "TAB": keyEq = "\t"
        case "ENTER": keyEq = "\r"
        case "SPACE": keyEq = " "
        case "F1": keyEq = String(UnicodeScalar(NSF1FunctionKey)!)
        case "F2": keyEq = String(UnicodeScalar(NSF2FunctionKey)!)
        case "F3": keyEq = String(UnicodeScalar(NSF3FunctionKey)!)
        case "F4": keyEq = String(UnicodeScalar(NSF4FunctionKey)!)
        case "F5": keyEq = String(UnicodeScalar(NSF5FunctionKey)!)
        case "F6": keyEq = String(UnicodeScalar(NSF6FunctionKey)!)
        case "F7": keyEq = String(UnicodeScalar(NSF7FunctionKey)!)
        case "F8": keyEq = String(UnicodeScalar(NSF8FunctionKey)!)
        case "F9": keyEq = String(UnicodeScalar(NSF9FunctionKey)!)
        case "F10": keyEq = String(UnicodeScalar(NSF10FunctionKey)!)
        case "F11": keyEq = String(UnicodeScalar(NSF11FunctionKey)!)
        case "F12": keyEq = String(UnicodeScalar(NSF12FunctionKey)!)
        default:
            if keyToken.count == 1 {
                keyEq = keyToken.lowercased()
            } else {
                return nil
            }
        }
        return (keyEq, mods)
    }

    /// Returns `true` only when `normalizedCombo` is safe to bind directly as an AppKit `NSMenuItem.keyEquivalent`
    /// without hijacking arrow/Enter/Tab/Escape/Backspace/Delete/Home/End/PageUp/PageDown keys from inline cell editing,
    /// Chinese Pinyin IME composition, or FindBar/FormulaBar `NSTextView` field editors (`desktop/main.ts:494` parity).
    static func shouldBindOnMainMenuItem(for normalizedCombo: String) -> Bool {
        let norm = combo(normalizedCombo)
        guard !norm.isEmpty else { return false }
        let literalPlus = norm.hasSuffix("++") || norm == "+"
        let prefix = literalPlus ? String(norm.dropLast()) : norm
        var parts = prefix.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        let keyToken: String
        if literalPlus {
            keyToken = "+"
        } else {
            guard let popped = parts.popLast() else { return false }
            keyToken = popped
        }

        let canvasAndTextReservedKeys: Set<String> = [
            "LEFT", "RIGHT", "UP", "DOWN",
            "HOME", "END", "PGUP", "PGDN",
            "INS", "INSERT", "DEL", "BACK",
            "ESC", "TAB", "ENTER", "SPACE"
        ]
        if canvasAndTextReservedKeys.contains(keyToken) {
            return false
        }

        let isFunctionKey = keyToken.hasPrefix("F") && Int(keyToken.dropFirst()) != nil
        if isFunctionKey {
            return true
        }
        return parts.contains("CTRL")
    }

    /// Formats a normalized shortcut combo for human-readable macOS display (`⌘⇧F4`, `⌘⌫`, `⌥⇧→`).
    static func displayString(for normalizedCombo: String) -> String {
        let norm = combo(normalizedCombo)
        guard !norm.isEmpty else { return "" }
        let literalPlus = norm.hasSuffix("++") || norm == "+"
        let prefix = literalPlus ? String(norm.dropLast()) : norm
        var parts = prefix.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        let keyToken: String
        if literalPlus {
            keyToken = "+"
        } else {
            keyToken = parts.popLast() ?? ""
        }
        let modString = parts.map { token -> String in
            switch token {
            case "CTRL": return "⌘"
            case "ALT": return "⌥"
            case "SHIFT": return "⇧"
            default: return token
            }
        }.joined()
        let keyDisplay: String
        switch keyToken {
        case "BACK": keyDisplay = "⌫"
        case "ENTER": keyDisplay = "↵"
        case "LEFT": keyDisplay = "←"
        case "RIGHT": keyDisplay = "→"
        case "UP": keyDisplay = "↑"
        case "DOWN": keyDisplay = "↓"
        default: keyDisplay = keyToken
        }
        return modString + keyDisplay
    }
}

// MARK: - Carbon System-Wide Global HotKey Controller (`GLOBALKEY`: `Ctrl+Alt+Shift+Space`)

@MainActor
final class GlobalHotKeyController {
    private var hotKeyRef: EventHotKeyRef? = nil
    private var eventHandlerRef: EventHandlerRef? = nil
    var onTrigger: (() -> Void)? = nil

    private(set) var isRegistered: Bool = false

    /// Registers or unregisters `Ctrl+Alt+Shift+Space` (`controlKey | optionKey | shiftKey`, `kVK_Space = 0x31`).
    /// Returns `true` if the desired state succeeded (always `true` when disabling; `true` when registration succeeded).
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        unregister()
        guard enabled else {
            return true
        }
        installHandlerIfNeeded()

        let hotKeyID = EventHotKeyID(signature: OSType(0x54534854), id: 1) // 'TSHT'
        let modifiers = UInt32(controlKey | optionKey | shiftKey)
        let keyCode = UInt32(kVK_Space) // 0x31

        var ref: EventHotKeyRef? = nil
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let validRef = ref {
            hotKeyRef = validRef
            isRegistered = true
            return true
        } else {
            hotKeyRef = nil
            isRegistered = false
            return false
        }
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        isRegistered = false
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef? = nil
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard err == noErr, hkID.signature == OSType(0x54534854), hkID.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            let controller = Unmanaged<GlobalHotKeyController>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                controller.onTrigger?()
            }
            return noErr
        }
        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            selfPtr,
            &handler
        )
        eventHandlerRef = handler
    }
}
