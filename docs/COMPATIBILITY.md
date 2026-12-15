# Compatibility

Unsupported APIs fail to compile; they are not silent no-ops.

Workspaces are **virtual xmonad tags** by default, not macOS Spaces. The
opt-in `nativeSpaces = True` mode binds each native Space to one workspace;
see [SPACES.md](SPACES.md).

## Core

| API | Status |
|---|---|
| `import XMonad`, `xmonad $ def { ... }` | Fields listed here |
| `XMonad.StackSet` | `view` / `greedyView` / `focus` / `swap` / `shift` / `float` / `sink` |
| `LayoutClass` | `runLayout`, `handleMessage`, `description`, … |
| `Tall` / `Mirror` / `Full` / `Choose` / `(\|\|\|)` | Portable |
| `doFloat` / `killWindow` / `float` | Portable |
| `Shrink` / `Expand` / `IncMasterN` / `NextLayout` / `JumpToLayout` | Layout messages |
| Custom pure layouts | Portable types only |
| `Rectangle` / `Window` | Signed logical points / per-session `Word64` |

## Contrib (ported modules, not the package)

xmonad-contrib cannot be a dependency. These modules are reimplemented under
the same names.

| Module | Notes |
|---|---|
| `Layout.LayoutModifier` / `LayoutCombinators` | No Combo/DragPane |
| `Layout.ThreeColumns` / `Circle` / `Grid` / `Simplest` | |
| `Layout.SimplestFloat` / `ResizableTile` | Snapshot frames, not X11 |
| `Layout.ResizableThreeCol` | Both variants; `Shrink` / `Expand` and `MirrorResize` from `ResizableTile` |
| `Layout.Column` / `Spiral` / `Dwindle` / `OneBig` | |
| `Layout.Mosaic` | `mosaic`, `Aspect`, `changeMaster`, `changeFocused`; adds `SetMosaicResizeFactor` and `MosaicWeights` for factor override and explicit/one-time share repair; no `MosaicAlt` |
| `Layout.MultiColumns` / `StackTile` / `Dishes` | |
| `Layout.CenteredIfSingle` / `Roledex` / `ToggleLayouts` | |
| `Layout.IfMax` / `Gaps` / `PerScreen` / `Named` | |
| `Layout.LimitWindows` | No `limitSelect` |
| `Layout.Renamed` / `Reflect` / `PerWorkspace` | |
| `Layout.TwoPane` / `Accordion` / `Spacing` | |
| `Layout.TwoPanePersistent` | Master stays left; the right pane keeps the last slave while the master is focused |
| `Layout.MouseResizableTile` | `mouseResizableTile`, `mouseResizableTileMirrored`, `MRTMessage`, `Shrink` / `Expand` / `IncMasterN`; no draggers, so mouse resizing is unsupported; `draggerType` only sets the gap and `BordersDragger` assumes a zero border width |
| `Layout.Magnifier` | Magnified window is listed last, not first |
| `Layout.BoringWindows` | |
| `Layout.Maximize` | `maximize`, `maximizeWithPadding`, `maximizeRestore`; maximized window is listed last |
| `Layout.Minimize` / `Actions.Minimize` | Logical minimize in `ExtensibleState` (not the Dock), hidden like any unlaid window; cooperates with `BoringWindows`; not persisted across restart |
| `Layout.BinarySpacePartition` | `emptyBSP` and tree/resize/selection messages; no `SetGeometry` mouse resize or selection highlight |
| `Layout.MultiToggle` / `MultiToggle.Instances` | `REFLECTX` / `REFLECTY` live in `Layout.Reflect` |
| `Layout.NoBorders` | No `OnlyLayoutFloatBelow` / `OtherIndicated`, no deprecated `borderEventHook` |
| `Actions.CycleWS` | `WSType`, `doTo`, `findWorkspace`; no `nextScreen` / `swapNextScreen`; use `PhysicalScreens` or `OnScreen` |
| `Actions.CycleRecentWS` | `recentWS`, `unView`, toggle functions; no held-modifier `cycleRecentWS` / `cycleRecentNonEmptyWS` / `cycleWindowSets` |
| `Actions.DynamicWorkspaces` | Add / append / remove / rename workspaces, the workspace index map, and the prompt entry points `withWorkspace`, `selectWorkspace`, `renameWorkspace`, `addWorkspacePrompt` and `appendWorkspacePrompt`, on top of the ported `XMonad.Prompt` |
| `Actions.Navigation2D` | Line/center/side strategies, window/screen navigation and swaps, `switchLayer`; observed rectangles, no layout modifier. When every window shares one rectangle (Full), the stack order carries focus instead of going dead. No unmapped-window rectangles or Prompt integration |
| `Actions.GroupNavigation` | Query-based navigation and `historyHook`; history persists through `ExtensibleState`, without `deepseq` |
| `Actions.UpdatePointer` | `updatePointer refPos ratio` in `logHook`; observed geometry, no warp inside the focused window or during mod-drag. Requires the matching helper |
| `Util.WorkspaceCompare` | Index/tag/physical-position sorts; no `ScreenComparator` or physical-rule variants |
| `Util.Loggers` | Window/display/system loggers and formatting; no `logTitles'`, `TitlesFormat`, `aumixVolume`, `battery`, `loadAvg`. Use `logCmd`; `Align` lives in `Util.Types` |
| `Actions.CycleWindows` | No `cycleRecentWindows` |
| `Actions.WithAll` / `SinkAll` / `RotSlaves` | |
| `Actions.SwapWorkspaces` / `DwmPromote` / `Promote` | |
| `Actions.PhysicalScreens` / `OnScreen` / `FocusNth` | |
| `Actions.WorkspaceNames` | Names, `workspaceNamesPP`, `swapTo` / `swapWithCurrent`; show names in the menu bar icon's tooltip via `macMenuBarPP (workspaceNamesPP def)`. No `renameWorkspace` / `workspaceNamePrompt` (they need the unported `historyCompletionP` and `promptKeymap` machinery) or `workspaceNamesEwmh` (EWMH) |
| `Actions.CopyWindow` | No `copiesPP` |
| `Actions.FindEmptyWorkspace` / `FloatKeys` | |
| `Actions.SpawnOn` | `spawnOn`, `spawnHere`, `spawnAndDo`, `manageSpawn`, `manageSpawnWithGC`; no Prompt helpers. Matches the window pid against the spawned shell and its descendants (read with `ps`), so apps started through `open` or already running never match; add `manageSpawn` to `manageHook` |
| `Actions.WindowGo` | `raiseVar` plus the `$BROWSER` / `$EDITOR` helpers `raiseBrowser` / `raiseEditor`, via the ported `Prompt.Shell` |
| `Actions.Submap` | No `visualSubmap`; the grab lapses after 5 s |
| `Hooks.ManageHelpers` / `InsertPosition` | No X11 property queries |
| `Hooks.OnPropertyChange` / `DynamicProperty` | `onXPropertyChange`, `onTitleChange`, `onClassChange`, `dynamicTitle`; the hook runs when a snapshot's title or app/bundle differs from the previous one, so detection is snapshot-latency bound and a change that reverts between snapshots is missed. Takes the config like upstream's `onXPropertyChange`; `dynamicPropertyChange` is `onXPropertyChange` (no `Event`). Only `WM_NAME`, `_NET_WM_NAME` and `WM_CLASS` are known; the endo does not request focus |
| `Hooks.Place` | `placeHook`, `placeFocused`, `smart`, `simpleSmart`, `fixed`, `underMouse`, `inBounds`, `withGaps`, `purePlaceWindow`. The engine has no pointer position, so `underMouse` uses the centre of the window's display; `smart` breaks overlap ties toward its corner argument |
| `Hooks.WorkspaceHistory` | History survives a restart |
| `Hooks.RefocusLast` | Full API. `refocusLastWhen` is a logHook, not an event hook (no X11 events): it judges each workspace's focused window every pass and uses that verdict once the window closes; use it instead of `refocusLastLogHook`, not with `refocusLastLayoutHook` |
| `Hooks.StatusBar.PP` | No `ppUrgent`; `ppOutput` defaults to stderr. Supports loggers and re-exports index/tag sorts |
| `Hooks.StatusBar` | `withSB`, `statusBarGeneric`, `statusBarPipe`; adds `statusBarFile`, `statusBarSpawn`, `macMenuBarPP`. No `statusBarProp` / `withEasySB` / `sbCleanupHook` (X11 properties, struts) |
| `Hooks.DynamicLog` | Re-exports `StatusBar.PP` plus `dynamicLog`; no xmobar/dzen launchers |
| `Util.EZConfig` / `Types` / `CustomKeys` | `checkKeymap` logs to stderr, not xmessage |
| `Util.SpawnOnce` | In-process, not persisted |
| `Util.ExtensibleState` | X monad only; `PersistentExtension` rides in the checkpoint |
| `Util.Run` | No dzen / `runInTerm` |
| `Util.NamedScratchpad` | `NSP` is created on demand and shows in the status list; a checkpoint restore drops it |
| `Prompt` / `Prompt.Shell` / `Prompt.Workspace` / `Prompt.Input` | One-shot prompts: the engine computes the completion and history lists once and sends them to the helper, which owns the input UI and answers with `promptResult`. Prompts are asynchronous, so `?+` is specialized to X and String and chains onto the registered continuation. `XPrompt` has only `showXPrompt`; the completion-list window, multiple modes, `promptKeymap`, `autoComplete`, `maxComplRows` / `maxComplColumns`, `alwaysHighlight`, `historyCompletion` and the compgen-based file completions (`safeDirPrompt`) are not ported — a config using them fails to compile. The helper filters completions by prefix only, so a custom `searchPredicate` is not honored while cycling |

