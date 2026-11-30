/// A global keyboard shortcut, written in config as e.g. `ctrl+opt+1`.
public struct Hotkey: Hashable, Sendable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let control = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let shift = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
    }

    public var modifiers: Modifiers
    /// Lowercase key name: a letter, digit, `f1`…`f12`, `space`, `return`, …
    public var key: String

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case empty
        case unknownKey(String)
        case unknownModifier(String)
        case needsModifier(String)

        public var description: String {
            switch self {
            case .empty: "is empty"
            case .unknownKey(let key): "\"\(key)\" isn't a key Burrow knows (use a letter, digit, f1–f12, space, …)"
            case .unknownModifier(let name): "\"\(name)\" isn't a modifier (use ctrl, opt, shift or cmd)"
            case .needsModifier(let text): "\"\(text)\" needs ctrl, opt or cmd, or it would steal normal typing"
            }
        }
    }

    public init(modifiers: Modifiers, key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    /// Parses `ctrl+opt+1`, `cmd+shift+b`, `⌃⌥B`, `F5`. Case-insensitive.
    public init(parsing text: String) throws(ParseError) {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { throw .empty }

        var modifiers: Modifiers = []
        var rest = Substring(trimmed)
        // Leading symbols: ⌃⌥⇧⌘
        while let first = rest.first, let symbol = Self.symbols[first] {
            modifiers.insert(symbol)
            rest = rest.dropFirst()
        }
        var parts = rest.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "ctrl++" means the plus key; keep it simple and don't support it.
        guard let keyPart = parts.popLast(), !keyPart.isEmpty else { throw .empty }
        for part in parts {
            guard let modifier = Self.modifierNames[part] else { throw .unknownModifier(part) }
            modifiers.insert(modifier)
        }
        let key = Self.keyAliases[keyPart] ?? keyPart
        guard Self.keyCodes[key] != nil else { throw .unknownKey(keyPart) }
        // Function keys may stand alone; anything else needs ctrl, opt or cmd.
        if !key.hasPrefix("f") || key.count == 1, modifiers.isDisjoint(with: [.control, .option, .command]) {
            throw .needsModifier(text)
        }
        self.init(modifiers: modifiers, key: key)
    }

    /// The config form, e.g. `ctrl+opt+1`.
    public var description: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        return (parts + [key]).joined(separator: "+")
    }

    /// The menu form, e.g. `⌃⌥1`.
    public var symbolString: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result + (Self.displayNames[key] ?? key.uppercased())
    }

    /// macOS virtual key code (ANSI layout), for registering the hotkey.
    public var keyCode: UInt32 { Self.keyCodes[key]! }

    /// The key name for a virtual key code, e.g. from a recorded key press.
    public static func key(forCode code: UInt16) -> String? {
        keyCodes.first { $0.value == UInt32(code) }?.key
    }

    // MARK: Tables

    private static let symbols: [Character: Modifiers] = ["⌃": .control, "⌥": .option, "⇧": .shift, "⌘": .command]

    private static let modifierNames: [String: Modifiers] = [
        "ctrl": .control, "control": .control, "⌃": .control,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "shift": .shift, "⇧": .shift,
        "cmd": .command, "command": .command, "⌘": .command,
    ]

    private static let keyAliases: [String: String] = [
        "enter": "return", "esc": "escape", "backspace": "delete", "←": "left", "→": "right", "↑": "up", "↓": "down",
    ]

    private static let displayNames: [String: String] = [
        "space": "Space", "return": "↩", "tab": "⇥", "delete": "⌫", "escape": "⎋",
        "left": "←", "right": "→", "up": "↑", "down": "↓",
        "minus": "-", "equal": "=", "comma": ",", "period": ".", "slash": "/", "semicolon": ";",
        "quote": "'", "backslash": "\\", "grave": "`", "leftbracket": "[", "rightbracket": "]",
    ]

    /// kVK_ANSI_* and friends from Carbon's Events.h.
    static let keyCodes: [String: UInt32] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "equal": 24, "9": 25, "7": 26,
        "minus": 27, "8": 28, "0": 29, "rightbracket": 30, "o": 31, "u": 32, "leftbracket": 33,
        "i": 34, "p": 35, "return": 36, "l": 37, "j": 38, "quote": 39, "k": 40, "semicolon": 41,
        "backslash": 42, "comma": 43, "slash": 44, "n": 45, "m": 46, "period": 47,
        "tab": 48, "space": 49, "grave": 50, "delete": 51, "escape": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]
}
