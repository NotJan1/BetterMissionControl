# Better Mission Control — Handover

Everything a new developer (or a new AI coding agent) needs to pick this project
up: what it is, how it's built, why it's built that way, the traps that cost
days the first time, and what's left to do.

Written 23 September 2026, at commit `3744538`.
Repo: <https://github.com/NotJan1/BetterMissionControl> (public).

- **[CLAUDE.md](CLAUDE.md)** is the PRD — the product requirements (R1–R12),
  written and owned by the user. Treat it as the spec, not as notes.
- **[README.md](README.md)** is the user-facing manual — how to build, grant
  permissions, and use the app.
- **This file** is the engineering handover: architecture, rationale, and the
  history behind decisions that look arbitrary without it.

---

## 1. What the app is

A macOS menu-bar utility that draws its own Mission Control-style overview of
every open window, and lets you act on each window directly from it: close,
minimize, zoom, quit, force-quit, activate, and drag tiles into an arrangement
that persists between sessions.

It is **not** a modification of Apple's Mission Control. Apple exposes no public
way to draw into or intercept the real thing (HyperDock did it with private APIs
and Apple broke it). This app builds its own overlay window that *looks* like
Mission Control, in the same way AltTab, Witch and Contexts build their own.

Status: feature-complete against the PRD (R1–R12 all implemented), used daily by
the author, unsigned for distribution (no Developer ID / notarization yet).

### What it does today

