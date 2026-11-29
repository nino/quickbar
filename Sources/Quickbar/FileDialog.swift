import AppKit
import ApplicationServices

/// The standard Open and Save panels of the app in front, reached through
/// Accessibility: whether one is showing, and moving it to a folder with its
/// own Go to Folder sheet (⇧⌘G). All of it is IPC to the other app, or waits
/// for its sheet to appear, so it runs on `queue`.
enum FileDialog {
    static let queue = DispatchQueue(label: "quickbar.dialog", qos: .userInitiated)

    enum Kind {
        case open, save
    }

    /// The AppKit panels identify themselves the same way in every app; a
    /// Save panel is a sheet on its document window, an Open panel a window.
    private static let panelIDs: [String: Kind] = ["open-panel": .open, "save-panel": .save]
    private static let goToSheetID = "GoToWindow"
    private static let goToFieldID = "PathTextField"
    private static let timeout: Float = 0.3

    /// Call on `queue`. The kind of panel that has the app's focus, if any.
    static func showing(in app: MenuApp) -> Kind? {
        guard AXIsProcessTrusted(), let window = focusedWindow(of: app) else { return nil }
        return kind(of: window)
    }

    /// Moves the panel to `path`. For a file, an Open panel goes to it and
    /// selects it; a Save panel goes to its folder, since given the file it
    /// would also take its name.
    static func goTo(_ path: String, isDirectory: Bool, in app: MenuApp) {
        queue.async {
            guard CGPreflightPostEventAccess() else {
                Log.info("dialog: cannot post keys: Accessibility permission is missing")
                _ = CGRequestPostEventAccess()
                return
            }
            waitForKeysUp()
            guard let window = focusedWindow(of: app) else { return }
            let target: String
            switch kind(of: window) {
            case .open: target = path
            case .save: target = isDirectory ? path : (path as NSString).deletingLastPathComponent
            case nil:
                Log.info("dialog: \(app.name) no longer shows an Open or Save panel")
                return
            }
            // Already open from an earlier try: reuse it rather than toggling it.
            if goToField(in: window) == nil { post(keyCode: 5, flags: [.maskCommand, .maskShift]) } // G
            var field: AXUIElement?
            let deadline = Date().addingTimeInterval(1.5)
            while field == nil, Date() < deadline {
                usleep(20_000)
                field = focusedWindow(of: app).flatMap(goToField(in:))
            }
            guard let field else {
                Log.info("dialog: the Go to Folder sheet did not appear in \(app.name)")
                return
            }
            let result = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, target as CFString)
            guard result == .success else {
                Log.info("dialog: setting the path failed (\(result.rawValue))")
                return
            }
            // The sheet looks the path up as it changes; Return before that goes nowhere.
            usleep(150_000)
            post(keyCode: 36, flags: [])
            Log.debug("dialog: went to \(target) in \(app.name)")
        }
    }

    private static func focusedWindow(of app: MenuApp) -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(root, timeout)
        return attribute(root, kAXFocusedWindowAttribute)
    }

    /// The focused window is the Go to sheet itself while it is open, which
    /// sits on the panel.
    private static func kind(of window: AXUIElement) -> Kind? {
        var element: AXUIElement? = window
        for _ in 0..<3 {
            guard let e = element else { return nil }
            if let id: String = attribute(e, kAXIdentifierAttribute), let kind = panelIDs[id] { return kind }
            element = attribute(e, kAXParentAttribute)
        }
        return nil
    }

    private static func goToField(in window: AXUIElement) -> AXUIElement? {
        guard (attribute(window, kAXIdentifierAttribute) as String?) == goToSheetID else { return nil }
        let children: [AXUIElement] = attribute(window, kAXChildrenAttribute) ?? []
        return children.first { (attribute($0, kAXIdentifierAttribute) as String?) == goToFieldID }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// ⌃ still held from ⌃↩ would make the panel see ⌃⇧⌘G.
    private static func waitForKeysUp() {
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let deadline = Date().addingTimeInterval(1.5)
        while !CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty, Date() < deadline {
            usleep(10_000)
        }
        // The app gets the keyboard back once the bar is gone.
        usleep(80_000)
    }

    /// Posted to the session, not the app's pid: the panel is drawn by a
    /// separate AppKit service that a pid-targeted event never reaches.
    private static func post(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }
}
