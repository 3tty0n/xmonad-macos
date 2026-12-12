# NDJSON protocol v1

One UTF-8 JSON object per line on stdin/stdout. Diagnostics go to stderr.
Haskell rejects lines over 1 MiB.

## Handshake

Engine first:

```json
{"type":"configure","protocol":1,"keys":[{"mask":8,"sym":106}],"mouseMask":8,"mouse":[{"mask":8,"button":1,"action":"move"},{"mask":8,"button":3,"action":"resize"}],"borderWidth":1,"borderColor":"#ff0000","normalBorderColor":"#dddddd","focusFollowsMouse":true,"nativeSpaces":false}
```

`mask`: Shift=1, Control=4, Option=8, Command=64. `sym` is a keysym mapped
to a physical key. Mask 0 is rejected. `borderWidth` 0 turns overlays off.
`nativeSpaces` (default false) asks for the opt-in read-only Mission Control
Spaces integration. An older helper ignores it and keeps virtual workspaces.
`tilingOnly` (default false) is the public-API tiling-only mode: the helper
must never park or minimize for a plan and restores any owned hides left by a
previous virtual-workspace session. `parkOnly` (default false) asks it to park
hidden windows without setting `AXMinimized`; see [SPACES.md](SPACES.md).
`fullSpaces` (default false) enables the Option C control plane: the helper
reuses the read-only Space read layer and sends switch/create/destroy/move
requests to an external backend over the socket described below. The helper
itself does not disable SIP or inject into Dock.

## Helper → engine

`pointerFocus` — pointer entered a window (`focusFollowsMouse` or
`MouseRaise`). `screenFocus` — an unbound click on no window, with the
`display` under it; policy views that screen's workspace. `ack` — a plan's
focus request observed, taken over, or expired. Snapshot:

```json
{"type":"snapshot","generation":3,"epoch":1,"screens":[{"display":10,"usable":{"x":0,"y":24,"width":1600,"height":1000}}],"windows":[{"wid":1,"pid":123,"app":"Terminal","bundle":"com.apple.Terminal","titleText":"shell","onDisplay":10,"frame":{"x":0,"y":24,"width":800,"height":1000},"minimized":false,"ownedHidden":false,"subrole":"AXStandardWindow","space":900,"cgWindowID":41749}],"focused":1,"restore":null,"nativeSpaces":true,"spaces":[{"display":10,"current":901,"spaces":[{"id":900,"type":0},{"id":901,"type":0}]}]}
```

`ownedHidden` is true for windows this WM parked or minimized, so their
**virtual** workspace is kept. Missing `subrole` is `AXStandardWindow`. An
`accessory` flag (default false) marks a window of an `LSUIElement` app: policy
floats it, and a newly admitted one carries a focus action because such an app
has no ordinary activation path.

`nativeSpaces` (absent/false: virtual workspaces) says the helper has the
read-only Spaces integration enabled. `spaces` is the Mission Control world:
each display, its `current` Space and its ordered `spaces` with `type` (0 is an
ordinary user Space; others, such as fullscreen, are not bound). It is absent
when this generation's read failed, in which case policy keeps the last good
world. Per-window `space` is the chosen Space ID (nil/absent when unknown) and
`cgWindowID` is diagnostic exact identity used to match the public
CGWindowList. Older engines ignore these fields.

```json
{"type":"key","mask":8,"sym":106}
{"type":"key","mask":0,"sym":97,"grabbed":true}
{"type":"mouseFloat","wid":1}
{"type":"promptResult","id":3,"text":"git status"}
```

`grabbed` answers a `grab`; any key is allowed (`sym=0` if unknown).
An ordinary key event clears any pending grab.
`promptResult` answers a `prompt` (see below); `text` is absent on cancel.

## Engine → helper

```json
{"type":"plan","generation":3,"epoch":1,"frames":[{"wid":1,"frame":{"x":4,"y":28,"width":1592,"height":992}}],"hide":[],"focus":1,"action":7,"focusForMs":400,"workspace":"1","layout":"Tall","screen":10,"checkpoint":{},"borders":[{"wid":1,"width":0}]}
```

`frames` / `hide` are disjoint. `focus` + `action` only for explicit
intent. `epoch` bumps on a native Space switch; both `generation` and
`epoch` must match or the plan is dropped. In `tilingOnly` mode a plan's
`hide` is ignored: that mode has no WM-owned hiding.

