# Disk map and navigation

After a scan, the user explores space with a sunburst or treemap disk map and the contents table. Selecting an item (chart or table) shows it in the inspector; drilling into a folder changes the focus shown in the breadcrumb, and Back/Forward, Go to Parent, and Go to Path move the focus around.

## Sub-features

- `map-style` toggles Sunburst / Treemap in the toolbar.
- `map-select-table` selects a row and shows it in the inspector.
- `map-select-chart` selects a segment with click or arrow keys.
- `map-drill` zooms into a folder (double-click, ⌘↓) and back up (⌘↑, Go to Parent).
- `map-history` Back / Forward (⌘[ / ⌘]).
- `map-goto` Navigate > Go to Path… (⌘⇧G) jumps to a path inside the scan.
- `map-hover` hovering a segment shows a tooltip with name, kind, size.

## How to get to it (user POV)

- Toolbar segmented control `Disk Map Style`: Sunburst, Treemap.
- Click or double-click a row in the contents table, or a segment/tile in the chart.
- Arrow keys and ⌘↓ / ⌘↑ while the chart has focus.
- Navigate menu: Back, Forward, Go to Path…, Go to Parent, Zoom Into Selection, Back to Scan Root. Toolbar Back / Forward buttons.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned ([scan-folder](./scan-folder.md) `scan-open-panel`) and the breadcrumb reads `Current location, RadixFixture`.

- **Select in table (`map-select-table`).** Run `$V ax click role=AXStaticText value=Media "in=Contents table"`. The inspector shows `Media`, `Allocated size 41.9 MB`, `65.0%, of scan`, and Largest Children buttons `clip-a.mov, 25.2 MB` and `clip-b.mov, 16.8 MB` (`$V ax find "contains=clip-a.mov"`).
- **Drill in (`map-drill`).** Run `$V ax doubleclick role=AXStaticText value=Media "in=Contents table"`, then `$V ax wait "desc=Current location, Media"`. The table lists clip-a.mov and clip-b.mov; toolbar `desc=Back` is enabled.
- **Go up.** Run `$V ax menu Navigate "Go to Parent"`, then `$V ax wait "desc=Current location, RadixFixture"`.
- **History (`map-history`).** Run `$V ax press role=AXButton desc=Back` after a drill-in; the breadcrumb returns to RadixFixture and `desc=Forward` becomes enabled; `$V ax press role=AXButton desc=Forward` returns to Media.
- **Chart keyboard (`map-select-chart`).** Run `$V ax click "desc=Disk usage chart"`, `$V ax key right`. The inspector path ends in `/RadixFixture/Media` (`$V ax find role=AXStaticText "contains=/RadixFixture/Media"`). Then `$V ax key cmd+down` → breadcrumb `Current location, Media`; `$V ax key cmd+up` → back to RadixFixture.
- **Hover (`map-hover`).** With the sunburst showing, `$V ax hover-at <x> <y>` on a segment (take the chart `@center` from `$V ax find "desc=Disk usage chart"` and move ~80 pt up or left of center into the ring). A tooltip appears: `$V ax find "contains=Folder 41.9 MB"` for Media.
- **Treemap (`map-style`).** Run `$V ax press role=AXRadioButton desc=Treemap`. `desc=Treemap` has `value="1"`, and the chart becomes `desc="Treemap disk usage chart"`. Switch back with `desc=Sunburst`.
- **Go to Path (`map-goto`).** Run `$V ax menu Navigate "Go to Path…"`, then `$V ax snap goto-sheet` to find its path field, `set` it to `$FX/Documents/Reports`, `$V ax key return`, and `$V ax wait "desc=Current location, Reports"`.
- **Proof.** `sleep 1; $V shot map-<step>` after each state change; `$V snap map-end`.

## Gotchas

- The chart is one AX element (`AXUnknown`) with no children; segments are reachable only by keyboard or coordinates. Prefer the keyboard path for assertions.
- Go to Parent is not a history step, so Forward stays disabled after it. Use Back to test history.
- Hover tooltips and the Quick Look panel look alike in AX (`id=QLAXImageAndText_Text`). If `$V ax windows` lists an extra panel, a stray Space or ⌘Y opened Quick Look; `key escape` closes it.
- The Go to Path sheet's field handle is not yet recorded here. `snap` it the first time and add the handle to this file.
- Wait ~1 s for chart animation before screenshots; a mid-animation sunburst looks broken.
