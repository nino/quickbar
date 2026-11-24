import AppKit
import QuickbarCore

/// Drives the launcher from the command line without showing it, so changes
/// can be checked without a human at the keyboard:
///
///     Quickbar --script "type:saf" "key:down" --dump --snapshot /tmp/out.png
///     Quickbar --bench
///
/// Steps: `type:<text>`, `key:<up|down|left|right|tab|return|backspace>`, `wait:<seconds>`,
/// `menus:sample` (the menu palette with sample commands) or `menus:<bundle id>`
/// (the menus of that running app; needs the Accessibility permission),
/// `dialog:<open|save>` (pretend the app in front shows that panel, for the
/// ⌃↩ hint) and `key:ctrl-return` (prints where the panel would go).
/// `--dump` prints the rows; `--snapshot` renders the panel to a PNG
/// (`--dark` in dark mode, `--clipboard` the clipboard panel with sample entries,
/// `--settings <0-4>` a pane of the Settings window; `--no-files` indexes no
/// folders and `--snippets` replaces the snippets with samples, for snapshots
/// that will be published; `--linear <workspace>` sets the Linear workspace).
/// ↩ on a snippet prints what it would insert.
/// In this mode no hotkeys are registered and the clipboard is not watched.
enum DebugHarness {
    private static let args = Array(CommandLine.arguments.dropFirst())
    static var isActive: Bool { args.contains("--script") || args.contains("--bench") }
    private static weak var launcher: LauncherController?
    private static var started = false
    private static var updates = 0

    static func start(launcher: LauncherController) {
        self.launcher = launcher
    }

    /// `--no-files` leaves the indexed folders out, so snapshots meant for
    /// other people show no personal file names.
    static func indexConfig(_ config: Config) -> Config {
        guard isActive else { return config }
        var copy = config
        if args.contains("--no-files") { copy.folders = [] }
        // `--snippets` swaps in sample snippets, for the same reason.
        if args.contains("--snippets") {
            copy.snippets = [
                Snippet(id: "sample-address", title: "Office Address", text: "1 Example Street\n12345 Springfield"),
                Snippet(id: "sample-reply", text: "Thanks for getting in touch. I will reply within two working days."),
            ]
        }
        return copy
    }

    /// Settings the harness changes for the whole run. Applied while the
    /// config store is created, so nothing is written back to config.json.
    static func overrides(_ config: Config) -> Config {
        guard isActive, let workspace = value(after: "--linear") else { return config }
        var copy = config
        copy.linearWorkspace = workspace
        return copy
    }

    static func indexReady() {
        // The first update carries applications only; wait for the full index.
        updates += 1
        guard isActive, !started, updates >= 2 else { return }
        started = true
        if args.contains("--bench") {
            bench()
            exit(0)
        }
        runScript()
    }

