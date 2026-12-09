# Snapshot export and import

The user exports a completed scan as a compact `.radixscan` package and later reopens it, from Finder or File > Import Snapshot…, as a read-only result marked `Imported Snapshot` with a lock.

## Sub-features

- `snapshot-export` File > Export Snapshot… (⌘⇧E) writes a `.radixscan` package.
- `snapshot-open-finder` opening a `.radixscan` from Finder shows the Import Snapshot sheet.
- `snapshot-import-menu` File > Import Snapshot… (⌘⇧I) picks one in an open panel.
- `snapshot-readonly` the imported scan is read-only and shows the original totals.

## How to get to it (user POV)

- File > Export Snapshot… with a scan open; save panel with an `Export` button.
- Double-click a `.radixscan` in Finder (driven as `open -a "$APP" <file>`).
- File > Import Snapshot…; open panel with an `Import` button.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned. `FH=$(dirname "$($V fixture)")`, `mkdir -p "$FH/Exports"`, `APP=$($V env | sed -n 's/^APP=//p')`.

- **Export (`snapshot-export`).** Run `$V ax menu File "Export Snapshot…"` and `$V ax wait id=saveAsNameTextField`. The suggested name is `RadixFixture <date> <time>.radixscan`. Then `$V ax key cmd+shift+g`, `$V ax wait id=PathTextField`, `$V ax set id=PathTextField --value "$FH/Exports"`, `$V ax key return`, `$V ax wait-gone id=PathTextField`, `$V ax set id=saveAsNameTextField --value fixture.radixscan`, `$V ax press id=OKButton` (title `Export`).
- **Export on disk.** Run `$V wait-path "$FH/Exports/fixture.radixscan/manifest.json"`. The package holds `manifest.json`, `nodes.jsonl.lzfse`, `topology.json.lzfse`, `stats.json`, `warnings.json`; `manifest.json` has `"format":"dev.colinkim.radix.scan"`.
- **Open from Finder (`snapshot-open-finder`).** Run `open -a "$APP" "$FH/Exports/fixture.radixscan"` then `$V ax wait role=AXStaticText value="Import Snapshot"`. The sheet shows RadixFixture, its path, `Scanned <date>`, Scanned Data / Files / Folders / Snapshot Size, and buttons `Details…`, `Cancel`, `Import`. `$V shot import-sheet`.
- **Import (`snapshot-readonly`).** Run `$V ax press role=AXButton desc=Import` and `$V ax wait-gone role=AXSheet`. The header shows a lock (`desc=Lock`) and `Imported Snapshot` (help `Imported snapshots are read-only.`) next to the name, with the exported totals. `$V shot imported; $V snap imported`.
- **Import from menu (`snapshot-import-menu`).** Run `$V ax menu File "Import Snapshot…"`, `$V ax wait id=OKButton`, then `cmd+shift+g` / `PathTextField` to `$FH/Exports`, select `fixture.radixscan` and press `id=OKButton` (title `Import`). The same Import Snapshot sheet appears. (Not yet observed; record what you see.)
- **Proof.** Screenshots of the sheet and the read-only header, the `ls` of the package, and a `note` with the totals compared to the live scan.

## Gotchas

- `open` without `-a "$APP"` lets LaunchServices pick the installed Radix. Always pass this run's copy.
- `cmd+shift+g` in the save panel only works while the panel is key; if `PathTextField` never appears, check `$V ax windows` (the panel may have been dismissed by stray input) and reopen.
- The save panel opens at the user's real last folder and shows their files.
- Totals in the export reflect the scan at export time, including trashes done during the run (61.4 MB / 408 files after the discard-pile recipe).
- Read-only mode hides trash and rescan actions; that's correct, not a failure.
