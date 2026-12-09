# Search and filters

The user searches by name within the current folder or across the entire scan, and narrows results by kind (Any, File, Folder, Package) and size. Results replace the contents table; entire-scan results show each item's parent path.

## Sub-features

- `search-current` searches the focused folder (scope `Current Contents`, ⌘F).
- `search-entire` searches the whole scan (scope `Entire Scan`, ⌘⇧F).
- `search-filter-kind` Kind filter in the Search Filters popover.
- `search-filter-size` Size comparison, value, and unit.
- `search-clear` clears the query and restores the folder listing.

## How to get to it (user POV)

- The search field above the contents table (placeholder `Search current contents` / `Search entire scan`).
- The scope menu button left of it (`Current Contents` / `Entire Scan`).
- Edit > Find > Search Current Contents (⌘F) or Search Entire Scan (⌘⇧F).
- The `Filters` button right of the field.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned and focus is RadixFixture.

- **Scope to entire scan (`search-entire`).** Run `$V ax menu Edit Find "Search Entire Scan"`. The scope button reads `Entire Scan` (`$V ax find role=AXMenuButton title="Entire Scan"`).
- **Query.** Run `$V ax set role=AXTextField nth=1 --value ledger`. Within ~1 s the table holds one result: `$V ax find role=AXStaticText "contains=ledger.dat" "in=Contents table"` shows `ledger.dat, …/RadixFixture/Documents/Reports/2026/Q4`, 1 MB, File.
- **Several matches.** `--value clip` yields two rows (clip-a.mov, clip-b.mov) with parent `…/RadixFixture/Media`.
- **Current-contents scope (`search-current`).** Drill into Documents (see [disk-map-navigation](./disk-map-navigation.md)), run `$V ax menu Edit Find "Search Current Contents"`, and set `--value clip`. No results, because the clips are outside Documents.
- **Filters (`search-filter-kind`, `search-filter-size`).** Run `$V ax press role=AXButton "desc=Search Filters"`, then `$V ax wait role=AXPopover`. Press `role=AXRadioButton desc=Folder`; set `desc="Size value"` to `5` with comparison `desc="Size comparison"` = `Greater Than` and unit `desc="Size unit"` = `MB`. With an empty query in Entire Scan, expect Media and Clones only (Archives' 8.4 MB is a single file). The Filters button `value` shows the active filter count.
- **Clear (`search-clear`).** Run `$V ax press role=AXButton "desc=Clear entire scan search"` (current scope: `contains="Clear"`). The field empties and the folder listing returns.
- **Proof.** `$V shot search-<query>` and `$V snap search-<query>` with results visible; note the scope used.

## Gotchas

- The search field has no AX label; it's the first `AXTextField` in the main window (`nth=1`) when no panel is open. With an open/save panel up, other text fields come first.
- `type` into the search field fails if Quick Look or a popover has focus, and user typing lands here. `set` replaces the whole value and is safe.
- Results are debounced; use `$V ax wait` on the expected row rather than sleeping.
- The filter popover's expected result (Media and Clones) is inferred from fixture sizes, not yet observed. Confirm on first run and correct this file.
