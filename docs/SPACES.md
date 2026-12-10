# macOS Mission Control (Spaces) Coexistence Design

This document records the architectural options for using `xmonad-macos` alongside
macOS native Mission Control Spaces, including trade-offs in responsiveness,
API stability, and System Integrity Protection (SIP) requirements.

**Options A, B and the Option C control plane are implemented as opt-in
modes.** The default remains the public-API virtual-workspace behavior
described in [DESIGN.md](DESIGN.md). Option A uses read-only private symbols
for Space identity plus a bridged WindowManagement transaction for moves;
Option B stays on public APIs; Option C talks to an externally installed
privileged backend and does **not** disable SIP or inject into Dock.app.
Set the corresponding field in `xmonad.hs` and rebuild/restart with a matching
helper:

```haskell
main = xmonad $ def { nativeSpaces = True }
```

The rest of this document is the original design record; the section
"Option A as implemented" below states the actual contract and limits.

## Background

macOS does not expose public APIs to enumerate Spaces, query a Space ID, determine
which Space owns an arbitrary `AXUIElement`, switch Spaces instantaneously, or move
a window between Spaces. Public APIs provide only:

- `NSWorkspace.activeSpaceDidChangeNotification` (Space switch occurred)
- `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` (PID + bounds of windows visible on the active Space)

Because `xmonad-macos` implements xmonad workspaces as logical tags (hiding inactive
workspaces via off-screen parking + `AXMinimized`), combining logical workspaces
with multiple native Spaces introduces two friction points:

1. **Window restoration latency**: unminimizing a hidden workspace window triggers
   macOS's Dock animation and a second-pass placement, and public Space switches
   require a brief settle delay before `CGWindowList` stabilizes.
2. **Cross-Space identity limits**: without a per-window Space ID, two same-PID
   windows with identical frames on different Spaces cannot always be distinguished
   purely from public metadata unless one is focused.

---

## Option A — Read-Only Private CGS/SLS Integration (SIP Enabled)

Use read-only private SkyLight (`CGS`/`SLS`) symbols plus `_AXUIElementGetWindow`
while keeping SIP fully enabled. **Implemented opt-in; see the section below.**

### Architecture
- Map each `AXUIElement` to its `CGWindowID` via `_AXUIElementGetWindow`.
- Query managed display Spaces, the active Space ID, and per-window Space
  membership (`CGSCopyManagedDisplaySpaces`, `CGSManagedDisplayGetCurrentSpace`,
  `CGSCopySpacesForWindows`).
- Bind **1 native Space ID ↔ 1 xmonad `Workspace`** (no WM-owned minimize/park
  needed when switching Spaces).
- Keep Space switching and window-to-Space movement on macOS native controls
  (trackpad swipe, Mission Control, `Ctrl+1..9`), optionally forwarding key
  bindings to macOS shortcuts.

### Pros
- **Instant window restoration on Space switch**: no minimize/unminimize animation
  and no post-switch settle delay waiting for `CGWindowList`.
- **Per-Space layout and focus memory**: each macOS Space retains its own xmonad
  layout (`Tall`, `Full`, `ThreeCol`, etc.) and window stack.
- **Eliminates same-PID/same-frame ambiguity**: exact `(CGWindowID, SpaceID)`
  membership removes cross-Space collisions completely.
- **SIP stays enabled**: no Dock injection or boot-arg changes.

### Cons
- Relies on private Apple APIs (may require maintenance on major macOS upgrades)
  and departs from the current public-API-only contract in [DESIGN.md](DESIGN.md).
- Space switch animation remains macOS-controlled (mitigated by enabling
  *Reduce Motion* in macOS Accessibility settings).
- Direct `M-Shift-<n>` (move window to another Space) is blocked on recent macOS
  with SIP enabled.

---

## Option B — Public-API-Only Optimization & Tiling-Only Mode (SIP Enabled)

Stay strictly on public AX/CG/AppKit APIs, and optimize either (1) a tiling-only
Spaces mode or (2) faster restoration for logical workspaces.

