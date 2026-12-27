# Snapshot export and import

The user exports a completed scan as a compact `.radixscan` package and later reopens it, from Finder or File > Import Snapshot…, as a read-only result marked `Imported Snapshot` with a lock.

## Sub-features

- `snapshot-export` File > Export Snapshot… (⌘⇧E) writes a `.radixscan` package.
- `snapshot-open-finder` opening a `.radixscan` from Finder shows the Import Snapshot sheet.
- `snapshot-import-menu` File > Import Snapshot… (⌘⇧I) picks one in an open panel.
- `snapshot-readonly` the imported scan is read-only and shows the original totals.

## How to get to it (user POV)

- File > Export Snapshot… with a scan open; save panel with an `Export` button.
- Double-click a `.radixscan` in Finder.
- File > Import Snapshot…; open panel with an `Import` button.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned. `FH=$(dirname "$($V fixture)")`, `mkdir -p "$FH/Exports"`, `APP=$($V env | sed -n 's/^APP=//p')`.
- Export has no background route (it exists only in the File and title menus), so this recipe needs the user's OK for foreground mode before the first step.

- **[foreground] Export (`snapshot-export`).** Run `$V ax --foreground menu File "Export Snapshot…"` and `$V ax wait id=saveAsNameTextField`. The suggested name is `RadixFixture <date> <time>.radixscan`. Then `$V ax --foreground key cmd+shift+g`, `$V ax wait id=PathTextField`, `$V ax set id=PathTextField --value "$FH/Exports"`, `$V ax --foreground key return`, `$V ax wait-gone id=PathTextField`, `$V ax set id=saveAsNameTextField --value fixture.radixscan`, `$V ax press id=OKButton` (title `Export`).
- **Export on disk.** Run `$V wait-path "$FH/Exports/fixture.radixscan/manifest.json"`. The package holds `manifest.json`, `tree.bin`, `stats.json`, `warnings.json`; `manifest.json` has `"format":"dev.colinkim.radix.scan"` and `"formatVersion":6`.
- **Open from Finder (`snapshot-open-finder`).** Run `open -g -a "$APP" "$FH/Exports/fixture.radixscan"`, then `$V ax wait role=AXStaticText value="Import Snapshot"`. The sheet shows RadixFixture, its path, `Scanned <date>`, Scanned Data / Files / Folders / Snapshot Size, and buttons `Details…`, `Cancel`, `Import`. `$V shot import-sheet`.
- **Import (`snapshot-readonly`).** Run `$V ax press role=AXButton desc=Import` and `$V ax wait-gone role=AXSheet`. `$V ax find "name=Current location, RadixFixture"` and `$V ax find "contains=Read-only snapshot"` match, the map shows the exported totals, and the toolbar has no Rescan button. `$V shot imported; $V snap imported`.
- **[foreground] Import from menu (`snapshot-import-menu`).** Run `$V ax --foreground menu File "Import Snapshot…"` and `$V ax wait id=OKButton`; navigate to `$FH/Exports` (foreground `cmd+shift+g` + `PathTextField`), select `fixture.radixscan` and press `id=OKButton` (title `Import`). The same Import Snapshot sheet should appear. (Not yet observed; record what you see.)
- **Proof.** Screenshots of the sheet and the read-only title, the `ls` of the package, and a `note` with the totals compared to the live scan and the mode of each step.

## Gotchas

- `open` without `-a "$APP"` lets LaunchServices pick the installed Radix; without `-g` it brings Radix to the front. Always pass both.
- `open -g` was verified in foreground runs only; confirm in background that `$V ax frontmost` still says `radix=background` afterwards.
- `cmd+shift+g` in a save/open panel needs foreground mode: the panel runs in a separate system process and ignores keys posted to Radix.
- The save panel starts in the last folder used (the fixture, unless changed). Don't export into `RadixFixture` itself: the new package would change the scanned folder's totals.
- Totals in the export reflect the scan at export time, including trashes done during the run (61.4 MB / 408 files after the discard-pile recipe).
- Read-only mode hides trash and rescan actions; that's correct, not a failure.
