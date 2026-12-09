---
name: verify-radix
description: Launch and drive the real Radix macOS app (SwiftUI disk-space analyzer) through the Accessibility API to prove a user-facing change works — scanning folders, disk-map navigation, search/filters, Discard Pile and Move to Trash, snapshot export/import. Use when a change alters user-facing behavior that `swift test` cannot show, or when the user asks to verify, screenshot, or demo Radix. Not for trivial changes (wording, copy, comments) — skip it then. Verify only the features the change touches, not the whole app. Takes several minutes; runs in the background by default, without taking over the user's screen, on an isolated copy that never touches the installed Radix's settings.
---

# Verify Radix

Radix is a native macOS app with one main window (`AXWindow id="main"`). There is no web UI, CLI, or test hook: you prove behavior by driving the real window through macOS Accessibility (AX) and capturing screenshots, AX tree dumps, and filesystem side effects.

Everything goes through one helper:

    V=scripts/radix-verify   # relative to this skill's directory; works from any cwd
    $V --help

Recipes for each feature are in [`features/`](features/README.md).

## When to run it, and how much

A run takes minutes (build, launch, drive, clean up). Spend that only when it buys real evidence.

**Skip it entirely** when the change can't plausibly break behavior a user would notice, for example:

- wording, labels, help text or localized strings (a Settings label rename needs no run);
- comments, docs, logging, or renames with no behavior change;
- logic in `RadixCore` whose behavior `swift test` already covers.

Say in your summary that you skipped verification and why. If you're unsure whether a change warrants a run, ask the user instead of running it.