### Architecture
- **Tiling-only mode** (recommended for public-API Spaces users):
  - Disable logical workspace hiding (single workspace per display, or an explicit
    `nativeSpacesMode` that rebuilds the `StackSet` strictly from the active
    Space's visible windows on each epoch change).
  - Zero WM-owned minimization, zero recovery-journal hiding, zero cross-Space
    workspace conflicts.
- **Logical-workspace latency reduction** (when keeping xmonad tags):
  - Reduce the `spaceChanged()` settle delay (`0.25s`) and debounce (`0.08s`), or
    offer an opt-in park-only hide mode (no `AXMinimized`, trading a tiny corner
    sliver in Mission Control for instantaneous workspace switching).
  - Re-apply target geometry immediately upon unminimize completion rather than
    waiting for the next poll cycle.

### Pros
- 100% public APIs; highest resilience across macOS upgrades and App signing.
- Tiling-only mode eliminates all minimize-restore latency and Mission Control
  conflicts.

### Cons
- Cannot remember distinct xmonad layouts per macOS Space ID (Space IDs are not
  publicly readable).
- Cross-Space same-PID/same-frame windows that are not focused still require
  conservative exclusion.

---

## Option C — Full Spaces Control (`yabai` + Scripting Addition Equivalent)

> **Implemented as a client/control plane only.** This repository does not
> currently ship, install, or automate the privileged backend described below
> (SIP changes, Dock injection, or `yabai`). The app talks to an external
> backend over a Unix socket and fails clearly when it is absent. See "Option C
> control plane as implemented" below.

Combine private CGS/SLS APIs with partial SIP disabling and Dock process
injection (scripting addition) to control Space creation, deletion, instant
switching, and cross-Space window moves directly from xmonad.

### Architecture
- Load a privileged scripting addition into `Dock.app` (requires partially disabled
  SIP and `arm64e` preview/nvram boot arguments on Apple Silicon).
- Expose Space switch, Space create/destroy, and `moveWindowToSpace` primitives
  to the Haskell engine so `M-1..9` and `M-Shift-1..9` operate directly on native
  Spaces without animation.

### Pros
- Closest to native X11 xmonad ergonomics while remaining on native macOS Spaces
  (zero-animation switching, native `M-Shift-<n>`, Mission Control parity).

### Cons
- Requires weakening SIP and maintaining binary offsets/injections across macOS
  point releases.
- Significantly higher security, support, and installation burden; unsuitable as
  the default architecture for `xmonad-macos`.

---

## Option A as implemented

The mode is deliberately small in surface area and conservative in failure:

- **Runtime-loaded, read-only symbols.** The helper uses `dlopen`/`dlsym` for
  `CGSMainConnectionID`, `CGSCopyManagedDisplaySpaces` and
  `CGSCopySpacesForWindows`, and `_AXUIElementGetWindow`; nothing is linked.
  Only copy/read entry points are called. SIP stays enabled and no Dock
  injection or scripting addition is used. If any symbol is missing the
  helper reports `nativeSpaces: false` and virtual workspaces continue.
- **Exact identity.** `_AXUIElementGetWindow` maps each `AXUIElement` to the
  `CGWindowID` already present in the public `CGWindowList`. A window's Space
  membership comes from `CGSCopySpacesForWindows` (all-Spaces mask). This
  removes the same-PID/same-frame ambiguity that the public-only path has to
  reject conservatively.
- **One Space ID ↔ one workspace tag.** Spaces are numbered in display
  order, main display first, then Mission Control order, like Mission
  Control's Desktops and their `Ctrl+N` shortcuts: the main display's Spaces
  are workspaces `1..n` and the next display's start at `n+1`. The numbering
  is recomputed from every complete Space read, so a reorder or a new main
  display renumbers; Spaces beyond the configuration get a generated
  `_space_<id>` tag. Bindings ride in the bridge checkpoint. Checkpoints
  written before this scheme are migrated once: their bindings are ignored
  and the visible windows follow their Space to the new workspace.
- **Follow, do not hide.** On every snapshot the screen of a display shows the
  workspace bound to that display's current Space. Windows on other Spaces
  are retained in the model with their last state but are never parked,
  minimized, placed or focused: they are already invisible because of the
  native Space. Logical minimize (`XMonad.Layout.Minimize`) on the visible
  Space still uses the helper's park/minimize path, so its recovery journal
  keeps working.
- **Forward the switch.** A plan whose visible workspace is bound to another
  Space carries `activateSpace`. The helper resolves the Space's Mission
  Control index and posts Control-`1`…`9` at once with a private event source
  and explicit flags, so holding Option while tapping 1/2/3 neither delays nor
  contaminates the chord (measured: the switch lands ~0.25s after the stroke
  even with the system believing Option is held). A newer target replaces an
  older pending one, a failed chord is retried once after the physical
  modifiers clear, and the helper logs a clear failure if the Space still does
  not change (usually: Mission Control shortcuts are disabled). A pending
  request suppresses the follow for up to three seconds so the one-second scan
  does not undo the user's request before the animation completes. Keys
  pressed while the destination Space settles are held, not dropped, and are
  replayed to the engine right after the fresh snapshot.
- **Bridged moves.** `M-S-<n>`, screen shifts and `manageHook` shifts move the
  window to the target native Space through the WindowManagement bridge:
  `WindowManagement.framework` is loaded for the `WMClientWindowManager` XPC
  client, and an `SLSBridgedMoveWindowsToManagedSpaceOperation` (window list
  + Space ID) is submitted through `SLSWindowManagementFallbackBridge`. This
  is the same transaction path the Dock uses; SIP stays enabled (the direct
  `SLSMoveWindowsToManagedSpace` and `SLSSpaceSetCompatID` calls are
  silently blocked for ordinary processes on macOS 15 and later). The
  transaction is asynchronous and reports no status: the next scan confirms
  the new Space membership, and the engine's move deadline returns the
  window to its Space's workspace if the transaction never lands. Only user
  Spaces are targets; fullscreen Spaces are refused.
- **Uncertainty is not permission.** A failed Space read keeps the previous
  world; windows with a previously known Space are retained but not mutated
  until a read succeeds. The helper reports the mode unavailable only when the
  symbols are missing, no complete world has ever been read after a 2-second
  grace, or a working world has been unreadable for 30 seconds; then the engine
  uses virtual workspaces instead of freezing windows. A single failed
  generation never triggers that fallback.

### Limits

- A cross-Space move depends on the bridged WindowManagement transaction. If
  the classes or the framework disappear in a macOS update, the move never
  lands: `bridge.log` records the failure, the move deadline returns the
  window to its Space's workspace, and the window is never parked or hidden
  in between. Mission Control drag remains the manual fallback.
- A workspace bound to another display's Space, or a configured tag with no
  Space at all, cannot be shown on this display. The attempt is logged and the
  screen stays on the workspace of its current Space.
- Key forwarding needs the system's Mission Control shortcuts (the default
  Control-`1`…`9`) and only covers the first nine ordinary Spaces on a display.
  Spaces beyond nine, or disabled shortcuts, need native controls.
