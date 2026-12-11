# Usage

## Config

Search order: explicit path, `$XMONAD_CONFIG`, `~/.xmonad/xmonad.hs`,
`~/.config/xmonad-mac/xmonad.hs`. A `lib/` next to the config is staged with
it. `make build` uses this search order, falling back to `example/xmonad.hs`.
Override with `make build CONFIG=<path>`; tests and packaging use the example.

After editing: `xmonad --recompile`, then `xmonad --restart`. Install a matching
helper with `make build && make install` when native code or the protocol changes.

Mosaic uses a **multiplier**, unlike Tall's additive resize delta:
`mosaic (103/100) [1,1,1]` grows the focused weight by 3% on Expand.
The example's `logHook` sets `SetMosaicResizeFactor (103/100)` and sends
`RepairMosaicWeights`: each workspace's Mosaic shares are equalized once to
repair old saved weights. Completion persists across restart; subsequent
resizing is preserved. Workspace membership, stack order, floats and surrounding
layout settings are unchanged. `M-C-m` explicitly equalizes Mosaic shares again.

## Keys

`M` is Option (`mod1Mask`), `S` is Shift, `C` is Control; `mod4Mask` is Command.
Bindings use physical US keys, not layout-dependent text keysyms.
The table includes example-config additions.

| Key | Action |
|---|---|
| `M-j` / `M-k` / `M-Tab` | Focus next / previous / next |
| `M-m` | Focus master |
| `M-S-j` / `M-S-k` | Swap in the stack |
| `M-←` / `M-→` / `M-↑` / `M-↓` | Focus the window in that direction |
| `M-S-←` / `M-S-→` / `M-S-↑` / `M-S-↓` | Move the window in that direction |
| `M-Return` / `M-S-Return` | Swap with master / launch terminal |
| `M-h` / `M-l` | Shrink / expand master |
| `M-C-m` | Equalize Mosaic shares (other layouts unchanged) |
| `M-,` / `M-.` | More / fewer masters |
| `M-Space` / `M-S-Space` | Next layout / reset |
| `M-1…9`, `M-0` | View that **virtual** workspace; in `nativeSpaces` mode, forward the native Space shortcut |
| `M-S-1…9`, `M-S-0` | Move focused window there; not possible across native Spaces |
| `M-w` / `M-e` | Focus screen 0 / 1 |
| `M-r` | Reflect layout (overrides default screen-2 focus) |
| `M-S-w` / `M-S-e` / `M-S-r` | Send to that screen's workspace |
| `M-f` / `M-t` | Toggle float |
| `M-C-Space` | Switch between the tiled and floating layer |
| `M-S-c` | Close (never force-quit) |
| `M-q` / `M-S-q` | Recompile / quit |
| `M-S-p` | Pause and restore hidden windows |
| `M` + left / right drag | Float and move / resize |
| `Ctrl-Opt-Cmd-Esc` | Emergency stop |

Drag sets `W.float`. Across displays, the window joins the workspace visible
there. Override with `mouseBindings` / `additionalMouseBindings`
(`MouseMove`, `MouseResize`, `MouseRaise`). Mask 0 is rejected.

Dialogs (`AXDialog` / `AXFloatingWindow`) float at the app's size. Sheets
and popovers are unmanaged. A window of an accessory (`LSUIElement`) app is
managed while the app owns it: it floats, and a newly shown one is brought
forward because such an app has no Dock icon or ordinary activation path. This
covers Box Drive's integration panel, which is a fixed-size standard window.

