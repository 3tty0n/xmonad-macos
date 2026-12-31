# Changelog

Written when a version tag is cut; between tags, see the git log.

## 1.4.0 - 2027-01-01

- `M-S-` and `M-C-` key descriptions parse when `modMask` already
  includes Shift or Control, so a composite `modMask` works with
  `navigation2DP` and `additionalKeysP`. When Shift is in `modMask`,
  the plain and shifted default bindings are the same chord; the plain
  action is kept.
- Full-screen floating windows are retiled when their workspace gains
  a window, instead of keeping the frame from before.
- A window the user drags to another Space is followed there, Space
  bindings follow the new numbers after a Mission Control reorder,
  window workspaces survive a sleep that locks the screen, and windows
  on inactive Spaces are kept when a Space switch happens.
- Focus is carried through the stack when `Full` shares one rectangle,
  and allocation paths that cannot fit any window fall back instead of
  aborting the plan.
- Recovery checks process instances before trusting a checkpoint and
  uses a versioned session file. A workspace style menu was added, and
  Space switching was made more robust.
- `XMonad.Prompt` and its `Shell`, `Workspace` and `Input` modules are
  ported, and `xmonad --recompile` succeeds under GHC 9.12.3.
- Property tests, Wire fuzzing and structured plan rejection logs were
  added, along with an automated real-machine AX test (`make
  device-test`) that restores the user's config afterwards.

## 1.3.0 - 2026-12-09

- Opt-in native Spaces mode (`nativeSpaces = True`): the helper reads each
  display's Spaces and every window's Space membership through read-only
  private symbols, and the engine binds Space IDs to workspace tags in
  display and Mission Control order, so workspace 1 is the first Space.
  Windows follow their own Space, and windows on inactive Spaces are neither
  parked nor minimized. If the symbols are unavailable or no complete Space
  world can be read, the mode reports unavailable and virtual workspaces
  continue.
- `M-1..9` in native Spaces mode posts the Mission Control chord right after
  the plan instead of waiting for the switch to settle: the synthetic
  Control-`n` goes out at once, the window server is polled to confirm the
  change, and keys pressed while the destination Space settles are held and
  replayed after the fresh snapshot, so rapid taps no longer fall into a
  dead zone.
- `M-S-<n>` and screen shifts move the window to the target native Space
  through the WindowManagement bridge, the same transaction path the Dock
  uses with SIP left enabled. Fullscreen Spaces are refused as targets, and
  a move that never lands returns the window to its Space's workspace after
  a deadline.
- Older checkpoints carry a binding scheme field; scheme version 3 is the
  ordinal scheme and older bindings are migrated once. The placeholder
  screen 0 that exists before the first snapshot no longer reserves
  workspace 1.
- Public-API Spaces modes: `tilingOnly` keeps one workspace per display and
  rebuilds the StackSet from the windows the active Space shows, and
  `parkOnlyHides` parks hidden windows without minimizing them, removing the
  Dock restore animation at the cost of a Mission Control corner sliver.
- The `fullSpaces` control plane talks to an externally installed privileged
  backend over a user-owned Unix socket for switch, create, destroy and
  cross-Space move requests. This repository does not disable SIP, inject
  into Dock or ship that backend; without a backend every plan is held and
  the session pauses with the socket path rather than touching the desktop.
- A window that refuses every planned frame, a fixed-size status window for
  example, is floated at the frame it keeps after three refused writes, so
  the rest of the workspace tiles cleanly; `M-t` re-tiles it by hand.
- A window the app closed with Cmd-W but that stays a member of the active
  Space while ordered out and undrawn is treated as gone rather than
  visible, so its tile and border no longer linger.

## 1.2.5 - 2026-12-06

- A mod-drag floats a window the way upstream does, on motion. A mod-click
  that never moves only focuses, so a window that filled the screen is no
  longer left behind as a full-screen float; such a float survives restarts
  in the checkpoint and made every layout look inert after a restart.
- Windows parked for another workspace are minimized as well, so Mission
  Control stops rendering their parked corner at a shrunken size. Apps that
  refuse that (Finder) keep the minimize-only path.
- A recompile that finishes while the helper is paused brings the session
  back, as upstream's recompile-then-restart does, and every reason a
  resume stopped is logged to bridge.log.
- The menu bar icon no longer carries the status text next to it; the icon
  has an accessibility label and the tooltip keeps the text.

## 1.2.4 - 2026-11-16

- A border is drawn only for a window the window server shows. A record kept
  for a closed, hidden or unresponsive window still reports its last frame,
  and its border used to stay behind outlining nothing.

## 1.2.3 - 2026-11-16

- Sending a window to a workspace shown on another screen keeps focus on the
  current screen, as in xmonad. macOS leaving native focus on the moved window
  no longer drags the current workspace to the other screen; only a change of
  native focus is followed.
