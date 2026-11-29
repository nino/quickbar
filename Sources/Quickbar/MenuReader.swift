import AppKit
import ApplicationServices
import QuickbarCore

/// The app whose menus the palette shows.
struct MenuApp: Equatable {
    let pid: pid_t
    let name: String
    let bundleID: String

    init(pid: pid_t, name: String, bundleID: String) {
        self.pid = pid
        self.name = name
        self.bundleID = bundleID
    }

    init(_ app: NSRunningApplication) {
        self.init(pid: app.processIdentifier, name: app.localizedName ?? "App",
                  bundleID: app.bundleIdentifier ?? app.localizedName ?? "pid\(app.processIdentifier)")
    }
}

/// One app's menu commands at the time they were read: rows, their search
/// index, and the Accessibility elements that run them, parallel to `items`.
final class MenuSnapshot {
    let app: MenuApp
    let items: [Item]
    let index: SearchIndex
    let elements: [AXUIElement]

    init(app: MenuApp, commands: [MenuCommand], elements: [AXUIElement]) {
        self.app = app
        items = commands.enumerated().map { $1.item(appID: app.bundleID, position: $0) }
        index = SearchIndex(items: items)
        self.elements = elements
    }

    /// Shown instead of commands while Quickbar may not read other apps.
    init(needsPermissionFor app: MenuApp) {
        self.app = app
        items = [Item(
            id: "menu-permission", title: "Allow Quickbar to read menus",
            subtitle: "Privacy & Security ▸ Accessibility", kind: .setting,
            payload: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            aux: "/System/Applications/System Settings.app")]
        index = SearchIndex(items: items)
        elements = []
    }

    var needsPermission: Bool { elements.isEmpty && items.first?.id == "menu-permission" }

    func element(for item: Item) -> AXUIElement? {
        guard item.kind == .menuCommand, let i = item.payload.flatMap(Int.init), elements.indices.contains(i) else { return nil }
        return elements[i]
    }
}

/// Reads and presses other apps' menu items through Accessibility. Everything
/// here is IPC to the other app, which may be slow or hung, so it all runs on
/// `queue`, never on the main thread.
enum MenuReader {
    static let queue = DispatchQueue(label: "quickbar.menus", qos: .userInitiated)

    /// A hung app would otherwise hold each call for the system default of six seconds.
    private static let timeout: Float = 0.5
    private static var prompted = false

    /// Call on `queue`.
    static func read(_ app: MenuApp) -> MenuSnapshot {
        guard AXIsProcessTrusted() else {
            // Scripted runs report the missing permission instead of raising a dialog.
            if !prompted, !DebugHarness.isActive {
                prompted = true
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            Log.info("menu palette: Accessibility permission is missing")
            return MenuSnapshot(needsPermissionFor: app)
        }
        let start = Date()
        let root = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(root, timeout)
        var commands = [MenuCommand]()
        var elements = [AXUIElement]()
        if let bar: AXUIElement = attribute(root, kAXMenuBarAttribute) {
            let barItems: [AXUIElement] = attribute(bar, kAXChildrenAttribute) ?? []
            // The first is the Apple menu: the same in every app, and not the app's own.
            for (i, barItem) in barItems.enumerated().dropFirst() {
                guard let title: String = attribute(barItem, kAXTitleAttribute), !title.isEmpty else { continue }
                let menus: [AXUIElement] = attribute(barItem, kAXChildrenAttribute) ?? []
                // Services act on a selection, not on the app, and would fill the
                // top of the list in every app.
                let skip: Set<String> = i == 1 ? ["Services"] : []
                for menu in menus { walk(menu, path: [title], skipping: skip, into: &commands, &elements) }
            }
        }
        Log.debug(String(format: "menu palette: read %d commands of %@ in %.0f ms",
                         commands.count, app.name, Date().timeIntervalSince(start) * 1000))
        return MenuSnapshot(app: app, commands: commands, elements: elements)
    }

    private static let itemAttributes = [
        kAXTitleAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
        kAXMenuItemCmdCharAttribute, kAXMenuItemCmdGlyphAttribute, kAXMenuItemCmdModifiersAttribute,
    ] as CFArray

    private static func walk(
        _ menu: AXUIElement, path: [String], skipping skipped: Set<String> = [],
        into commands: inout [MenuCommand], _ elements: inout [AXUIElement]
    ) {
        // Deep enough for any real menu; guards against an app that reports a cycle.
        guard path.count < 8 else { return }
        let children: [AXUIElement] = attribute(menu, kAXChildrenAttribute) ?? []
        for child in children {
            // One round trip per item instead of six.
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(child, itemAttributes, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == 6
            else { continue }
            // Separators have no title.
            guard let title = values[0] as? String, !title.isEmpty else { continue }
            let submenus = (values[2] as? [AXUIElement]) ?? []
            if !submenus.isEmpty {
                if skipped.contains(title) { continue }
                for submenu in submenus { walk(submenu, path: path + [title], into: &commands, &elements) }
                continue
            }
            // Disabled items would do nothing when chosen.
            guard (values[1] as? Bool) == true else { continue }
            let shortcut = MenuShortcut.fromAccessibility(
                char: values[3] as? String, glyph: (values[4] as? NSNumber)?.intValue,
                modifiers: (values[5] as? NSNumber)?.intValue)
            commands.append(MenuCommand(path: path + [title], shortcut: shortcut))
            elements.append(child)
        }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// Runs the menu item as if clicked. Some apps answer only after a dialog
    /// the command opened is dismissed, which is fine on this queue.
    static func press(_ element: AXUIElement, title: String) {
        queue.async {
            let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
            if result != .success && result != .cannotComplete {
                Log.info("menu palette: pressing “\(title)” failed (\(result.rawValue))")
            }
        }
    }
}
