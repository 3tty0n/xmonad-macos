#!/usr/bin/env python3
"""Static packaging/protocol guards; not a Haskell compiler or macOS runtime test."""
from pathlib import Path
import plistlib, re
root=Path(__file__).resolve().parents[1]
checks=0
def check(value, message):
    global checks
    assert value, message
    checks += 1
def at(pattern, text):
    """Offset of a pattern, or -1. Formatting-independent, unlike `in`."""
    m=re.search(pattern,text)
    return m.start() if m else -1
for path in (root/'src').rglob('*.hs'):
    src=path.read_text()
    for module in re.findall(r'^import\s+(?:qualified\s+)?(XMonad(?:\.[A-Za-z0-9_]+)*)',src,re.M):
        check((root/'src'/(module.replace('.','/')+'.hs')).is_file(),f'{path}: missing {module}')
    check('import Graphics.X11' not in src, f'X11 dependency leaked into {path}')
for name in ['README.md','LICENSE','docs/DESIGN.md','docs/COMPATIBILITY.md','docs/PROTOCOL.md','docs/TESTING.md','docs/UPSTREAM.md','native/Pointer.swift']:
    check((root/name).is_file(), f'Missing deliverable {name}')
icon=(root/'native/icon.svg').read_text()
check('m15.478 65.584' not in icon and 'm17.44 70.017' not in icon,
      'App icon must not copy the upstream xmonad X paths')
check('λ tiled' in icon and 'Hans Heintze' not in icon,
      'App icon is the tiled λ mark, not the Heintze glyph')
check('#3c3844' in icon, 'App icon plate should stay the original dark squircle')
check('tiled λ' in (root/'native/menubar.svg').read_text(),
      'Menu bar template must keep the tiled λ mark')
info=plistlib.loads((root/'native/Info.plist').read_bytes())
check(info['CFBundleIdentifier']=='org.xmonad.XMonadMac','Bundle identity changed')
check(info['LSUIElement'] is True,'Menu bar app flag missing')
check(info['LSMinimumSystemVersion']=='13.0','Deployment targets disagree')
cabal_version=re.search(r'^version:\s*(\S+)',(root/'xmonad-macos.cabal').read_text(),re.M).group(1)
check(info['CFBundleShortVersionString']==cabal_version,
      'Info.plist and xmonad-macos.cabal must carry the same version')
changelog=root/'CHANGELOG.md'
check(not changelog.is_file()
      or re.search(rf'^## {re.escape(cabal_version)} - \d{{4}}-\d{{2}}-\d{{2}}$',
                   changelog.read_text(),re.M),
      f'CHANGELOG.md has no dated section for {cabal_version}')
check('Paths_xmonad_macos' in (root/'xmonad-macos.cabal').read_text(),
      'xmonad --version needs the generated Paths module')
app=(root/'native/App.swift').read_text()
for literal in ['--no-startup','--dry-run','--validate-config','--self-test','runToken','checkpoint','O_NOFOLLOW','recompileConfig','--recompile','Open xmonad.hs','PointerTap','mouseFloat']:
    check(literal in app, f'Missing native contract {literal}')
ax=(root/'native/Accessibility.swift').read_text()
# Ordering, not text: -1 on a missing side fails the comparison too.
check(0 <= at(r'try journal\.add\(entry\)',ax) < at(r'r\.hideRequestedAt\s*=\s*Date\(\)',ax),
      'Journal must precede hiding')
check('parkingSpot' in ax and 'onAnyDisplay' in ax,'Off-screen parking missing')
wire=(root/'native/Wire.swift').read_text()
check('workspaceRow' in wire,'Workspace indicator missing')
check('beginPointerDrag' in ax and 'pointerDrag?.wid' in ax,'Native pointer drag safety missing')
check('runAXSelfTest' in ax and 'readBackMatched' in ax,'AX self-test/read-back missing')
check('pointerPendingPoint' in app and 'pointerUpdateInFlight' in app,'Pointer AX updates are not coalesced')
check('reply(toApplicationShouldTerminate' not in app and 'restored.wait(timeout:' in app,
      'Quit must bound its wait instead of replying on the undrained main queue')
