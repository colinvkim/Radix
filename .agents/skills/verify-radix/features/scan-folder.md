# Scan a folder

The user picks a folder or volume and Radix scans it with live progress, then shows the workspace: header with name, path, Scanned / Files / Folders / Warnings totals, the disk map, the contents table, and a new row under Recent Scans in the sidebar.

## Sub-features

- `scan-open-panel` scans a folder chosen in the open panel (button `Scan`).
- `scan-toolbar` opens the same panel from the toolbar's Choose Folder button.
- `scan-menu` opens it from File > Scan Folder… (⌘O).
- `scan-smart-location` scans a sidebar Smart Location (Home, Desktop, Documents, Downloads, Library, Applications, volumes) in one click.
- `scan-recent` reopens a folder from Recent Scans.
- `scan-totals` header totals match the folder on disk.

## How to get to it (user POV)

- Empty state: `Choose Folder…` button (or `Scan Macintosh HD`, which scans the whole disk; don't use it for verification).
- Toolbar `Choose Folder` button, available any time.
- File > Scan Folder… or ⌘O.
- Click a row under Smart Locations or Recent Scans in the sidebar.
- Drag a folder from Finder onto the window (not driven by this harness; report as skipped).

## Driving it with radix-verify

Preconditions:

- Baseline state (no scan open, `Recent Scans` absent).
- `FX=$($V fixture)`.

- **Open panel (`scan-open-panel`).** Choose `Choose Folder…`. Run `$V ax press role=AXButton "desc=Choose Folder…"` then `$V ax wait id=OKButton`. An Open panel appears with a `Scan` button (`title=Scan id=OKButton`).
- **Go to the fixture.** Run `$V ax key cmd+shift+g`, `$V ax wait id=PathTextField`, `$V ax set id=PathTextField --value "$FX"`, `$V ax key return`, `$V ax wait-gone id=PathTextField`. The panel now shows the fixture folder's contents.
- **Start the scan.** Run `$V ax press id=OKButton`, then `$V ax wait role=AXStaticText value=409 --timeout 30`. The panel closes and the header shows the folder.
- **Totals (`scan-totals`).** Run `$V ax find role=AXStaticText value=RadixFixture`, `$V ax find value="64.6 MB"`, `$V ax find value=409`, `$V ax find value=10`. All match. The table (`in="Contents table"`) lists Media 41.9 MB first, then Archives 8.4 MB, Clones 6.3 MB, Documents 3.1 MB, Cleanup 3.1 MB, Tiny 1.6 MB.
- **Recent Scans row.** Run `$V ax find role=AXStaticText value=RadixFixture "in=Sidebar"`. A RadixFixture row exists under the `Recent Scans` heading (`desc="Recent Scans"`).
- **Toolbar entry (`scan-toolbar`).** Run `$V ax press role=AXButton "desc=Choose Folder"`, `$V ax wait id=OKButton`, then `$V ax press id=CancelButton`. The same panel opens and cancelling leaves the scan unchanged.
- **Menu entry (`scan-menu`).** Run `$V ax menu File "Scan Folder…"`, `$V ax wait id=OKButton`, `$V ax press id=CancelButton`. Same panel.
- **Smart Location (`scan-smart-location`).** Click the Home row: `$V ax click role=AXStaticText value=Home "in=Sidebar"`, then `$V ax wait role=AXStaticText value=home --timeout 30`. The header name is `home` (the fixture home), its path is the fixture home, and RadixFixture appears in the table.
- **Recent entry (`scan-recent`).** Click `$V ax click role=AXStaticText value=RadixFixture "in=Sidebar"` then `$V ax wait "desc=Current location, RadixFixture"`. The workspace returns to the RadixFixture scan with the same totals.
- **Proof.** `sleep 1; $V shot scan-folder-done; $V snap scan-folder-done; $V note "scan-folder via <entry points>: PASS"`.

## Gotchas

- The open panel ignores the fixture home and opens at the user's real last folder, showing their files. Navigate with `cmd+shift+g` + `PathTextField`; don't screenshot the panel.
- `PathTextField` only exists after `cmd+shift+g`, and `key` is global: if the user is typing, the shortcut can be lost. Re-check with `$V ax wait id=PathTextField`.
- Header values are separate `AXStaticText` elements under labels `Scanned`, `Files`, `Folders`. A `value=10` match could also be another 10; confirm with `snap` when it matters.
- The Clones folder shows 6.3 MB, not 12.6 MB, because the clone shares blocks. A regression in clone accounting shows here.
- Don't use `Scan Macintosh HD` or the Macintosh HD / Applications rows: they scan real data, take minutes, and may trigger Full Disk Access prompts.
