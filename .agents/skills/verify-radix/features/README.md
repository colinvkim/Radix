# Radix verification map

One recipe per user-facing feature. How to launch, drive, and capture evidence, and the background/foreground rule, are in [`../SKILL.md`](../SKILL.md); commands use `V=scripts/radix-verify` from there.

## Scope and starting state

Run only the recipe(s) for the feature your change touches, and only the steps the change could affect (see "When to run it, and how much" in `../SKILL.md`). These are a menu, not a checklist.

Every recipe starts from a run launched with `$V launch` and a passing `$V doctor`: no scan open, Recent Scans empty, the empty-state text `Choose a Folder or Disk` visible, and the fixture at `$($V fixture)`. Most recipes then need the fixture scanned; as setup, that's just `press "desc=Choose Folder…"`, `press id=OKButton`, `wait value=409` from [scan-folder](./scan-folder.md), not a scan-folder verification.

Steps run in background mode unless labeled **[foreground]**, which needs the user's yes first.

## Features

- [Scan a folder](./scan-folder.md): open panel, toolbar, File menu, sidebar Smart Locations, Recent Scans; header totals.
- [Disk map and navigation](./disk-map-navigation.md): sunburst/treemap, table and chart selection, inspector, opening folders, breadcrumb, Back/Forward, Go to Path.
- [Search and filters](./search-and-filter.md): current-contents and entire-scan search, kind/size filters, clear.
- [Discard Pile and Move to Trash](./discard-pile-trash.md): mark, review, unmark, trash with confirmation, disk side effect.
- [Snapshot export and import](./snapshot-export-import.md): export `.radixscan`, open from Finder or the File menu, read-only mode.

## Not yet mapped

Compare Scans (toolbar `desc="Compare Scans"`), Rescan Current Folder / Rescan Entire Scan and incremental rescans, Stop Scan, Settings (exclusions, hidden files, detail depth, autosave folder, appearance, usage stats), onboarding and the Quick Tour (`$V launch --onboarding`), Quick Look / Reveal in Finder / Copy Path, drag-and-drop onto the window, Full Disk Access guidance.

## Adding a feature

New files follow the same shape: an H1 and one paragraph on the user-visible behavior, then exactly `## Sub-features` (short ids), `## How to get to it (user POV)` (every entry point), `## Driving it with radix-verify` (`Preconditions:`, then labeled steps with exact commands and the observable result, **[foreground]** where needed), and `## Gotchas`. Name only user paths, stable handles, commands and observable proof.
