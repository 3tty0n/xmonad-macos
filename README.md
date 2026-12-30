# XMonadMac

<div align="center">
<img src="./native/icon.svg" width="350" alt="XMonadMac Icon">
</div>

[XMonad](https://xmonad.org/)'s policy core, ported to macOS. Your `xmonad.hs` is compiled as real
Haskell and drives a signed Swift helper that moves the windows.

![Tall layout with three terminals](docs/images/tall.jpg)

> [!IMPORTANT]
> It is a subset, not a drop-in replacement. See [Compatibility](docs/COMPATIBILITY.md).
>
> Workspaces are **virtual** (xmonad tags such as `1`…`9` / `0`) by default.
> They are not macOS Mission Control Desktops / Spaces. By default it cannot
> move another app's window between native Spaces, so it pages windows itself.
> An opt-in `nativeSpaces = True` mode maps native Spaces to workspaces
> one-to-one (see [Native Spaces](#native-spaces-opt-in)). Space *reading*
> is read-only; cross-Space moves go through a WindowManagement bridge and
> fall back after a deadline when the bridge is unavailable.

## Screenshots

| `ThreeColMid` | `Tall`, flipped with `M-r` |
|---|---|
| ![ThreeColMid layout](docs/images/threecol.jpg) | ![Tall layout reflected](docs/images/reflect.jpg) |

## Install

- Download `XMonadMac-<version>-arm64.zip` from
[Releases](https://github.com/3tty0n/xmonad-macos/releases),
- unzip it, and
- move `XMonadMac.app` to `/Applications`.
- Open it, add it under System Settings → Privacy & Security → Accessibility, then
- choose **Restart XMonadMac** from its menu.

A build that is not notarized is blocked on first open;
allow it with **Open Anyway** in Privacy & Security.

The first launch installs the engine, writes `~/.config/xmonad-mac/xmonad.hs`
if you have no config yet, and links `xmonad` into `~/.local/bin`. Opening a
newer release later recompiles your config for it.

> [!NOTE]
> Changing `xmonad.hs` means compiling Haskell, so install the toolchain
> first: `brew install ghc@9.12 cabal-install`.

### From source

```sh
git clone https://github.com/3tty0n/xmonad-macos.git
cd xmonad-macos
make bootstrap
```

This installs `~/Applications/XMonadMac.app`; grant it Accessibility the same
way. To update, run `make build && make install`. If the app is running,
install quits it (restoring its windows), swaps it, and relaunches it in
the same mode. `make package` builds the release bundle instead.

## Prerequisite

- macOS 13+, Apple silicon for the release bundle
- Homebrew, GHC 9.12 and cabal to compile a config
- Xcode Command Line Tools to build from source

## Run

```sh
make dry-run     # read-only: logs what it would do, touches nothing
make run
```

System sleep pauses tiling and puts windows back; waking resumes it. A
session you paused yourself stays paused.

> [!CAUTION]
> Stage Manager is not tiled: while it is on, XMonadMac pauses and
> restores its windows. Turn it off to tile.

## Configure

Put your config in `~/.config/xmonad-mac/xmonad.hs` (or `~/.xmonad/`):

```haskell
import XMonad
import XMonad.Util.EZConfig
import XMonad.MacOS

main :: IO ()
main = xmonad $ def
  { terminal = "open -a Terminal"
  , modMask = mod1Mask                       -- Option
  , workspaces = map show [1..9] ++ ["0"]
  , layoutHook = Tall 1 (3/100) (1/2) ||| Full
  , manageHook = composeAll
      [ bundleId =? "com.apple.systempreferences" --> doFloat ]
  }
  `additionalKeysP` [ ("M-f", toggleFloat), ("M-t", toggleFloat) ]
```

```sh
xmonad --recompile     # compile; the running engine keeps going
xmonad --restart       # run the new one
```

A compile failure never replaces the running engine.

Match windows with `bundleId`, `className`, `title`, or `subrole`. Dialogs
and floating panels are floated automatically.

> [!NOTE]
> Ported layouts and contrib modules: [Compatibility](docs/COMPATIBILITY.md).
> Paths, keys, and recovery: [Usage](docs/USAGE.md).

## Keys

`M` is Option, `S` is Shift.

| Key | Action |
|---|---|
| `M-j` / `M-k` | Focus next / previous |
| `M-S-j` / `M-S-k` | Move window down / up the stack |
| `M-←` / `M-→` / `M-↑` / `M-↓` | Focus the window in that direction |
| `M-S-←` / `M-S-→` / `M-S-↑` / `M-S-↓` | Move the window in that direction |
| `M-Return` | Make the focused window master |
| `M-S-Return` | Launch the terminal |
| `M-h` / `M-l` | Shrink / expand the master area |
| `M-Space` | Next layout |
| `M-r` | Flip the layout left to right (bundled config) |
| `M-1…0` | Go to that **virtual** workspace |
| `M-S-1…0` | Send the window to that workspace |
| `M-f` / `M-t` | Toggle float |
| `M-C-Space` | Switch between the tiled and floating layer |
| `M` + drag | Move (left) or resize (right) |
| `M-S-c` | Close the window |
| `M-q` / `M-S-q` | Recompile / quit |
| `Ctrl-Opt-Cmd-Esc` | Emergency stop; restores every hidden window |

## Virtual workspaces

`M-1`…`M-0` switch XMonadMac workspaces. Switching a Desktop in Mission
Control is a different, native Space and is not how this port hides windows
unless the opt-in mode below is on.

Windows on other virtual workspaces are parked off-screen and then
minimized, so they stay out of Mission Control; while hidden they show in
the Dock like any minimized window. An app that refuses that (Finder) is
minimized only. `xmonad recover` puts every WM-hidden window back.

### Native Spaces (opt-in)

Set `nativeSpaces = True`, then recompile and restart with a matching helper:

```haskell
main = xmonad $ def { nativeSpaces = True }
```

Each display's native Mission Control Spaces are bound one-to-one to your
workspace tags. Switching a native Space shows the bound workspace instead of
unminimizing anything, so windows on other Spaces are left where macOS put
them. `M-1`…`M-9` asks the helper to forward the corresponding Mission Control
shortcut; `M-S-n` moves the focused window to that Space through the
WindowManagement bridge, and a move that never lands returns the window to
its source workspace after a deadline, with a log entry. The mode needs a
helper with SkyLight support for reading Spaces; if that is unavailable it
logs and keeps the virtual workspaces above. See [Spaces design](docs/SPACES.md),
which is authoritative for the Spaces modes.

### Public tiling-only mode

If you use native Spaces but want to stay on public APIs, `tilingOnly = True`
tiles the active Space's visible windows with one workspace per display and
never parks or minimizes a window for a plan; switching Spaces has no restore
animation. Per-Space stack/layout memory is unavailable, and workspace
switching keys are disabled (use native Spaces). `parkOnlyHides = True` is the
faster virtual-workspace alternative: hidden windows are parked without being
minimized, so they return without the Dock animation, at the cost of a corner
sliver in Mission Control. See [Spaces design](docs/SPACES.md).

### Full Spaces control (Option C control plane)

`fullSpaces = True` uses an **external** privileged backend for instant Space
switching, Space creation/deletion and cross-Space window moves. The app
connects to `~/Library/Application Support/XMonadMac/spaces-control.sock` and
fails clearly when the backend is absent. This project does not disable SIP,
inject into Dock.app, call yabai, or ship the backend. `createSpace` and
`destroyCurrentSpace` are exported from `XMonad.MacOS` for custom keys. See
[Spaces design](docs/SPACES.md) and [Protocol](docs/PROTOCOL.md).

## Commands

`make` builds; `xmonad` drives a running instance.

| | |
|---|---|
| `make bootstrap` | Toolchain, build, install |
| `make build` / `make install` | Build / install |
| `make package` | Release `XMonadMac.app` and zip |
| `make run` / `make dry-run` | `xmonad start` / `xmonad start --dry-run` |
| `make check` | Tests |
| `xmonad start [--dry-run]` | Launch the installed app |
| `xmonad --recompile` / `--restart` | Compile the config / run it |
| `xmonad recompile` / `reload` | Compile and restart / reload the compiled engine |
| `xmonad status` / `log` / `doctor` | What it is doing |
| `xmonad pause` / `resume` / `recover` | Suspend / resume / unhide |
| `xmonad relaunch` / `--version` | Restart the app / print the version |
| `xmonad autostart on` | Start at login |
| `xmonad config` / `dump` / `self-test` | Open `xmonad.hs` / diagnostic snapshot / AX self-test |

Hover over the XMonadMac menu bar icon to see status such as `1 [9] · Tall`.
`xmonad status` publishes the same status in JSON for external bars.

## Accessibility grant

Rebuilding an ad-hoc signed app asks for Accessibility again. Once:

```sh
./scripts/signing-identity.sh
```

## Documentation

- [Usage](docs/USAGE.md) — keys, paths, recovery
- [Design](docs/DESIGN.md) — policy vs helper
- [Compatibility](docs/COMPATIBILITY.md) — xmonad API subset
- [Protocol](docs/PROTOCOL.md) — NDJSON
- [Spaces](docs/SPACES.md) — native Mission Control coexistence
- [Testing](docs/TESTING.md) — checks and manual matrix
- [Upstream](docs/UPSTREAM.md) — attribution

## License

BSD-3-Clause. See [LICENSE](LICENSE).
