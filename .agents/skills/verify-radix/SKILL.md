---
name: verify-radix
description: Launch and drive the real Radix macOS app (SwiftUI disk-space analyzer) through the Accessibility API to prove a user-facing change works — scanning folders, disk-map navigation, search/filters, Discard Pile and Move to Trash, snapshot export/import. Run only when the user asks to verify Radix. Runs an isolated copy that never touches the installed Radix's settings.
---

# Verify Radix

Radix is a native macOS app with one main window (`AXWindow id="main"`). There is no web UI, CLI, or test hook: you prove behavior by driving the real window through macOS Accessibility (AX) with `scripts/radix-verify`, and capturing screenshots, AX tree dumps, and filesystem side effects.

Everything goes through one helper, run from the repo root:

    V=scripts/radix-verify   # relative to this skill's directory
    $V --help

## Isolation model (read once)

- The Debug build has the **same bundle id as the user's installed Radix** (`com.colinkim.Radix`), and all app state (recent scans, preferences, onboarding, usage stats) lives in that UserDefaults domain. Never launch `.build/.../Debug/Radix.app` directly for verification, never `open -a Radix`, never `killall Radix`, never `tell application "Radix"`.
- `launch` copies the build to `.build/verify-radix/runs/<run>/Radix.app`, rewrites its bundle id to `com.colinkim.Radix.verify.<run>`, ad-hoc re-signs it, seeds that private defaults domain, and starts it with `CFFIXED_USER_HOME` pointing at a fixture home. Result: empty Recent Scans, the sidebar's Home/Desktop/Documents/Downloads/Library point into the fixture, and the user's real Radix is untouched.
- `CFFIXED_USER_HOME` alone does **not** isolate preferences (cfprefsd ignores it); the bundle id does. Don't "simplify" that away.
- Several runs can exist side by side (`--run-id`, `RADIX_RUN_ID=<run>`), but there is **one keyboard and mouse**: only one run may use `key`/`type`/`click` at a time.
- Moving to Trash puts fixture files in the user's real `~/.Trash`. Only files whose name contains the run id may be trashed; cleanup deletes exactly those.

## Prerequisites

- The terminal app running the agent needs **Accessibility** and **Screen Recording** in System Settings > Privacy & Security. `doctor` checks both; if either fails, ask the user to grant it (and restart the terminal for Screen Recording).
- Xcode toolchain (`xcodebuild`, `swiftc`). `radix-ax` (the AX driver) is compiled automatically on first use into `.build/verify-radix/bin/`.
- **Ask the user to keep hands off the keyboard and mouse while you drive.** Synthetic keys and clicks go to whatever is frontmost; user typing lands in Radix's fields and a stray Space/⌘Y opens Quick Look over the app. AX `press`/`set` are immune, so prefer them.

## Launch

    $V launch                      # incremental xcodebuild, then copy + seed + start
    $V launch --no-build           # reuse the current Debug build
    $V launch --run-id my-check    # name the run (letters, digits, hyphens)
    $V launch --onboarding         # start with first-run onboarding instead of skipping it

Ready means usable: `launch` returns only after AX sees the empty-state text `Choose a Folder or Disk` in the main window (≈10 s with `--no-build`, ≈60 s on a cold build). It prints `run_id`, `pid`, `bundle_id`, `fixture`, `evidence`, then `ready`. On failure it prints the app log tail; run `$V cleanup` before retrying.

Fixture (`$V fixture`, inside the fixture home) — known values a fresh scan must show: **64.6 MB scanned, 409 files, 10 folders**.

| Path under `RadixFixture/` | Allocated (as shown) | Purpose |
| --- | --- | --- |
| `Media/clip-a.mov`, `Media/clip-b.mov` | 25.2 MB, 16.8 MB (folder 41.9 MB) | largest folder |
| `Archives/backup-2025.zip` | 8.4 MB | |
| `Clones/original.bin` + `clone-of-original.bin` | folder 6.3 MB | APFS clone pair; counted once |
| `Documents/notes.txt`, `Documents/Reports/annual-report.pdf`, `Documents/Reports/2026/Q4/ledger.dat` | folder 3.1 MB | nesting, search |
| `Cleanup/discard-<run>.log` | 3.1 MB | the only file you may trash |
| `Tiny/t001.txt` … `t400.txt` | folder 1.6 MB | many small files |

The fixture home also has empty `Desktop`, `Documents`, `Downloads`, and an `Exports/` folder appears if you export there.

## Doctor

Run first, and again whenever anything looks off:

    $V doctor

Read-only. Checks: the PID is alive **and** is this run's copy (not the installed app); the copy's bundle id; the copy matches the latest Debug build (a `FAIL` here means you rebuilt after launching — relaunch to test new code); Accessibility trust; the `main` window is exposed and on screen; the private defaults domain exists; the fixture is intact. Exit status 1 if any check fails.

## Drive

`$V ax <command>` drives the current run's PID only, and appends each command and its output to `evidence/<run>/actions.log`.