- Native Spaces are expected to be per display ("Displays have separate
  Spaces"). Mission Control's animation is not removed (Reduce Motion helps).
- Space IDs are session-scoped. Across a reboot the checkpoint bindings are
  dropped and re-established from the display order; layouts remain attached
  to their workspace tags.
- These are private Apple interfaces. A macOS release may remove them; the
  documented fallback is the public-API virtual-workspace path.

### macOS update recovery

Everything this mode touches is resolved at runtime (`dlopen`, `dlsym`,
Objective-C class lookup), so a macOS update degrades the mode instead of
breaking the install:

- broken **reads** report `nativeSpaces: false` and the session falls back
  to public-API virtual workspaces automatically;
- broken **moves** keep `M-S-<n>` safe: the move deadline returns the window
  after ~3s and `bridge.log` names the reason. Every class and symbol is
  resolved before any call is made, so a missing entry point degrades to a
  logged refusal, not a crash.

To repair after an update:

1. **Diagnose.**
   ```sh
   xmonadctl doctor 2>&1 | grep -E '"available"|movesAvailable|movesReason'
   xmonadctl log | grep -i "move"
   ```
   - `"available" : false` → the SkyLight **read** symbols moved.
   - `"movesAvailable" : false` → `WindowManagement.framework` or the
     bridged operation classes moved.
   - `"movesAvailable" : true` but moves still revert after ~3s → the
     transaction is silently rejected again (macOS tightened it).

2. **Find the new entry points on the updated OS before touching code.**
   The Objective-C classes are visible with a tiny harness
   (`objc_getClass` + `class_copyMethodList` after `dlopen`-ing SkyLight);
   yabai's issue #2788 / commit history is the reference for whatever
   replaces them. Keep the three invariants learned in this port:
   - `WindowManagement.framework` must be `dlopen`-ed **before** the
     fallback bridge is created — SkyLight resolves its client class by
     name only, and without the dlopen every operation silently no-ops
     against a nil client.
   - Never `unsafeBitCast` a Swift metatype (`AnyClass`) to a pointer:
     it compiles to a runtime `brk` trap. Resolve classes through the
     `dlsym`-ed raw `objc_getClass` (returns a plain pointer) and keep
     every Objective-C value an untyped pointer.
   - Do not reintroduce `SLSMoveWindowsToManagedSpace` or the Sonoma 14.5
     `SLSSpaceSetCompatID` + `SLSSetWindowListWorkspace` pair: both are
     silently rejected for ordinary processes with SIP enabled on macOS
     15 and later (error 1006, no movement).

3. **Update and rebuild.** Put the new names or signatures in
   `native/NativeSpaces.swift`, then:
   ```sh
   make check && make build && make install
   ```
   `make install` only relaunches the app if it was already running; after
   a crash loop start it manually with `open ~/Applications/XMonadMac.app`.

4. **Verify.**
   ```sh
   xmonadctl doctor   # movesAvailable: true, movesReason: null
   xmonadctl self-test
   ```
   Then `make ax-fixture`, focus the fixture window and press `M-S-2`: the
   window must physically move to the second Space with no new failure
   lines in `xmonadctl log`. While testing, confirm
   `~/Library/Logs/DiagnosticReports/` gains no new XMonadMac reports.

If the private interfaces are gone for good, switch the config to
`nativeSpaces = False` (public-API virtual workspaces) or `tilingOnly = True`
(Option B); both keep the session stable without code changes.

**Note:** The private entry points used are:

- `CGSMainConnectionID` (read)
- `CGSCopyManagedDisplaySpaces` (read)
- `CGSCopySpacesForWindows` (read)
- `SLSSpaceGetType` (read; the move preflight rejects non-user Spaces)
- `_AXUIElementGetWindow` (read, from HIServices)
- WindowManagement.framework's `WMClientWindowManager` (loaded with `dlopen`;
  the XPC client used for moves)