border=(root/'native/Border.swift').read_text()
check('dockWindow' in border and 'orderFrontRegardless' in border,
      'Borders must sit below the Dock and menu bar, or they draw over a revealed Dock')
check('hole(in' in border and 'occluders(of' in border,
      'Unfocused borders must clip out the windows above them, focused or not')
check('animationBehavior' in border and 'alphaValue' in border,
      'Focus border must not orderOut and fade back in after a workspace switch')
check(at(r'panels\s*:\s*\[\s*UInt64\s*:\s*NSPanel\s*\]',border) >= 0
      and at(r'private var focused\s*:\s*NSPanel\?',border) < 0,
      'Each window keeps its own border panel so a focus change does not swap panels')
check('tracesFocusBorder' in wire and 'tracesFocusBorder' in app,
      'Focus border visibility is decided by a portable helper')
check('borderPin' in app and 'plan.focus' in app,
      'Focus border pins only to an explicit focus request, not every plan')
check('borderRest' not in app and 'rest.isEmpty ?' not in app,
      'Empty overlay rest must clear unfocused borders instead of reusing the last workspace')
# Private symbols are allowed only in the opt-in, dynamically loaded,
# read-only native-Spaces reader. Comments in Accessibility.swift may name
# them; calls may not appear there.
ax_code = re.sub(r'//[^\n]*', '', ax)
check('_AXUIElementGetWindow' not in ax_code
      and not re.search(r'\b_?(?:CGS|SLS)[A-Z]\w*\s*\(', ax_code),
      'Private API introduced outside NativeSpaces.swift')
spaces=root/'native/NativeSpaces.swift'
check(spaces.is_file(), 'Native Spaces reader missing')
space_code=spaces.read_text()
check('dlopen' in space_code and 'dlsym' in space_code,
      'Private Space symbols must be resolved at runtime, not linked')
check('_AXUIElementGetWindow' in space_code
      and 'CGSCopyManagedDisplaySpaces' in space_code
      and 'CGSCopySpacesForWindows' in space_code,
      'Native Spaces reader is missing a read-only symbol')
check(not re.search(r'\bCGS\w*(?:Set|Move|Add|Remove)\w*\s*\(', space_code),
      'Native Spaces integration must stay read-only')
check('CGSManagedDisplaySet' not in space_code and 'CGSSpaceSet' not in space_code,
      'Native Spaces integration must not call a private setter')
check('native/NativeSpaces.swift' in (root/'scripts/build-native.sh').read_text(),
      'Native build omits the read-only Spaces reader')
check('look.nativeSpaces' in app,
      'Native Spaces must be opt-in through the configure handshake')
engine=(root/'src/XMonad/MacOS/Engine.hs').read_text()
check('pendingFocus' in engine and 'AckEvent' in engine,'Focus requests use action ids and native acks')
check('rescreenWith' in engine,'Display affinity survives reconnects')
check('normalBorderColor' in (root/'src/XMonad/Config.hs').read_text(),'Unfocused border colour missing')
check('mouseBindings' in (root/'src/XMonad/Config.hs').read_text(),'mouseBindings missing from the default config')
check('0.45' in ax,'Scan total latency budget missing')
check('AppScanBackoff' in wire and 'scanBackoff' in ax,
      'A repeatedly timing-out app must enter a bounded scan cooldown')
check('unresponsive: unresponsivePIDs.contains' in ax and 'ax-unresponsive' in wire,
      'An unresponsive app must retain known windows without authorizing mutations')
check('scanMs' in app and 'scanTimeouts' in app,
      'Scan duration and timeout counts must be visible in status/doctor')
check('AX queue did not restore within 8s' in app,
      'A paused helper must not wait forever on a wedged AX queue')
recovery=(root/'native/Recovery.swift').read_text()
check('RecoveryEnvelope' in recovery and 'currentVersion' in recovery,
      'Recovery journal needs a versioned envelope')
check('quarantineURL' in recovery and '.corrupt-' in recovery,
      'A corrupt recovery journal must be preserved, not discarded')
check('--recover-report' in app
      and '--recover-report' in (root/'src/XMonad/MacOS/CLI.hs').read_text(),
      'The redacted recovery report must be reachable from the CLI')
check('native/Recovery.swift' in (root/'scripts/build-native.sh').read_text(),
      'Native build omits the recovery journal')
