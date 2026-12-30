# macOS Mission Control (Spaces) coexistence

Options for using `xmonad-macos` alongside native Mission Control Spaces. A, B
and the Option C control plane are implemented as opt-in modes; the default
stays the public-API virtual-workspace behavior of [DESIGN.md](DESIGN.md).
Enable one in `xmonad.hs` and rebuild:

```haskell
main = xmonad $ def { nativeSpaces = True }
```

## Background

Public APIs cannot enumerate Spaces, give a Space ID, map a window to its
Space, switch without animation, or move a window between Spaces; combining
logical tags with native Spaces costs a Dock restore animation and leaves
same-PID/same-frame windows across Spaces indistinguishable.

## Option A: private CGS/SLS (read-only reads, bridged moves), SIP enabled

Read Space identity and membership through `_AXUIElementGetWindow`,
`CGSCopyManagedDisplaySpaces` and `CGSCopySpacesForWindows`, and bind one
Space to one workspace. Cross-Space moves use the WindowManagement bridge
below; reading stays read-only. Instant restore, per-Space memory and exact
identity follow; the cost is private interfaces. **Implemented opt-in; see
below.**

## Option B: public APIs only, SIP enabled

Tiling-only mode (one workspace per display, rebuilt from the active Space's
windows, no hiding), or faster restores for logical workspaces. Fully public,
but without Space IDs, so no per-Space layout memory.

## Option C: full Spaces control (SIP off, Dock injection)

A privileged scripting addition in `Dock.app` exposes switch, create/destroy
and `moveWindowToSpace`, closest to X11 ergonomics, at the cost of weakened
SIP and maintained offsets. **Implemented as a client/control plane only.**

## Option A as implemented

Runtime-loaded symbols (a missing read symbol falls back to virtual
workspaces; a missing move bridge degrades only cross-Space moves);
exact `(CGWindowID, SpaceID)` identity; one Space per workspace
tag, numbered like Mission Control's Desktops; the screen follows its
display's active Space while other Spaces' windows are retained;
`activateSpace` forwards Control-`1`…`9`; `M-S-<n>` moves through the bridged
WindowManagement transaction the Dock uses, with a three-second deadline; a
failed read keeps the previous world.

### Limits

Moves depend on the bridged transaction (Mission Control drag is the
fallback); a workspace bound to another display's Space cannot be shown here;
key forwarding covers the first nine ordinary Spaces; Space IDs are
session-scoped; a macOS release may remove the interfaces, falling back to
virtual workspaces.

### macOS update recovery

Everything resolves at runtime, so an update degrades the mode instead of
breaking the install. To repair:

1. **Diagnose.**
   ```sh
   xmonadctl doctor 2>&1 | grep -E '"available"|movesAvailable|movesReason'
   xmonadctl log | grep -i "move"
   ```
   - `"available" : false` means the read symbols moved;
     `"movesAvailable" : false` means the WindowManagement classes moved;
     moves still reverting after ~3s mean the transaction is rejected
     again.

2. **Find the new entry points** (`objc_getClass` + `class_copyMethodList`;
   yabai's issue #2788 is the reference), keeping the invariants: `dlopen`
   WindowManagement before the bridge, never `unsafeBitCast` a Swift
   metatype, and avoid the silently rejected `SLSMoveWindowsToManagedSpace`
   / `SLSSpaceSetCompatID` pair.

3. **Update and rebuild.**
   ```sh
   make check && make build && make install
   ```

4. **Verify.**
   ```sh
   xmonadctl doctor   # movesAvailable: true, movesReason: null
   xmonadctl self-test
   ```
   Then `make ax-fixture`, focus the fixture and press `M-S-2`: the window
   must physically move, with no new failures.

If the interfaces are gone for good, use `nativeSpaces = False` or `tilingOnly
= True`; both keep the session stable without code changes. The private entry
points are `CGSMainConnectionID`, `CGSCopyManagedDisplaySpaces`,
`CGSCopySpacesForWindows`, `SLSSpaceGetType`, `_AXUIElementGetWindow`,
`WMClientWindowManager`, `SLSWindowManagementFallbackBridge` and
`SLSBridgedMoveWindowsToManagedSpaceOperation`; all are resolved at runtime.

## Option B as implemented

Both paths stay on public APIs and neither combines with the other or with
`nativeSpaces`.

### Tiling-only Spaces mode

`tilingOnly = True` makes the active native Space the only workspace content:
one workspace per display; no WM-owned hiding; every epoch change rebuilds the
`StackSet` from the windows the active Space shows; floating membership
survives an epoch, but per-Space stack order, layout state and focus memory do
not; `M-1..0`, `M-S-n`, screen moves and `doShift` are refused and logged;
hiding layouts become no-ops.

```haskell
main = xmonad $ def { tilingOnly = True }
```

### Park-only hides (virtual workspaces)

`parkOnlyHides = True` parks a hidden window off-screen without `AXMinimized`,
so restoring it needs no Dock animation; the trade-off is a Mission Control
corner sliver. Finder still minimizes, and the journal is written before the
park.

```haskell
main = xmonad $ def { parkOnlyHides = True }
```

## Option C control plane as implemented

The project implements the policy and protocol side of Option C and contains
no SIP-disabling tool, Dock injector or `yabai` call. An external privileged
backend owns those operations, and the signed helper talks to it over a
user-owned Unix socket:

```
~/Library/Application Support/XMonadMac/spaces-control.sock
```

```haskell
main = xmonad $ def { fullSpaces = True }
```

`fullSpaces` reuses Option A's identity for bindings and following;
`activateSpace` sends `switch` to the backend instead of forwarding a
shortcut; cross-Space shifts carry `moveWindows`, reverted after three seconds
on failure; `createSpace` / `destroyCurrentSpace` queue backend commands.

### Backend contract

One JSON object per line on each connection; the backend replies with one line and
closes:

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

### Limits

The backend is not shipped, so without it the mode is unavailable by design;
switching and creation depend on private interfaces and the backend, which an
update can break; the socket carries no titles or arbitrary commands.

## Summary comparison

| Capability | Option A (CGS/SLS + WM Bridge) | Option B (Public API / Tiling-Only) | Option C (SIP-Off + Dock Injection) |
|---|---|---|---|
| SIP enabled | Yes | Yes | No |
| Instant window restore on Space switch | Yes | Yes (tiling-only) / Partial | Yes |
| Per-Space layout memory | Yes | No | Yes |
| Zero Space-switch animation | No (Reduce Motion helps) | No | Yes |
| `M-Shift-<n>` across native Spaces | Yes (WM bridge) | No | Yes |
| Eliminates cross-Space frame ambiguity | Yes | Partial (focused peer only) | Yes |
| macOS upgrade resilience | Medium | High | Low |

Options A and B are opt-in and default off. Option A needs read-only private
symbols plus the bridged move transaction; Option B stays on public APIs;
Option C is the control-plane client for an external backend.
