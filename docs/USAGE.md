# Usage

## Config

The config is searched in this order: an explicit path, `$XMONAD_CONFIG`,
`~/.xmonad/xmonad.hs`, `~/.config/xmonad-mac/xmonad.hs`; a `lib/` next to it
is staged with it. `make build` follows the same order, falling back to
`example/xmonad.hs`. After editing: `xmonad --recompile`, then `xmonad
--restart`.

Mosaic uses a multiplier, unlike Tall's additive delta: `mosaic (103/100)
[1,1,1]` grows the focused weight by 3% on Expand; `M-C-m` equalizes the
shares again.

## Keys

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

Drag sets `W.float`; across displays the window joins the workspace visible
there.

Keys match physical key positions, so switching input sources (ABC, Japanese)
does not remap bindings, and Caps Lock and Fn do not affect matching. On a JIS
keyboard the punctuation keys sit on different keycodes than the ANSI table
used here; letter, digit and arrow bindings are unaffected.

Dialogs (`AXDialog` / `AXFloatingWindow`) float at the app's size; sheets and
popovers are unmanaged. An accessory (`LSUIElement`) app's window floats.

A window whose writes succeed but whose frame never reaches the tile is
fixed-size (Tailscale's status window, other SwiftUI apps); after three
refused writes the policy floats it.

Dialogs and accessory panels are overlays in front of the tiling, lifted by
activating their owner when covered. Mark more with `alwaysOnTop`:

```haskell
, alwaysOnTop = bundleId =? "com.apple.systempreferences"
```

Borders are click-through overlays (`borderWidth`, `focusedBorderColor`,
`normalBorderColor`; 0 turns them off). `focusFollowsMouse` is on by default.

## Native Spaces (opt-in)

`nativeSpaces = True` maps workspaces one-to-one onto native Mission Control
Spaces:

```haskell
main = xmonad $ def { nativeSpaces = True }
```

The menu bar's **Workspaces** submenu picks the style (*Virtual workspaces*,
*macOS Spaces*, *As in xmonad.hs*) and takes effect at once by pausing and
resuming the session.

The helper reports each display's Spaces and each window's Space read-only.
Spaces are numbered like Mission Control's Desktops, main display first. Each
display shows the workspace bound to its active Space; windows on another
Space are retained, never parked or minimized.

`M-1`…`M-9` forwards the system's Mission Control shortcut (Control-`1`…`9`)
as a real chord from a private event source, immediately; a later target
replaces an earlier pending one, and a failed chord is retried once after the
modifier clears. The path needs those shortcuts enabled and covers the first
nine ordinary Spaces. Space reading is read-only, but cross-Space moves are
not: `M-S-n` and `doShift` move the window through the WindowManagement
bridge. A move that never lands is reverted to the source workspace after a
three-second deadline, with a log entry; if the bridge is unavailable the
same fallback applies.

### Public tiling-only Spaces (Option B)

`tilingOnly = True` tiles the visible windows of the active Space with one
workspace per display:

```haskell
main = xmonad $ def { tilingOnly = True }
```

Nothing is parked or minimized, so switching has no restore animation. On
every switch or wake the window set is rebuilt from what the Space shows;
old-Space windows are dropped. Floating membership survives; stack order,
layout state and focus memory do not. `M-1..0`, `M-S-n`, screen moves and
`doShift` are refused and logged; hiding layouts become no-ops.

### Park-only hides

`parkOnlyHides = True` parks hidden windows without `AXMinimized`, skipping
the Dock animation on restore:

```haskell
main = xmonad $ def { parkOnlyHides = True }
```

Mission Control may still show a corner sliver, and Finder still minimizes.
This mode cannot combine with `tilingOnly` or `nativeSpaces`.

### Full Spaces control (Option C control plane)

`fullSpaces = True` switches, creates, destroys and moves Spaces through an
external privileged backend:

```haskell
main = xmonad $ def { fullSpaces = True }
```

The helper connects to `~/Library/Application
Support/XMonadMac/spaces-control.sock` and sends
`ping`/`switch`/`create`/`destroy`/`moveWindow`; you install the backend, and
this project ships no SIP tool, injector or yabai call. With a missing socket
or failed `ping`, plans are held and the helper pauses with the path. With a
working backend: `M-1..9` switches instantly, `M-S-n` moves the focused
window, and `createSpace` / `destroyCurrentSpace` (`XMonad.MacOS`) queue
backend commands:

```haskell
import XMonad.MacOS (createSpace, destroyCurrentSpace)
  `additionalKeysP`
    [ ("M-C-n", createSpace)
    , ("M-C-d", destroyCurrentSpace) ]
```

The backend protocol is in [Protocol](PROTOCOL.md#external-spaces-backend).
`fullSpaces` cannot combine with `tilingOnly` or `parkOnlyHides`.

## Displays and focus

One virtual workspace per display by default. Screen 0 is the macOS main
display; later screens follow the physical arrangement, left to right then top
to bottom, so `M-w`/`M-e`/`M-r` match where the displays sit. A replug with
the same display ID reclaims its workspace. Geometry is in points, so Retina
and mixed-scaling displays tile the same way. With `nativeSpaces = True`, the
active Space selects the workspace instead.

## Menu and status

Menu bar: `[2] 1 3 - Tall`. Settings can swallow macOS window shortcuts while
tiling (nothing is written to System Settings), log key events, and delete old
logs. `xmonad status` is JSON for an external bar. **Restart XMonadMac** (or
`xmonad relaunch`) quits, restoring its windows, and starts again in the same
mode. `bridge.log` rotates at 5 MB, and logs older than 7 days are removed by
default.

## Paths

| Path | |
|---|---|
| `/Applications` or `~/Applications/XMonadMac.app` | Helper |
| `~/.local/bin/xmonad` | Control command (also `xmonadctl`) |
| `~/Library/Application Support/XMonadMac/` | Engine, `build-kit`, `recovery.json`, `session.json` |
| `~/Library/Logs/XMonadMac/bridge.log` | Log, with kept `bridge-*.log` |

`./scripts/signing-identity.sh` keeps the Accessibility grant across rebuilds.
`xmonad recover` restores WM-hidden windows after a crash; `--report` prints
counts and the quarantine path, never titles.
`./scripts/make-upstream-fork.sh` grafts this tree under `macos/` onto xmonad
at `a9a8b5c1`.