    private static func value(after flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static func bench() {
        let index = IndexManager.shared.index
        print("items: \(index.items.count)")
        if args.contains("--spin") {
            let end = Date().addingTimeInterval(6)
            while Date() < end { _ = index.search("s") }
        }
        let clock = ContinuousClock()
        for q in ["s", "sa", "saf", "term", "vsc", "xyzzy", "documents", "a b c"] {
            var best = Duration.seconds(1)
            var count = 0
            for _ in 0..<20 {
                let d = clock.measure { count = index.search(q, bonus: Learning.store.bonus(for: q)).count }
                best = min(best, d)
            }
            let micros = Double(best.components.attoseconds) / 1e12
            print(String(format: "%-12@ %4d hits  %7.1f µs", q as NSString, count, micros))
        }
    }

    private static func runScript() {
        guard let launcher, let start = args.firstIndex(of: "--script") else { exit(1) }
        let steps = args[(start + 1)...].prefix { !$0.hasPrefix("--") }
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        launcher.panel.position(height: LauncherController.barHeight)

        var delay = 0.0
        for step in steps {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let argument = parts.count > 1 ? parts[1] : ""
            if parts[0] == "wait" {
                delay += Double(argument) ?? 0.5
                continue
            }
            delay += 0.25
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                switch parts[0] {
                case "type": launcher.debugType(argument)
                case "key" where argument == "ctrl-return": launcher.debugControlReturn()
                case "key": launcher.debugSendCommand(selector(for: argument))
                case "dialog": launcher.debugShowDialog(argument == "save" ? .save : .open)
                case "menus": showMenus(argument, in: launcher)
                default: print("unknown step \(step)")
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.4) {
            if args.contains("--dump") {
                for (i, row) in launcher.debugRows.enumerated() {
                    let mark = i == launcher.debugSelectedRow ? ">" : " "
                    let shortcut = row.kind == .menuCommand ? row.aux.map { "  |  \($0)" } ?? "" : ""
                    print("\(mark) [\(row.kind.rawValue)] \(row.title)  |  \(row.subtitle)\(shortcut)")
                }
            }
            if let path = value(after: "--snapshot") {
                if let tab = value(after: "--settings").flatMap(Int.init) {
                    // Never ordered on screen; laid out and drawn into the bitmap only.
                    let window = SettingsWindowController.shared.makeWindow()
                    (window.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = tab
                    window.layoutIfNeeded()
                    if let view = window.contentView?.superview ?? window.contentView {
                        snapshot(view, to: path)
                    }
                } else if args.contains("--clipboard"), let clipboard = AppDelegate.shared?.clipboardPanel {
                    let texts = ["git commit --amend --no-edit", "https://kagi.com/search?q=swift+concurrency",
                                 "func handleEvents(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {\n    let relevant = events.contains { event in\n        event.flags & structural != 0\n    }\n}",
                                 "Meeting moved to Thursday 15:00", "41e3175"]
                    var sample = texts.enumerated().map { ClipboardEntry(text: $1, date: Date().addingTimeInterval(-Double($0 * $0) * 400)) }
                    sample.insert(ClipboardEntry(kind: .image, date: Date().addingTimeInterval(-90),
                                                 payloads: [.init(type: "public.png", file: "sample.png", bytes: 201_606)],
                                                 width: 1024, height: 1024, hash: "sample"), at: 1)
                    sample.insert(ClipboardEntry(kind: .files, date: Date().addingTimeInterval(-200),
                                                 files: ["/System/Library/Sounds/Glass.aiff", "/System/Library/Sounds/Ping.aiff"]), at: 3)
                    // The sample image has no stored file; the app icon stands in for its thumbnail.
                    let panel = clipboard.debugPresent(sample, thumbnail: NSImage(contentsOfFile: "Resources/AppIcon.icns") ?? NSApp.applicationIconImage)
                    if let view = panel.contentView { snapshot(view, to: path, rounded: true) }
                } else if let view = launcher.panel.contentView {
                    snapshot(view, to: path, rounded: true)
                }
            }
            exit(0)
        }
    }

    private static func showMenus(_ which: String, in launcher: LauncherController) {
        if which == "sample" || which.isEmpty {
            let app = MenuApp(pid: getpid(), name: "TextEdit", bundleID: "com.example.sample")
            let commands: [MenuCommand] = [
                (["TextEdit", "Settings…"], ",", 0), (["TextEdit", "Hide TextEdit"], "H", 0),
                (["File", "New"], "N", 0), (["File", "Open…"], "O", 0), (["File", "Open Recent", "Notes.txt"], nil, 0),
                (["File", "Close"], "W", 0), (["File", "Save…"], "S", 0), (["File", "Duplicate"], "S", 1 | 2),
                (["File", "Export as PDF…"], nil, 0), (["File", "Print…"], "P", 0),
                (["Edit", "Undo"], "Z", 0), (["Edit", "Paste and Match Style"], "V", 1 | 2),
                (["Edit", "Find", "Find…"], "F", 0), (["Edit", "Find", "Find and Replace…"], "F", 2),
                (["Format", "Font", "Show Fonts"], "T", 0), (["Format", "Make Plain Text"], "T", 1),
                (["View", "Enter Full Screen"], "F", 4), (["Window", "Minimize"], "M", 0),
            ].map { MenuCommand(path: $0.0, shortcut: MenuShortcut.fromAccessibility(char: $0.1, glyph: nil, modifiers: $0.2)) }
            let stand = AXUIElementCreateApplication(getpid())
            launcher.debugShowMenus(MenuSnapshot(app: app, commands: commands, elements: commands.map { _ in stand }))
            return
        }
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: which).first else {
            print("no running app \(which)")
            return
        }
        let start = Date()
        let snapshot = MenuReader.queue.sync { MenuReader.read(MenuApp(running)) }
        print(String(format: "read %d menu commands in %.0f ms", snapshot.items.count, Date().timeIntervalSince(start) * 1000))
        launcher.debugShowMenus(snapshot)
    }

    private static func selector(for key: String) -> Selector {
        switch key {
        case "up": return #selector(NSResponder.moveUp(_:))
        case "down": return #selector(NSResponder.moveDown(_:))
        case "left": return #selector(NSResponder.moveLeft(_:))
        case "right": return #selector(NSResponder.moveRight(_:))
        case "tab": return #selector(NSResponder.insertTab(_:))
        case "backspace": return #selector(NSResponder.deleteBackward(_:))
        default: return #selector(NSResponder.insertNewline(_:))
        }
    }

    private static func snapshot(_ view: NSView, to path: String, rounded: Bool = false) {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        // The blur behind the panel is not captured; put a plain background under it.
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        // Panels are clipped to their rounded shape, leaving the corners transparent.
        if rounded {
            NSBezierPath(roundedRect: view.bounds, xRadius: Theme.cornerRadius, yRadius: Theme.cornerRadius).addClip()
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
        }
        rep.draw(in: view.bounds)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: URL(fileURLWithPath: path))
        print("snapshot: \(path)")
    }
}
