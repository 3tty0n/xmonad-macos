# NDJSON protocol v1

One UTF-8 JSON object per line on stdin/stdout; diagnostics go to stderr;
lines over 1 MiB are rejected.

## Handshake

The engine speaks first:

```json
{"type":"configure","protocol":1,"keys":[{"mask":8,"sym":106}],"mouseMask":8,"mouse":[{"mask":8,"button":1,"action":"move"},{"mask":8,"button":3,"action":"resize"}],"borderWidth":1,"borderColor":"#ff0000","normalBorderColor":"#dddddd","focusFollowsMouse":true,"nativeSpaces":false,"tilingOnly":false,"parkOnly":false,"fullSpaces":false}
```

`tilingOnly`, `parkOnly` and `fullSpaces` are always sent by the engine and
default to `false` when absent.

`mask`: Shift=1, Control=4, Option=8, Command=64 (0 rejected); `sym` is a
keysym on a physical key; `borderWidth` 0 turns overlays off.

## Helper → engine

`pointerFocus`, `screenFocus` (a click on no window, with its `display`) and
`ack` (a focus request observed, taken over, or expired). Snapshot:

```json
{"type":"snapshot","generation":3,"epoch":1,"screens":[{"display":10,"usable":{"x":0,"y":24,"width":1600,"height":1000}}],"windows":[{"wid":1,"pid":123,"app":"Terminal","bundle":"com.apple.Terminal","titleText":"shell","onDisplay":10,"frame":{"x":0,"y":24,"width":800,"height":1000},"minimized":false,"ownedHidden":false,"subrole":"AXStandardWindow","space":900,"cgWindowID":41749}],"focused":1,"restore":null,"nativeSpaces":true,"spaces":[{"display":10,"current":901,"spaces":[{"id":900,"type":0},{"id":901,"type":0}]}]}
```

`ownedHidden` marks windows this WM parked or minimized; `spaces` is the
Mission Control world, absent when the read failed.

```json
{"type":"key","mask":8,"sym":106}
{"type":"key","mask":0,"sym":97,"grabbed":true}
{"type":"mouseFloat","wid":1}
{"type":"promptResult","id":3,"text":"git status"}
```

`grabbed` answers a `grab`; an ordinary key event clears a pending grab;
`promptResult` answers a `prompt`, `text` absent on cancel.

## Engine → helper

```json
{"type":"plan","generation":3,"epoch":1,"frames":[{"wid":1,"frame":{"x":4,"y":28,"width":1592,"height":992}}],"hide":[],"focus":1,"action":7,"focusForMs":400,"workspace":"1","layout":"Tall","screen":10,"checkpoint":{},"borders":[{"wid":1,"width":0}]}
```

`frames` and `hide` are disjoint; `focus` + `action` appear only for explicit
intent. `generation` and `epoch` must match or the plan is dropped;
`tilingOnly` ignores `hide`. `borders` overrides widths for this plan only.
`floating` lists placed floats bottom to top; `overlay` is the subset that
stays in front of the tiling. `activateSpace` selects a native Space;
`moveWindows` asks for a cross-Space move — through the external backend
under `fullSpaces`, through the WindowManagement bridge under
`nativeSpaces` — reverted after three seconds on failure.

### External Spaces backend

`fullSpaces` helpers connect to `~/Library/Application
Support/XMonadMac/spaces-control.sock`, one JSON object per line, one
connection per request:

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

The backend is installed separately; a missing one pauses the helper.
`checkpoint` is stored by the helper and returned in `restore`.

## Control

`ping`/`exit`/`promptResult` helper→engine;
`pong`/`command`/`movePointer`/`prompt` engine→helper. Commands: `close`,
`reload`, `recompile`, `pause`, `quit`, `grab`, `createSpace`, `destroySpace`
(the last two go to the backend). JSON is never executed as a shell command.
`grab` captures one stroke, expires after 5 s. Unknown engine→helper message
types are logged and ignored so a newer engine can coexist with an older helper;
malformed known messages still pause the helper.

## Prompt

The engine computes the completion and history lists once; the helper owns the
input UI, cycles completions on Tab/Shift-Tab, walks history on the arrows,
and submits on Return.

```json
{"type":"prompt","id":3,"text":"Run: ","initial":"","completions":["git","github"],
 "history":["git status"],"position":{"kind":"bottom"},
 "height":18,"font":"xft:monospace-12","bgColor":"grey22","fgColor":"grey80",
 "borderColor":"white","borderWidth":1,"caseSensitive":true}
```

```json
{"type":"promptResult","id":3,"text":"git status"}
```

Only the matching `id` resumes the continuation; an open prompt closes on
pause or restart without answering.
