# Scan a folder

The user picks a folder or volume and Radix scans it with live progress, then shows the workspace: header with name, path, Scanned / Files / Folders / Warnings totals, the disk map, the contents table, and a new row under Recent Scans in the sidebar.

## Sub-features

- `scan-open-panel` scans a folder chosen in the open panel (button `Scan`).
- `scan-toolbar` opens the same panel from the toolbar's Choose Folder button.
- `scan-menu` opens it from File > Scan Folder… (⌘O).
- `scan-smart-location` scans a sidebar Smart Location (Home, Desktop, Documents, Downloads, Library, Applications, volumes).
- `scan-recent` reopens a folder from Recent Scans.
- `scan-totals` header totals match the folder on disk.

## How to get to it (user POV)

- Empty state: `Choose Folder…` button (or `Scan Macintosh HD`, which scans the whole disk; don't use it for verification).
- Toolbar `Choose Folder` button, available any time.
- File > Scan Folder… or ⌘O.
- Click a row under Smart Locations or Recent Scans in the sidebar.
- Drag a folder from Finder onto the window.

## Driving it with radix-verify

Preconditions:

- Baseline state (no scan open, `Recent Scans` absent). The open panel's start folder is the fixture (seeded by `launch`).

- **Open panel (`scan-open-panel`).** Choose `Choose Folder…`. Run `$V ax press role=AXButton "desc=Choose Folder…"`, then `$V ax wait id=OKButton`. The Open panel shows `id="where popup"` with value `RadixFixture` and lists Media, Archives, Clones, Documents, Cleanup, Tiny.
- **Start the scan.** With nothing selected, `Scan` picks the panel's current folder. Run `$V ax press id=OKButton`, then `$V ax wait role=AXStaticText value=409 --timeout 30`.
- **Totals (`scan-totals`).** Run `$V ax find "desc=Current location, RadixFixture"`, `$V ax find value="64.6 MB"`, `$V ax find role=AXStaticText value=409`, `$V ax find role=AXStaticText value=10`. All match. The table (`in="Contents table"`) lists Media 41.9 MB first, then Archives 8.4 MB, Clones 6.3 MB, Documents 3.1 MB, Cleanup 3.1 MB, Tiny 1.6 MB.
- **Recent Scans row.** Run `$V ax find role=AXStaticText value=RadixFixture "in=Sidebar"` and `$V ax find "desc=Recent Scans"`. A RadixFixture row sits under the `Recent Scans` heading.
- **Toolbar entry (`scan-toolbar`).** Run `$V ax press role=AXButton "desc=Choose Folder"`, `$V ax wait id=OKButton`, then `$V ax press id=CancelButton` and `$V ax wait-gone id=OKButton`. The same panel opens; cancelling leaves the scan unchanged.
- **Smart Location (`scan-smart-location`).** Run `$V ax select role=AXStaticText value=Home "in=Sidebar"`, then `$V ax wait "desc=Current location, home" --timeout 30`. The header name is `home` (the fixture home) and RadixFixture appears in the table.
- **Recent entry (`scan-recent`).** Run `$V ax select role=AXStaticText value=RadixFixture "in=Sidebar"`, then `$V ax wait "desc=Current location, RadixFixture" --timeout 20`. Totals are again 64.6 MB / 409 / 10.
- **[foreground] Menu entry (`scan-menu`).** Run `$V ax --foreground menu File "Scan Folder…"`, `$V ax wait id=OKButton`, `$V ax press id=CancelButton`. Same panel. In background mode the menu item is disabled.
- **Proof.** `sleep 1; $V shot scan-folder-done; $V snap scan-folder-done; $V note "scan-folder via <entry points> (<mode>): PASS"`.

## Gotchas

- The panel remembers the last folder used in this run. After scanning Home it still opens in the last folder chosen through the panel, not in Home.
- Header values are separate `AXStaticText` elements under labels `Scanned`, `Files`, `Folders`. A `value=10` match could also be another 10; confirm with `snap` when it matters.
- The Clones folder shows 6.3 MB, not 12.6 MB, because the clone shares blocks. A regression in clone accounting shows here.
- Don't use `Scan Macintosh HD` or the Macintosh HD / Applications rows: they scan real data, take minutes, and may trigger Full Disk Access prompts.
- Drag-and-drop can't be driven by this harness in either mode; report it as skipped.