check('native/Recovery.swift' in (root/'scripts/test-portable.sh').read_text(),
      'Portable tests omit the recovery journal')
fixture=root/'tests/AXFixture.swift'
harness=root/'tests/ax_harness.py'
check(fixture.is_file() and harness.is_file(),
      'The native AX fixture and driver must exist')
check('--allow-desktop' in harness.read_text(),
      'The desktop harness must require explicit consent')
check('ax-test' in (root/'Makefile').read_text(),
      'The desktop harness needs a make target')
device_test=root/'scripts/test-device.sh'
check(device_test.is_file(), 'The automated real-machine test script must exist')
if device_test.is_file():
    device=device_test.read_text()
    check('device-test' in (root/'Makefile').read_text(),
          'The automated real-machine test needs a make target')
    check('--allow-desktop' in device,
          'The device test must pass explicit desktop consent to the harness')
    check('trap' in device and 'build-engine.sh' in device,
          'The device test must restore the user config on exit, including failures')
    check('example/xmonad.hs' in device,
          'The device test must run the example config, not the personal one')
    check('test-device' in (root/'docs/TESTING.md').read_text(),
          'The device test must be documented')
check('resizeFloor' in ax and 'AXMinSize' in ax,'Resize floor must read AX minimum size')
check('takeAck' in ax and 'actionFirstSeen' in ax,'Native action acknowledgement missing')
check('tilingOnly' in engine and 'checkModes' in engine,'Public tiling-only mode missing')
check('parkOnly' in ax and 'parkOnly' in app,'Park-only hide mode is not threaded through')
check('tilingOnly' in wire and 'parkOnly' in wire,
      'The configure handshake does not carry the public modes')
check('fullSpaces' in engine and 'planMoveWindows' in engine,
      'The Option C control plane is missing from policy')
check('SpacesControlRequest' in wire and 'SpacesControlClient' in app,
      'The Option C backend client is not wired into the helper')
check('native/SpacesControl.swift' in (root/'scripts/build-native.sh').read_text(),
      'Native build omits the Spaces control client')
native_code = ''.join(path.read_text() for path in (root/'native').glob('*.swift'))
check('csrutil' not in native_code and 'task_for_pid' not in native_code
      and 'mach_inject' not in native_code,
      'The app must not disable SIP or inject into another process')
check('session.json' in app or 'Paths.session' in app,'Helper-restart session persistence missing')
check('additionalMouseBindings' in (root/'src/XMonad/Util/EZConfig.hs').read_text(),
      'additionalMouseBindings missing')
check('not (ownedHidden wi)' in engine,'Do not follow WM-owned hide animations')
check('onScreenWorkspace' in engine and 'W.findTag w ws' in engine,
      'Observed focus must not switch to a hidden workspace')
protocol=(root/'src/XMonad/MacOS/Protocol.hs').read_text()
check('Recompile -> named "recompile"' in protocol,'Recompile command protocol missing')
check('MouseFloatEvent' in protocol,'Mouse float protocol missing')
config=(root/'src/XMonad/Config.hs').read_text()
# Bind-and-reach rather than an exact source line, so refactoring the config
# cannot silently drop the safe recompile path.
check(re.search(r'xK_q\s*\)\s*,\s*recompile', config),'M-q must recompile the config')
check(re.search(r'xK_q\s*\)\s*,\s*quit', config),'M-S-q must quit')
macos=(root/'src/XMonad/MacOS.hs').read_text()
check(re.search(r'recompile\s*=\s*request Recompile', macos),'Recompile must reach the helper')
check(re.search(r'quit\s*=\s*request Quit', macos),'Quit must reach the helper')
native_build=(root/'scripts/build-native.sh').read_text()
check('native/Pointer.swift' in native_build,'Native build omits pointer backend')
check('native/Install.swift' in native_build,'Native build omits the bundled installer')
package=(root/'scripts/package.sh').read_text()
check('stage_kit' in package and 'stage_kit' in (root/'scripts/install.sh').read_text(),
      'The release bundle and make install must ship the same kit')
check('Contents/Helpers' in package and 'Contents/Helpers' in (root/'native/Install.swift').read_text(),
      'The bundled engine must live where the installer looks for it')