Not ported: Tabbed, Decoration, EWMH, `Layout.WindowNavigation`.

Use `Navigation2D` bindings without importing `WindowNavigation` or adding
`windowNavigation`: this port uses observed window frames. Named scratchpad
exclusives, dynamic scratchpads and `nsHideOnFocusLoss` are unsupported.
Held-modifier cycling is unavailable because modifier releases are not reported.

`NoBorders` / `withBorder` require a matching helper; older helpers ignore
per-window widths and use the configured default.

Layouts list windows bottom to top (the reverse of upstream), but the helper
does not restack them: only the focused window is raised. macOS has no public
API to order another application's window without activating it
(`kAXRaiseAction` reorders within the app and can change its main window), so
in overlapping layouts (`Circle`, `Accordion`, `Roledex`, `Magnifier`, floats)
the other windows keep the order the user last left them in. Borders follow
the real order: an unfocused border is clipped to the visible part of its
window, read from the window server's on-screen list.

Floating windows stay in front of tiled windows only within one app: after
focusing a tiled window, or after the user clicks one that an observed scan
shows covering a float of the same app, the helper re-raises that app's floats
(`kAXRaiseAction`, no activation) and restores main/focused window if AX moved
it. Floats of other apps can be covered by a tiled window.

## Runtime

| API | Status |
|---|---|
| `logHook` | Run before every plan, i.e. after each state change |
| `manageHook` | `composeAll`, `doFloat`, `doShift`, `doIgnore`; dialogs and accessory-app windows float |
| `alwaysOnTop` | port-specific: matched windows float and stay in front of the tiling |
| `className` / `bundleId` / `title` / `subrole` | App name / bundle / `AXTitle` / AX subrole |
| `isDialog` | AX dialog and floating-panel subroles |
| `isAccessory` | Window belongs to an `LSUIElement` app (no Dock icon) |
| `spawn` / `kill` | Shell command / native Close |
| `keys` / `additionalKeysP` | Sequences (`"M-x a"`) become submaps; unsupported keys and a key that is also a prefix are hard errors |
| `mod1Mask` / `mod4Mask` | Option / Command |
| `mouseBindings` | `move` / `resize` / `raise` |
| Multi-screen | One virtual workspace per display; hotplug by display ID |
| `nativeSpaces` | Opt-in read-only native Mission Control Spaces: one Space ↔ one workspace, active-Space follow, no minimize on Space switches; `M-S-n` across Spaces is corrected and logged; requires a matching helper |
| `tilingOnly` | Public-API tiling-only Spaces: one workspace per display, no WM-owned hiding, epoch rebuild from the active Space's visible windows; workspace views/shifts and hiding layouts are refused/logged; no per-Space layout memory |
| `parkOnlyHides` | Virtual workspaces hide by parking without `AXMinimized` (faster restore; Mission Control corner sliver); Finder still minimizes; not combinable with `tilingOnly` or `nativeSpaces` |
| `fullSpaces` | Option C control plane: instant switch/create/destroy and cross-Space moves through an external privileged backend; no SIP/injection code in this project; not combinable with `tilingOnly` or `parkOnlyHides` |
| `createSpace` / `destroyCurrentSpace` | `XMonad.MacOS` actions that queue `fullSpaces` backend commands |
| Borders / `focusFollowsMouse` | Overlay; on by default |
| Native tabs, Stage Manager, Spaces | Not implemented |

X11 `Display` / atoms / `withDisplay` are not faked.