Queries are `key=value` terms that must all hold: `role=AXButton`, `subrole=`, `name=` (exact match on any of title/desc/value/id/help), `title=`, `desc=`, `value=`, `id=`, `contains=` (case-insensitive substring of any of them), `in=` (exact name of an **ancestor** element, e.g. `in=Contents table`; siblings don't count), `nth=2`.

| Command | Use |
| --- | --- |
| `tree [query] [--depth N]` | dump the AX tree (all windows, or one subtree). Start here when a handle is unknown. |
| `find <query>` | list matches with role, names, state, `@centerX,centerY WxH` |
| `wait <query> [--timeout s]` / `wait-gone <query>` | block until an element appears / disappears |
| `press <query>` | AXPress — buttons, toolbar items, segments, sheet buttons. Preferred. |
| `set <query> --value TEXT` | focus a text field and set its value (search field, open/save panel fields). Preferred over `type`. |
| `menu <Top> <Item> [<Sub>]` | press a menu bar item by exact title, e.g. `menu Edit Find "Search Entire Scan"`. `menus [depth]` lists them. |
| `click` / `doubleclick` / `rightclick` / `hover <query>` | real mouse events at the element's center (table rows, chart) |
| `click-at x y` / `hover-at x y` | mouse at screen points (chart regions) |
| `key <combo>...` | e.g. `key cmd+shift+g`, `key return`, `key escape`, `key right`, `key cmd+down` |
| `type <text>` | synthetic typing into the focused field (only when `set` won't do) |
| `read <query>` | every attribute of one element |
| `rect <query>`, `windows`, `activate` | geometry, window list (incl. panels/popovers), bring to front |

Stable handles in this app (all verified): main window `id=main`; toolbar `desc=Choose Folder`, `desc="Rescan Entire Scan"`, `desc="Compare Scans"`, `desc=Back`, `desc=Forward`, segments `desc=Sunburst` / `desc=Treemap`; empty state `desc="Choose Folder…"`; sidebar `desc=Sidebar` with row text `value=Home`, etc.; `desc="Discard Pile"` (its value is the summary, e.g. `1 item • 3.1 MB`); file table `desc="Contents table"`; charts `desc="Disk usage chart"` / `desc="Treemap disk usage chart"`; breadcrumb `contains="Current location"`; open/save panels `id=PathTextField` (after `key cmd+shift+g`), `id=saveAsNameTextField`, `id=OKButton`, `id=CancelButton`. The feature map has the rest.

Open/save panels show the **user's real files** (the panel ignores the fixture home). Don't screenshot them unless the proof needs it; AX dumps are enough.

## Evidence

Everything lands in `.build/verify-radix/evidence/<run>/` (git-ignored, survives cleanup):

    $V shot <name>        # PNG of the main window's screen rect, incl. sheets/popovers over it
    $V snap <name>        # full AX tree as <name>.ax.txt (exact values for assertions)
    $V note "<text>"      # append to notes.md: feature id, entry point, verdict
    $V wait-path [--gone] <path> [timeout]   # prove filesystem side effects
    # actions.log is written automatically by every `ax` call

Proof standards:

- Drive the real user path: buttons, menus, panels, keyboard shortcuts, the chart. Never edit defaults to fake state, never call app internals.
- Capture the action and the resulting state: a `shot`/`snap` before the decisive action and after it, plus the `ax` lines in `actions.log`.
- Assert on AX values (`find`/`snap`), not only on what a screenshot looks like.
- Verify side effects on disk: trashed files gone from the fixture and present in `~/.Trash`; exported `.radixscan` packages exist with a `manifest.json`.
- Every feature in `features/README.md` lists its entry points. A proof that used one entry point says which; don't claim the others.
- Report a failure with the command, its output, and the state you saw. Never weaken a recipe to make it pass.

## Cleanup

    $V cleanup                 # current run
    $V cleanup --run-id <run>  # a specific run
    $V cleanup --all           # every run under .build/verify-radix/runs
    $V runs                    # what exists and whether it's alive

Cleanup kills only the PID it launched (after confirming the PID's executable is the run's copy), deletes the run's defaults domain and plist, saved state, caches, LaunchServices registration, the run directory (copy + fixture home + exports), and `~/.Trash` entries containing the run id. It prints the evidence path and lists what was kept. Run it after every session, including failed ones.

## Gotchas

- Synthetic input is global. If `type`/`key` seem to do nothing, check `$V ax windows` for a Quick Look panel or popover stealing focus, `key escape`, and prefer `set`/`press`.
- A text field must be focused for `type`; menu-driven focus (`⌘F`) can fail silently when the app isn't key. `set` focuses for you.
- On multi-display setups the window may open on a secondary screen; AX coordinates can be negative. `shot`, `click`, and `hover-at` handle that, so don't treat negative `@x,y` values as errors.
- Disk map animates for ~1 s after a scan or navigation; wait before `shot`.
- Move to Trash and export finish asynchronously. Wait with `wait-path`, not `sleep`.
- After trashing, the open scan updates in place (e.g. 61.4 MB / 408 files), and an export taken afterwards carries those numbers.
- Opening a `.radixscan` with `open -a "$APP" <file>` (APP from `$V env`) reaches the running copy, the same way a Finder double-click would. Never use `open` without `-a "$APP"`: LaunchServices would pick the installed Radix.
- `$V ax menus` shows key equivalents without all modifiers; trust `Radix/App/RadixCommands.swift` for exact shortcuts.
- Sparkle update checks are disabled in the copy (`SUEnableAutomaticChecks=NO`), so no update sheet interrupts a run.
