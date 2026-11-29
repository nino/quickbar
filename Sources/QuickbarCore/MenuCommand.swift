import Foundation

/// A keyboard shortcut shown next to a menu item, e.g. "⇧⌘S".
public struct MenuShortcut: Equatable, Sendable {
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let control = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let shift = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
    }

    public var key: String
    public var modifiers: Modifiers

    public init(key: String, modifiers: Modifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Modifiers in the order menus draw them: ⌃⌥⇧⌘.
    public var display: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + key
    }

    /// Builds the shortcut from a menu item's Accessibility attributes:
    /// `AXMenuItemCmdChar`, `AXMenuItemCmdGlyph` and `AXMenuItemCmdModifiers`.
    /// The modifier bits are Carbon's: 1 shift, 2 option, 4 control, and 8
    /// "no command"; command is implied unless 8 is set.
    public static func fromAccessibility(char: String?, glyph: Int?, modifiers: Int?) -> MenuShortcut? {
        let key: String
        if let glyph, glyph != 0, let name = glyphNames[glyph] {
            key = name
        } else if let char, let first = char.unicodeScalars.first, !char.isEmpty {
            // Some apps name the key ("space") instead of giving its character.
            key = functionKeyNames[first.value] ?? (char.count > 1 ? char.capitalized : char.uppercased())
        } else {
            return nil
        }
        let bits = modifiers ?? 0
        var mods: Modifiers = []
        if bits & 1 != 0 { mods.insert(.shift) }
        if bits & 2 != 0 { mods.insert(.option) }
        if bits & 4 != 0 { mods.insert(.control) }
        if bits & 8 == 0 { mods.insert(.command) }
        return MenuShortcut(key: key, modifiers: mods)
    }

    /// Carbon menu glyph codes (`kMenu…Glyph` in Menus.h) for keys that have no
    /// printable character.
    static let glyphNames: [Int: String] = {
        var names: [Int: String] = [
            0x02: "⇥", 0x03: "⇤", 0x04: "⌤", 0x09: "Space", 0x0A: "⌦", 0x0B: "↩", 0x0C: "↩", 0x0D: "↩",
            0x17: "⌫", 0x1B: "⎋", 0x1C: "⌧", 0x62: "⇞", 0x63: "⇪", 0x64: "←", 0x65: "→",
            0x66: "↖", 0x67: "?", 0x68: "↑", 0x69: "↘", 0x6A: "↓", 0x6B: "⇟", 0x8C: "⏏",
        ]
        for n in 1...12 { names[0x6E + n] = "F\(n)" }
        for n in 13...15 { names[0x87 + n - 13] = "F\(n)" }
        for n in 16...19 { names[0x8F + n - 16] = "F\(n)" }
        return names
    }()

    /// `NS…FunctionKey` characters and control characters a key equivalent may use.
    static let functionKeyNames: [UInt32: String] = {
        var names: [UInt32: String] = [
            0xF700: "↑", 0xF701: "↓", 0xF702: "←", 0xF703: "→",
            0xF728: "⌦", 0xF729: "↖", 0xF72B: "↘", 0xF72C: "⇞", 0xF72D: "⇟",
            0x0D: "↩", 0x03: "⌤", 0x09: "⇥", 0x19: "⇤", 0x1B: "⎋", 0x08: "⌫", 0x7F: "⌫", 0x20: "Space",
        ]
        for n in 1...35 { names[0xF703 + UInt32(n)] = "F\(n)" }
        return names
    }()
}

/// A command from another app's menu bar, as read through Accessibility.
public struct MenuCommand: Equatable, Sendable {
    /// Menu titles from the menu bar down, e.g. ["File", "Export", "PDF…"].
    public var path: [String]
    public var shortcut: MenuShortcut?

    public init(path: [String], shortcut: MenuShortcut? = nil) {
        self.path = path
        self.shortcut = shortcut
    }

    public static let pathSeparator = " ▸ "
    static let idPrefix = "menu:"

    /// The row for this command. `position` is where its element sits in the
    /// reader's list, so running it needs no lookup by id.
    public func item(appID: String, position: Int) -> Item {
        Item(
            id: Self.idPrefix + appID + ":" + path.joined(separator: Self.pathSeparator),
            title: path.last ?? "",
            subtitle: path.dropLast().joined(separator: Self.pathSeparator),
            kind: .menuCommand,
            payload: String(position),
            aux: shortcut?.display)
    }

    /// "File ▸ Save As…" for an id made by `item(appID:position:)`, for lists
    /// such as learned abbreviations. Nil for any other id.
    public static func displayName(forItemID id: String) -> String? {
        guard id.hasPrefix(idPrefix) else { return nil }
        let rest = id.dropFirst(idPrefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        return String(rest[rest.index(after: colon)...]) + " (" + rest[..<colon] + ")"
    }
}