check('@loader_path' in package,'The bundled engine must carry its non-system libraries')
check('scripts/package.sh' in (root/'.github/workflows/release.yml').read_text(),
      'The release workflow must build with package.sh')
entitlements=plistlib.loads((root/'native/XMonadMac.entitlements').read_bytes())
check(isinstance(entitlements, dict), 'Entitlements file must be a parseable plist')
native_build_text=(root/'scripts/build-native.sh').read_text()
check('--entitlements' in native_build_text and '--options runtime' in native_build_text,
      'Native build must sign with hardened runtime and entitlements')
check('Developer ID Application:' in package and 'NOTARY_APPLE_ID' in package
      and 'notarized' in package.lower(),
      'Developer ID packages must require notarization credentials')
check('macos-26' in (root/'.github/workflows/release.yml').read_text(),
      'Portable checks must also run on the newest macOS runner')
check('threadActive' in (root/'native/EventTap.swift').read_text(),
      'EventTap must clear its thread state so a tap can retry after a grant')
check('inputMonitoringGranted' in app and 'stageManagerEnabled' in app
      and 'Privacy_Accessibility' in app and 'Privacy_InputMonitoring' in app,
      'Permission diagnosis and Settings deep links missing')
check('activateApplication' in (root/'native/Accessibility.swift').read_text()
      and 'activateApplication' in (root/'native/Prompt.swift').read_text()
      and 'activate(options:' not in (root/'native/Accessibility.swift').read_text()
      and (root/'native/Prompt.swift').read_text().count('activate(options:') == 1,
      'Activation must go through the macOS 14 migrate helper')
check('NSVisualEffectView' in (root/'native/Prompt.swift').read_text()
      and 'NSEvent.mouseLocation' in (root/'native/Prompt.swift').read_text(),
      'Prompt must use a material background on the pointer display')
check('tapDisabledByTimeout' in (root/'native/Keyboard.swift').read_text()
      and 'tapDisabledByTimeout' in (root/'native/Pointer.swift').read_text()
      and 'return handler(type, event)' in (root/'native/EventTap.swift').read_text(),
      'Tap re-enable must reach handlers so stale key state is cleared')
check('displayID(for:' in app and 'CGDisplayBounds' in app
      and 'CGMainDisplayID' in (root/'native/Border.swift').read_text(),
      'Display IDs must fall back to bounds and borders must use the main display')
check('Restart XMonadMac' in app and 'restartApp' in app,'Restart menu item missing')
check('LogFiles.prune' in app and 'pruneLogsDefaultsKey' in app,'Old log deletion option missing')
check('forwardToLog(engineLog)' in app,'Engine output must follow bridge.log rotation')
install=(root/'scripts/install.sh').read_text()
check('build-kit' in install, 'Install integration missing build-kit')
check("sed -n 's/^designated => //p' || true" in install,
      'First install must not abort when codesign has nothing to read')
check('scripts/recompile-installed.sh' not in install and 'scripts/autostart.sh' not in install,
      'Installed instance must not copy shell recompile/autostart helpers')
check('rm -f "$SUPPORT/recompile.sh"' in install,
      'Install should remove leftover copied recompile/autostart helpers')
cli=(root/'src/XMonad/MacOS/CLI.hs').read_text()
check("bin/xmonad-engine" not in install and 'xmonad-engine" "$HOME/.local/bin/xmonad"' in install,
      'xmonad must be the compiled config binary')
check('recompileInstalled' in cli and 'launchPlist' in cli,
      'Recompile and autostart must live in the Haskell CLI')
for command in ['status','recompile','--restart','autostart','self-test','recover','start','doctor']:
    check(f'"{command}"' in cli, f'CLI is missing {command}')
for gone in ['recompile-installed.sh','autostart.sh','doctor.sh','recover.sh','reload.sh','run.sh','prepare-config.sh']:
    check(not (root/'scripts'/gone).exists(), f'{gone} belongs in the Haskell CLI, not scripts/')
check(not (root/'tests'/'ops_smoke.sh').exists(), 'Atomic recompile belongs in CoreTests, not ops_smoke.sh')
check('mouseMask' in engine and 'floatObservedWindow' in engine,'Haskell mouse policy integration missing')
check('isDialog --> doFloat' in engine,'Dialogs must float by default')
check('isAccessory --> doFloat' in engine,'Accessory app windows must float by default')
check('onScreenApplicationPIDs' in app and 'accessory: accessory' in app,
      'Accessory apps with on-screen windows must be scanned')
