# Testing

```sh
make check                  # all automated checks (CI-safe, no desktop)
./scripts/test-portable.sh  # Swift unit tests and static checks
./scripts/test.sh           # Haskell tests and NDJSON integration
make build                  # native SDK and config compilation
make ax-test                # desktop AX fixture checks against the running helper
make device-test            # build + install + ax-test, then restore your config
```

Tests use `example/xmonad.hs`, staged in `build/config`, not your personal config.

| Suite | Coverage |
|---|---|
| `WireTests.swift` | Protocol, geometry, admission, fingerprints, plan safety, scan backoff, journal format |
| `CoreTests.hs` and companion modules | StackSet, layouts, actions, checkpoints, lifecycle, recompile |
| `integration.py` | Compiled example over NDJSON |
| `static_checks.py` | Source/packaging guards; **not** compilation or desktop testing |

## Native AX fixture

`make ax-test` builds `build/AXFixture.app` and runs the desktop checks
against the running helper, comparing AppKit's `topLeftFrame` and
`isMiniaturized` with the helper's `xmonad dump` snapshot. It needs a
logged-in desktop, a running/configured XMonadMac, Accessibility permission,
and `--allow-desktop` because it creates and closes fixture windows. The
fixture covers ordinary, duplicate-title, min/max-size and fixed-size windows,
delayed minimize, an accessory mode, `hang N`, `post-key` chords and
`move-to-screen N`; the checks cover membership, focus, close, minimize
ownership, tab groups, a hung app not starving a responsive one, and the
accessory float path, plus per-screen association with two or more displays
(skipped on a single-display machine).

## Automated real-machine test

`make device-test` (or `./scripts/test-device.sh`) removes the manual
steps above: it builds the app and engine from `example/xmonad.hs`, installs
them, waits for a configured non-dry-run session, runs the AX harness, and
then recompiles your own config and reloads it into the helper (or stops the
helper if it was not running), even when the harness fails. A full log
lands in `build/device-test.log`. It refuses to start while yabai/skhd is
running or Stage Manager is on, and needs an unlocked desktop with
Accessibility granted. `--native-spaces` builds the example config with
`nativeSpaces = True` and runs the native-Spaces checks; `--skip-install`
runs only the harness against an already-installed example build;
`--keep-running-config` leaves the test build installed for debugging.
These checks cannot run in CI: the GitHub runners have no logged-in GUI
session and no interactive TCC grant, so `make check` stays desktop-free.

## Recorded results

The dated log of what has actually been executed lives in this file's git history.
Recent entries:

- 2026-12-15: the sleep/lock fix. A locked screen degrades the session's AX
  window elements, so a scan on it reads the world as empty and every window
  loses its workspace: the scan now holds while `CGSSessionScreenIsLocked`,
  the visibility graces reset on wake instead of spanning the sleep, the last
  CGWindowID survives a failed `_AXUIElementGetWindow`, and the engine
  remembers each window's last workspace so a re-admitted window returns there
  instead of joining the workspace in view. Desktop-verified: the screen locked
  at sleep, the scan held, and on unlock the windows were re-adopted onto their
  bound workspaces with no stray bundling.
- 2026-12-15: the native Spaces workspace fix (`spaceProof` retains an
  inactive-Space window across a Space switch) and the Full-layout focus fix
  (`Navigation2D` falls back to stack order under Full).
- 2026-12-12: the `XMonad.Prompt` port, desktop-verified with the AX
  fixture.
- 2026-12-11: the native Space switch latency investigation.
- 2026-12-08..10: Options A, B and C, Mission Control order bindings,
  physical display ordering, and the multi-display ax-test check.
- 2026-11-02 and earlier: self-test, ax-test, recompile, autostart, recover,
  corrupt-journal quarantine, Ghostty tabs, overlays, and the 1.2.x
  releases.

**Remaining limit:** an omission beyond the generation grace still drops
membership; extending retention needs a persistence contract.

## Desktop checklist

Use saved, sacrificial windows, the example config, one native Space per
display and Stage Manager off. TCC permission requires interactive consent.

| Test | Expected |
|---|---|
| AX permission / dry-run | Waits for permission; dry-run moves nothing |
| Stage Manager on | Pauses and restores owned windows; Resume is refused until it is off |
| Input Monitoring revoked | `xmonad doctor` reports `inputMonitoring: false`; tap failure pauses and Resume retries the tap |
| `xmonad self-test` | Focused standard window, settable geometry, CG correlation |
| Three windows / native tabs | Tiles in usable area; tabs appear as one AX window |
| `M-j` / `M-k` | Focus moves without being stolen back |
| `M-Space` to Full | All windows remain unminimized; focused window fills screen |
| `M` + left/right drag | Floats and moves/resizes without snap-back |
| Float drag across displays with mixed scaling | The window follows the pointer, joins the workspace of the display it lands on, and keeps the right geometry on both displays (needs two displays; `make ax-test` covers association automatically) |
| Save panel / Settings | Floats; newly focused Settings stays in front |
| Box Drive integration panel | Floats with a border; a newly shown one comes to the front and keeps keyboard focus |
| Right-click / Chrome extension popup | Stays open; hover resumes after dismissal |
| `M-2` then `M-1` | Only WM-hidden windows return; Finder minimizes/restores |
| User `Cmd-M` | Never auto-restored |
| Bad `M-q` | Old engine keeps running |
| Kill helper / `xmonad recover` | Restores WM-owned hides |
| Space switch / display wake | Rejects stale plans; preserves surviving workspace state |
| `nativeSpaces = True` + trackpad Space switch | The display shows that Space's bound workspace; windows on the old Space stay put, with no unminimize animation |
| `nativeSpaces` + `M-2` / `M-1` | Forwards Control-2/1; the view switch completes; with the shortcut disabled the log says so and the view returns after ~3s |
| `nativeSpaces` + `M-S-2` | The window physically moves to the target Space; the view stays on the source Space (standard `shiftWindow`); if the bridge fails it returns after ~3s and bridge.log names the reason |
| `nativeSpaces` + fullscreen Space | Tiling is suspended while the fullscreen Space is active and resumes on return |
| `tilingOnly = True` + trackpad Space switch | The new Space's visible windows are tiled; the old Space's windows vanish from the layout with no Dock item and no hide |
| `tilingOnly` + `M-2` / `M-S-2` | Refused and logged; the screen/window stays on its display's workspace |
| `parkOnlyHides = True` + `M-2` then `M-1` | Windows return without the Dock unminimize animation; check for a Mission Control corner sliver |
| `fullSpaces = True` without backend | The session pauses and the status/bridge.log names `spaces-control.sock` |
| `fullSpaces` + external backend, `M-2` | Instant Space switch; no Mission Control animation |
| `fullSpaces` + `M-S-2` | The window moves to that Space; with the backend stopped it returns after ~3s and logs |
| `fullSpaces` + `createSpace` / `destroyCurrentSpace` | The Space appears/disappears in Mission Control and the next snapshot |
| Native full-screen | Suspends tiling |
| Temporary AX timeout | Does not re-adopt known windows or change their stack/workspace |
| `shellPrompt` / `inputPrompt` + `?+` | The panel appears where the config says; Tab / Shift-Tab cycle the matches, Up/Down walk the history, Esc / Ctrl-G / Ctrl-[ cancel, Return runs the action; keyboard focus returns to the app that had it; the emergency stop still pauses while the prompt is open |

