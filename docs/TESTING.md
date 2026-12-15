# Testing

```sh
make check                  # all automated checks
./scripts/test-portable.sh  # Swift unit tests and static checks
./scripts/test.sh           # Haskell tests and NDJSON integration
make build                  # native SDK and config compilation
make ax-test                # desktop AX fixture checks (needs permission)
```

Tests use `example/xmonad.hs`, staged in `build/config`, not your personal config.

| Suite | Coverage |
|---|---|
| `WireTests.swift` | Protocol, geometry, admission, fingerprints, plan safety, scan backoff, journal format |
| `CoreTests.hs` and companion modules | StackSet, layouts, actions, checkpoints, lifecycle, recompile |
| `integration.py` | Compiled example over NDJSON |
| `static_checks.py` | Source/packaging guards; **not** compilation or desktop testing |

## Native AX fixture

`make ax-test` builds `build/AXFixture.app` and runs the desktop checks against
the running helper. It needs a logged-in desktop, a running/configured
XMonadMac, Accessibility permission for it, and `--allow-desktop` (the Makefile
passes it) because it creates and closes fixture windows. The fixture supports:

- ordinary, duplicate-title, min/max-size and fixed-size windows;
- delayed minimize and explicit unminimize;
- an accessory (`LSUIElement`) mode;
- `hang N` to block its main thread while other apps must keep working;
- `post-key` chords (US digits, letters, the arrow keys, Space, Return,
  Escape) for driving bindings and prompts;
- `move-to-screen N` placement, and a state file reporting every screen's
  frame, scale factor and main display.

The driver compares AppKit's actual `topLeftFrame` and `isMiniaturized` state
with the helper's `xmonad dump` snapshot. It covers membership, focus, close,
user-minimize ownership, duplicate titles, native tab groups, delayed minimize,
a hung app not starving a responsive one, and the accessory fixed-size floating
path. With two or more displays it also places the fixture window on each
screen and checks the helper's `onDisplay` association and top-left frame
conversion there, plus a window straddling two adjacent displays (the largest
overlap decides); on a single-display machine that check reports itself
skipped. It does not replace the manual matrix below for native Spaces,
display hotplug or mixed Retina.

## Recorded results

- 2026-12-15: workspace-configuration fix for native Spaces. Returning from
  another workspace to the original one sometimes cleared the old workspace's
  window arrangement and re-tiled it. Cause: a Space switch bumps the epoch,
  and `invalidate` empties the helper's previous window list; AX does not
  enumerate windows on an inactive Space, so the retention decision for one
  (`known || readsReady`) could never be true again while the user stayed
  away. The old Space's windows left the snapshot, the engine's three-
  generation retention grace ran out, and the way back re-admitted them as
  new windows: stack order, focus and any layout state reset. "Rarely" was
  how long the user stayed away before four scans passed. `spaceProof` now
  retains an inactive-Space window whenever the membership query proved it
  exists on some Space (a closed window keeps empty membership, and a hidden
  app or a user-minimized window still leaves management). `make check`
  passed (574 portable Swift checks, 615 static checks, `core-tests`, NDJSON
  integration) on macOS 26.6.2 (25G83, arm64, GHC 9.12.3, cabal 3.18.1.0,
  Swift 6.4.2). New coverage: three `WireTests.swift` decision checks and a
  `SpaceTests.hs` regression (an epoch-bump snapshot that misses a window
  keeps it unconfirmed; its stack survives the way back). **Desktop run:**
  `make build`, `make install` and `xmonad self-test` against the user's
  `~/.xmonad/xmonad.hs` (`nativeSpaces = True`), then a real M-2 switch away
  (Space 1542 -> 1540) and back with Safari and Ghostty windows: bridge.log
  shows the old Space's windows re-entering as `native-space-inactive` right
  after the epoch bump instead of leaving the snapshot, no `left snapshot`
  line while away, and the return plan re-places workspace "1" in its
  original order (`P182/182:2/2:1:1:1,2`, the same frames as the pre-switch
  plan). `make ax-test` passed (multi-display check skipped: single display).
  Not verified: a multi-display Space round trip.
