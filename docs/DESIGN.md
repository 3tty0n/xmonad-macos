# Design

```text
xmonad.hs → Haskell engine ⇄ NDJSON ⇄ signed Swift helper → macOS windows
```

- **Haskell:** `StackSet`, layouts, messages, hooks and configuration.
- **Swift:** public AX, AppKit and event taps; AX mutations run on a serial
  queue, never on the event-tap thread.
- No XQuartz, X11 proxy, Dock injection or SIP changes; the opt-in
  `nativeSpaces` mode adds runtime-loaded SkyLight symbols: Space identity
  and membership are read read-only, cross-Space moves go through a
  WindowManagement bridge ([SPACES.md](SPACES.md), authoritative for the
  Spaces modes).

## Windows and workspaces

`Window` is a per-session handle, not an XID or CGWindowID. Workspaces are
xmonad tags, not macOS Spaces, by default; hidden windows are parked
off-screen and then minimized. `Full` hides nothing, and native full-screen
suspends tiling.

### Native Spaces (opt-in)

`nativeSpaces = True` binds each Space ID to a workspace tag and shows it on
the display whose Space is active. Windows on an inactive Space are retained,
never parked or minimized; a plan that asks for another Space carries
`activateSpace`.

### Public tiling-only and park-only modes

`tilingOnly = True` keeps one workspace per display with no WM-owned hiding
and rebuilds from the active Space's windows on every epoch change.
`parkOnlyHides = True` parks hides without `AXMinimized`, trading a Mission
Control corner sliver for an instant restore. Neither combines with the other
or with `nativeSpaces`. `fullSpaces = True` is the Option C control plane: an
external privileged backend over a Unix socket does the switching and moving.

A mod-drag floats on motion, as upstream does; a mod-click that never moves
only focuses. Dialogs and panels are overlays in front of the tiling. Epoch
rebuilds carry stacks, layouts and floats for surviving windows.

## Safety and recovery

Plans require matching generation and epoch, and focus requests carry action
IDs and deadlines. Hides are journaled before mutation; recovery restores only
WM-owned hides, `recovery.json` is versioned, and a corrupt file is copied
aside with the helper starting paused. A repeatedly timing-out app enters a
bounded cooldown (2s doubling to 30s), its windows retained but never
actionable.

## Recompile

The engine lives outside the signed app. `xmonad --recompile` builds against
the installed `build-kit` and swaps the engine only after validation; a failed
compile leaves the old engine running.