**Verify only what the change touches.** Pick the recipe(s) in `features/` for the affected feature, and within them only the sub-features and entry points the change could affect. Don't verify unrelated features. A change to snapshot export/import means running the snapshot recipe, not checking scanning, the disk map or search. Other recipes' steps that a recipe needs as setup (e.g. scanning the fixture so there's something to export) are setup: use the quickest route and don't assert on them beyond what the next step needs.

**Run it more broadly only when the change is broad**: shared code that several features use (the scan engine, file-tree model, AppModel navigation), or when the user asks for a full pass.

## Background by default; foreground only with permission

The user keeps working while you verify. **Background mode is the default and needs no permission.** Radix's window opens behind the user's apps and stays there; `ax` acts through Accessibility and posts keys to Radix's process only; `shot` captures Radix's windows by id even while they're covered. The user's frontmost app, keyboard focus and cursor are never touched. `$V ax frontmost` (also printed by `doctor`) should always say `radix=background`.

**Foreground mode takes over the user's computer**: it brings Radix to the front, moves the real cursor, and sends system-wide keystrokes. Recipes mark the steps that need it **[foreground]**: app menu commands, mouse hover/double-click, the search-scope pop-up.

Before the first foreground step, **stop and ask the user** in a message of its own, saying what will happen. For example: "To verify snapshot export I need to take over your screen for about 30 seconds: Radix will come to the front and I'll use the File menu. Please don't type or click until I say I'm done. OK to go ahead?" Only after a clear yes, run those steps with `$V ax --foreground …` / `$V shot --foreground …`, and tell the user when you're done. A yes covers the steps you described, not the rest of the session. If the answer is no, report those steps as skipped (not failed) and carry on in background mode.

The helper enforces the gate: `click`, `doubleclick`, `rightclick`, `hover`, `hover-at` and `activate` exit with status 4 unless run with `--foreground`, and `actions.log` records every command as `ax(background)` or `ax(FOREGROUND)`. Never add `--foreground` without the user's yes, and never work around a refusal by other means (AppleScript, `open` without `-g`, `cliclick`, …).

## Isolation

- The Debug build has the **same bundle id as the user's installed Radix** (`com.colinkim.Radix`), and all app state (recent scans, preferences, onboarding, usage stats) lives in that UserDefaults domain. Never run `.build/.../Debug/Radix.app` directly, `open -a Radix`, `killall Radix`, or `tell application "Radix"`.
- `launch` copies the build to `.build/verify-radix/runs/<run>/Radix.app`, gives it the bundle id `com.colinkim.Radix.verify.<run>`, ad-hoc re-signs it, seeds that private defaults domain, and starts it with `CFFIXED_USER_HOME` set to a fixture home. Recent Scans start empty, the sidebar's Home/Desktop/Documents/Downloads/Library point into the fixture, and the open panel starts inside the fixture.
- `CFFIXED_USER_HOME` alone does **not** isolate preferences (cfprefsd ignores it); the bundle id does. Don't simplify that away.
- Runs can coexist (`--run-id`, `RADIX_RUN_ID=<run>`): background commands target one PID each. Foreground commands share the one keyboard and mouse, so only one run may be in foreground mode at a time.
- Move to Trash puts fixture files in the user's real `~/.Trash`. Only `Cleanup/discard-<run>.log` may be trashed; cleanup deletes exactly the Trash entries containing the run id.

## Prerequisites

- The app hosting the agent's terminal needs **Accessibility** and **Screen Recording** (System Settings > Privacy & Security). `doctor` checks both; if either fails, ask the user to grant it (Screen Recording needs a terminal restart).
- Xcode (`xcodebuild`, `swiftc`). The AX driver `scripts/radix-ax.swift` compiles itself into `.build/verify-radix/bin/` on first use.

## Launch

    $V launch                      # incremental xcodebuild, then copy, seed, start
    $V launch --no-build           # reuse the current Debug build
    $V launch --run-id my-check    # name the run (letters, digits, hyphens)
    $V launch --onboarding         # keep first-run onboarding instead of skipping it

`launch` never brings Radix to the front. It returns once AX sees the empty-state text `Choose a Folder or Disk` (≈10 s with `--no-build`, ≈60 s on a cold build) and prints `run_id`, `pid`, `bundle_id`, `fixture`, `evidence`, `ready`. On failure it prints the app log tail; run `$V cleanup` before retrying.

The fixture (`$V fixture`) has known sizes; a fresh scan shows **64.6 MB scanned, 409 files, 10 folders**.

| Path under `RadixFixture/` | Shown as | Purpose |
| --- | --- | --- |
| `Media/clip-a.mov`, `Media/clip-b.mov` | 25.2 MB, 16.8 MB (folder 41.9 MB) | largest folder |
| `Archives/backup-2025.zip` | 8.4 MB | |
| `Clones/original.bin` + `clone-of-original.bin` | folder 6.3 MB | APFS clone pair, counted once |
| `Documents/notes.txt`, `Documents/Reports/annual-report.pdf`, `Documents/Reports/2026/Q4/ledger.dat` | folder 3.1 MB | nesting |
| `Cleanup/discard-<run>.log` | 3.1 MB | the only file you may trash |
| `Tiny/t001.txt` … `t400.txt` | folder 1.6 MB | many small files |

## Doctor

    $V doctor

Run it first and whenever something looks off. Read-only; exits 1 on any failure. Checks that the PID is alive **and** is this run's copy, the copy's bundle id, that the copy matches the latest Debug build (`FAIL` means you rebuilt after launching: relaunch), Accessibility trust, that the main window is exposed to AX and on screen with Screen Recording granted, that the private defaults domain exists, and that the fixture is intact. A final `info` line shows the frontmost app.

## Drive

`$V ax [--foreground] <command>` drives only this run's PID and appends the command and its output to `actions.log`.

A query is `key=value` terms that must all hold: `role=`, `subrole=`, `name=` (exact match on any of title/desc/value/id/help), `title=`, `desc=`, `value=`, `id=`, `contains=` (case-insensitive substring of any of them), `in=` (exact name of an **ancestor**, e.g. `in="Contents table"`; siblings don't count), `nth=2`.

| Command | Mode | Use |
| --- | --- | --- |
| `tree [query] [--depth N]` | background | dump the AX tree; start here when a handle is unknown |
| `find <query>` | background | list matches with role, names, state, `@centerX,centerY WxH` |
| `wait <query> [--timeout s]` / `wait-gone <query>` | background | block until an element appears / disappears |
| `press <query> [--timeout s]` | background | AXPress: buttons, toolbar items, segments, sheet and panel buttons |
| `set <query> --value TEXT` | background | set a text field's value (search field, panel fields) |
| `select <query>` | background | select the table or sidebar row containing the match |
| `focus <query>` | background | give an element keyboard focus inside Radix (chart, table) |
| `key <combo>…` | background | keys posted to Radix only: `return`, `escape`, arrows. Doesn't reach open/save panels, which run in a separate process |
| `menus [depth]`, `rect <query>`, `window-ids`, `frontmost` | background | inspection |
| `menu <Top> <Item> [<Sub>]` | **foreground** | app menu items are disabled while Radix is in the background; in background mode this reports `is disabled` |
| `click` / `doubleclick` / `rightclick` / `hover <query>` | **foreground** | real mouse at the element's center |
| `hover-at x y` | **foreground** | real mouse at a screen point (inside the chart) |
| `activate` | **foreground** | bring Radix to the front |

Background routes for common actions:

- Open a folder in the table: `select` its row, `focus "desc=Contents table"`, `key return`.
- Go up: press the breadcrumb button `desc="Show <folder>"`, or toolbar `desc=Back`.
- Scan a sidebar location or recent scan: `select` its row.
- Move through the chart: `focus "desc=Disk usage chart"`, then `key right` / `left` / `up` / `down`.

Shortcuts that belong to app menus (⌘F, ⌘↓, ⌘⇧E, …) do nothing in background mode, for the same reason the menus are disabled.

## Evidence

Everything lands in `.build/verify-radix/evidence/<run>/` (git-ignored, kept by cleanup):

    $V shot <name>               # main window by id -> <name>.png, works while covered;
                                 #   plus <name>-1.png… per sheet/popover/panel (a sheet's PNG shows it over the window)
    $V shot --foreground <name>  # screen region incl. menus/tooltips; brings Radix to the front
    $V snap <name>               # full AX tree -> <name>.ax.txt, for exact assertions
    $V note "<text>"             # notes.md: feature id, entry point, mode, verdict
    $V wait-path [--gone] <path> [timeout]   # filesystem side effects
    # actions.log is written by every `ax` call

Proof standards:

- Drive the real user path: buttons, panels, the table, the chart, menus (foreground). Never edit defaults to fake app state or call app internals; the open-panel start folder seeded at launch is setup, not app state.
- Capture the action and the resulting state: `shot`/`snap` before and after the decisive step, plus `actions.log`.
- Assert on AX values (`find`, `snap`), not only on screenshots.
- Verify side effects on disk: trashed files gone from the fixture and present in `~/.Trash`; exported `.radixscan` packages exist with a `manifest.json`.
- Record each feature id with its entry point and mode in `note`. Report what you verified, nothing more: a proof through one entry point doesn't claim the others. A [foreground] step the user didn't approve is reported as skipped.
- Report a failure with the command, its output, and the state you saw. Never weaken a recipe to make it pass.

## Cleanup

    $V cleanup                 # current run
    $V cleanup --run-id <run>  # a specific run
    $V cleanup --all           # every run
    $V runs                    # list runs and whether their process is alive

Cleanup kills only the PID it launched (after confirming the PID's executable is the run's copy), then deletes the run's defaults domain and plist, saved state, caches, LaunchServices registration, the run directory (copy, fixture home, exports), and `~/.Trash` entries containing the run id. It lists the evidence it kept. Run it after every session, including failed ones.

## Gotchas

- Background screenshots show Radix's inactive appearance (dimmed toolbar and selection colors). That's expected.
- If `key` seems to do nothing, focus is on a different element inside Radix: `focus` the target first and check `$V ax window-ids` for an open sheet or popover.
- The inspector can be hidden. If `desc="Show Inspector"` exists, press it before looking for inspector buttons such as `Add to Discard Pile`.
- `press` may print `sent, no reply (app busy)` when the press opens a panel or sheet; that's normal. Confirm with `wait`.
- On multi-display setups the window may open on another screen and AX coordinates can be negative. That's fine.
- The disk map animates for ~1 s after a scan or navigation; wait before `shot`.
- Move to Trash and export finish asynchronously. Use `wait-path`, not `sleep`.
- Open a `.radixscan` with `open -g -a "$APP" <file>` (`APP` from `$V env`), the equivalent of a Finder double-click. Without `-a "$APP"`, LaunchServices picks the installed Radix; without `-g`, Radix comes to the front.
- The open panel remembers the last folder chosen in the run. If it opened outside the fixture it may show the user's real files: don't screenshot it.
- Sparkle update checks are disabled in the copy, so no update sheet interrupts a run.
