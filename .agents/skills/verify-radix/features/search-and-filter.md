# Search and filters

The user searches by name within the current folder or across the entire scan, and narrows results by kind (Any, File, Folder, Package) and size. Results replace the contents table; entire-scan results show each item's parent path.

## Sub-features

- `search-current` searches the focused folder's direct children (scope `Current Contents`, ⌘F).
- `search-entire` searches the whole scan (scope `Entire Scan`, ⌘⇧F).
- `search-filter-kind` Kind filter in the Search Filters popover.
- `search-filter-size` Size comparison, value, and unit.
- `search-clear` clears the query and restores the folder listing.

## How to get to it (user POV)

- The search field in the bar below the disk map (placeholder `Search current contents` / `Search entire scan`).
- The scope pop-up button left of it (`Current Contents` / `Entire Scan`).
- Edit > Find > Search Current Contents (⌘F) or Search Entire Scan (⌘⇧F).
- The `Filters` button right of the field, once the contents table is open.

## Driving it with radix-verify

Preconditions:

- The fixture is scanned and focus is RadixFixture; scope is `Current Contents` (`$V ax find role=AXMenuButton title="Current Contents"`).

- **Current contents (`search-current`).** Run `$V ax set role=AXTextField nth=1 --value Media`. The table opens if it was closed and shows only the Media folder. With `--value ledger` it shows `No Matching Items` (`$V ax find value="No Matching Items"`), because ledger.dat is nested, not a direct child.
- **Nested current contents.** Open Documents ([disk-map-navigation](./disk-map-navigation.md) `map-drill`), then `set` the field to `notes`. notes.txt is listed.
- **Filters (`search-filter-kind`, `search-filter-size`).** Run `$V ax press role=AXButton "desc=Search Filters"` (with the contents table open), then `$V ax wait role=AXPopover`. Run `$V ax press role=AXRadioButton desc=Folder`. The Filters button's value becomes `1` (`$V ax find role=AXButton "desc=Search Filters"`). The popover also has `desc="Size comparison"` (default `Greater Than`), `desc="Size value"` and `desc="Size unit"` (default `MB`). Close it with `$V ax key escape`; reset with `desc=Any`.
- **Clear (`search-clear`).** Run `$V ax press role=AXButton "desc=Clear current contents search"` (entire scope: `desc="Clear entire scan search"`). The field empties and the folder listing returns.
- **[foreground] Entire scan (`search-entire`).** Run `$V ax --foreground menu Edit Find "Search Entire Scan"`; the scope button reads `Entire Scan`. Then `$V ax set role=AXTextField nth=1 --value ledger` → one row `ledger.dat, …/RadixFixture/Documents/Reports/2026/Q4`, 1 MB, File; `--value clip` → clip-a.mov and clip-b.mov with parent `…/RadixFixture/Media`. The scope pop-up is an alternative route, also foreground (an open menu captures all input).
- **Proof.** `$V shot search-<query>` and `$V snap search-<query>` with results visible; note the scope and mode used.

## Gotchas

- `Current Contents` is not recursive: it matches direct children only. "No results" for a nested file in that scope is correct.
- The search field has no AX label; it's the first `AXTextField` in the main window (`nth=1`) when no panel is open. With an open/save panel up, other text fields come first.
- `set` replaces the whole value, so it's safe even if something else typed into the field.
- Results are debounced; use `$V ax wait` on the expected row rather than sleeping.
- The filter results for combined kind + size (e.g. Folder > 5 MB) are not yet recorded here. Confirm on first run and add them.