check('sizeSettable || accessory' in wire,'Fixed-size accessory windows must be eligible to float')
check('refreshDescriptor' in ax and 'var descriptor: AppDescriptor' in ax,
      'An accessory policy change after the first scan must reach existing records')
check('axHasTabGroupChild' in ax and 'tabSibling' in ax,
      'Native tab siblings must not look like same-frame ambiguity')
check('addTabbedWindow' in (root/'tests/AXFixture.swift').read_text(),
      'The AX fixture must cover native tabs')
check('subroleText' in (root/'src/XMonad/MacOS/Types.hs').read_text(),'Window subrole missing from protocol types')
check('isManagedPopupSubrole' in wire and 'cgWindowIsApplicationLayer' in wire,'Popup admission helpers missing')
check('bundleOmitsOnScreenCGWindows' in wire,'Chrome CGWindow omission helper missing')
check('parkedOffDisplay' in wire and 'cgShowsOriginal' in wire,'Hide verification against the window server missing')
check('parksByMinimizing' in wire and 'com.apple.finder' in wire,'Finder must hide by minimizing, not parking')
check('processStartTime' in wire and 'KERN_PROC_PID' in wire,'Process instance identity helper missing')
check('processStartTime(app.processIdentifier)' in app,'Apps without a launch date must still get a process instance')
check('windowEligible' in ax,'Popup window admission missing')
check('windowRoleIsEligible' in wire and 'reportsAsWindowRole' in wire,
      'Emacs AXTextField / empty-subrole admission helpers missing')
check('axWindowRoot' in ax and 'axSameWindow' in ax,
      'Focus must walk from an Emacs text area to its window')
check('cgMatchesAXFrame' in ax and 'cgMatchesAXFrame' in wire,
      'On-screen match must allow a titlebar-sized AX/CG slop')
check('focusedAXWindow' in ax and 'frontmostApplication' in ax,'Chromium focus fallback missing')
check('AXEnhancedUserInterface' in ax and 'withImmediateAXGeometry' in ax,'Chromium geometry write fallback missing')
check('AXDialog' in wire and 'AXSystemDialog' in wire,'Popup subroles missing')
check('isDialog' in (root/'src/XMonad/Hooks/ManageHelpers.hs').read_text(),'isDialog helper missing')
nav=(root/'src/XMonad/Actions/Navigation2D.hs').read_text()
check('lineNavigation' in nav and 'centerNavigation' in nav and 'sideNavigation' in nav,
      'Directional navigation strategies missing')
check('windowGo' in nav and 'windowSwap' in nav and 'screenGo' in nav and 'screenSwap' in nav,
      'Directional navigation actions missing')
check('withNavigation2DConfig' in nav and 'additionalNav2DKeysP' in nav,
      'Directional navigation config plumbing missing')
check('addWrapping' in nav and 'wrapOffsets' in nav,
      'Wrap-around navigation missing')
check('windowInfo' in nav,'Navigation must read the observation, not the layout')
loggers=(root/'src/XMonad/Util/Loggers.hs').read_text()
check('logCurrent' in loggers and 'logTitles' in loggers and 'logClassnames' in loggers,
      'XMonad loggers missing')
check('fixedWidthL' in loggers and 'onLogger' in loggers,'Logger formatting missing')
check('date' in loggers and 'logCmd' in loggers,'System loggers missing')
wc=(root/'src/XMonad/Util/WorkspaceCompare.hs').read_text()
check('WorkspaceSort' in wc and 'getSortByXineramaRule' in wc and 'filterOutWs' in wc,
      'Workspace comparison helpers missing')
pp=(root/'src/XMonad/Hooks/StatusBar/PP.hs').read_text()
check('XMonad.Util.WorkspaceCompare' in pp and 'getSortByIndex =' not in pp,
      'The workspace sorts belong in XMonad.Util.WorkspaceCompare, not PP')
cws=(root/'src/XMonad/Actions/CycleWS.hs').read_text()
check('wsTypeToPred' in cws and 'moveTo :: Direction1D -> WSType -> X ()' in cws,
      'CycleWS must cycle by workspace type, not only by config order')
