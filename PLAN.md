# Quickbar implementation plan

A LaunchBar replacement that does a small set of things and never makes you wait.

## Principles

1. **The main thread only draws and handles keys.** No file I/O, no network, no
   scanning, no icon loading on it. Everything else runs on background queues
   and hands finished results back.
2. **Search is in-memory.** The index is an immutable snapshot (one contiguous
   byte blob plus a bitmask per item). A keystroke scans it in well under a
   millisecond for a typical index; the target is < 5 ms at 50k items.
3. **The panel is created once at launch** and only shown/hidden afterwards.
   The hotkey handler does nothing but `orderFront`.
4. **No dependencies.** AppKit + Carbon hotkeys + Foundation. SwiftUI only for
   the Settings window, which is not on the hot path.

## Architecture

```
Sources/QuickbarCore   pure logic, unit tested, no AppKit
  FuzzyMatcher         abbreviation scoring (DP over bytes)
  SearchIndex          immutable snapshot + search
  LearningStore        abbreviation -> item learning, usage counts
  Calculator           recursive-descent arithmetic
  URLDetector          "is this a URL?"
  Config               JSON config with defaults
  ClipboardHistory     dedupe + cap model
  FileScanner          apps / folders / directory listings
  Suggestions          OpenSearch suggestion parsing (Kagi)

Sources/Quickbar       the app
  HotKey               Carbon global hotkeys
  LauncherPanel        the bar: text field + results table
  LauncherController   state machine: root / browse folder / search text
  IndexManager         background scans + FSEvents
  IconCache            async icons
  ClipboardMonitor     pasteboard polling on a background queue
  ClipboardPanel       cmd-\ cycling UI
  SettingsWindow       SwiftUI settings
```

## Stages

Status (2026-11-13): all stages are built and Quickbar is installed in
/Applications. Verified live: hotkey, search, launch, retype select-all, math,
clipboard cycling, Settings opens, rescan after a file is added or removed.
Not yet exercised by hand: the individual Settings controls, launch at login.

| # | Stage | Done when |
|---|-------|-----------|
| 1 | Repo, package, build script, docs | `swift build` and `scripts/build-app.sh` work |
| 2 | Core: fuzzy matcher, index, learning, calculator, URL detection, config | `swift test` green, perf test under budget |
| 3 | App shell: hotkey, panel, results list, open apps | hotkey shows bar, typing finds and launches apps |
| 4 | Indexing: configured folders, FSEvents, folder browsing with arrows | arrows walk the hierarchy, enter opens |
| 5 | Calculator, URLs, search templates, Kagi suggestions | `2+2`, pasted URL, `kagi<space>query` all work |
| 6 | Learning + custom abbreviations + retype delay | 3 selections flips the ranking; overrides win |
| 7 | Clipboard history + cmd-\ cycling | copies captured, cycling commits on release |
| 8 | Settings window, launch at login | folders/hotkeys/abbreviations editable |
| 9 | Verify in the running app, install | installed in /Applications and running |

## Snippets (2026-11-20)

Text snippets from Settings are in the index; ↩ pastes, ⌘↩ types, ⌘C copies.
Written in a Linux container: the core tests ran there, the app target was
not compiled. Still to do on the Mac: build, then check paste and typing into
another app, the Accessibility prompt, and the Snippets pane in Settings.
Known limits: ⌘V is posted by key code, so it assumes a layout with V in the
QWERTY position; typing sends Return for line breaks, which submits in some
chat fields.

## Menu palette (2026-11-29)

⌥⌘Space shows the frontmost app's menu commands, fuzzy-searchable, with their
shortcuts; ↩ presses the item through Accessibility. Disabled items and
separators are left out, as is the app menu's Services submenu. Reads take
~70–150 ms for typical apps, ~500 ms for DaVinci Resolve (765 commands); the
last read per app is shown at once while a fresh one runs. Choices are learned
per abbreviation like the launcher. Needs the Accessibility permission; without
it the palette shows one row that opens the right Settings pane.
Checked through the harness against TextEdit, Finder, Brave, Obsidian, Ableton
Live, OmniFocus and Resolve. Verified live: ⌥⌘Space, "dup" ↩ duplicates in
TextEdit, "new finder" ↩ opens a Finder window, the choice is learned, and the
hotkey again closes the palette.

## Go to folder in Open/Save dialogs (2026-11-29)

With an Open or Save panel in the front app, ⌃↩ on a folder moves the panel
there; on a file, an Open panel selects it and a Save panel goes to its folder
(given the file, Go to Folder would also take its name). It drops the
path onto the panel's file list with a synthetic drag from a tiny window of
ours (how Default Folder X does it), ~300 ms with nothing else appearing; the
cursor jumps there and back. A collapsed Save sheet has no file list, so it
falls back to the panel's Go to Folder sheet (⇧⌘G, path set through AX,
Return; the sheet appears in ~0.4 s). When the bar shows it asks the front
app for a panel in the background and adds the ⌃↩ hint to the footer if
there is one.
Verified live in TextEdit: Open panel to Downloads and Desktop by drop, a
file selected in the Open panel, an expanded Save sheet to Downloads keeping
the file name, and a collapsed one to Desktop through Go to Folder.

## Later / ideas

- Clipboard: paste-on-release
- Contacts, bookmarks in the index
- Main-thread stall watchdog
- Search is ~0.05–0.1 ms per query on 3k items. (It was ~0.8 ms while learning
  bonuses were looked up by hashing every match's id; they are now resolved to
  index positions once per query.)
- LaunchBar also registers ⌘\\ for its clipboard history; while both run, both react.
