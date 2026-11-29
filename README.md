# Quickbar

A small, fast launcher for macOS, built to replace the handful of LaunchBar
features I actually use. Native Swift, no dependencies.

<img src="docs/screenshots/launcher.png" width="600" alt="Quickbar showing results for “term”, with matched letters in bold and key hints in the footer">

| | |
|---|---|
| <img src="docs/screenshots/kagi.png" width="400" alt="Kagi search with live suggestions"> | <img src="docs/screenshots/browse.png" width="400" alt="Browsing a folder with the arrow keys"> |
| Web search with live suggestions | Walking folders with the arrow keys |
| <img src="docs/screenshots/system-settings.png" width="400" alt="A System Settings pane in the results"> | <img src="docs/screenshots/clipboard.png" width="400" alt="Clipboard history panel"> |
| System Settings panes | Clipboard history on ⌘\ |

The images are rendered by the app's headless harness (see Development), so
they lack the blur and shadow of the real window.

## Install

```bash
scripts/install.sh
```

Builds, copies to `/Applications/Quickbar.app` (or `~/Applications/Quickbar.app`
if you are not an admin) and starts it. Turn on
**Launch at login** in Settings.

## Using it

| Key | What it does |
|-----|--------------|
| ⌥Space | Show / hide the bar (change in Settings) |
| ⌥⌘Space | Search the menu commands of the app in front (see below) |
| type | Abbreviation search over apps, files, folders, System Settings panes, search templates, snippets |
| ↑ ↓ | Move through results |
| ↩ | Open the selected item |
| ⌘↩ | Reveal it in Finder |
| ⌃↩ | With an Open or Save dialog in front: go there in the dialog (a file is selected in an Open dialog) |
| ⌥↩ | Open it and pin what you typed as its abbreviation |
| → | Step into the selected folder |
| ← | Go to the containing folder |
| ⇥ | On a search template or folder: step in. Otherwise: search the web for what you typed |
| Space | After an abbreviation that selected a search template: start typing the query |
| ⌫ on empty text | Back to the index |
| ⌘, | Settings |
| ⌘Q | Quit Quickbar (while the bar or clipboard panel is open) |
| Esc | Hide |

- **Retype delay.** Pause for a second and the abbreviation is selected, so
  the next key starts a new one. Text that is not an abbreviation (math, URLs,
  paths, several words) is left alone.
- **Learning.** Pick the same item for an abbreviation three times and it
  becomes the first result. Custom abbreviations (Settings, or ⌥↩) always win.
- **Math.** `2+2`, `sqrt(2)*10`, `15% * 80`, `2^10`, `0xff + 1`. ↩ copies the result.
- **URLs.** Type or paste one; ↩ opens it.
- **Paths.** Start with `/` or `~` to walk the file system from anywhere.
- **Snippets.** Pieces of text you add in Settings, found by their title or,
  without one, by the start of their text. ↩ pastes the selected snippet into
  the app you were in, ⌘↩ types it key by key (for fields that block pasting),
  ⌘C copies it. Pasting and typing need the Accessibility permission; macOS
  asks the first time. A pasted snippet stays on the clipboard.
- **Kagi.** `kagi`, Space, then type: suggestions appear as you type. Anything
  with no better match also offers "Search Kagi for …". Suggestions are only
  requested while you are typing a search, never for ordinary abbreviations.

### Clipboard history

Text (with its formatting), images and copied files are kept (100 entries by
default). Images are stored as PNG, up to 32 MB each and 512 MB in total;
for files only the location is remembered. Hold ⌘ and press
`\` repeatedly to step back through older entries; release ⌘ and the selected
one is on the clipboard. ⌘⇧\ steps the other way while the list is open (when it is closed, that key is left to other apps). If you tap and release
quickly the list stays open: ↑ ↓ to choose, ↩ to take, ⌫ to delete an entry,
Esc to cancel. Images and files show a thumbnail. Entries marked as secrets
by password managers are skipped.

### Menu commands

<img src="docs/screenshots/menus.png" width="600" alt="The menu palette for TextEdit, showing commands matching “f” with their menus and keyboard shortcuts">

⌥⌘Space opens a command palette for the app in front, like ⌘P in an editor:
every enabled item in its menu bar, with the menu it lives in and its
keyboard shortcut, so the palette doubles as a way to learn them. With
nothing typed it lists them in menu order; type to fuzzy-search the titles.
↩ runs the command in the app, as if you had picked it from the menu. Choices
are learned per abbreviation, as in the bar. Disabled items and the Services
submenu are left out.

Menus are read again each time the palette opens, so they match the app's
current state (open windows, recent files). A large app takes a moment the
first time; after that the last read shows at once while a fresh one
arrives. Reading other apps' menus needs the Accessibility permission; until
it is granted, the palette shows one row that opens the right pane of System
Settings.

## Configuration

Settings covers hotkeys, the retype delay, indexed folders and their depth,
abbreviations, search templates and snippets. Everything is stored in
`~/Library/Application Support/Quickbar/config.json`, which can also be edited
by hand; run "Reload Quickbar Config" from the bar afterwards.

## Development

See [CLAUDE.md](CLAUDE.md) and [PLAN.md](PLAN.md).
