import AppKit
import QuickbarCore

/// The bar itself: one text field over a results table.
///
/// Every keystroke bumps `generation` and hands the query to the search queue;
/// results come back to the main thread and are dropped if a newer keystroke
/// has happened since. The main thread never waits on anything.
final class LauncherController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let width: CGFloat = 600
    static let barHeight: CGFloat = 38
    static let rowHeight: CGFloat = 24
    static let maxVisibleRows = 12
    static let listPadding: CGFloat = 4

    let panel = FloatingPanel(size: NSSize(width: LauncherController.width, height: LauncherController.barHeight))
    private let field = NSTextField()
    private let chip = NSTextField(labelWithString: "")
    private let chipPill = TintedBox(fill: NSColor.labelColor.withAlphaComponent(0.09), radius: 5)
    private let modeIcon = NSImageView()
    private let separator = NSBox()
    private let footerSeparator = NSBox()
    private let hints = KeyHintBar(trailing: .init(key: "⌘,", label: "Settings"))
    private let table: ResultsTableView
    private let scroll: NSScrollView

    private var rows: [Item] = []
    /// Matched parts of each row's title (UTF-16 ranges), parallel to `rows`.
    private var highlights: [[Range<Int>]] = []
    private var mode: LauncherMode = .root
    private var lastText = ""
    private var suggestions: [String] = []
    /// Row to select once the next results arrive (used when moving between folders).
    private var pendingSelectionID: String?

    private let engine = QueryEngine()
    private let searchQueue = DispatchQueue(label: "quickbar.search", qos: .userInteractive)
    private let generationLock = NSLock()
    private var generation: UInt64 = 0
    private let suggestClient = SuggestClient()
    private var retypeTimer: Timer?

    /// Menu commands of the app the palette is showing; nil until first read.
    private var menuSnapshot: MenuSnapshot?
    /// Last read per app, shown at once while a fresh read runs.
    private var menuCache: [pid_t: MenuSnapshot] = [:]
    /// The app in front, kept up to date from activation notifications so the
    /// hotkey handler does not have to ask for it.
    private var frontApp: MenuApp?
    /// An Open or Save panel in the app in front, looked up each time the bar
    /// shows; ⌃↩ moves it to the selected folder.
    private var dialog: (app: MenuApp, kind: FileDialog.Kind)?
    private var dialogLookup: UInt64 = 0

    /// Performs built-in actions ("settings", "quit", ...).
    var actionHandler: ((String) -> Void)?

    override init() {
        (table, scroll) = NSTableView.makeResultsTable(rowHeight: Self.rowHeight)
        super.init()
        buildViews()
        if let app = NSWorkspace.shared.frontmostApplication { frontApp = MenuApp(app) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.frontApp = MenuApp(app)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.menuCache[app.processIdentifier] = nil
            }
        }
    }

    private static let rootPlaceholder = "Search apps and files"

    /// Abbreviations are retyped, not edited, so they get no caret (as in
    /// LaunchBar). Text you would edit does: a search, or math, a URL or a path.
    private func updateCaret() {
        guard let editor = field.currentEditor() as? NSTextView else { return }
        var editable = QueryEngine.isSticky(field.stringValue)
        switch mode {
        case .text, .menus: editable = true
        case .root, .browse: break
        }
        let color: NSColor = editable ? .controlAccentColor : .clear
        if editor.insertionPointColor != color { editor.insertionPointColor = color }
    }

    private func setModeIcon(_ name: String) {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        modeIcon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    /// What the keys do for the selected row, shown in the footer.
    private func updateHints() {
        guard let item = selectedItem else { return }
        typealias Hint = KeyHintBar.Hint
        var list: [Hint]
        switch item.kind {
        case .app, .file:
            list = [Hint(key: "↩", label: "Open"), Hint(key: "⌘↩", label: "Show in Finder")]
            switch dialog?.kind {
            case .open: list.insert(Hint(key: "⌃↩", label: "Select in Dialog"), at: 0)
            case .save: list.insert(Hint(key: "⌃↩", label: "Go to Folder in Dialog"), at: 0)
            case nil: break
            }
        case .folder:
            list = [Hint(key: "↩", label: "Open"), Hint(key: "→", label: "Browse"), Hint(key: "⌘↩", label: "Show in Finder")]
            if dialog != nil { list.insert(Hint(key: "⌃↩", label: "Go to in Dialog"), at: 0) }
        case .searchTemplate:
            list = [Hint(key: "space", label: "Type a search")]
        case .webSearch:
            list = [Hint(key: "↩", label: "Search")]
        case .url:
            list = [Hint(key: "↩", label: "Open Link")]
        case .linearTicket:
            list = [Hint(key: "↩", label: "Open in Linear")]
        case .calculation:
            list = [Hint(key: "↩", label: "Copy Result")]
        case .action:
            list = [Hint(key: "↩", label: "Run")]
        case .setting:
            list = [Hint(key: "↩", label: "Open in System Settings")]
        case .snippet:
            list = [Hint(key: "↩", label: "Paste"), Hint(key: "⌘↩", label: "Type"), Hint(key: "⌘C", label: "Copy")]
        case .menuCommand:
            list = [Hint(key: "↩", label: "Run")]
        }
        let text = field.stringValue
        if mode == .root, !text.isEmpty, !QueryEngine.isSticky(text), item.kind != .searchTemplate {
            list.append(Hint(key: "⌥↩", label: "Always use for “\(text.prefix(12))”"))
        }
        hints.set(list)
    }

    private func buildViews() {
        guard let content = panel.contentView else { return }
        panel.delegate = self

        modeIcon.contentTintColor = .secondaryLabelColor
        modeIcon.imageScaling = .scaleNone
        modeIcon.setContentHuggingPriority(.required, for: .horizontal)
        setModeIcon("magnifyingglass")

        chip.font = .systemFont(ofSize: 11.5, weight: .medium)
        chip.textColor = .secondaryLabelColor
        chip.lineBreakMode = .byTruncatingHead
        chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chip.translatesAutoresizingMaskIntoConstraints = false
        chipPill.addSubview(chip)
        chipPill.setContentHuggingPriority(.required, for: .horizontal)
        chipPill.isHidden = true

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 17, weight: .regular)
        field.placeholderString = Self.rootPlaceholder
        field.delegate = self
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false

        let bar = NSStackView(views: [modeIcon, chipPill, field])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 7
        bar.edgeInsets = NSEdgeInsets(top: 0, left: Theme.contentInset + 1, bottom: 0, right: Theme.contentInset)

        separator.boxType = .separator
        separator.isHidden = true
        footerSeparator.boxType = .separator
        footerSeparator.isHidden = true
        hints.isHidden = true

        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(rowDoubleClicked)

        for v in [bar, separator, scroll, footerSeparator, hints] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        // With no rows the panel is only as tall as the bar, so the list's
        // bottom edge has to give way.
        let listBottom = scroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor, constant: -Self.listPadding)
        // Below windowSizeStayPut (500): anything stronger makes Auto Layout
        // grow the window to fit the footer even when there is nothing to list.
        listBottom.priority = NSLayoutConstraint.Priority(490)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            chip.leadingAnchor.constraint(equalTo: chipPill.leadingAnchor, constant: 6),
            chip.trailingAnchor.constraint(equalTo: chipPill.trailingAnchor, constant: -6),
            chip.topAnchor.constraint(equalTo: chipPill.topAnchor, constant: 2),
            chip.bottomAnchor.constraint(equalTo: chipPill.bottomAnchor, constant: -2),
            chip.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            separator.topAnchor.constraint(equalTo: bar.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: Self.listPadding),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            listBottom,
            footerSeparator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footerSeparator.bottomAnchor.constraint(equalTo: hints.topAnchor),
            hints.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            hints.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            hints.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            hints.heightAnchor.constraint(equalToConstant: Theme.footerHeight),
        ])

        panel.keyEquivalentHandler = { [weak self] event in self?.handleKeyEquivalent(event) ?? false }
    }

    // MARK: - Show / hide

    var isVisible: Bool { panel.isVisible }

    func toggle() {
        if panel.isVisible { hide() } else { show() }
    }

    /// The menu hotkey: shows the commands of the app in front, or hides the
    /// palette if it is already showing.
    func toggleMenus() {
        if panel.isVisible, case .menus = mode { hide(); return }
        guard let app = frontApp else { return }
        showMenus(of: app)
    }

    func showMenus(of app: MenuApp) {
        retypeTimer?.invalidate()
        menuSnapshot = menuCache[app.pid]
        setMode(.menus(app: app))
        setText("")
        refresh()
        if !panel.isVisible {
            panel.position(height: currentHeight())
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(field)
        }
        updateCaret()
        readMenus(of: app)
    }

    /// Menus change with the app's state (titles, enabled items, open
    /// windows), so they are read again every time the palette opens.
    private func readMenus(of app: MenuApp) {
        MenuReader.queue.async { [weak self] in
            let snapshot = MenuReader.read(app)
            DispatchQueue.main.async {
                guard let self else { return }
                if !snapshot.needsPermission {
                    self.menuCache[app.pid] = snapshot
                    // A few recently used apps is plenty; elements pin memory in the other app.
                    if self.menuCache.count > 8, let drop = self.menuCache.keys.first(where: { $0 != app.pid }) {
                        self.menuCache[drop] = nil
                    }
                }
                guard self.mode == .menus(app: app) else { return }
                self.menuSnapshot = snapshot
                self.updateMenuPlaceholder()
                self.refresh(keepSelection: true)
            }
        }
    }

    private func updateMenuPlaceholder() {
        guard case .menus(let app) = mode else { return }
        if menuSnapshot == nil {
            field.placeholderString = "Reading \(app.name)’s menus…"
        } else if menuSnapshot?.items.isEmpty == true {
            field.placeholderString = "\(app.name) has no menu commands to show"
        } else {
            field.placeholderString = "Search \(app.name)’s menus"
        }
    }

    func show() {
        // Always come back to the index, keeping the last abbreviation selected
        // so Enter repeats it and typing replaces it.
        if mode != .root {
            setMode(.root)
            field.stringValue = ""
            lastText = ""
            refresh()
        }
        panel.position(height: currentHeight())
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        updateCaret()
        lookUpDialog()
    }

    /// Asks the app in front whether it shows an Open or Save panel. The
    /// answer only adds a footer hint, so the bar shows without waiting for it.
    private func lookUpDialog() {
        dialog = nil
        updateHints()
        guard !DebugHarness.isActive, let app = frontApp else { return }
        dialogLookup &+= 1
        let lookup = dialogLookup
        FileDialog.queue.async { [weak self] in
            let kind = FileDialog.showing(in: app)
            DispatchQueue.main.async {
                guard let self, lookup == self.dialogLookup, self.panel.isVisible, let kind else { return }
                self.dialog = (app, kind)
                self.updateHints()
            }
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        retypeTimer?.invalidate()
        suggestClient.cancel()
        panel.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

    /// The index changed underneath us; re-run the current query.
    func indexDidUpdate() {
        if panel.isVisible, mode == .root, !field.stringValue.isEmpty { refresh(keepSelection: true) }
    }

    // MARK: - Query

    private func setMode(_ newMode: LauncherMode) {
        mode = newMode
        suggestions = []
        suggestClient.cancel()
        switch newMode {
        case .root:
            chipPill.isHidden = true
            setModeIcon("magnifyingglass")
            field.placeholderString = Self.rootPlaceholder
        case .browse(let path):
            chip.stringValue = PathDisplay.friendly(path)
            chipPill.isHidden = false
            setModeIcon("folder")
            field.placeholderString = "Filter"
        case .text(let template):
            chip.stringValue = template.name
            chipPill.isHidden = false
            setModeIcon("magnifyingglass")
            field.placeholderString = "Search \(template.name)"
        case .menus(let app):
            chip.stringValue = app.name
            chipPill.isHidden = false
            setModeIcon("menubar.rectangle")
            updateMenuPlaceholder()
        }
        searchQueue.async { [engine] in engine.invalidateDirectoryCache() }
    }

    private func setText(_ text: String) {
        field.stringValue = text
        lastText = text
        if let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        updateCaret()
    }

    private func nextGeneration() -> UInt64 {
        generationLock.lock(); defer { generationLock.unlock() }
        generation &+= 1
        return generation
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        generationLock.lock(); defer { generationLock.unlock() }
        return gen == generation
    }

    private func refresh(keepSelection: Bool = false, fetchSuggestions: Bool = true) {
        let gen = nextGeneration()
        let query = field.stringValue
        let mode = mode
        let config = ConfigStore.shared.config
        let index = IndexManager.shared.index
        let suggestions = suggestions
        let keepID = keepSelection ? selectedItem?.id : nil
        let menus = menuSnapshot

        searchQueue.async { [weak self, engine] in
            // Skip work for keystrokes that have already been superseded.
            guard let self, self.isCurrent(gen) else { return }
            let rows = engine.rows(mode: mode, query: query, config: config, index: index,
                                   suggestions: suggestions, menus: menus)
            let highlights = QueryEngine.highlights(for: rows, mode: mode, query: query)
            DispatchQueue.main.async {
                guard self.isCurrent(gen) else { return }
                self.apply(rows, highlights: highlights, selecting: self.pendingSelectionID ?? keepID)
                self.pendingSelectionID = nil
            }
        }

        if fetchSuggestions, case .text(let template) = mode {
            suggestClient.fetch(template: template, query: query) { [weak self] result in
                guard let self, self.mode == mode, self.field.stringValue == query else { return }
                self.suggestions = result
                self.refresh(keepSelection: true, fetchSuggestions: false)
            }
        }
    }

    private func apply(_ newRows: [Item], highlights newHighlights: [[Range<Int>]], selecting id: String?) {
        rows = newRows
        highlights = newHighlights
        table.reloadData()
        separator.isHidden = rows.isEmpty
        footerSeparator.isHidden = rows.isEmpty
        hints.isHidden = rows.isEmpty
        if !rows.isEmpty {
            let row = id.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
            select(row)
        }
        panel.setHeight(currentHeight())
    }

    private func currentHeight() -> CGFloat {
        guard !rows.isEmpty else { return Self.barHeight }
        let visible = CGFloat(min(rows.count, Self.maxVisibleRows))
        return Self.barHeight + 1 + visible * Self.rowHeight + 2 * Self.listPadding + 1 + Theme.footerHeight
    }

    private var selectedItem: Item? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }

    private func select(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        updateHints()
    }

    private func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let current = table.selectedRow
        select(min(max(current + delta, 0), rows.count - 1))
    }

    // MARK: - Text field

    func controlTextDidChange(_ notification: Notification) {
        let text = field.stringValue
        let previous = lastText
        lastText = text

        // Space after an abbreviation that selected a search template starts typing its query.
        // After the retype delay the abbreviation is selected, so Space replaces it
        // and the field holds just " "; that must count too.
        if mode == .root, text == previous + " " || text == " ", !previous.isEmpty, !previous.contains(" "),
           let item = selectedItem, item.kind == .searchTemplate,
           let template = item.payload.flatMap(ConfigStore.shared.config.template(withID:)) {
            learn(item, query: previous)
            enterTextMode(template, text: "")
            return
        }

        refresh()
        scheduleRetype()
        updateCaret()
    }

    /// After a pause the typed abbreviation is selected, so the next keystroke
    /// starts over instead of appending — LaunchBar's retype delay.
    private func scheduleRetype() {
        retypeTimer?.invalidate()
        switch mode {
        case .text, .menus: return
        case .root, .browse: break
        }
        let text = field.stringValue
        guard !text.isEmpty, !QueryEngine.isSticky(text) else { return }
        let delay = max(ConfigStore.shared.config.retypeDelay, 0.2)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.panel.isVisible, self.field.stringValue == text else { return }
            self.field.currentEditor()?.selectAll(nil)
        }
        RunLoop.main.add(timer, forMode: .common)
        retypeTimer = timer
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
            moveSelection(by: Self.maxVisibleRows)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
            moveSelection(by: -Self.maxVisibleRows)
        case #selector(NSResponder.insertNewline(_:)):
            execute(pin: false, reveal: false)
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            // Option-Enter: open and make this the permanent target of the typed abbreviation.
            execute(pin: true, reveal: false)
        case #selector(NSResponder.cancelOperation(_:)):
            hide()
        case #selector(NSResponder.insertTab(_:)):
            tab()
        case #selector(NSResponder.insertBacktab(_:)):
            return goToParent()
        case #selector(NSResponder.moveRight(_:)):
            return drillIntoSelection(textView: textView)
        case #selector(NSResponder.moveLeft(_:)):
            switch mode {
            case .text, .menus: return false
            case .root, .browse: break
            }
            if mode == .root, QueryEngine.isSticky(field.stringValue), !isPathQuery { return false }
            return goToParent()
        case #selector(NSResponder.deleteBackward(_:)):
            // The palette is its own thing, not a level of the launcher to back out of.
            if case .menus = mode { return false }
            guard field.stringValue.isEmpty, mode != .root else { return false }
            setMode(.root)
            refresh()
            updateCaret()
        default:
            return false
        }
        return true
    }

    private var isPathQuery: Bool {
        let t = field.stringValue
        return t.hasPrefix("/") || t.hasPrefix("~")
    }

    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .control, event.keyCode == 36 || event.keyCode == 76 {
            goToInDialog()
            return true
        }
        guard flags == .command else { return false }
        switch event.keyCode {
        case 36, 76: // Return, Enter
            execute(pin: false, reveal: true)
            return true
        case 43: // comma
            hide()
            actionHandler?("settings")
            return true
        case 8: // C
            // Only on a snippet; otherwise ⌘C copies from the text field as usual.
            guard let item = selectedItem, item.kind == .snippet, let text = item.payload else { return false }
            learn(item, query: field.stringValue.trimmingCharacters(in: .whitespaces))
            hide()
            TextInserter.copy(text)
            return true
        default:
            return false
        }
    }

    @objc private func rowDoubleClicked() {
        if table.clickedRow >= 0 {
            select(table.clickedRow)
            execute(pin: false, reveal: false)
        }
    }

    // MARK: - Navigation

    private func enterTextMode(_ template: SearchTemplate, text: String) {
        retypeTimer?.invalidate()
        setMode(.text(template: template))
        setText(text)
        refresh()
    }

    private func browse(_ path: String, selecting id: String? = nil) {
        retypeTimer?.invalidate()
        setMode(.browse(path: path))
        setText("")
        pendingSelectionID = id
        refresh()
    }

    private func tab() {
        guard let item = selectedItem else { return }
        if case .text = mode { return }
        if item.kind == .searchTemplate, let t = item.payload.flatMap(ConfigStore.shared.config.template(withID:)) {
            enterTextMode(t, text: "")
        } else if item.kind == .folder, let path = item.path {
            browse(path)
        } else if mode == .root {
            // Tab on anything else: keep what was typed and search the web for it, with suggestions.
            let config = ConfigStore.shared.config
            if let t = config.template(withID: config.defaultSearchTemplate) ?? config.searchTemplates.first {
                enterTextMode(t, text: field.stringValue)
            }
        }
    }

    /// Right arrow: step into the selected folder.
    private func drillIntoSelection(textView: NSTextView) -> Bool {
        if case .text = mode { return false }
        guard let item = selectedItem, item.kind == .folder, let path = item.path else { return false }
        // Only when the cursor is at the end, so the arrow still edits text otherwise.
        let range = textView.selectedRange()
        guard range.upperBound == (textView.string as NSString).length else { return false }
        browse(path)
        return true
    }

    /// Left arrow: show the folder containing the current folder or the selected item.
    private func goToParent() -> Bool {
        switch mode {
        case .text, .menus:
            return false
        case .browse(let path):
            guard path != "/" else { return true }
            browse((path as NSString).deletingLastPathComponent, selecting: path)
            return true
        case .root:
            guard let item = selectedItem, let path = item.path else { return false }
            browse((path as NSString).deletingLastPathComponent, selecting: item.id)
            return true
        }
    }

    // MARK: - Acting on the selection

    /// ⌃↩: the Open or Save panel of the app in front goes to the selected
    /// folder, or to the selected file.
    private func goToInDialog() {
        guard let item = selectedItem, let path = item.path, let app = dialog?.app ?? frontApp else { return }
        switch item.kind {
        case .folder, .file, .app: break
        default: return
        }
        learn(item, query: field.stringValue.trimmingCharacters(in: .whitespaces))
        // The panel must have the keyboard again for its Go to sheet.
        hide()
        if DebugHarness.isActive {
            print("dialog: go to \(path)")
            return
        }
        // Checked again there: the lookup may not have answered yet.
        FileDialog.goTo(path, isDirectory: item.kind != .file, in: app)
    }

    private func learn(_ item: Item, query: String) {
        if case .menus = mode {
            // Learned per abbreviation like the launcher, so "sa" settles on Save As….
            Learning.store.record(query: query, itemID: item.id)
            Learning.save()
            return
        }
        guard mode == .root, !query.isEmpty, !QueryEngine.isSticky(query) else {
            if item.isFileSystemItem { Learning.store.recordUse(itemID: item.id); Learning.save() }
            return
        }
        Learning.store.record(query: query, itemID: item.id)
        Learning.save()
    }

    private func execute(pin: Bool, reveal: Bool) {
        guard let item = selectedItem else { return }
        let query = field.stringValue.trimmingCharacters(in: .whitespaces)
        let config = ConfigStore.shared.config

        switch item.kind {
        case .searchTemplate:
            learn(item, query: query)
            if let t = item.payload.flatMap(config.template(withID:)) { enterTextMode(t, text: "") }
            return

        case .app, .file, .folder:
            guard let path = item.path else { return }
            learn(item, query: query)
            if pin { self.pin(item, to: query) }
            hide()
            let url = URL(fileURLWithPath: path)
            if reveal {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                Opener.open(url)
            }

        case .webSearch:
            guard let text = item.payload,
                  let template = item.aux.flatMap(config.template(withID:)),
                  let url = template.searchURL(for: text)
            else { return }
            hide()
            Opener.open(url)

        case .url:
            guard let url = item.payload.flatMap(URL.init(string:)) else { return }
            hide()
            Opener.open(url)

        case .linearTicket:
            guard let web = item.payload.flatMap(URL.init(string:)) else { return }
            hide()
            Opener.open(item.aux.flatMap(URL.init(string:)), fallback: web)

        case .calculation:
            if let result = item.payload {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result, forType: .string)
            }
            hide()

        case .action:
            learn(item, query: query)
            hide()
            if let name = item.payload { actionHandler?(name) }

        case .setting:
            guard let url = item.payload.flatMap(URL.init(string:)) else { return }
            learn(item, query: query)
            hide()
            Opener.open(url)

        case .snippet:
            guard let text = item.payload else { return }
            learn(item, query: query)
            if pin { self.pin(item, to: query) }
            // Hide first: the keys must go to the app behind the bar.
            hide()
            // ⌘↩ types instead, for fields that block pasting.
            if reveal { TextInserter.typeOut(text) } else { TextInserter.paste(text) }

        case .menuCommand:
            guard let element = menuSnapshot?.element(for: item) else { return }
            learn(item, query: query)
            // The panel never took focus from the app, so the command lands there.
            hide()
            if DebugHarness.isActive {
                print("menu: \(item.subtitle)\(MenuCommand.pathSeparator)\(item.title)")
                return
            }
            MenuReader.press(element, title: item.title)
        }
    }

    /// Makes `item` the permanent target of the typed abbreviation.
    private func pin(_ item: Item, to query: String) {
        guard mode == .root, !query.isEmpty, !QueryEngine.isSticky(query) else { return }
        var updated = ConfigStore.shared.config
        updated.abbreviations.removeAll { Fuzzy.normalize($0.abbreviation) == Fuzzy.normalize(query) }
        updated.abbreviations.append(CustomAbbreviation(abbreviation: Fuzzy.normalize(query), target: item.id))
        ConfigStore.shared.config = updated
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: ResultCell.identifier, owner: nil) as? ResultCell ?? ResultCell(frame: .zero)
        cell.configure(with: rows[row], highlights: highlights.indices.contains(row) ? highlights[row] : [])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ResultRowView()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateHints()
    }

    // MARK: - Debugging

    /// Types `text` as if the user had, for snapshots and smoke tests.
    func debugType(_ text: String) {
        field.stringValue = text
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    }

    func debugSendCommand(_ selector: Selector) {
        // Headless runs have no field editor; stand in one with the cursor at the end.
        let editor = field.currentEditor() as? NSTextView ?? {
            let stand = NSTextView()
            stand.string = field.stringValue
            stand.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
            return stand
        }()
        if !control(field, textView: editor, doCommandBy: selector),
           selector == #selector(NSResponder.deleteBackward(_:)) {
            debugType(String(field.stringValue.dropLast()))
        }
    }

    /// Shows the palette with given commands instead of reading an app.
    func debugShowMenus(_ snapshot: MenuSnapshot) {
        menuSnapshot = snapshot
        setMode(.menus(app: snapshot.app))
        setText("")
        refresh()
    }

    func debugShowDialog(_ kind: FileDialog.Kind) {
        dialog = (MenuApp(pid: getpid(), name: "Sample", bundleID: "sample"), kind)
        updateHints()
    }

    func debugControlReturn() { goToInDialog() }

    var debugRows: [Item] { rows }
    var debugSelectedRow: Int { table.selectedRow }
}

/// Opens things without making the main thread wait on Launch Services.
enum Opener {
    private static let queue = DispatchQueue(label: "quickbar.open", qos: .userInitiated)

    static func open(_ url: URL) {
        queue.async {
            NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { Log.info("could not open \(url): \(error.localizedDescription)") }
            }
        }
    }

    /// Opens `preferred` if some app handles its scheme, otherwise `fallback`.
    /// The handler lookup is a Launch Services call, so it runs on the queue too.
    static func open(_ preferred: URL?, fallback: URL) {
        queue.async {
            let url = preferred.flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil ? $0 : nil } ?? fallback
            NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { Log.info("could not open \(url): \(error.localizedDescription)") }
            }
        }
    }
}