`borders` overrides widths for this plan only; 0 disables a border, omitted
windows use the handshake default. Entries for unplaced windows are ignored,
not rejected. Older helpers ignore this field.

`floating`, when present, lists the placed windows that are floating, bottom
to top. After focusing a tiled window the helper re-raises the floats of the
same app, in that order. Older helpers ignore it; older engines omit it and
nothing is raised.

`overlay`, when present, is the subset of `floating` that must stay in front
of the tiling: system dialogs and panels, plus what the config marks. The
helper lifts a covered overlay above another application's windows by
activating its owner — public APIs cannot reorder windows across
applications — on the focused display, cooled down per window. Older helpers
ignore it; older engines omit it and nothing is lifted.

`status`, when present, is the text a logHook rendered for the menu bar
icon's tooltip (`macMenuBarPP`); otherwise the helper builds a workspace row.

`activateSpace` (`{"display":10,"space":901}`), when present, asks the helper
to select that native Space. In read-only `nativeSpaces` sessions it forwards
the Mission Control shortcut (Control-`1`…`9`); in `fullSpaces` it asks the
external backend for an instant switch. It appears only when the workspace in
view is bound to a Space the display is not showing. Older helpers ignore it.

`moveWindows` (`[{"wid":2,"space":901}]`), when present, asks the `fullSpaces`
backend to move those windows to the target native Spaces. It is absent in
every other mode. The engine keeps those windows out of `frames`/`hide` while
the request is outstanding and reverts a failed move after three seconds.
Older helpers ignore it.

### External Spaces backend

`fullSpaces` helpers connect to
`~/Library/Application Support/XMonadMac/spaces-control.sock` (owner-only
directory) and exchange one JSON object per line, one connection per request:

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

The backend is installed and managed separately. This project does not ship,
install or automate a SIP-disabling injector. A missing backend pauses the
helper with the socket path; no arbitrary commands or window titles cross the
socket.

`checkpoint` is stored by the helper and returned in `restore`.
`savedExtensions` contains persistent (type, `show`) pairs; absent means no
extensible state. In native-Spaces mode it also carries
`savedSpaceBindings` (Space ID -> workspace tag) and
`savedSpaceBindingScheme: 3` (Mission Control/workspace order); older engines
ignore them, and a checkpoint without the scheme is migrated once.
Helper restarts remap handles using public fingerprints.

## Control

`ping`/`exit`/`promptResult` helper→engine; `pong`/`command`/`movePointer`/
`prompt` engine→helper.
Commands: `close`, `reload`, `recompile`, `pause`, `quit`, `grab`,
`createSpace`, and `destroySpace` (with a `space` field). `createSpace` and
`destroySpace` are forwarded to the external `fullSpaces` backend. JSON is
never executed as a shell command.

`movePointer` carries `bounds` (clip box) and `focus` (window rectangle).
The helper uses `CGWarpMouseCursorPosition` only outside `focus` and without
an active mod-drag. Older helpers reject this message; install the matching app.

`grab` captures one stroke for a submap. Nested submaps reissue it. It expires
after 5 s, on pause or on `configure`; emergency stop is never captured.
Escape or an unbound stroke cancels in the engine; there is no `ungrab`.

## Prompt

`prompt` is a top-level engine→helper message (not a `command`); the helper
answers with `promptResult` helper→engine. The engine computes the completion
and history lists once, when the prompt opens; the helper owns the input UI.

```json
{"type":"prompt","id":3,"text":"Run: ","initial":"","completions":["git","github"],
 "history":["git status"],"position":{"kind":"bottom"},
 "height":18,"font":"xft:monospace-12","bgColor":"grey22","fgColor":"grey80",
 "borderColor":"white","borderWidth":1,"caseSensitive":true}
```

`position.kind` is `top`, `bottom`, or `centered`; `centered` also carries
`centerY` and `width` as fractions (0–1) of the screen. `history` is newest
first. The helper shows the panel, cycles `completions` by the typed last word
on Tab/Shift-Tab, walks `history` on the arrows, and submits on Return. It
may grow a panel that is shorter than the font's line box.

```json
{"type":"promptResult","id":3,"text":"git status"}
```

`text` is absent when the user cancels (Esc, Ctrl-G, Ctrl-[). Only the matching
`id` resumes the engine's continuation; a result for a replaced or cleared
prompt is dropped. The helper passes all keyboard input through while a prompt
is open, except the emergency stop, and closes any open prompt on pause or
engine restart without answering it.