- `SLSWindowManagementFallbackBridge` and
  `SLSBridgedMoveWindowsToManagedSpaceOperation` (Objective-C classes in
  SkyLight, resolved with the raw `objc_getClass` and called with
  `objc_msgSend`)

Everything is resolved at runtime, never linked. SIP stays enabled and no
Dock injection or scripting addition is used.

---

## Option B as implemented

Both Option B paths stay strictly on public AX/CG/AppKit APIs. They are
separate modes and cannot be combined with each other or with `nativeSpaces`;

### Tiling-only Spaces mode

`tilingOnly = True` makes the active native Space the only workspace content:

- One workspace per display, remembered by display affinity. Visible windows
  are admitted to their display's workspace and tiled with the configured
  layout.
- **No WM-owned hiding.** A plan never contains a hide, the helper ignores a
  hide request in this mode, and configuring the mode restores any hides left
  by a previous virtual-workspace session. The recovery journal is therefore
  not used for Space switching.
- On every epoch change (a native Space switch or display wake) the
  `StackSet` is rebuilt strictly from the windows the active Space shows. Old
  Space windows disappear from the model instead of being parked; a window
  absent from the latest snapshot is dropped immediately, not kept for a
  grace, because there is no hidden workspace to preserve.
- Floating membership survives an epoch for windows that are still visible.
  Per-Space stack order, layout state and focus memory do **not**, because
  public APIs expose no Space ID (the Option B trade-off).
- `M-1..0`, `M-S-n`, screen moves and `doShift` cannot hide or move between
  Spaces; they are refused, logged to `bridge.log`, and the window returns to
  its display's workspace. Switch native Spaces with the trackpad, Mission
  Control or the system shortcuts.
- `Minimize` and other hiding layouts become no-ops: a window they omit stays
  where it was, visible, rather than being parked.
- No private symbols are loaded. The mode requires only the public helper.

```haskell
main = xmonad $ def { tilingOnly = True }
```

### Park-only hides (virtual workspaces)

`parkOnlyHides = True` keeps the default virtual workspaces but changes how a
hidden window is hidden. The helper parks it off-screen and **does not** set
`AXMinimized`; restoring it needs no Dock animation. The trade-off is the
documented corner sliver in Mission Control. Finder still minimizes because it
refuses position-only parking. The recovery journal is still written before
the park, so restart/recovery restores the window.

```haskell
main = xmonad $ def { parkOnlyHides = True }
```