bsp=(root/'src/XMonad/Layout/BinarySpacePartition.hs').read_text()
check('emptyBSP' in bsp and 'ResizeDirectional' in bsp and 'SplitShiftDirectional' in bsp,
      'BinarySpacePartition resize messages missing')
check('TreeBalance' in bsp and 'FocusParent' in bsp and 'SelectMoveNode' in bsp,
      'BinarySpacePartition tree messages missing')
check('import XMonad.Util.XUtils' not in bsp and 'import XMonad.Layout.WindowArranger' not in bsp,
      'BSP must not depend on the unported X11 drawing modules')
gn=(root/'src/XMonad/Actions/GroupNavigation.hs').read_text()
for api in ['nextMatch','nextMatchOrDo','nextMatchWithThis','historyHook','isOnAnyVisibleWS']:
    check(api in gn, f'GroupNavigation is missing {api}')
check('import Graphics.X11' not in gn and 'import Control.DeepSeq' not in gn,
      'GroupNavigation must stay free of X11 and deepseq')
dw=(root/'src/XMonad/Actions/DynamicWorkspaces.hs').read_text()
check('DynamicWorkspaceState' in dw and 'getSortByIndex' in dw,
      'DynamicWorkspaces must keep the index map and the ported sort')
check(all(a in dw for a in ['withWorkspace','selectWorkspace','renameWorkspace',
                            'addWorkspacePrompt','appendWorkspacePrompt']),
      'DynamicWorkspaces must keep the prompt entry points')
check('XMonad.Prompt.Workspace' in dw,
      'DynamicWorkspaces must use the ported XMonad.Prompt')
pr=(root/'src/XMonad/Prompt.hs').read_text()
check('safeDirPrompt' not in pr and 'compgen' not in pr,
      'Prompt must not export the compgen-based helpers')
sh=(root/'src/XMonad/Prompt/Shell.hs').read_text()
check('safeDirPrompt' not in sh.split('module XMonad.Prompt.Shell')[1].split(') where')[0],
      'Shell must not export safeDirPrompt')
wg=(root/'src/XMonad/Actions/WindowGo.hs').read_text()
check(all(a in wg for a in ['raiseVar','raiseBrowser','raiseEditor']),
      'WindowGo must keep the browser/editor raisers')
crws=(root/'src/XMonad/Actions/CycleRecentWS.hs').read_text()
check('recentWS' in crws and 'toggleRecentWS' in crws and 'unView' in crws,
      'CycleRecentWS must keep the portable recency, toggle and unView policy')
check('repeatableSt' not in crws and 'grabKeyboard' not in crws,
      'CycleRecentWS must not pull in the unported keyboard-grab cyclers')
mosaic=(root/'src/XMonad/Layout/Mosaic.hs').read_text()
check('Aspect' in mosaic and 'SlopeMod' in mosaic and '"Mosaic"' in mosaic,
      'Mosaic layout missing its aspect messages or description')
rtc=(root/'src/XMonad/Layout/ResizableThreeCol.hs').read_text()
check('ResizableThreeColMid' in rtc and 'MirrorResize' in rtc,
      'ResizableThreeCol must define both variants and re-export MirrorResize')
check('import XMonad.Layout.ResizableTile (MirrorResize(..))' in rtc,
      'ResizableThreeCol must reuse the ported ResizableTile helper')
uptr=(root/'src/XMonad/Actions/UpdatePointer.hs').read_text()
check('updatePointer' in uptr and 'MovePointer' in uptr,
      'UpdatePointer must move the pointer through a native command')
check('movePointer' in (root/'src/XMonad/MacOS/Protocol.hs').read_text(),
      'movePointer protocol missing')
check('CGWarpMouseCursorPosition' in app and 'isDragging' in app,
      'Pointer warp must be a public CGWarpMouseCursorPosition that skips a drag')
for path in (root/'scripts').glob('*.sh'):
    check(path.read_text().startswith('#!/bin/bash'), f'Wrong shell: {path}')
    check(path.stat().st_mode & 0o111, f'Not executable: {path}')
print(f'PASS: {checks} static source/packaging checks (not SDK/GHC compilation)')