- 2026-12-15: Full-layout focus fix. `windowGo`/`windowSwap` went dead when
  every window shared one rectangle: Full places the whole workspace on the
  screen, and the line and side strategies need a far edge behind a near
  edge, so no candidate survived and M-`<arrow>` never moved focus. Two
  windows of one browser under Full kept focus on whichever window already
  had it. `XMonad.Actions.Navigation2D` now falls back to stack order when
  the geometric strategies find nothing and the focused window shares its
  rectangle with others: D/R take the next window, U/L the one before, and
  the walk wraps like `focusDown`/`focusUp`. Only windows in the same
  rectangle take part, so a full-height row still answers "nothing above".
  `make check` passed (571 portable Swift checks, 615 static checks,
  `core-tests`, NDJSON integration) on macOS 26.6.2 (25G83, arm64, GHC
  9.12.3, cabal 3.18.1.0, Swift 6.4.2). New coverage: `CoreTests.hs`
  `navFull` (D/U cycle the stack, swap exchanges neighbours under one frame)
  and the integration Full branch (sink, M-`<Down>` carries focus between
  the two windows and back). **Desktop run:** `make build` and `make
  install` against the user's `~/.xmonad/xmonad.hs`, then a two-window
  AXFixture on the real desktop: under Full both windows report the same
  full frame, and posted Option-`<Down>` chords moved the observed focus
  through the whole stack, reaching both windows of the same app. Before the
  fix the same chords left the focus untouched, both from a policy-level
  probe of the compiled engine and on the desktop.