A standard window whose AX writes succeed but whose frame never reaches the
tile is fixed-size (Tailscale's status window and other SwiftUI apps). Tiled
it sits at its own size, overlapping its neighbors, so the workspace looks
untiled. After three refused writes for the same tile the policy floats it at
the frame it keeps: the rest of the workspace tiles cleanly and the window is
draggable like any float. `M-f` / `M-t` re-tile it by hand; it floats again
until the app accepts a resize.

Dialogs and accessory panels are **overlays**: they stay in front of the
tiling. An overlay another application covers is lifted by activating its
owner — macOS cannot reorder windows across applications by raising alone —
on the display you are working on, cooled down per window. Mark more windows
with the `alwaysOnTop` query; a matched window floats at admission and stays
in front the same way:

```haskell
, alwaysOnTop = bundleId =? "com.apple.systempreferences"
```

Borders: `borderWidth`, `focusedBorderColor`, `normalBorderColor` (0 turns
them off). They are click-through overlays. `focusFollowsMouse` is on by
default. `XMonad.Actions.UpdatePointer`'s `updatePointer` in the `logHook`
moves the pointer to the focused window; the helper skips it when the pointer
is already there or a mod-drag is in progress.

## Native Spaces (opt-in)

`nativeSpaces = True` turns the default virtual workspaces into a one-to-one
mapping with native Mission Control Spaces:

```haskell
main = xmonad $ def { nativeSpaces = True }
```

The menu bar's **Workspaces** submenu picks the style without editing the
config: *Virtual workspaces (XMonadMac)*, *macOS Spaces*, or *As in
xmonad.hs*. The choice overrides `nativeSpaces` (and clears `tilingOnly`, or
`fullSpaces` for the virtual style), survives relaunches, and takes effect at
once: the session pauses, which restores every window XMonadMac hid, and
resumes on the chosen style.

The helper reads each display's Spaces and each window's Space read-only and
reports them with the snapshot. Spaces are numbered like Mission Control's
Desktops: the main display's Spaces are workspaces 1..n in Mission Control
order, and the next display's start at n+1 (two Spaces on the main display
put the other display's first Space on workspace 3). The numbering follows
every change of arrangement or main display. Each display shows the workspace
bound to its active Space. Windows
on another Space are retained but never parked or minimized, so switching a
Space has no restore animation. Per-Space layout, stack and focus are the
workspace state you already use; the checkpoint carries the bindings.

`M-1`…`M-9` on the visible display asks the helper to forward the system's
Mission Control shortcut (Control-`1`…`9` by default). The helper posts a real
Control chord from a private event source immediately — holding Option while
tapping 1/2/3 is fine — and a later target replaces an earlier pending one, so
rapid taps follow your last press. That path needs those shortcuts enabled and
covers the first nine ordinary Spaces. If the switch does not happen, it is
retried once after the modifier is released and `bridge.log` says so; the view
returns to the active Space after about three seconds.

Read-only mode cannot move a window between native Spaces, so `M-S-n`,
`doShift` and similar moves are undone on the next snapshot (with a log
entry); drag the window in Mission Control instead. Modes, fullscreen Spaces
and Mission Control's animation are macOS's; the mode expects "Displays have
separate Spaces". If the read-only symbols are missing after an OS update,
the helper reports that and virtual workspaces continue. See
[Spaces design](SPACES.md).

`xmonad status` and `xmonad doctor` include the Space world and availability;
`--diagnose` prints them directly.

### Public tiling-only Spaces (Option B)

If you use native Spaces but do not want private APIs, `tilingOnly = True`
tiles the visible windows of the active Space with one workspace per display:

```haskell
main = xmonad $ def { tilingOnly = True }
```

No window is parked or minimized for a plan, so switching a native Space has
no restore animation and the recovery journal is not used for Space switching.
On every Space switch or display wake the window set is rebuilt from the
windows that Space currently shows; old-Space windows are dropped rather than
hidden. Floating membership survives for windows that remain visible, but
stack order, layout state and per-Space focus memory do not, because public
APIs expose no Space ID. `M-1..0`, `M-S-n`, screen moves and `doShift` cannot
switch or move between Spaces: the attempt is logged and the window stays on
its display's workspace. Minimize/hiding layouts become no-ops. Use the
trackpad, Mission Control or the system's Space shortcuts.

### Park-only hides

`parkOnlyHides = True` keeps virtual workspaces but parks hidden windows
without `AXMinimized`, so bringing them back skips the Dock animation:

```haskell
main = xmonad $ def { parkOnlyHides = True }
```

Mission Control may still render a corner sliver of a parked window, and
Finder is still minimized because it refuses position-only parking. The
recovery journal is written before the park. This mode cannot be combined with
`tilingOnly` or `nativeSpaces`; the engine rejects that configuration.

### Full Spaces control (Option C control plane)

`fullSpaces = True` enables instant Space switching, Space creation/deletion
and cross-Space window moves through an **external** privileged backend:

```haskell
main = xmonad $ def { fullSpaces = True }
```

The helper listens to no socket; it **connects** to
`~/Library/Application Support/XMonadMac/spaces-control.sock` and sends
`ping`/`switch`/`create`/`destroy`/`moveWindow` requests. The backend is
installed and managed by you; this project does not disable SIP, inject into
Dock.app, call yabai, or ship that backend. If the socket is missing or `ping`
fails, plans are held (no tiling or focus change) while the helper retries;
it then pauses with the path in `bridge.log` and the menu status.

With a working backend:

- `M-1..9` switches the native Space instantly instead of forwarding a
  Mission Control shortcut.
- `M-S-n` moves the focused window to the Space bound to the target workspace.
  If the backend fails, the window returns after three seconds and the failure
  is logged.
- Workspace views and bindings behave as in `nativeSpaces`; per-Space layouts
  are remembered.
- `createSpace` and `destroyCurrentSpace` are exported from `XMonad.MacOS` for
  custom keys:

```haskell
import XMonad.MacOS (createSpace, destroyCurrentSpace)
  `additionalKeysP`
    [ ("M-C-n", createSpace)
    , ("M-C-d", destroyCurrentSpace) ]
```

The next snapshot reflects a created/destroyed Space. `fullSpaces` cannot be
combined with `tilingOnly` or `parkOnlyHides`. The backend protocol is in
[Protocol](PROTOCOL.md#external-spaces-backend); it receives only numeric
display/Space/window identifiers.

## Displays and focus

One virtual workspace per display by default. Screen 0 is the macOS main
display (the one with the Dock and menu bar); screens after it are numbered in
the physical arrangement, left to right then top to bottom, so `M-w`/`M-e`/`M-r`
follow where the displays actually sit rather than the window server's display
ids. A replug with the same display ID reclaims its workspace. With
`nativeSpaces = True`, the active Space of each display selects its workspace
instead; bindings follow the Space ID.

## Menu and status

Menu bar: `[2] 1 3 - Tall`. Settings can swallow macOS window shortcuts
while tiling (nothing is written to System Settings), log key events, and
delete old logs. `xmonad status` is JSON for an external bar.

**Restart XMonadMac** (or `xmonad relaunch`) quits the app, restoring its
windows, and starts it again in the same mode.

`bridge.log` is kept as `bridge-<date>-<time>.log` once it passes 5 MB. With
**Delete logs older than 7 days** on, which is the default, kept logs past
that age are removed.

For custom bars, `Hooks.StatusBar` supports `statusBarFile`, `statusBarSpawn`,
`statusBarPipe` and `macMenuBarPP` through `withSB`. Output updates when text
changes. `ppTitle` uses AXTitle; `ppOutput` defaults to stderr because stdout
is reserved for the protocol.

## Paths

| Path | |
|---|---|
| `/Applications` or `~/Applications/XMonadMac.app` | Helper |
| `~/.local/bin/xmonad` | Control command (also `xmonadctl`) |
| `~/Library/Application Support/XMonadMac/` | Engine, `build-kit`, `recovery.json`, `session.json` |
| `~/Library/Logs/XMonadMac/bridge.log` | Log, with kept `bridge-*.log` |

`./scripts/signing-identity.sh` makes the Accessibility grant survive
rebuilds. `xmonad recover` restores WM-hidden windows after a crash.
Ambiguous records are kept, not guessed: an entry is removed only when its
process instance positively ended (no such PID, or the PID was reused), while
an app that is alive but unreadable keeps its entry for a later run.
`xmonad recover --report` prints the journal format, entry count, any load
error and the quarantine path, but never window titles.

`./scripts/make-upstream-fork.sh` grafts this tree under `macos/` onto
xmonad at `a9a8b5c1`.
