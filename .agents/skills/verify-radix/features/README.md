# Radix verification map

The maintained source for verifying Radix's user-facing behavior. Read this index, then use the matching feature file as the recipe. Commands assume the repo root and `V=.claude/skills/verify-radix/scripts/radix-verify`.

## Baseline preconditions

- A run launched with `$V launch` (or `$V launch --no-build` when the Debug build is current) and `$V doctor` passing.
- Fresh state: onboarding skipped, no recent scans, no scan open, empty-state text `Choose a Folder or Disk` visible.
- Fixture at `$($V fixture)` with the sizes listed in `../SKILL.md`. A fresh scan of it shows 64.6 MB, 409 files, 10 folders.
- Never drive an instance this run did not launch. Never target the installed `com.colinkim.Radix`.
- The user is not using the keyboard or mouse while you drive.

## Driving conventions

- Start each recipe from the baseline unless its preconditions say otherwise. Most recipes need a scan of the fixture first; get one with [scan-folder](./scan-folder.md) `scan-open-panel`.
- Prefer `ax press` and `ax set` (process-targeted) over `ax click`, `ax key`, `ax type` (global input).
- Address elements by AX description/value/identifier, never by coordinates, except inside the chart (`click-at`/`hover-at`), which exposes no children.
- Wait on elements (`ax wait`, `ax wait-gone`) and files (`wait-path`), not on `sleep`. The only acceptable sleep is ~1 s for chart animation before a screenshot.
- Commands are literal. Keep the `…` (U+2026) in titles such as `Choose Folder…` and `Export Snapshot…`.

## Proof and skip reporting

- Each proof has `shot` before and after the decisive action, a `snap` of the end state, and the `actions.log` the `ax` calls write.
- Record the feature id and entry point with `$V note "<feature-id> via <entry point>: PASS|FAIL <detail>"`.
- Mutations (trash, export) include filesystem proof (`wait-path`, `ls`), not just UI.
- An entry point that could not be driven is reported as skipped, with the command tried and what blocked it. Never report it as verified through another path.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior, then exactly four H2 sections in this order:

1. `Sub-features`: short IDs, one line each.
2. `How to get to it (user POV)`: every user entry point.
3. `Driving it with radix-verify`: starts with `Preconditions:`, then labeled bullets pairing each user action with exact commands and the observable result.
4. `Gotchas`: traps that waste or invalidate a run.

Keep implementation details out. Name only user paths, stable handles, required state, commands, and observable proof.

## Features

- [Scan a folder](./scan-folder.md): open panel, toolbar, menu/⌘O, sidebar Smart Locations, Recent Scans; header totals.
- [Disk map and navigation](./disk-map-navigation.md): sunburst/treemap, chart and table selection, inspector, drill in/out, Back/Forward, Go to Path.
- [Search and filters](./search-and-filter.md): current-contents vs entire-scan search, kind/size filters, clear.
- [Discard Pile and Move to Trash](./discard-pile-trash.md): mark, review, remove, trash with confirmation, disk side effect.
- [Snapshot export and import](./snapshot-export-import.md): export `.radixscan`, reopen from Finder/`open` or File menu, read-only mode.

## Not yet mapped

Compare Scans (`⌘⇧D`, toolbar `desc="Compare Scans"`), Rescan Current Folder / Rescan Entire Scan and incremental rescans, Stop Scan, Settings (exclusions, hidden files, detail depth, autosave folder, appearance, usage stats), onboarding and the Quick Tour (`$V launch --onboarding`, Help > Take a Quick Tour), Quick Look / Reveal in Finder / Copy Path, drag-and-drop of a folder onto the window, Full Disk Access guidance. Add a file here when you first verify one of them.
