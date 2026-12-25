# Disk map and navigation

After a scan, the user explores space with a sunburst or treemap disk map and the contents table. Selecting an item (chart or table) shows it in the inspector; opening a folder changes the focus shown in the breadcrumb, and Back/Forward, the breadcrumb, Go to Parent, and Go to Path move the focus around.

## Sub-features

- `map-style` toggles Sunburst / Treemap in the toolbar.
- `map-select-table` selects a row and shows it in the inspector.
- `map-select-chart` selects a segment with arrow keys (or a click).
- `map-drill` opens a folder (Return or double-click on a row, ⌘↓ on the chart) and goes back up (path in the title, middle of the sunburst, header of the treemap, ⌘↑, Go to Parent).
- `map-history` Back / Forward (toolbar, ⌘[ / ⌘]).
- `map-goto` Navigate > Go to Path… (⌘⇧G) jumps to a path inside the scan.
- `map-hover` hovering a segment shows its name, size and share of the folder in the middle of the sunburst, or at the right end of the treemap's header. Hovering the middle or the header shows an up arrow instead of the words, unless the open folder is the scanned one.
- `map-contents` the file list below the map opens and closes.

## How to get to it (user POV)

- Toolbar segmented control `Disk Map Style`: Sunburst, Treemap.
- Click a row in the contents table, then Return or double-click to open a folder.
- Click a segment or tile in the chart; arrow keys and ⌘↓ / ⌘↑ while the chart has focus.
- The path in the window title: `Show <folder>` buttons for the enclosing folders, `Show More Folders` when some are collapsed, and the open folder (`Current location, <folder>`), a menu of actions; the middle of the sunburst; toolbar Back / Forward.
- `Hide Contents` / `Show Contents` at the bottom right of the map, View > Show Contents (⌃⌘L), or dragging the divider.
- Navigate menu: Back, Forward, Go to Path…, Go to Parent, Zoom Into Selection, Back to Scan Root.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned ([scan-folder](./scan-folder.md) `scan-open-panel`) and the title reads `Current location, RadixFixture`.
- The inspector is visible: if `$V ax find "desc=Show Inspector"` matches, press it.

- **Close and open the list (`map-contents`).** It starts open. Run `$V ax press "desc=Hide Contents"` and `$V ax wait-gone "desc=Contents table"`, then `$V ax press "desc=Show Contents"` and `$V ax wait "desc=Contents table"`. Whether it is open is remembered per window.
- **Select in table (`map-select-table`).** Run `$V ax select role=AXStaticText value=Media "in=Contents table"`. The inspector shows the path ending `/RadixFixture/Media`, `Allocated size 41.9 MB`, `65.0%, of scan`, and Largest Children buttons `clip-a.mov, 25.2 MB` and `clip-b.mov, 16.8 MB` (`$V ax find "contains=clip-a.mov"`).
- **Open the folder (`map-drill`).** Run `$V ax focus "desc=Contents table"`, `$V ax key return`, then `$V ax wait "name=Current location, Media"`. The table lists clip-a.mov and clip-b.mov; toolbar `desc=Back` is enabled.
- **Go up via the path.** Run `$V ax press "desc=Show RadixFixture"`, then `$V ax wait "name=Current location, RadixFixture"`. Don't open the menus in the title in background mode; an open menu captures all input.
- **History (`map-history`).** After opening Media again, run `$V ax press role=AXButton desc=Back` → title `RadixFixture`, and `desc=Forward` becomes enabled; `$V ax press role=AXButton desc=Forward` → back in Media.
- **Chart keyboard (`map-select-chart`).** Run `$V ax focus "desc=Disk usage chart"`, then `$V ax key right`. The inspector path changes to the next top-level folder (`$V ax find role=AXStaticText "contains=/RadixFixture/"`); repeated `key right` / `key left` walks the ring.
- **Treemap (`map-style`).** Run `$V ax press role=AXRadioButton desc=Treemap`. `desc=Treemap` has `value="1"`, and the chart becomes `desc="Treemap disk usage chart"`. Switch back with `desc=Sunburst`.
- **[foreground] Chart zoom shortcuts.** With the chart focused, `$V ax --foreground key cmd+down` → title `Current location, <selected folder>`; `$V ax --foreground key cmd+up` → back. Menu shortcuts do nothing in background mode.
- **[foreground] Double-click a row.** `$V ax --foreground doubleclick role=AXStaticText value=Media "in=Contents table"` → `Current location, Media`.
- **[foreground] Go to Parent / Go to Path (`map-goto`).** `$V ax --foreground menu Navigate "Go to Parent"`. For Go to Path, `$V ax --foreground menu Navigate "Go to Path…"`, `snap` the sheet to find its path field, `set` it to `$FX/Documents/Reports`, `key return`, and `$V ax wait "name=Current location, Reports"`.
- **[foreground] Hover (`map-hover`).** `$V ax --foreground hover-at <x> <y>` on a segment (chart `@center` from `find`, ~80 pt into the ring). The middle of the sunburst changes: `$V ax find "contains=41.9 MB, 65.0% of RadixFixture"` for Media.
- **Proof.** `sleep 1; $V shot map-<step>` after each state change; `$V snap map-end`.

## Gotchas

- The chart is one AX element (`AXUnknown`) with no children; in background mode, segments are reachable only with `focus` + arrow keys.
- `key return` opens the selected row only while the table has focus; `focus "desc=Contents table"` first.
- Go to Parent is not a history step, so Forward stays disabled after it. Use Back to test history.
- If `$V ax window-ids` lists an extra window, Quick Look may be open; `key escape` closes it.
- The Go to Path sheet's field handle is not yet recorded here. `snap` it the first time and add the handle to this file.
- Wait ~1 s for chart animation before screenshots; a mid-animation sunburst looks broken.
