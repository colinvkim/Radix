# Discard Pile and Move to Trash

The user marks items from the disk map, table, or inspector into the Discard Pile, reviews them together in a sheet, and either removes marks or moves everything to the Trash after a confirmation listing each path. The scan updates in place and the files leave the disk.

## Sub-features

- `discard-mark` adds the selected item (inspector button, File > Add to Discard Pile ⌘L, context menu).
- `discard-review` opens the review sheet from the sidebar's Discard Pile button (or ⌘⇧L).
- `discard-unmark` removes one item, or all with `Remove All Marks…`.
- `discard-trash` Move to Trash… → confirmation → files moved, pile emptied, scan totals updated.

## How to get to it (user POV)

- Select an item, then the inspector's `Add to Discard Pile` button, File > Add to Discard Pile (⌘L), or right-click > Add to Discard Pile.
- Sidebar bottom: `Discard Pile` button showing `No items marked` or `N item(s) • size`.
- In the review sheet: per-row remove buttons, `Remove All Marks…`, `Done`, and `Move to Trash…`.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned. Only `Cleanup/discard-<run>.log` may be trashed; it carries the run id so cleanup can purge it from `~/.Trash`.
- `FX=$($V fixture)`, `RUN=$($V env | sed -n 's/^RUN_ID=//p')`.

- **Find the file.** Run `$V ax menu Edit Find "Search Entire Scan"` and `$V ax set role=AXTextField nth=1 --value discard`. One row: `discard-$RUN.log, …/RadixFixture/Cleanup`, 3.1 MB.
- **Mark (`discard-mark`).** Run `$V ax click role=AXStaticText "contains=discard-$RUN.log" "in=Contents table"` and `$V ax press role=AXButton "desc=Add to Discard Pile"`. The sidebar button changes: `$V ax find role=AXButton "desc=Discard Pile"` shows `value="1 item • 3.1 MB"`.
- **Review (`discard-review`).** Run `$V ax press role=AXButton "desc=Discard Pile"` and `$V ax wait role=AXSheet`. The sheet titled `Discard Pile` lists `discard-$RUN.log`, 3.1 MB, with its full path and a `Remove discard-$RUN.log from Discard Pile` button; the footer reads `1 item • 3.1 MB`. `$V shot discard-review`.
- **Ask to trash.** Run `$V ax press role=AXButton "desc=Move to Trash…"`. A confirmation sheet with heading `Move to Trash?` lists under `Items to Move` the full path, with buttons `Cancel` and `Move 1 Item to Trash`. `$V shot trash-confirm`.
- **Trash (`discard-trash`).** Run `$V ax press role=AXButton "desc=Move 1 Item to Trash"`, then `$V wait-path --gone "$FX/Cleanup/discard-$RUN.log"` and `$V wait-path "$HOME/.Trash/discard-$RUN.log"`. The sidebar shows `No items marked`, and the scan header drops to 61.4 MB / 408 files.
- **Unmark (`discard-unmark`).** On a fresh mark, press the row's `desc="Remove discard-$RUN.log from Discard Pile"` button or `desc="Remove All Marks…"`; the pile returns to `No items marked` and the file stays on disk.
- **Proof.** `$V shot after-trash`, `$V snap after-trash`, and the two `wait-path` lines (copy them into `$V note`).

## Gotchas

- Trash is asynchronous: the file is still on disk for a second or two after confirming. Use `wait-path`, never an immediate `ls`.
- Files go to the user's real `~/.Trash`. Never mark anything but `discard-<run>.log`; cleanup only purges names containing the run id.
- The `Move to Trash…` control is a segment of a split button (`AXSegment`); press it by `desc`, not by clicking the popup.
- The confirmation's button title counts items (`Move 1 Item to Trash`); with more items marked the title changes.
- Read-only mode (imported snapshots) hides trash actions; trash from a live scan.
