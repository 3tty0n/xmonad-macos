# Design

```text
xmonad.hs → Haskell engine ⇄ NDJSON ⇄ signed Swift helper → macOS windows
```

- **Haskell:** `StackSet`, layouts, messages, hooks and configuration.
- **Swift:** public AX, AppKit and event taps. AX mutations run on a serial
  queue, never on the event-tap thread.
- No XQuartz, X11 proxy, Dock injection or SIP changes. The default helper
  uses public AX/AppKit/CG APIs only. An opt-in `nativeSpaces` mode loads
  three read-only SkyLight symbols at runtime (see [SPACES.md](SPACES.md));
  it is off by default and falls back to virtual workspaces when unavailable.

## Windows and workspaces

`Window` is a per-session handle, not an XID or CGWindowID. Window identity
uses AX elements and public fingerprints; process identity includes launch time.
Admission uses AX roles/capabilities and conservative public PID/frame matching.
Chrome's missing CG metadata and Emacs's AX roles have explicit handling.

Workspaces are **xmonad tags, not macOS Spaces** by default. Hidden windows
are parked off-screen and then minimized, so the window server stops painting
their parked corner into the current Space and Mission Control does not render
them; apps that refuse that (Finder) are only minimized. `Full` hides
nothing. Dialogs and windows of accessory (`LSUIElement`) apps float; sheets,
popovers, hidden apps and user-minimized windows are left alone. Native
full-screen suspends tiling.

### Native Spaces (opt-in)

With `nativeSpaces = True` the helper additionally reports, read-only, the
Mission Control Spaces of each display and the Space of each window. Policy
binds each Space ID to a workspace tag in display order (main display first), then Mission
Control order, so workspace 1 is the main display's first Space, and shows the bound workspace on the display
whose Space is active. A window on an inactive Space is retained
but never parked, minimized, placed or focused: switching a native Space only
changes which workspace is on screen, so there is no restore animation. A plan
that asks for a Space the display is not showing carries `activateSpace`; the
helper forwards Control-`1`…`9` because read-only CGS cannot select a Space.
`M-S-<n>` cannot move a window across native Spaces and is corrected and
logged. The mode uses runtime-loaded private read-only symbols; if they are
missing, the helper says so and virtual workspaces continue. See
[SPACES.md](SPACES.md).

### Public tiling-only and park-only modes

`tilingOnly = True` needs no private symbol: one workspace per display,
visible windows tiled, no WM-owned hiding, and an epoch rebuild strictly from
the active Space's windows. Old-Space windows are dropped rather than parked;
workspace views/shifts are refused and logged; per-Space layouts are not
remembered because public APIs expose no Space ID. `parkOnlyHides = True`
keeps virtual workspaces but parks hidden windows without `AXMinimized`, so
restoring them skips the Dock animation at the cost of a Mission Control
corner sliver. The two modes are mutually exclusive and cannot be combined
with `nativeSpaces`; see [SPACES.md](SPACES.md).

`fullSpaces = True` is the Option C control plane. It reuses the read-only
Space identity for bindings and following, but sends switch/create/destroy/
cross-Space-move requests to an external privileged backend over a Unix
socket. This repository does not disable SIP, inject into Dock, call yabai, or
ship that backend; the mode pauses with a clear status when the backend is
absent, and stops rather than silently falling back if the Space world fails.
Cross-Space moves are requested per plan and reverted after three seconds if
the backend does not confirm them.

A mod-drag floats a window the way upstream does, on motion: a mod-click
that never moves only focuses, so a full-screen window is not left behind
as a full-screen float that a checkpoint would restore forever.

Those dialogs and panels are **overlays**: they stay in front of the tiling.
One is classified from its AX subrole or accessory app, or marked by the
config's `alwaysOnTop` query. A newly shown overlay is brought forward by a
focus request. An overlay behind another application's windows cannot be
reordered past them by AX raising alone — the frontmost app's windows sit
above every other app's — so the helper activates its owner to lift it, only
on the display the focused window is on, cooled down per window, and never
against another overlay. Older engines omit the overlay list and nothing is
lifted.

Epoch rebuilds carry workspace stacks, layouts, current workspace and floats
for surviving windows. Failed AX eligibility reads retain the last known state.
A window absent from a snapshot keeps its membership for a bounded grace but is
kept out of every plan while unconfirmed, so a transient observation gap cannot
move it to another workspace. A window whose process start time cannot be read
is still tiled when its AX attributes are readable and the process instance
matches. Repeated writes to a size an app clamps back off exponentially.

## Safety and recovery

- Plans require matching generation and epoch.
- Explicit focus requests have action IDs and deadlines. User takeover cancels
  retries; ordinary scans do not activate apps.
- Hides are journaled **before** mutation. Recovery restores only WM-owned
  hides, not user-minimized windows; it is not a full geometry rollback.
- `recovery.json` uses a versioned envelope. A legacy bare array is migrated;
  an unreadable or unknown-version file is preserved (corrupt files are copied
  to `recovery.corrupt-*.json`) and the helper starts paused instead of hiding
  a window without a durable restore path. `xmonad recover --report` prints
  counts and the quarantine path without titles.
- An app that repeatedly times out enters a bounded scan cooldown (2s doubling
  to 30s). Its known windows stay in the snapshot with their last observed
  state but are never actionable, so one hung app cannot drop another app's
  workspace or make every scan pay its timeout.
- `session.json` restores workspace/float state after helper restart using
  public fingerprints. Ambiguous matches remain unresolved.
- A paused helper that cannot finish restoring within 8s exits with the journal
  intact; the next launch recovers. It does not remain alive but wedged.
- Emergency stop and recovery do not depend on the Haskell engine.

## Recompile

The engine lives outside the signed app. `xmonad --recompile` builds against
the installed `build-kit` and replaces the engine only after validation.
A failed compile leaves the old engine running. `xmonad autostart on` registers
the signed app with launchd.