- A click on no window focuses the screen under it, as a click on the root
  window does in xmonad, so `M-<n>` acts on an empty screen. The helper sends
  a new `screenFocus` event.
- `M-t` toggles floating in the example config.
- A window whose Electron app refuses `AXWindows` after its last window closed
  is dropped at once instead of keeping its tile and border.
- Installing no longer keeps `.previous` copies of the app, engine and build
  kit, and removes old ones.

## 1.2.2 - 2026-11-02

- A native tab group (Ghostty and other AppKit-tabbed windows) is no longer
  mistaken for several same-frame windows. Only the window carrying the
  `AXTabGroup` child is managed; tab siblings at the same frame are ignored.
  Switching away from a workspace whose only window is a tabbed Ghostty now
  parks it instead of leaving it on screen.

## 1.2.1 - 2026-11-02

- Windows of accessory (`LSUIElement`) applications are managed while they own
  an on-screen window. Box Drive's fixed-size integration panel is floated and
  a newly shown one is activated and raised, instead of being ignored and left
  behind the tiles. A fixed-size accessory window is eligible because it can be
  moved even though it cannot be resized; the `isAccessory` manage-hook query
  exposes the same fact to a config.
- Hovering the window that already has policy focus no longer sends a focus
  request. The old request activated its app and raised it, which pushed an
  unmanaged panel in front of it to the back.
- A hung app no longer re-opens its AX timeout for every window on every scan.
  Failed apps enter a bounded 2s-to-30s cooldown, their known windows stay in
  the snapshot but are never actionable, and scan duration/timeout/deferred
  counts appear in `xmonad status`/`doctor`. A paused helper that cannot
  restore within 8s exits with the journal intact instead of hanging.
- `recovery.json` is versioned. Legacy arrays migrate, unknown versions are
  refused, and corrupt files are preserved in quarantine while the helper
  starts paused. `xmonad recover --report` prints a redacted summary.
- Added `make ax-test`, a controllable AppKit fixture and a desktop driver for
  membership, focus, close, minimize ownership, duplicate titles, delayed
  minimize, hung-app isolation and accessory fixed-size floating.
- Ported `Layout.Maximize`, `Layout.Minimize`, `Actions.Minimize`,
  `Actions.SpawnOn`, `Hooks.OnPropertyChange`, `Hooks.DynamicProperty`,
  `Hooks.Place`, `Layout.TwoPanePersistent`, `Layout.MouseResizableTile`,
  `Actions.WorkspaceNames` and `Hooks.RefocusLast`. `MouseResizableTile`
  matches upstream geometry and messages; see `docs/COMPATIBILITY.md` for the
  supported subset and remaining differences.
- Diagnostic logs are more compact, unbound keycodes are no longer reported,
  and the menu item for the config editor is named consistently.

## 1.2.0 - 2026-10-10

- Popups stop stealing focus back: right-click menus and Chrome extension
  popups stay open, a newly focused Settings-style float is not hidden behind
  older windows, and hover targeting no longer clicks through a menu to its
  owner.
- A window the helper briefly fails to observe keeps its workspace, stack
  position and floating state instead of being re-adopted onto one workspace.
  The same holds across a display wake, and a window from an app whose process
  start time cannot be read is tiled normally.
- Mod-dragging a floating window repaints its focus overlay as it moves, and a
  size an app clamps is retried with a per-window backoff instead of every two
  seconds.
- Mosaic: resizing uses the tiled window's index when floats are present; the
  shipped multiplier is `103/100`; old saved multipliers and distorted shares
  are repaired once per workspace without resetting the arrangement; `M-C-m`
  equalizes Mosaic shares explicitly.
- `Actions.GroupNavigation`, `Actions.CycleRecentWS`, `Actions.DynamicWorkspaces`
  and `Actions.UpdatePointer`, the `BinarySpacePartition`, `Mosaic` and
  `ResizableThreeCol` layouts, and `Util.Loggers` / `Util.WorkspaceCompare`
  are ported, with `docs/COMPATIBILITY.md` listing what is absent.

## 1.1.0 - 2026-09-29

- Ported more xmonad-contrib modules: the `BinarySpacePartition`, `Mosaic` and
  `ResizableThreeCol` layouts, and the `Navigation2D`, `UpdatePointer`,
  `GroupNavigation`, `CycleRecentWS`, `DynamicWorkspaces`, `Loggers`,
  `WorkspaceCompare` actions and helpers, with the `WSType` predicates in
  `CycleWS` (see `docs/COMPATIBILITY.md` for what is not ported).
- `make build` compiles `~/.xmonad/xmonad.hs` when one exists; the shipped
  config lives in `example/xmonad.hs`.
- Focus follows the mouse, and the pointer follows the focused window.
- Fixed moving a window to another workspace dragging the map there with it.
- Fixed a display wake piling every window onto one workspace.

## 1.0.0

This is the first release of xmonad-macos.