- 2026-12-12: XMonad.Prompt ported (`XMonad.Prompt`, `Prompt.Shell`,
  `Prompt.Workspace`, `Prompt.Input`), with the DynamicWorkspaces prompt entry
  points and WindowGo's `raiseBrowser`/`raiseEditor`. The engine computes the
  completion and history lists once and sends one `prompt` message; the helper
  shows an NSPanel, owns Tab/Shift-Tab cycling, history arrows and the cancel
  keys, and answers with `promptResult`. `make check` passed: the core tests
  (new prompt plumbing, wire-shape, completion/util and history cases) and the
  NDJSON integration; `make check`'s portable tier grew to 571 Swift checks
  (prompt decoding, colour/font/frame/completion/history policy) and 615
  static checks. `scripts/build-native.sh` built and signed the helper, and
  the user's `~/.xmonad/xmonad.hs` still compiles against the new library.
  **Desktop run:** `make install`, then
  `python3 tests/ax_harness.py --allow-desktop --native-spaces` passed on
  macOS 26.6.2 (25G83, arm64, GHC 9.12.3, cabal 3.18.1.0, Swift 6.2, one
  3840x2160 display, 9 user Spaces): fullscreen round trip, cross-Space
  move and back, and view switch and back, with the fixture window
  unminimized and not WM-hidden. `xmonadctl self-test` returned every
  check true with a standard window focused. The run corrected two harness
  assumptions: the helper sends no snapshot while the fullscreen Space is
  active (check `status.json` and the fixture's own frames instead), and a
  scan only sees the Space on screen. A bridged `M-S-n` moved the window
  without following it with the view; the harness prints the tag it
  observed.
  **Prompt UI (live):** Option+Control+R opened the bottom panel with the
  `Run:` label and took the keyboard; Return submitted the typed text to
  `spawn` (`/bin/sh` ran the IME-converted string), Up recalled it, Esc and
  Ctrl-G cancelled, focus returned to the previous app, and
  Control+Option+Command+Escape paused the session, closed the panel, and
  resumed cleanly. The live run found two helper bugs, both fixed here: the
  borderless panel could not become key (keys leaked to the previous app)
  and the prompt label was never drawn. The panel now grows to the font's
  line box when the configured height is smaller than AppKit needs. Tab
  cycling was not exercised live because this binding uses `inputPrompt`
  (empty completions); the core and portable tests cover the policy.
- 2026-12-11: native Space switch latency investigation (A1), read-only
  probes plus controlled chord experiments on this machine (macOS 26.6.2,
  arm64, single display, 9 user Spaces). Measured: a clean Control-`n` chord
  posted from a private source flips the display in 250-370 ms, and
  consecutive chords to different desktops 250 ms or more apart are all
  accepted — there is no long WindowServer drop window for clean chords.
  `SLSManagedDisplayIsAnimating` resolves but returned false through two
  observed switches, so the `driveSwitch` animation gate is inert on this
  OS; the post/verify/re-post loop carries the retry. The helper's
  stray-modifier dance (release Option, chord, re-press) with a synthetically
  held Option completed 6 consecutive switches at ~700 ms intervals, every
  one confirmed by a single post (~280 ms). `bridge.log` shows that rapid
  Option-`n` bursts on the current build (from 2026-12-10 21:37) need 3 posts
  (~1.1 s to confirm) for roughly a third of the switches, while the older
  deferred build (until 2026-12-10 21:28) failed hard instead; the current
  build never exceeded its 3 s budget. None of the failures reproduced with
  synthetic modifier state; the remaining untested variable is the physical
  modifier device state (a physically held Option may be seen by the
  WindowServer's shortcut matcher as Control-Option-N regardless of the
  synthetic release). The `held=80000` log field is ambiguous: the dance's
  Option re-press leaves the same residue in the system state even when no
  physical key is held. No behavior change was made — every measured case
  recovers through the re-post loop, and the gate is left in place because it
  may work on other OS versions.
- 2026-12-11: the ax-test harness grew a multi-display check (per-screen
  placement via the fixture's new `move-to-screen`, `onDisplay` association
  and frame conversion on each display, and a straddling-window overlap rule
  mirroring `bestDisplay`); the fixture state now reports the screen
  arrangement and per-window screen index/scale. The fixture and driver build;
  the check itself has **not** been run — this machine currently has a single
  display attached (LS27D70xE, 4K, 1x, main), so it would report itself
  skipped. The mixed-display float-drag validation pass remains outstanding
  until a second display (mixed scaling preferred) is attached and `make
  ax-test` is run.
- 2026-12-10: display ordering now follows the physical arrangement (main
  display first, then left to right, top to bottom) instead of the window
  server's display-id order. `make check` passed: 515 portable Swift checks
  (four new `orderedDisplays` cases), 592 static checks, the Haskell core
  tests and the NDJSON integration. A read-only `NSScreen` probe on this
  two-display Mac (main 3360x1860 on top, 1800x1131 below) confirmed the
  reported order; on-desktop verification after install is pending.
- Earlier desktop run: macOS 26.6.2, arm64, GHC 9.12.3, cabal 3.18.1.0,
  Swift 6.2. Handshake, tiling, `M-0`, Finder hide/restore, recompile/restart
  and quit were confirmed.
- Latest local checks (2026-12-08): `make check` and `make build` passed
  (with a workspace-local cabal index/store because this session could not
  write the user's cabal cache); 496 portable Swift checks, 590 static checks,
  the Haskell core tests (including the new `SpaceTests`) and the NDJSON
  integration.
- 2026-12-01: overlay/always-in-front policy (system dialogs, accessory
  panels, `alwaysOnTop` config) built and installed; `xmonadctl self-test`
  and recompile confirmed. Desktop verification of covered-overlay lifting
  (dialog covered by another app's window) has not been recorded yet.
- 2026-12-02: helper crashed on menu-bar clicks (in-process AppKit
  accessibility entry point answered off the main thread, twice:
  EXC_BAD_ACCESS on the ax queue and EXC_BREAKPOINT in the status item
  popup). Fixed by skipping the system-wide hit-test outside usable display
  areas, cutting the border panels and our own application out of AX
  resolution, and treating our own frontmost process as user takeover.
  Rebuilt, installed and relaunched; self-test clean. Menu-bar clicking by
  hand has not been re-verified yet.
- 2026-11-02 desktop run (macOS 26.6.2, arm64, GHC 9.12.3, cabal 3.18.1.0,
  Swift 6.2): `xmonad self-test`, `make ax-test`, `xmonad --recompile`,
  `xmonadctl recompile`, `xmonad autostart on/off/status` and
  `xmonad recover --report` passed. The fixture verified membership, focus,
  close, user-minimize ownership, duplicate titles, delayed minimize, a hung
  app not starving another and the accessory fixed-size floating path. A
  deliberately corrupt `recovery.json` started paused, produced exactly one
  quarantine copy, and `recover --report` returned 2 without adding another.
  The original journal was restored and the helper resumed.
- 2026-11-02 Ghostty tab verification: with four AX windows at one frame
  (native tab group), the helper managed exactly one container. Switching from
  the single-Ghostty workspace to workspace 3 parked it off-screen and switching
  back restored it at its original frame. The extra test tab was closed.
- 2026-12-08: opt-in read-only native Spaces (docs/SPACES.md Option A). A
  standalone probe on macOS 26.6.2 confirmed that SkyLight is loadable from
  the dyld shared cache, that `CGSMainConnectionID`,
  `CGSCopyManagedDisplaySpaces`, `CGSCopySpacesForWindows` and
  `_AXUIElementGetWindow` resolve, that display UUIDs map to
  `CGDirectDisplayID`s, and that a window's Space membership correlates with
  its AX window. The built helper's `--diagnose` reports
  `nativeSpaces.available: true` on the same machine. The helper and engine
  build with the mode; the Space binding,
  follow, no-hide and plan-switch rules are unit-tested with fake snapshots.
  No desktop session was started with `nativeSpaces = True`: Space switching,
  shortcut forwarding, minimize-free restore and multi-display following are
  **not** desktop-verified.
- 2026-12-09: Option B implemented as two public-API-only opt-ins.
  `tilingOnly = True` (one workspace per display, no hides, epoch rebuild from
  visible windows, refused workspace views/shifts) has pure engine tests.
  `parkOnlyHides = True` parks without `AXMinimized` and is plumbed through
  configure in both directions. Neither was exercised on a desktop: Space
  switching, the no-hide rebuild, refused views, and park-only restore/sliver
  behavior are **not** desktop-verified.
- 2026-12-09: Option C control plane implemented without SIP/Dock-injection
  code. `fullSpaces` reuses the read-only Space world, sends switch/create/
  destroy/move requests to an external Unix-socket backend, requests cross-
  Space moves per plan with a three-second revert deadline, and pauses when
  the backend is missing. `FullSpacesTests` covers mode validation, move
  requests/success/revert, create/destroy commands and wire encoding. The
  external backend itself does not exist in this repository, and no desktop
  switch/create/move was attempted: **not** desktop-verified.
- 2026-12-09 startup report: a `fullSpaces = True` config without a backend
  applied one plan, then paused after the probe, which moved windows/focus.
  Fixed by holding plans and keyboard/pointer taps until the backend's `ping`
  succeeds; the helper now pauses with the socket path and leaves the desktop
  untouched. `plansAllowed` is unit-tested. After switching the test config to
  `nativeSpaces = True` and installing that build, status showed
  running/configured with epoch/generation advancing, and the snapshot's
  focused window PID matched the frontmost application PID. A follow-up
  report showed the first Space bound to workspace 2 and the second to
  workspace 1; bindings now use Mission Control order and old checkpoints
  migrate once. `SpaceTests` covers the ordinal rule, the placeholder display
  and migration. After reinstalling, status showed `[1]`, the session held
  `[[3,"1"],[1540,"2"]]` with scheme 3, and the migrated windows were placed
  on workspace 1.
- 2026-12-09 key-forwarding report: `M-2` then `M-1` was unstable because the
  synthetic Control-`1`…`9` was posted while Option was still held, producing
  Control-Option-`n`, and it relied only on event flags. The helper now posts a
  real Control chord from a private event source with explicit flags, so the
  held modifier cannot contaminate it, and confirms by polling the WindowServer.
- 2026-12-09 switch-latency report: while Option was held between number taps,
  the previous "wait for the modifier to clear" design deferred the chord —
  every ~1s engine re-request reset the bounded wait, so `bridge.log` shows a
  chord posted up to 4s after the stroke, plus a keyboard dead zone until the
  post-switch scan. The chord is now posted at once (probe-measured ~1ms from
  the plan), the switch is verified by polling (usually ~0.28s), and keys
  pressed during the settle are replayed after the fresh snapshot (~0.13s
  after the change). A temporary `--spaces-probe` diagnostic simulated a held
  Option through the HID state and pressed Option-2/Option-1 through the real
  pipeline: the running helper's chord switched Space 3 -> 1540 -> 3 in
  247ms/245ms with no fallback chord, proving the immediate chord is clean
  while a modifier is held. The diagnostic was removed after the measurement;
  the physical `M-2` -> `M-1` retest with the installed build is still
  outstanding.
- 2026-12-09 cross-Space move report: `M-S-<n>` in `nativeSpaces = True` never
  moved a window; bridge.log filled with "SkyLight API returned failure" on
  every plan. Root cause: the assumed direct signatures are not callable here
  — `SLSMoveWindow` is an Objective-C thunk, and
  `SLSMoveWindowsToManagedSpace` as well as the Sonoma 14.5
  `SLSSpaceSetCompatID` + `SLSSetWindowListWorkspace` pair are silently
  rejected for ordinary processes with SIP enabled (error 1006, no
  movement; Hammerspoon `hs.spaces` has the same breakage since macOS 15).
  The shipped path is now the bridged WindowManagement transaction the Dock
  itself uses (yabai issue #2788): `WindowManagement.framework` must be
  explicitly dlopen'd (it holds the `WMClientWindowManager` XPC client;
  SkyLight resolves that class by name, so without the dlopen the fallback
  bridge silently forwards every operation to a nil client), then an
  `SLSBridgedMoveWindowsToManagedSpaceOperation` is submitted through
  `SLSWindowManagementFallbackBridge`. A standalone C harness moved the
  AXFixture window Space 3 -> 1540 -> 3 on macOS 26.6.2 (25G83, arm64e, SIP
  enabled), the membership read confirming each hop.
  The first Swift port then crash-looped the app (three .ips reports,
  EXC_BREAKPOINT brk #1 in NativeSpaceWriter.moveWindows on the
  spaces-control queue about a second after each launch): unsafeBitCast of
  the AnyClass metatype to a raw pointer compiles to a runtime trap on
  this toolchain, and the checkpoint's pending move executed it at every
  start. The fix dlsym's `objc_getClass` as a raw C function so every
  Objective-C value stays an untyped pointer; a Swift standalone harness
  then moved the AXFixture window 1540 -> 3 the same way, and the rebuilt
  app (`make check`/`make build`/`make install`) has stayed alive with
  `movesAvailable: true` and no further crash reports. The live `M-S-2`
  keypress matrix row is still to be exercised by the user.
- Recent regressions covered: transient AX eligibility reads, Settings focus
  takeover, popup-role classification and queued-hover invalidation. The log
  showed a known window briefly leaving with `eligible=false` and returning
  with the same handle. Desktop reproduction/verification remains outstanding.

**Not desktop-verified:** hotplug, mixed Retina, native Space transitions,
the opt-in native-Spaces mode (Space follow, shortcut forwarding, no-minimize
restore, multi-display binding), Option B (tiling-only rebuild/refusals and
park-only restore), the Option C external backend (switch/create/destroy/move,
missing-backend pause), the 8s wedged-AX-queue exit path, crash
injection between journal write and minimize confirmation, Magnifier,
BoringWindows, NamedScratchpad, NoBorders, Settings/popup focus fixes,
transient-read workspace/stack stability, floating-drag overlay repaint, the
real Box Drive panel (the synthetic accessory fixture is covered), and every
native fix below. Automated success does not establish these.

The accessory path was observed once on the desktop: Box Drive's search panel
entered the snapshot with `accessory=true`, was floated at its own frame (no
constrained-geometry log), and was reported as the focused window. Box closes
that panel on losing focus, so its own lifetime is not a stable target.

Additional regressions:
- Native: fake-clock visibility grace and failed-versus-empty CG queries;
  conservative actionability and owned-window restore; queued-hover
  invalidation; popup/settings focus; floating-drag overlay repaint; the
  constrained-write backoff; and the process-start-time readiness decision.
  A fixed-size standard window of an accessory app is eligible only to float.
  A repeatedly timing-out app enters scan cooldown, keeps its known windows in
  the snapshot but not actionable, and cannot exceed the 30s retry cap.
  Native tab siblings at a container's frame are excluded from same-frame
  ambiguity, so the visible tab group remains manageable.
- Haskell: an accessory-app window is floated and a newly admitted one carries
  a focus action; hovering the already focused window sends no action; Mosaic's
  real Expand/Shrink path, spacing, signed origins, checkpoint/layout reset and
  one-time share repair; bounded retention of a window omitted from a snapshot
  (membership kept, plan-omitted, re-appearance, expiry, no premature removal,
  epoch rebuild).
- The bridge log showed a known window briefly leaving with `eligible=false`
  and returning with the same handle; a drag moved a floating frame without
  repainting its overlay. Desktop reproduction remains outstanding.

**Remaining limit:** a prolonged omission beyond the generation grace still
drops membership; extending retention further needs a persistence contract.

## Desktop checklist

Use saved, sacrificial windows, the example config, one native Space per
display and Stage Manager off. TCC permission requires interactive consent.

| Test | Expected |
|---|---|
| AX permission / dry-run | Waits for permission; dry-run moves nothing |
| `xmonad self-test` | Focused standard window, settable geometry, CG correlation |
| Three windows / native tabs | Tiles in usable area; tabs appear as one AX window |
| `M-j` / `M-k` | Focus moves without being stolen back |
| `M-Space` to Full | All windows remain unminimized; focused window fills screen |
| `M` + left/right drag | Floats and moves/resizes without snap-back |
| Float drag across displays with mixed scaling | The window follows the pointer, joins the workspace of the display it lands on, and keeps the right geometry on both displays (needs two displays; `make ax-test` covers association automatically) |
| Save panel / Settings | Floats; newly focused Settings stays in front |
| Box Drive integration panel | Floats with a border; a newly shown one comes to the front and keeps keyboard focus |
| Right-click / Chrome extension popup | Stays open; hover resumes after dismissal |
| `M-2` then `M-1` | Only WM-hidden windows return; Finder minimizes/restores |
| User `Cmd-M` | Never auto-restored |
| Bad `M-q` | Old engine keeps running |
| Kill helper / `xmonad recover` | Restores WM-owned hides |
| Space switch / display wake | Rejects stale plans; preserves surviving workspace state |
| `nativeSpaces = True` + trackpad Space switch | The display shows that Space's bound workspace; windows on the old Space stay put, with no unminimize animation |
| `nativeSpaces` + `M-2` / `M-1` | Forwards Control-2/1; the view switch completes; with the shortcut disabled the log says so and the view returns after ~3s |
| `nativeSpaces` + `M-S-2` | The window physically moves to the target Space; the view stays on the source Space (standard `shiftWindow`); if the bridge fails it returns after ~3s and bridge.log names the reason |
| `nativeSpaces` + fullscreen Space | Tiling is suspended while the fullscreen Space is active and resumes on return |
| `tilingOnly = True` + trackpad Space switch | The new Space's visible windows are tiled; the old Space's windows vanish from the layout with no Dock item and no hide |
| `tilingOnly` + `M-2` / `M-S-2` | Refused and logged; the screen/window stays on its display's workspace |
| `parkOnlyHides = True` + `M-2` then `M-1` | Windows return without the Dock unminimize animation; check for a Mission Control corner sliver |
| `fullSpaces = True` without backend | The session pauses and the status/bridge.log names `spaces-control.sock` |
| `fullSpaces` + external backend, `M-2` | Instant Space switch; no Mission Control animation |
| `fullSpaces` + `M-S-2` | The window moves to that Space; with the backend stopped it returns after ~3s and logs |
| `fullSpaces` + `createSpace` / `destroyCurrentSpace` | The Space appears/disappears in Mission Control and the next snapshot |
| Native full-screen | Suspends tiling |
| Temporary AX timeout | Does not re-adopt known windows or change their stack/workspace |
| `shellPrompt` / `inputPrompt` + `?+` | The panel appears where the config says; Tab / Shift-Tab cycle the matches, Up/Down walk the history, Esc / Ctrl-G / Ctrl-[ cancel, Return runs the action; keyboard focus returns to the app that had it; the emergency stop still pauses while the prompt is open |

Debug with `xmonad log`, `doctor` and `dump`. Logs/dumps are private and may
contain titles; redact them before sharing.
