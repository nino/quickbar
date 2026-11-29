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
    ///
    /// The path is dropped onto the panel's file list, as if dragged there
    /// from the Finder (Default Folder X does the same), which moves the panel
    /// without anything else appearing. Where that is not possible, such as a
    /// collapsed Save sheet with no file list, the panel's Go to Folder sheet
    /// does it instead.
    static func goTo(_ path: String, isDirectory: Bool, in app: MenuApp) {
        queue.async {
            guard CGPreflightPostEventAccess() else {
                Log.info("dialog: cannot post events: Accessibility permission is missing")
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
            let start = Date()
            if goToField(in: window) == nil, let list = fileList(in: window), drop(target, onto: list, in: window) {
                Log.debug(String(format: "dialog: dropped %@ in %@ in %.0f ms", target, app.name,
                                 Date().timeIntervalSince(start) * 1000))
                return
            }
            goToWithSheet(target, in: app)
        }
    }

    private static func goToWithSheet(_ target: String, in app: MenuApp) {
        guard let window = focusedWindow(of: app) else { return }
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
        Log.debug("dialog: went to \(target) in \(app.name) with Go to Folder")
    }

    // MARK: - Dropping

    /// The panel's file list, in whichever view it shows: the largest scroll
    /// area or column browser that is not the sidebar.
    private static func fileList(in window: AXUIElement) -> CGRect? {
        var best: CGRect?
        func visit(_ element: AXUIElement, depth: Int) {
            guard depth < 5 else { return }
            let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
            for child in children {
                let role: String? = attribute(child, kAXRoleAttribute)
                if role == kAXScrollAreaRole || role == kAXBrowserRole {
                    let inner: [AXUIElement] = attribute(child, kAXChildrenAttribute) ?? []
                    let isSidebar = inner.contains { (attribute($0, kAXDescriptionAttribute) as String?) == "sidebar" }
                    if !isSidebar, let frame = frame(of: child), frame.width > 80, frame.height > 60,
                       frame.width * frame.height > (best.map { $0.width * $0.height } ?? 0) {
                        best = frame
                    }
                } else {
                    visit(child, depth: depth + 1)
                }
            }
        }
        visit(window, depth: 0)
        return best
    }

    /// Drags `path` from a tiny window of ours onto `list` and lets go. False
    /// when the drop could not be made or the panel did not take it.
    private static func drop(_ path: String, onto list: CGRect, in window: AXUIElement) -> Bool {
        // Screen coordinates with the origin at the top left, as AX and CGEvent use.
        let to = CGPoint(x: list.midX, y: list.midY)
        let from = CGPoint(x: to.x - 24, y: to.y - 16)
        // Only a drop on the panel itself; anything above it would get the file.
        guard list.contains(from), panel(at: to) == window, panel(at: from) == window else { return false }

        let source = DispatchQueue.main.sync { DragSource(path: path, at: from) }
        defer { DispatchQueue.main.async { source.close() } }
        let saved = CGEvent(source: nil)?.location ?? from
        // The hand on the mouse must not steer the drag.
        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            CGWarpMouseCursorPosition(saved)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        let events = CGEventSource(stateID: .hidSystemState)
        func mouse(_ type: CGEventType, _ point: CGPoint) {
            guard let event = CGEvent(mouseEventSource: events, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        mouse(.mouseMoved, from)
        // Until the window server routes the click to the window just shown.
        usleep(60_000)
        mouse(.leftMouseDown, from)
        usleep(30_000)
        for step in 1...4 {
            let t = CGFloat(step) / 4
            mouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            usleep(16_000)
        }
        // The panel takes the drop only after it has seen the drag hover.
        mouse(.leftMouseDragged, CGPoint(x: to.x + 1, y: to.y))
        usleep(50_000)
        mouse(.leftMouseUp, CGPoint(x: to.x + 1, y: to.y))
        guard source.ended.wait(timeout: .now() + 1) == .success else {
            Log.info("dialog: the drag did not end")
            return false
        }
        if source.operation.isEmpty { Log.info("dialog: the panel did not take the drop") }
        return !source.operation.isEmpty
    }

    /// The Open or Save panel window under a screen point, if that is what is there.
    private static func panel(at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
              let hit
        else { return nil }
        // The panel's elements have no AXWindow attribute; climb to it.
        var element: AXUIElement? = hit
        for _ in 0..<16 {
            guard let e = element else { return nil }
            let role: String? = attribute(e, kAXRoleAttribute)
            if role == kAXWindowRole || role == kAXSheetRole { return kind(of: e) != nil ? e : nil }
            element = attribute(e, kAXParentAttribute)
        }
        return nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let position: AXValue = attribute(element, kAXPositionAttribute),
              let size: AXValue = attribute(element, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position, .cgPoint, &origin)
        AXValueGetValue(size, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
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

/// A few transparent points under the cursor that start a drag of one file
/// when clicked. Main thread only, apart from `ended` and `operation`.
private final class DragSource: NSView, NSDraggingSource {
    let ended = DispatchSemaphore(value: 0)
    private(set) var operation: NSDragOperation = []
    private let url: URL
    private let panel: NSPanel

    init(path: String, at point: CGPoint) {
        url = URL(fileURLWithPath: path)
        let size: CGFloat = 8
        let height = NSScreen.screens.first?.frame.height ?? 0
        panel = NSPanel(
            contentRect: NSRect(x: point.x - size / 2, y: height - point.y - size / 2, width: size, height: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        panel.level = .popUpMenu
        // Fully clear pixels let clicks through to the window below.
        panel.backgroundColor = NSColor(white: 0, alpha: 0.01)
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.contentView = self
        panel.orderFrontRegardless()
    }

    required init?(coder: NSCoder) { nil }

    func close() { panel.orderOut(nil) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: nil)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    /// Generic only: nothing that would let a drop copy or move the file.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .generic
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        self.operation = operation
        ended.signal()
    }
}