| Feature | Notes |
|---|---|
| Overview on a global hotkey | Default ⌃⌥↑, configurable in Settings |
| Opens on F3 | Optional, off by default — intercepts the real Mission Control key |
| Opens on a four-finger swipe up, closes on swipe down | Optional, off by default, private MultitouchSupport framework |
| Live thumbnails, grouped by app | ScreenCaptureKit, 1 Hz refresh while open |
| Per-tile controls | Force quit (purple), close (red), minimize (yellow), zoom (green) |
| Keyboard | Arrows/Tab to move, Return to activate, ⌘W / ⌘M / ⌘Q, Esc to dismiss |
| Middle-click a tile | Closes that window (works with MiddleClick's three-finger click) |
| Free-form drag, remembered | Positions and stacking order persisted as JSON |
| Tiles drawn to scale | One shared scale, so relative window sizes read correctly |
| Dock stays visible | Auto-hide is temporarily switched off while the overview is open |
| Escape hatch | A button that dismisses this and opens Apple's Mission Control |

---

## 2. Environment and toolchain — read this first

This is the part that surprises everyone. The development machine has **the
Command Line Tools, not Xcode**. Several standard approaches are therefore
unavailable, and the project is shaped around that.

| Constraint | Consequence |
|---|---|
| No `xcodebuild`, no `.xcodeproj` | The project is a **SwiftPM executable**; `build.sh` hand-assembles the `.app` bundle |
| No Xcode → no SwiftUI macro plugins | **`@State` does not compile.** Its macro implementation (`libSwiftUIMacros.dylib`) ships only with Xcode. `@Observable` (from swift-observation) *is* present in the CLT, so all view state lives in `@Observable` model classes instead |
| No test target | Testing is a home-grown harness, `SelfTest.swift`, gated by the `BMC_SELFTEST` environment variable |
| Apple Silicon only | `swift build --arch arm64`; macOS 27 doesn't run on Intel anyway |

Toolchain: Swift 6.x, `swiftLanguageMode(.v5)` (Swift 6 strict concurrency was
not worth fighting for a single-actor GUI app). Deployment target macOS 26.0;
developed on macOS 27.

**If you move to a machine with full Xcode**, `@State` becomes available and the
`@Observable` models could be simplified — but don't do it casually: the models
are also what make `SelfTest` able to drive the UI headlessly.

---

## 3. Build, run, install

```bash
./build.sh          # debug build + assemble dist/BetterMissionControl.app
./build.sh release  # optimised
./build.sh run      # build, kill any running copy, launch
```

`build.sh` does four things: compiles with SwiftPM, copies the binary into a
hand-made bundle layout, copies `Resources/Info.plist` and `AppIcon.icns`, and
code-signs.

```
dist/BetterMissionControl.app/
  Contents/
    MacOS/BetterMissionControl   # the SwiftPM binary
    Resources/AppIcon.icns
    Info.plist                   # from Resources/Info.plist
    PkgInfo
```

Key `Info.plist` values: bundle id `com.janszalinski.BetterMissionControl`,
`LSUIElement` true (menu-bar only, no Dock icon), `LSMinimumSystemVersion` 26.0,
`NSAppleEventsUsageDescription` (needed for the Dock auto-hide toggle).

Other scripts:

- `scripts/create-signing-identity.sh` — creates the local self-signed
  certificate. **Run once per machine.** See §5.
- `scripts/make-icon.sh` — regenerates `AppIcon.icns` from
  `Resources/AppIcon.png` (1024×1024 master) with `sips` + `iconutil`.

---

## 4. Code map

5,600 lines of Swift across 26 files in `Sources/BetterMissionControl/`.

### Entry and shell

| File | Responsibility |
|---|---|
| `main.swift` | 14 lines. Creates the delegate inside `MainActor.assumeIsolated` (a top-level `@main` type wouldn't satisfy actor isolation here) and runs the app |
| `AppDelegate.swift` | Accessory activation policy, Dock recovery, self-test branch, hotkey registration, status-bar menu, main menu (⌘, but deliberately **no ⌘Q** item — inside the overview ⌘Q must quit the app under the selected tile), welcome window |
| `WelcomeWindow.swift` | First-run explanation of the permissions (R11) |
| `SettingsWindow.swift` | 529 lines. Hotkey recorder, conflict warnings, F3 and trackpad toggles, System Settings deep links (R12) |

### The overview

| File | Responsibility |
|---|---|
| `OverlayController.swift` | Owns the panel and its lifecycle: show/hide, local key and mouse monitors, Dock reveal timing, the Apple Mission Control escape hatch |
| `OverlayPanel.swift` | The `NSPanel` itself: borderless, `canBecomeKey`, window level, collection behaviours |
| `OverlayView.swift` | SwiftUI root: background, tile canvas, drag gesture, banner, permissions notice |
| `WindowTileView.swift` | One tile: thumbnail, traffic lights, app icon, title |
| `OverviewModel.swift` | 632 lines, the heart of it. `@Observable`, `@MainActor`. Window list, refresh loop, positions, selection, drag state, all window actions |
| `OverlayLayout.swift` | Pure geometry: tile scale, automatic arrangement, free-space placement, clamping |
| `ManagedWindow.swift` | The per-window value type and its layout key |
| `LayoutStore.swift` | JSON persistence of positions, stacking order and tile scale |

### System glue

| File | Responsibility |
|---|---|
| `WindowEnumerator.swift` | ScreenCaptureKit enumeration + filtering + app grouping |
| `ThumbnailCapturer.swift` | One-shot captures, desktop backdrop, gaussian blur |
| `WindowActions.swift` | Accessibility API: match a window, then activate/close/minimize/zoom/quit/force-quit |
| `Permissions.swift` | Which permissions, why, how to check and request them |
| `DockVisibility.swift` | Turns Dock auto-hide off and back on via AppleScript |
| `AppleMissionControl.swift` | Launches `/System/Applications/Mission Control.app` |
| `HotKeyCombo.swift`, `HotKeyManager.swift`, `SystemHotKeys.swift` | Carbon global hotkey + conflict detection against `com.apple.symbolichotkeys` |
| `MissionControlKeyTap.swift` | `CGEventTap` that swallows F3 |
| `MultitouchBridge.swift`, `TrackpadGesture.swift` | Private MultitouchSupport binding and swipe recognition |
| `InputProbe.swift` | Diagnostic: what macOS actually delivers for F3 and swipes |
| `SelfTest.swift` | 1,040 lines. The test harness (§10) |

---

## 5. Permissions and code signing — the biggest trap

The app needs:

| Permission | For | Checked by |
|---|---|---|
| **Screen Recording** | Window thumbnails and the desktop backdrop | `CGPreflightScreenCaptureAccess()` — macOS only re-reads this **at launch**, so granting it requires a relaunch |
| **Accessibility** | Closing, minimizing, zooming, raising other apps' windows | `AXIsProcessTrusted()` |
| **Automation → System Events** | Toggling Dock auto-hide | Prompted on first use; error `-1743` means denied |

Input Monitoring is deliberately *not* required: the global hotkey uses Carbon's
`RegisterEventHotKey`, which doesn't need it. The optional F3 tap uses
`CGEventTap`, which macOS permits on the strength of the Accessibility grant —
if the tap ever fails to install, check Input Monitoring in System Settings.

### Why permissions kept resetting after every rebuild

This wasted a lot of time, so it's worth stating plainly.

macOS ties a TCC grant to the app's **code signature**. An ad-hoc signature
(`codesign --sign -`) has no stable identity, so the grant is pinned to the
binary's `cdhash` — which changes on **every single rebuild**. The switches stay
visibly "on" in System Settings while the app is silently denied.

The fix is `scripts/create-signing-identity.sh`: it creates a self-signed
`codeSigning` certificate called **"Better Mission Control Dev"** in the login
keychain, and `build.sh` signs with it when present. That gives a stable
designated requirement (`identifier "com.janszalinski.BetterMissionControl" and
certificate leaf = H"8b43f5f0…"`), and the grants survive rebuilds. Details that
matter if you ever rewrite that script:

- The PKCS#12 bundle must be built with legacy algorithms
  (`-macalg sha1 -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES`, or `-legacy`);
  OpenSSL 3 defaults produce a file the keychain rejects with
  "MAC verification failed".
- `security find-identity -v -p codesigning` does **not** list a self-signed
  certificate (it isn't trusted for that policy). Use it **without `-v`**.
- `CSSMERR_TP_NOT_TRUSTED` during import is expected and harmless.

For release you'd swap in a Developer ID Application certificate and run
`notarytool`; the signing step in `build.sh` is the only thing that changes.

### TCC inheritance when testing

A binary launched from a terminal **inherits the terminal's TCC grants**. So
`dist/BetterMissionControl.app/Contents/MacOS/BetterMissionControl` run from a
shell may work while the real `open`-launched app is denied — and vice versa.
This produced a long false trail once. Rules of thumb:

- Testing app behaviour → run the self-tests from a terminal that itself has
  Screen Recording and Accessibility (this is why they work).
- Testing *permissions* → always `open dist/BetterMissionControl.app`.

---

## 6. Architecture and data flow

Single `@MainActor` island: everything UI- or window-related is main-actor
isolated. Async work (ScreenCaptureKit) is awaited from there.

### Opening the overview

```
hotkey / F3 tap / swipe up / menu bar
  └─ OverlayController.show()
       ├─ create OverlayPanel sized to the screen under the cursor
       ├─ model.overlaySize / overlayOrigin   (screen → overlay coordinates)
       ├─ model.start()                       → refresh loop begins
       ├─ NSApp.activate(ignoringOtherApps: true)   ← required, see §11
       ├─ panel.makeKeyAndOrderFront + makeFirstResponder
       └─ after 620 ms: DockVisibility.show()  ← deliberately last, see §9
```

`model.start()` kicks off `runRefreshLoop()`: enumerate → reconcile → resolve
positions → (first load only) capture the desktop backdrop → publish state →
reveal → capture thumbnails; then sleep 1 s and repeat. The loop **skips
entirely while a drag is in progress** — a full cycle costs ~200 ms on the main
actor and that was once the cause of stuttering drags.

### Reveal animation

Tiles start at their window's real position and size, then fly into the
overview, which is what sells the Mission Control resemblance.

- `isRevealed` is false for one frame, then set inside
  `withAnimation(.spring(response: 0.42, dampingFraction: 0.82))`.
- The 24 ms delay before flipping it is essential: without a frame at the
  source geometry, SwiftUI collapses the change into the first layout pass and
  nothing animates.
- `sourceCenter` / `sourceScale` come from `layoutFrame`, not `frame` (below).
- Tiles appear as soon as geometry is known, *before* thumbnails land —
  waiting on ~220 ms of captures made the hotkey feel unresponsive.

### Coordinate spaces (a recurring source of bugs)

| Space | Origin | Used by |
|---|---|---|
| Global screen, y-down | Top-left of the main display | `ManagedWindow.frame`, Accessibility, ScreenCaptureKit |
| Overlay points, y-down | Top-left of the overlay panel | Tile centres, hit-testing, layout maths |
| Normalized (0…1) | Fraction of overlay size | `normalizedCenter`, persisted layout |
| AppKit window coords, y-**up** | Bottom-left | `NSEvent.locationInWindow` — **flip before hit-testing** (see the middle-click handler) |

### `frame` vs `layoutFrame`

`ManagedWindow` carries two rectangles, and conflating them causes a very
visible bug:

- **`frame`** — live, refreshed every cycle. Accessibility matching compares
  against the window's real position, so this must stay current.
- **`layoutFrame`** — frozen when the window first enters the overview. All tile
  geometry derives from it.

Why: revealing the Dock reflows every full-height window (measured: 1205 → 1113
pt, a 92 pt loss). With tiles laid out from the live frame, every tile changed
aspect ratio and resized about half a second after opening — the "everything
glitches right after it opens" bug. Freezing the layout frame holds the overview
still. The `reflow` self-test guards this.

---

## 7. The layout system (`OverlayLayout.swift` + `LayoutStore.swift`)

This was rewritten most recently (commit `3744538`) and is the part most likely
to need further tuning.

### Tile sizing — one shared scale

`TileMetrics { scale, iconSize }` is computed **once per session** and held in
`OverviewModel.tileMetrics`.

- Every window is drawn at the *same* `scale`, so a big window gives a big tile.
  (Before this, each window was fitted into a uniform grid cell, so every tile
  came out the same size and only the shape differed — the user's complaint that
  started the rewrite.)
- `scale` is found by binary search (24 iterations): the largest value at which
  the automatic arrangement fits the screen, capped at `maximumScale = 0.7`.
- `minimumThumbnailWidth = 120` pt is the one exception to true relative size —
  below it a tile has no room for its four controls.
- `iconSize` is uniform: 15% of the **median** tile width, clamped to 34…60 pt.
- The metrics are **frozen for the session** on purpose. Recomputing as windows
  come and go would resize every tile each time one opened or closed, and
  hand-placed tiles would grow into each other.

### Automatic arrangement (R3)

Tiles flow left-to-right into rows in the order `WindowEnumerator.autoArranged`
produces (grouped by app, groups ordered roughly by screen position), wrapping
when a row is full. Rows are centred on their own contents, the block is centred
in the arrangement area, and tiles of different heights sit on their row's centre
line.

The arrangement area is the overlay inset by `outerPadding` (72 pt) — except on
the Dock's edge, where it reserves `Dock tile size + 26 + 20` pt. The Dock is
drawn *over* the overlay (§9), so a flat margin let a tile's title disappear
underneath it. The Dock's edge and icon size are read from
`UserDefaults(suiteName: "com.apple.dock")` (`orientation`, `tilesize`); the
`+26` is empirical — a 66 pt icon size takes 92 pt of screen.

### Placing a window that appears later

`OverlayLayout.openCenter(for:near:avoiding:in:)` searches a 12 pt grid across
the arrangement area for the position with the least overlap against tiles
already placed, tie-broken by distance to a preferred point. Overlap is bucketed
in 2%-of-tile steps so a marginally clearer spot across the screen doesn't beat a
perfectly good one nearby. Placed tiles are inflated by `spacing / 2` so "clear"
means clear with a gutter.

- On first load the preferred point is the window's slot in the automatic
  arrangement — with nothing in the way the result is *exactly* the automatic
  arrangement, so nothing changes for the common case.
- For a window that opens **while the overview is up**, the preferred point is
  where the window really sits on screen. Previously such a window took its grid
  slot regardless of what was already there and routinely landed square on top
  of another tile.

### Persistence

`~/Library/Application Support/BetterMissionControl/layout.json`:

```json
{ "version": 2,
  "scale": 0.299,
  "entries": [ { "key": {"appID": "...", "title": "..."},
                 "center": [0.148, 0.273],
                 "stackOrder": 3 } ] }
```

- Identity is **bundle id + window title** (`LayoutKey`). Accessibility and
  ScreenCaptureKit window references aren't stable across relaunches. Two
  windows of one app sharing a title are interchangeable for placement; the
  `consumed` set in `LayoutStore.entry(for:consumed:)` hands each a different
  saved slot.
- Centres are normalized, so a layout survives a resolution or display change.
- The **scale is saved with the layout**, and on reopen the session uses
  `min(savedScale, fittedScale)`. Reusing the saved scale reproduces the
  arrangement exactly; growing past it would push hand-placed tiles into each
  other, while shrinking (to fit more windows than it was arranged with) only
  ever pulls them apart.
- **Version 1 (a bare JSON array) is deliberately not read.** Those positions
  were arranged around uniformly-sized tiles and overlap at true sizes.
- Every `endDrag()` writes the whole arrangement, not just the dragged tile.

---

## 8. Input routes

Four ways in, three of them fought for:

1. **Carbon global hotkey** (`RegisterEventHotKey`) — default ⌃⌥↑, one modifier
   away from Mission Control's ⌃↑ so both don't fire. Configurable; a bare
   function key is accepted (`isStandaloneCapable`), any other bare key is not.
   `SystemHotKeys` reads `com.apple.symbolichotkeys` to warn about conflicts.
2. **F3** (`MissionControlKeyTap`, off by default). The key facts, each of them
   measured with `InputProbe` rather than assumed:
   - The tap must be at **`.cghidEventTap`**. A session tap sits *after* the
     WindowServer's own handling and never sees the key.
   - It must be `.defaultTap`, not `.listenOnly`, to swallow the event.
   - F3 arrives as **virtual code 160** in its normal media-key role, and as 99
     (`kVK_F3`) when "use F1, F2 as standard function keys" is on. Both are
     matched, so media keys keep working — this is how Karabiner does it.
   - Unticking Mission Control's own shortcut in System Settings does **not**
     free the key; the tap is the only thing that works.
   - The tap re-enables itself on `.tapDisabledByTimeout`.
3. **Four-finger swipe** (`MultitouchBridge` + `TrackpadGesture`, off by
   default). Uses the private **MultitouchSupport** framework via `dlopen`/
   `dlsym`. Notes for anyone touching it:
   - Swift's CFArray bridging silently fails on the touch array — use
     `CFArrayGetCount` / `CFArrayGetValueAtIndex`.
   - The callback must be `@convention(c)`-representable: file-scope structs,
     raw pointers, no nested types.
   - Thresholds: ≥4 contacts, mean vY > 0.6 (up) or < −0.35 (down), sustained 3
     frames, 0.5 s between fires. Up opens, down dismisses.
4. **Middle click** on a tile closes it — an `.otherMouseDown` local monitor
   (`buttonNumber == 2`), hit-tested through `model.window(at:in:)` after
   flipping y. Pairs with the MiddleClick app's three-finger click.

---

## 9. The Dock

The user runs with Dock auto-hide on and wanted the Dock visible while the
overview is open.

- The overlay panel sits at `CGWindowLevelForKey(.dockWindow) - 1` (= 19), so
  the Dock (20) and menu bar (24) draw **over** it. This was the only approach
  that worked: at a higher level the Dock is hidden behind the overlay, and
  synthetic mouse events can't make it reveal itself.
- `DockVisibility` turns auto-hide off via AppleScript to System Events, and
  back on afterwards. A `DockAutohideRestorePending` flag in `UserDefaults`
  means a crash with the overlay open doesn't leave the Dock stuck — the next
  launch calls `recoverIfInterrupted()`.
- The reveal is deliberately **deferred 620 ms** after the overlay opens. Doing
  it first made opening look broken: Dock appears → every window reflows → *then*
  the overview opens.
- On dismissal the order is reversed: `DockVisibility.restore()` runs **before**
  raising the chosen window, otherwise a full-screen app was raised into the
  pre-restore screen size and its bottom was cut off.

---

## 10. Testing

There is no test target (no Xcode), so `SelfTest.swift` drives the **real** code
paths in-process, gated by an environment variable:

```bash
BMC_SELFTEST=sizes dist/BetterMissionControl.app/Contents/MacOS/BetterMissionControl
BMC_SELFTEST=close BMC_SELFTEST_APP=TextEdit dist/…/BetterMissionControl
```

Environment variables: `BMC_SELFTEST` (mode), `BMC_SELFTEST_APP` (target app
where a mode needs one), `BMC_SELFTEST_OUT` (where PNGs go),
`BMC_SELFTEST_SECONDS`, `BMC_SELFTEST_FOLDER`.

| Mode | What it proves |
|---|---|
| `list`, `match` | Enumeration, and what Accessibility matching decides (non-destructive) |
| `close`, `minimize` | The real actions against `BMC_SELFTEST_APP` (destructive) |
| `key` | ⌘W through the real key handler — catches "the panel never took focus" |
| `focus` | Does the panel actually become key |
| `drag`, `persist`, `dragtrack` | Free positions, persistence, 1:1 pointer tracking, refresh suspension |
| `sizes` | Every tile at the shared scale; worst overlap; saves a PNG |
| `arrival` | Opens a Finder window mid-session and measures where its tile lands |
| `thumbs`, `perf` | Capture resolution vs drawn size; timings of each stage |
| `zorder` | Most recently dragged tile on top |
| `screenshot`, `animate` | Visual captures, including frames of the reveal |
| `capture` | Refresh cycles stop when the overview closes (the "is it recording?" question) |
| `hotkey`, `settings`, `settingsui`, `f3`, `keys`, `gesture`, `input` | Hotkey registration, Settings model and UI, tap placement, what macOS delivers |
| `dock`, `docknudge`, `dockframe`, `reflow` | Dock toggling, screen area, and that tiles hold still through a reflow |

Caveats: these open the overlay **on the real screen**, so user activity during a
run can dismiss it (`screenshot` checks the panel is on screen before capturing);
modes that end with `endDrag()` **write `layout.json`**; and the TCC inheritance
rule in §5 applies.

Useful one-liner when a layout gets into a bad state:

```bash
rm ~/Library/Application\ Support/BetterMissionControl/layout.json
```

---

## 11. Hard-won lessons

Each of these cost real time; none is obvious from the code alone.

1. **`@State` doesn't compile without Xcode.** Its macro plugin isn't in the
   CLT. Use `@Observable` models.
2. **An accessory app's panel won't become key with a plain `NSApp.activate()`.**
   It must be `activate(ignoringOtherApps: true)`, or every keyboard shortcut
   silently does nothing (this was the original ⌘W bug).
3. **`DragGesture` must use `.global`.** The default `.local` space belongs to
   the very tile the gesture is moving, so each frame the reported translation
   shrank and the tile converged on the pointer instead of tracking it — the
   "it feels like it has drag" bug. Not fixable by tuning animations.
4. **Never set `panel.sharingType = .none`.** It makes the overlay invisible to
   *all* screen capture, including the user's own recordings and this project's
   own screenshot tests.
5. **Don't remove a tile optimistically.** Remove only when the action really
   succeeded; otherwise a failed close left the window open, the next refresh
   re-added it at the end of the list, and the tile appeared to teleport.
6. **Explicit sizes, not greedy frames.** `.frame(maxWidth:maxHeight:)` with
   `.aspectRatio` expands to fill, which stretched tiles to full screen height.
   `OverlayLayout` computes exact sizes; the tile is framed to `tileSize` so its
   hit area matches what's drawn.
7. **`.equatable()` on tiles matters.** The whole window array republishes on
   every drag frame; without it every tile re-renders. It needs a concrete view
   type, so the drag gesture is attached *outside* `WindowTileView`.
8. **Apply thumbnail updates as one mutation.** Assigning into `windows` element
   by element publishes one observation change per window and invalidates the
   canvas N times per refresh.
9. **Blur once, at capture time.** A `.blur` modifier re-runs a full-screen
   gaussian on every redraw; the backdrop is blurred once with CoreImage.
10. **Measure the input stack, don't reason about it.** Two wrong conclusions
    were reached by reasoning (F3 "can't" be caught; system-defined code 2 was
    assumed to be F3 when it was Brightness Up). `InputProbe` and the `keys`
    mode settled both.
11. **Ad-hoc signing breaks TCC on every rebuild** (§5).
12. **Icon conversion: use Core Graphics.** A manual pixel copy through
    `NSImage`'s TIFF representation produced striping, desaturation and square
    corners. `CGImageSource` + a rounded-rect clip is correct.

---

## 12. Known limitations and ideas

Non-goals for v1 (from the PRD): modifying the real Mission Control, multiple
Spaces, Mac App Store distribution, Intel.

Real limitations worth knowing:

- **Single display.** The overlay opens on the display under the cursor; other
  displays are ignored. Multi-display is the most obvious next feature.
- **No Spaces support.** Windows on other Spaces aren't enumerated.
- **Minimized windows are excluded**, matching native Mission Control (R2).
- **Layout identity is bundle id + title.** A renamed window (most browser tabs,
  any editor) loses its saved position. A stabler identity would be a genuine
  improvement.
- **Tile scale is frozen per session**, so the overview doesn't re-flow when
  windows open or close. That's deliberate, but it means a session that starts
  with 20 windows keeps small tiles after 17 of them close.
- **Row packing is greedy**, so the last row can be sparse. A balanced or
  space-filling packer would look tidier with awkward window counts.
- **Placement is a 12 pt grid search.** Fine for tens of windows; it is O(grid ×
  tiles) and would need attention at hundreds.
- **The Dock footprint is a heuristic** (`tilesize + 26`). Dock magnification
  and unusual configurations aren't accounted for.
- **No notarization**, so a second machine needs a manual Gatekeeper override.
- **`SelfTest.swift` and `SettingsWindow.swift` are large** (1,040 and 529
  lines) and could reasonably be split.

---

## 13. Conventions

- **The PRD (`CLAUDE.md`) is the user's document.** Requirements are referenced
  in code comments as `R1`…`R12`. Don't rewrite it unasked.
- **Comments explain *why*, not *what*.** Most comments in this codebase record
  a decision or a bug that motivated the code. They are the reason a rewrite
  doesn't reintroduce fixed bugs — keep them with the code they explain.
- **Commits**: imperative subject, body explaining the reasoning, one logical
  change each. The existing history (`git log`) is a good guide to the level of
  detail expected. Commits so far carry a `Co-Authored-By: Claude Opus 5` trailer
  — under a new tool, use whatever trailer that tool asks for, or none.
- **Update `README.md` alongside behaviour changes**; it's the user's manual and
  is kept current.
- **Add a `SelfTest` mode for anything you fix that you couldn't otherwise
  prove.** Every mode in §10 exists because a bug was hard to confirm by eye.

---

## 14. Notes for OpenAI Codex

Nothing in the codebase is tied to any particular assistant, but a few practical
points for moving the work over:

- **Add an `AGENTS.md` at the repo root.** Codex reads it the way this project's
  previous tool read `CLAUDE.md`. Keep `CLAUDE.md` as the PRD and have
  `AGENTS.md` carry the operational essentials: build with `./build.sh`, never
  assume `xcodebuild` exists, `@State` doesn't compile, run `BMC_SELFTEST=…`
  modes to verify, and point at this handover.
- **Sandboxes and this app don't mix.** The app needs Screen Recording and
  Accessibility, opens real windows, and drives the real Dock. Anything beyond
  compiling has to run **unsandboxed, in the user's own GUI session**, with the
  permissions granted to whichever process launches it (§5). A sandboxed or
  headless agent can still: compile, read and edit code, and reason about the
  self-test output a human pastes back.
- **Compilation is the cheap check**: `swift build --arch arm64` (~10–30 s) will
  catch the majority of mistakes. `./build.sh` also signs, which is what the
  permissions depend on.
- **The self-tests are the acceptance criteria.** When changing layout, run
  `sizes` and `arrival`; when changing the open/close sequence, run `animate`,
  `reflow` and `dockframe`; when changing actions, run `match` then `key`.
- **Keep the comment style.** A model that "tidies up" the *why* comments will
  strip out the accumulated knowledge in §11, which is the most valuable thing
  in the repo after the working code.

---

## 15. Quick reference

```
Bundle id          com.janszalinski.BetterMissionControl
Signing identity   "Better Mission Control Dev" (local, self-signed)
Layout file        ~/Library/Application Support/BetterMissionControl/layout.json
Defaults keys      HotKeyKeyCode, HotKeyModifiers, MissionControlKeyEnabled,
                   TrackpadGestureEnabled, HasLaunchedBefore,
                   DockAutohideRestorePending
Window level       CGWindowLevelForKey(.dockWindow) - 1  (= 19)
Refresh interval   1 s, suspended during a drag
Reveal             24 ms delay, spring(response: 0.42, dampingFraction: 0.82)
Dock reveal        620 ms after opening
Tile scale         binary search, cap 0.7; min thumbnail width 120 pt
Icon size          15% of median tile width, clamped 34…60 pt
Spacing / padding  26 pt / 72 pt (Dock edge: tilesize + 46 pt)
Placement search   12 pt grid, overlap bucketed in 2% steps
AX match scoring   origin 4, size 3, title 3; minimum accepted score 5
Enumeration filter layer 0, ≥96×72 pt, on screen, not our pid,
                   activationPolicy == .regular, minus 8 system bundle ids
```

### Requirements → code

| | Requirement | Where |
|---|---|---|
| R1 | Hotkey shows overlay on the cursor's display | `HotKeyManager`, `OverlayController.show()`, `WindowEnumerator.screenUnderCursor()` |
| R2 | Live thumbnail per visible window, grouped by app | `WindowEnumerator` (`onScreenWindowsOnly`), `ThumbnailCapturer`, `autoArranged` |
| R3 | Automatic arrangement when no saved layout | `OverlayLayout.automaticCenters` |
| R4 | Free placement, persisted | `OverviewModel.beginDrag/updateDrag/endDrag`, `LayoutStore` |
| R5 | Arrow/Tab navigation | `OverviewModel.moveSelection`, `nearest(to:going:)` |
| R6 | Return / ⌘W / ⌘M / ⌘Q on the selection | `OverlayController.handleKey`, `WindowActions` |
| R7 | Close control without selecting first | `WindowTileView.closeButton` |
| R8 | Click a tile to activate and dismiss | `WindowTileView` tap → `OverlayController.activateAndDismiss` |
| R9 | Esc or click outside dismisses | `OverlayController`, `OverlayView` background tap |
| R10 | Live updates while open | `OverviewModel.runRefreshLoop`, termination observer |
| R11 | Plain-English permission explanations | `Permissions.swift`, `WelcomeWindow`, `PermissionsNoticeView` |
| R12 | Settings (⌘,) with configurable hotkey and guidance | `SettingsWindow.swift`, `SystemHotKeys` |