`parkOnlyHides` cannot be combined with `tilingOnly` (which never hides) or
`nativeSpaces` (which only hides logical minimizes on the active Space); the
engine rejects the configuration with a clear error.

---
---

## Option C control plane as implemented

The project implements the policy/protocol side of Option C and deliberately
does **not** contain a SIP-disabling tool, a Dock injector, or a `yabai` call.
An external, separately-installed privileged backend owns those operations.
The signed helper only talks to it over a user-owned Unix socket:

```
~/Library/Application Support/XMonadMac/spaces-control.sock
```

Enable the mode with:

```haskell
main = xmonad $ def { fullSpaces = True }
```

`fullSpaces` reuses the read-only Space/window identity from Option A to bind
Space IDs to workspaces and follow active Spaces. It differs in what happens
when a plan asks for a control action:

- **Switch** (`activateSpace`): the helper sends `switch` to the backend
  instead of forwarding Control-`1`…`9`. A backend can switch without the
  Mission Control animation.
- **Move a window across Spaces**: in every other mode a shift to a workspace
  bound to another Space is reverted. In `fullSpaces` the plan carries
  `moveWindows` with the target Space, the helper resolves the session handle
  to its `CGWindowID` and asks the backend to move it. The policy keeps the
  window out of placement/hide while the request is outstanding; a failed
  request is reverted after three seconds with a log entry.
- **Create/destroy**: `XMonad.MacOS.createSpace` and
  `XMonad.MacOS.destroyCurrentSpace` queue helper commands. The backend
  creates a Space on the focused display or destroys the Space bound to the
  current workspace. The next snapshot shows the new world.

### Backend contract

One JSON object per line on each connection; the backend replies with one
line and closes:

```json
{"op":"ping"}
{"op":"switch","display":2,"space":901}
{"op":"create","display":2}
{"op":"destroy","space":901}
{"op":"moveWindow","window":41749,"space":901}
```

```json
{"ok":true}
{"ok":true,"space":902}
{"ok":false,"error":"operation not permitted"}
```

The helper never executes a command from the backend, never sends window
titles, and only sends numeric display/Space/window identifiers. The socket
lives in the app's owner-only support directory. The backend is a separate
trust domain: it runs after the user has made the SIP/injection decision, and
this repository neither performs nor verifies that decision.

If the backend is missing or `ping` fails at startup, the helper **holds every
engine plan** (no tiling, placement or focus change) while it retries, then
pauses with a status naming the socket. This matters because applying a plan
and then pausing would leave the user on a re-tiled, re-focused window even
though the mode never started. If the read-only Space world fails after a
working backend session, `fullSpaces` stops instead of silently reverting to
virtual workspaces. A backend failure during an individual switch/move is
logged; a move is reverted after its deadline. `fullSpaces` cannot be combined
with
`tilingOnly` or `parkOnlyHides`.

### Limits

- The backend is not shipped. Without it the mode is unavailable by design.
- Space creation/deletion and animation-free switching depend on private
  Apple interfaces and a privileged backend; a macOS update can break them.
- Windows moved by the backend remain session handles; policy learns the new
  Space on the next snapshot.
- There is no title or arbitrary command channel to the backend.

---
---

## Summary Comparison

| Capability | Option A (CGS/SLS + WM Bridge) | Option B (Public API / Tiling-Only) | Option C (SIP-Off + Dock Injection) |
|---|---|---|---|
| SIP enabled | Yes | Yes | No |
| Instant window restore on Space switch | Yes | Yes (tiling-only) / Partial | Yes |
| Per-Space layout memory | Yes | No | Yes |
| Zero Space-switch animation | No (Reduce Motion helps) | No | Yes |
| `M-Shift-<n>` across native Spaces | Yes (WM bridge) | No | Yes |
| Eliminates cross-Space frame ambiguity | Yes | Partial (focused peer only) | Yes |
| macOS upgrade resilience | Medium | High | Low |

Options A and B are implemented as opt-in modes and are default off. Option A
(`nativeSpaces = True`) needs read-only private symbols for Space identity
plus the bridged WindowManagement transaction for moves; Option B
(`tilingOnly = True` or `parkOnlyHides = True`) stays on public APIs. Option C
(`fullSpaces = True`) implements the control-plane client for an external
privileged backend; it does not itself disable SIP, inject into Dock, or ship
the backend.
