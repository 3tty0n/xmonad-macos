{-# LANGUAGE OverloadedStrings #-}
module SpaceTests (runSpaceTests) where
import XMonad
import XMonad.MacOS.Engine (initialState, makePlan, reconcile, checkpoint, restoreCheckpoint, applyWorkspaceStyle, checkModes)
import XMonad.MacOS.Protocol (InputEvent(..), Plan(..), Snapshot(..), SpaceSwitch(..), Placement(..), WindowMove(..))
import XMonad.MacOS.Spaces
import XMonad.Layout.Minimize (minimize, MinimizeMsg(..))
import XMonad.Operations (sendMessage, windows)
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Control.Monad (unless)
import Data.Aeson (Value(..), eitherDecode, encode)
import qualified Data.ByteString.Lazy.Char8 as BL
import qualified Data.Aeson.KeyMap as KM
import Data.List (sort)

check :: String -> Bool -> IO ()
check name ok = unless ok $ ioError $ userError ("FAIL: " ++ name)

screen :: Rectangle
screen = Rectangle 0 0 1200 800
screen2 :: Rectangle
screen2 = Rectangle 1200 0 800 800

cfg :: XConfig Layout
cfg = def { layoutHook = Layout (Tall 1 0 0.5 :: Tall Window)
          , workspaces = ["1","2","3"]
          , nativeSpaces = True }

conf :: XConf
conf = XConf cfg

spaces :: Integer -> [DisplaySpaces]
spaces current =
  [ DisplaySpaces 10 (fromIntegral current)
      [SpaceInfo 900 0, SpaceInfo 901 0, SpaceInfo 902 0] ]

wi :: Window -> Maybe SpaceId -> WindowInfo
wi w sid = wiAt 10 (Rectangle 0 0 600 800) w sid

wiAt :: Int -> Rectangle -> Window -> Maybe SpaceId -> WindowInfo
wiAt d r w sid = WindowInfo w 123 "Terminal" "com.apple.Terminal" (show w) d
  r False False "AXStandardWindow" False sid Nothing False

snap :: Int -> Integer -> [WindowInfo] -> Snapshot
snap g current ws = Snapshot g 1 [DisplayInfo 10 screen] ws (Just 1) Nothing
  True (Just (spaces current))

st0 :: XState
st0 = initialState cfg [DisplayInfo 10 screen]

planOf :: XState -> IO Plan
planOf s = fst <$> runX conf s makePlan

runSpaceTests :: IO ()
runSpaceTests = do
  -- Binding: display order (main first), then Mission Control order, into
  -- the configured tags; a reorder renumbers.
  let shown = M.fromList [(10, "1")]
      ds = spaces 900
      b = bindSpaces ["1","2","3"] shown ds
  check "the current Space binds to the tag already on its display"
    (M.lookup 900 b == Just "1")
  check "the next Space takes the next free configured tag"
    (M.lookup 901 b == Just "2" && M.lookup 902 b == Just "3")
  check "a Mission Control reorder renumbers the Spaces in their new order"
    (bindSpaces ["1","2","3"] shown
       [DisplaySpaces 10 902 [SpaceInfo 902 0, SpaceInfo 900 0, SpaceInfo 901 0]]
       == M.fromList [(902,"1"),(900,"2"),(901,"3")])
  check "the main display's Spaces come first; the next display continues"
    (bindSpaces ["1","2","3"] (M.fromList [(20,"1"),(10,"3")])
       [DisplaySpaces 20 1540 [SpaceInfo 1540 0, SpaceInfo 1542 0],
        DisplaySpaces 10 1633 [SpaceInfo 1633 0]]
       == M.fromList [(1540,"1"),(1542,"2"),(1633,"3")])
  check "a new Space takes the next free tag when the current tag is taken"
    (M.lookup 901 (bindSpaces ["1"] (M.fromList [(10,"1")])
       [DisplaySpaces 10 900 [SpaceInfo 900 0, SpaceInfo 901 0]])
       == Just "_space_901")
  check "only ordinary user Spaces are bound"
    (M.keys (bindSpaces ["1"] (M.fromList [(10,"1")])
       [DisplaySpaces 10 900 [SpaceInfo 900 0, SpaceInfo 950 4]])
       == [900])
  check "a fresh session numbers Spaces in Mission Control order"
    (let ordinal = bindSpaces ["1","2"] (M.fromList [(10,"1")])
           [DisplaySpaces 10 901 [SpaceInfo 900 0, SpaceInfo 901 0]]
     in M.lookup 900 ordinal == Just "1" && M.lookup 901 ordinal == Just "2")
  let placeholder = initialState cfg []
  (_, fromPlaceholder) <- runX conf placeholder
    (reconcile (snap 1 900 [wi 1 (Just 900), wi 2 (Just 901)]))
  check "the pre-snapshot placeholder display does not reserve workspace 1"
    (M.lookup 900 (spaceBindings fromPlaceholder) == Just "1"
      && M.lookup 901 (spaceBindings fromPlaceholder) == Just "2")
  check "two displays keep their own shown tags"
    (let two = bindSpaces ["1","3"] (M.fromList [(10,"1"),(20,"3")])
           [DisplaySpaces 10 900 [SpaceInfo 900 0],
            DisplaySpaces 20 910 [SpaceInfo 910 0]]
     in M.lookup 900 two == Just "1" && M.lookup 910 two == Just "3")
  check "an unobserved display keeps its tag reserved"
    (let one = bindSpaces ["1","2","3"] (M.fromList [(10,"1"),(20,"2")])
           [DisplaySpaces 10 900 [SpaceInfo 900 0, SpaceInfo 901 0]]
     in M.lookup 900 one == Just "1" && M.lookup 901 one == Just "3")
  check "a destroyed Space loses its binding"
    (M.keys b == [900,901,902]
      && M.keys (bindSpaces ["1","2","3"] shown
           [DisplaySpaces 10 900 [SpaceInfo 900 0]]) == [900])

  -- Following: each display shows the workspace bound to its active Space.
  let ws0 = windowset st0
      followed = assignScreenTags (M.fromList [(10, "2")]) ws0
  check "following a Space shows its bound workspace"
    (W.currentTag followed == "2")
  check "the focused screen identity does not change when following"
    (W.screen (W.current followed) == W.screen (W.current ws0))
  check "the displaced workspace becomes hidden"
    (sort (map W.tag (W.hidden followed)) == ["1","3"])
  check "desiredSpaces reads the bound Space of the shown workspace"
    (desiredSpaces (M.fromList [(900,"1"),(901,"2")]) followed == S.singleton 901)

  -- A Space switch (epoch bump) follows to the new active Space and reports
  -- only windows on it, while nothing on the old Space is hidden.
  (_, s1) <- runX conf st0 (reconcile (snap 1 900 [wi 1 (Just 900), wi 2 (Just 901), wi 3 (Just 901)]))
  check "a window joins the workspace bound to its Space"
    (W.findTag 2 (windowset s1) == Just "2")
  check "the active Space's workspace is on screen"
    (W.currentTag (windowset s1) == "1")
  p1 <- planOf s1
  check "the plan places only windows on the active Space"
    (map (\(Placement w _) -> w) (planFrames p1) == [1])
  check "windows on an inactive Space are never parked or minimized"
    (planHide p1 == [])
  check "a matched active Space needs no forwarded switch" (planActivateSpace p1 == Nothing)

  (_, s2) <- runX conf s1 (reconcile (snap 2 901 [wi 1 (Just 900), wi 2 (Just 901), wi 3 (Just 901)]))
  check "following the switched Space changes the workspace"
    (W.currentTag (windowset s2) == "2")
  p2 <- planOf s2
  check "after the switch only the destination Space's windows are placed"
    (sort (map (\(Placement w _) -> w) (planFrames p2)) == [2,3])
  check "the plan still hides nothing after a Space switch"
    (planHide p2 == [])

  -- M-2 without a native switch: the focused screen now shows workspace 2,
  -- whose Space is not active. The plan asks the helper to forward the
  -- shortcut but still must not minimize workspace 1, which is already
  -- off-screen on its own Space.
  let viewed = W.view "2" (windowset s1)
      asked = s1 {windowset = viewed}
  p3 <- planOf asked
  check "viewing a workspace bound to another Space asks for a native switch"
    (planActivateSpace p3 == Just (SpaceSwitch 10 901))
  check "requesting a switch does not hide the old Space's windows"
    (planHide p3 == [])

  -- A shift to another workspace is impossible in read-only mode. Until the
  -- next reconcile corrects it, the window is neither placed nor hidden, so
  -- it does not flicker into the Dock and back.
  let shiftedOnce = s1 {windowset = W.shiftWin "2" 1 (windowset s1)}
  p4 <- planOf shiftedOnce
  check "an impossible workspace move is left alone until reconciliation"
    (planHide p4 == [] && null (planFrames p4))

  -- Logical minimize on the active Space still uses the park/minimize path:
  -- the window is in its own workspace and its Space is the active one.
  let miniCfg = cfg {layoutHook = Layout (minimize (Tall 1 0 0.5 :: Tall Window))}
      miniConf = XConf miniCfg
      miniState = initialState miniCfg [DisplayInfo 10 screen]
  (_, minimized) <- runX miniConf miniState
    (reconcile (snap 1 900 [wi 1 (Just 900), wi 2 (Just 901), wi 3 (Just 901)])
      >> sendMessage (MinimizeWin 1))
  p4m <- fst <$> runX miniConf minimized makePlan
  check "a logically minimized window on the active Space is still parked"
    (planHide p4m == [1])

  -- A shift to another workspace is now possible through the WindowManagement
  -- bridge. When a move is pending, the window stays on the new workspace until
  -- the move completes or times out.
  let shifted = s1 {windowset = W.shiftWin "2" 1 (windowset s1)}
      farFuture = read "2035-01-01 00:00:00"
      shiftedWithPending = shifted {spaceMovePending = M.fromList [(1, (901, farFuture))]}
  (_, corrected) <- runX conf shiftedWithPending (reconcile (snap 3 900 [wi 1 (Just 900), wi 2 (Just 901), wi 3 (Just 901)]))
  check "a window shifted to another workspace stays there when move is pending"
    (W.findTag 1 (windowset corrected) == Just "2")
  check "restoring Space membership leaves the other Space's window alone"
    (W.findTag 2 (windowset corrected) == Just "2")

  -- A shift to a workspace with no bound Space (a configured tag beyond the
  -- last Space, or one whose Space was destroyed) can move nothing: the plan
  -- requests no move and hides nothing, and reconciliation returns the
  -- window to the workspace of its own Space.
  let cfg9 = cfg {workspaces = ["1","2","9"]}
      conf9 = XConf cfg9
      snap9 g ws = Snapshot g 1 [DisplayInfo 10 screen] ws (Just 1) Nothing
        True (Just [DisplaySpaces 10 900 [SpaceInfo 900 0, SpaceInfo 901 0]])
  (_, s9) <- runX conf9 (initialState cfg9 [DisplayInfo 10 screen])
    (reconcile (snap9 1 [wi 1 (Just 900), wi 2 (Just 901)]))
  check "a configured tag without a Space has no binding"
    (spaceForTag (spaceBindings s9) "9" == Nothing
      && spaceForTag (spaceBindings s9) "2" == Just 901)
  let shifted9 = s9 {windowset = W.shiftWin "9" 1 (windowset s9)}
  p9 <- fst <$> runX conf9 shifted9 makePlan
  check "a shift to a Space-less workspace requests no move"
    (planMoveWindows p9 == [])
  check "a window shifted to a Space-less workspace is left alone"
    (planHide p9 == [] && null (planFrames p9))
  (_, reverted9) <- runX conf9 shifted9
    (reconcile (snap9 2 [wi 1 (Just 900), wi 2 (Just 901)]))
  check "reconciliation returns the window to its own Space's workspace"
    (W.findTag 1 (windowset reverted9) == Just "1")
  check "shifting to a tag that does not exist is a no-op"
    (W.findTag 1 (W.shiftWin "7" 1 (windowset s9)) == Just "1")

  -- A Mission Control reorder renumbers the bindings without the user moving
  -- any window. The windows must follow their own Space to the new tag;
  -- a move request would instead drag them to whatever Space now wears the
  -- tag they had before the reorder.
  let reorderSnap g order cur = Snapshot g 1 [DisplayInfo 10 screen]
        [wi 1 (Just 900), wi 2 (Just 901)] (Just 1) Nothing True
        (Just [DisplaySpaces 10 cur (map (\s -> SpaceInfo s 0) order)])
  (_, re0') <- runX conf st0 (reconcile (reorderSnap 1 [900,901,902] 900))
  (_, re1) <- runX conf re0' (reconcile (reorderSnap 2 [901,900,902] 900))
  check "a reorder renumbers the bindings"
    (M.lookup 901 (spaceBindings re1) == Just "1"
      && M.lookup 900 (spaceBindings re1) == Just "2")
  check "reordered windows follow their Space, not their old tag's new Space"
    (W.findTag 1 (windowset re1) == Just "2"
      && W.findTag 2 (windowset re1) == Just "1")
  pr <- fst <$> runX conf re1 makePlan
  check "a reordered workspace plans no cross-Space move"
    (null (planMoveWindows pr))
  -- The same mismatch after a real M-S-n shift is still a move request: the
  -- window's own tag changed, so the Space is what the tag points at.
  let shiftedRe = re1 {windowset = W.shiftWin "3" 1 (windowset re1)}
  ps <- fst <$> runX conf shiftedRe makePlan
  check "an M-S-n shift still requests the cross-Space move"
    (planMoveWindows ps == [WindowMove 1 902])

  -- A window the user moved by hand, dragging it to another Space in Mission
  -- Control, keeps its new Space: the tag follows the Space and nothing is
  -- moved back.
  let handSnap g ws = Snapshot g 1 [DisplayInfo 10 screen] ws (Just 1) Nothing
        True (Just (spaces 900))
  (_, hand0) <- runX conf st0 (reconcile (handSnap 1 [wi 1 (Just 900), wi 2 (Just 901)]))
  (_, hand1) <- runX conf hand0 (reconcile (handSnap 2 [wi 1 (Just 900), wi 2 (Just 900)]))
  check "a hand-moved window follows its new Space"
    (W.findTag 2 (windowset hand1) == Just "1")
  ph <- fst <$> runX conf hand1 makePlan
  check "a hand-moved window is not moved back"
    (null (planMoveWindows ph))
  -- The next real shift from there still moves the window.
  let shiftedHand = hand1 {windowset = W.shiftWin "2" 2 (windowset hand1)}
  ph2 <- fst <$> runX conf shiftedHand makePlan
  check "a shift after a hand move still requests the move"
    (planMoveWindows ph2 == [WindowMove 2 901])

  -- Two displays: each screen follows its own active Space, and switching
  -- one display's Space does not move the other screen or the focus.
  let shown2 = M.fromList [(10, "1"), (20, "2")]
      b2 = bindSpaces ["1","2","3"] shown2
        [DisplaySpaces 10 900 [SpaceInfo 900 0, SpaceInfo 901 0],
         DisplaySpaces 20 910 [SpaceInfo 910 0]]
      ws2 = windowset (initialState cfg [DisplayInfo 10 screen, DisplayInfo 20 screen2])
      swapped = assignScreenTags (M.fromList [(10, "2"), (20, "1")]) ws2
  check "targeting workspaces across two displays swaps them without duplicates"
    (W.currentTag swapped == "2"
      && map (W.tag . W.workspace) (W.visible swapped) == ["1"]
      && map W.tag (W.hidden swapped) == ["3"])
  let st2 = initialState cfg [DisplayInfo 10 screen, DisplayInfo 20 screen2]
      sn2 g cur10 = Snapshot g 1 [DisplayInfo 10 screen, DisplayInfo 20 screen2]
        [wiAt 10 (Rectangle 0 0 600 800) 1 (Just 900)
        ,wiAt 20 (Rectangle 1200 0 600 800) 2 (Just 910)
        ,wiAt 10 (Rectangle 0 0 600 800) 3 (Just 901)]
        (Just 1) Nothing True
        (Just [DisplaySpaces 10 cur10 [SpaceInfo 900 0, SpaceInfo 901 0],
               DisplaySpaces 20 910 [SpaceInfo 910 0, SpaceInfo 911 0]])
  (_, two0) <- runX conf st2 (reconcile (sn2 1 900))
  check "two displays start on the workspaces bound to their active Spaces"
    (W.currentTag (windowset two0) == "1"
      && map (W.tag . W.workspace) (W.visible (windowset two0)) == ["3"])
  (_, two1) <- runX conf two0 (reconcile (sn2 2 901))
  check "switching one display's Space follows only that display"
    (W.currentTag (windowset two1) == "2"
      && map (W.tag . W.workspace) (W.visible (windowset two1)) == ["3"])
  p5 <- planOf two1
  check "the plan keeps both displays' active-Space windows"
    (sort (map (\(Placement w _) -> w) (planFrames p5)) == [2,3])
  check "a two-display Space switch hides nothing" (planHide p5 == [])

  -- The menu's workspace style overrides xmonad.hs and never produces a
  -- combination checkModes rejects.
  let tiled = cfg {nativeSpaces = False, tilingOnly = True}
      native' = applyWorkspaceStyle (Just "native") tiled
      virtual' = applyWorkspaceStyle (Just "virtual") cfg
  check "the macOS Spaces style turns nativeSpaces on"
    (nativeSpaces native' && not (tilingOnly native') && checkModes native' == Right ())
  check "the virtual style turns native Spaces off"
    (not (nativeSpaces virtual') && not (fullSpaces virtual'))
  check "no style keeps xmonad.hs"
    (nativeSpaces (applyWorkspaceStyle Nothing cfg))

  -- A native Space change bumps the epoch and rebuilds the screens from
  -- scratch, which put workspace 2 on the second display. Going to the main
  -- display's second Space must leave focus on the main display.
  let cfgM = cfg {workspaces = ["1","2","3","4"]}
      confM = XConf cfgM
      mainD = DisplayInfo 2 screen
      subD = DisplayInfo 1 screen2
      snM g ep cur = Snapshot g ep [mainD, subD]
        [wiAt 2 (Rectangle 0 0 600 800) 1 (Just 1540)
        ,wiAt 2 (Rectangle 600 0 600 800) 2 (Just 1540)]
        (Just 1) Nothing True
        (Just [DisplaySpaces 2 cur [SpaceInfo 1540 0, SpaceInfo 1542 0, SpaceInfo 1647 0],
               DisplaySpaces 1 1633 [SpaceInfo 1633 0]])
  (_, m0) <- runX confM (initialState cfgM [mainD, subD]) (reconcile (snM 1 1 1540))
  (pm1, m1) <- runX confM m0 (windows (W.greedyView "2") >> makePlan)
  check "M-2 asks the main display for its second Space"
    (planActivateSpace pm1 == Just (SpaceSwitch 2 1542))
  (_, m2) <- runX confM m1 (reconcile (snM 2 2 1542))
  pm2 <- planOf m2
  check "the main display's second Space keeps focus on the main display"
    (W.currentTag (windowset m2) == "2"
      && map (W.tag . W.workspace) (W.visible (windowset m2)) == ["4"]
      && planScreen pm2 == 2)

  -- Adding a window to a workspace that is not the current one must keep
  -- the windows already above its focused window.
  let stacked = W.view "1" (foldr W.insertUp (W.view "2" (windowset st2)) [4,5,6])
      stackOf tag ws = W.integrate' . W.stack . head $
        filter ((== tag) . W.tag) (W.workspaces ws)
      before = stackOf "2" stacked
      added = W.insertUpIn "2" 7 stacked
      after = stackOf "2" added
  check "adding to a visible workspace keeps its stack"
    (before == [4,5,6] && after == [7,4,5,6])
  check "adding to another workspace leaves the current one alone"
    (W.currentTag (windowset st2) == "1"
      && W.currentTag added == "1"
      && length (W.allWindows added) == 4)

  check "a target already shown on an unobserved screen is not duplicated"
    (let one = assignScreenTags (M.fromList [(10, "2")]) ws2
     in W.currentTag one == "1"
        && map (W.tag . W.workspace) (W.visible one) == ["2"])

  -- A workspace bound to another display's Space cannot be shown here.
  let offDisplay = two0
        {windowset = W.view "_space_911" (windowset two0)}
  (p7, fixedView) <- runX conf offDisplay makePlan
  check "a workspace bound to another display's Space is refused"
    (W.currentTag (windowset fixedView) == "1"
      && map (W.tag . W.workspace) (W.visible (windowset fixedView)) == ["3"]
      && planActivateSpace p7 == Nothing
      && planHide p7 == []
      && sort (map (\(Placement w _) -> w) (planFrames p7)) == [1,2])

  -- An older checkpoint kept reverse bindings (Space 3 -> workspace 2).
  -- The first snapshot with no binding scheme must migrate to ordinal order
  -- and move the windows with their Space.
  let oldState = s1
        { windowset = W.view "2" (W.shiftWin "2" 1 (windowset s1))
        , spaceBindings = M.fromList [(900,"2"),(901,"1"),(902,"3")] }
      oldValue = case checkpoint oldState of
        Object o -> Object (KM.delete "savedSpaceBindingScheme" o)
        other -> other
      migrationSnap = (snap 1 900 [wi 1 (Just 900), wi 2 (Just 901)])
        {snapRestore = Just oldValue}
  (_, migrated) <- runX conf st0 (reconcile migrationSnap)
  check "an old checkpoint migrates to ordinal Space bindings"
    (M.lookup 900 (spaceBindings migrated) == Just "1"
      && M.lookup 901 (spaceBindings migrated) == Just "2"
      && W.currentTag (windowset migrated) == "1")

  -- A partial world (one attached display missing) is not a smaller world:
  -- keep the previous one instead of freezing the unobserved display.
  let partial = (sn2 3 901) {snapSpaces = Just
        [DisplaySpaces 10 901 [SpaceInfo 900 0, SpaceInfo 901 0]]}
  (_, two2) <- runX conf two1 (reconcile partial)
  check "a partial Space world keeps the previous world"
    (W.currentTag (windowset two2) == "2"
      && map (W.tag . W.workspace) (W.visible (windowset two2)) == ["3"])

  -- A helper without the integration (or a config that did not ask for it)
  -- must keep the virtual-workspace behavior instead of freezing windows.
  let plain = Snapshot 1 1 [DisplayInfo 10 screen]
        [wi 1 Nothing, wi 2 Nothing] (Just 1) Nothing False Nothing
  (_, fallback) <- runX conf st0 (reconcile plain)
  p6 <- planOf fallback
  check "a helper without native Spaces keeps virtual workspaces"
    (not (nativeSpacesOn fallback) && length (planFrames p6) == 2)

  check "a Space without a display observation is ignored"
    (let untouched = assignScreenTags (M.fromList [(99, "2")]) ws0
     in W.currentTag untouched == W.currentTag ws0
        && map W.tag (W.hidden untouched) == map W.tag (W.hidden ws0))

  -- Wire compatibility: the new snapshot fields are additive and a plan
  -- carries a switch hint only when the workspace is bound to another Space.
  let rawSnapshot = "{\"type\":\"snapshot\",\"generation\":9,\"epoch\":2,"
        ++ "\"screens\":[{\"display\":10,\"usable\":{\"x\":0,\"y\":0,\"width\":1200,\"height\":800}}],"
        ++ "\"windows\":[{\"wid\":1,\"pid\":123,\"app\":\"A\",\"bundle\":\"b\","
        ++ "\"titleText\":\"t\",\"onDisplay\":10,"
        ++ "\"frame\":{\"x\":0,\"y\":0,\"width\":600,\"height\":800},"
        ++ "\"minimized\":false,\"ownedHidden\":false,\"space\":900,\"cgWindowID\":42}],"
        ++ "\"focused\":1,\"nativeSpaces\":true,"
        ++ "\"spaces\":[{\"display\":10,\"current\":901,"
        ++ "\"spaces\":[{\"id\":900,\"type\":0},{\"id\":901,\"type\":0}]}]}"
  case eitherDecode (BL.pack rawSnapshot) of
    Left problem -> ioError (userError ("FAIL: snapshot with spaces: " ++ problem))
    Right (SnapshotEvent decoded) -> do
      check "a snapshot decodes its native-Spaces capability"
        (snapNativeSpaces decoded)
      check "a snapshot decodes per-display Spaces"
        (fmap (map spaceCurrent) (snapSpaces decoded) == Just [901])
      check "a snapshot decodes a window's Space and CGWindowID"
        (map windowSpace (snapWindows decoded) == [Just 900]
          && map windowCGID (snapWindows decoded) == [Just 42])
    Right _ -> ioError (userError "FAIL: snapshot decoded as another event")
  case eitherDecode (encode p1) :: Either String Value of
    Right (Object o) -> check "a virtual-workspace plan omits activateSpace"
      (KM.lookup "activateSpace" o == Nothing)
    _ -> ioError (userError "FAIL: plan did not encode as an object")
  case eitherDecode (encode p3) :: Either String Value of
    Right (Object o) -> check "a native-switch plan carries display and Space"
      (case KM.lookup "activateSpace" o of
         Just (Object sw) -> KM.lookup "display" sw == Just (Number 10)
           && KM.lookup "space" sw == Just (Number 901)
         _ -> False)
    _ -> ioError (userError "FAIL: switch plan did not encode as an object")

  -- A checkpoint from before this mode must still restore; a native one
  -- carries the Space bindings forward.
  check "a new checkpoint records Space bindings"
    (case checkpoint s1 of
       Object o -> KM.lookup "savedSpaceBindings" o /= Nothing
       _ -> False)
  let oldCheckpoint = case checkpoint s1 of
        Object o -> Object (KM.delete "savedSpaceBindings" o)
        other -> other
  check "an old checkpoint without Space bindings still restores"
    (case restoreCheckpoint cfg (epoch s1) [DisplayInfo 10 screen]
            (windowInfo s1) oldCheckpoint of
       Right _ -> True
       Left _ -> False)

  -- A Space switch empties the helper's previous window list, and AX no
  -- longer enumerates the windows on the old Space. Their Space membership
  -- keeps them in the snapshot, but the generations right after the bump can
  -- still miss them while the world settles. The engine must keep the old
  -- workspace's windows, with their stack, until they are observed again --
  -- not drop them and re-tile them as new on the way back.
  let epochSnap g ep cur ws = Snapshot g ep [DisplayInfo 10 screen] ws (Just 2) Nothing
        True (Just (spaces cur))
      stackOf tag ws' = W.integrate' . W.stack . head $
        filter ((== tag) . W.tag) (W.workspaces ws')
      before = [3, 2, 1 :: Window]
  (_, sw0) <- runX conf st0
    (reconcile (snap 1 900 [wi 1 (Just 900), wi 2 (Just 900), wi 3 (Just 900)]))
  check "the workspace stacks its windows in admission order"
    (stackOf "1" (windowset sw0) == before)
  (_, sw1) <- runX conf sw0
    (reconcile (epochSnap 2 2 901 [wi 2 (Just 900)]))
  check "a window the switch generation misses stays unconfirmed, not gone"
    (M.member 1 (unconfirmed sw1) && M.member 3 (unconfirmed sw1)
       && W.member 1 (windowset sw1) && W.member 3 (windowset sw1))
  (_, sw2) <- runX conf sw1
    (reconcile (epochSnap 3 2 901
        [wi 1 (Just 900), wi 2 (Just 900), wi 3 (Just 900)]))
  check "the windows of the switched-away Space keep their stack"
    (stackOf "1" (windowset sw2) == before)
  check "and are no longer unconfirmed"
    (not (M.member 1 (unconfirmed sw2)) && not (M.member 3 (unconfirmed sw2)))

  -- A sleep/wake settle can drop a window from the snapshot for longer than
  -- the retention grace, and its Space read may not be ready when it comes
  -- back. It must return to the workspace it was last on, not to the one in
  -- view: the engine remembers every window's last workspace.
  let wakeSnap g cur ws = Snapshot g 1 [DisplayInfo 10 screen] ws (Just 2) Nothing
        True (Just (spaces cur))
  (_, wk0) <- runX conf st0
    (reconcile (snap 1 900 [wi 1 (Just 900), wi 2 (Just 901), wi 3 (Just 901)]))
  check "the engine remembers each window's last workspace"
    (lastMembership wk0 == M.fromList [(1, "1"), (2, "2"), (3, "2")])
  -- Window 2 goes missing at generation 2 and stays missing past the grace.
  (_, wk1) <- runX conf wk0 (reconcile (wakeSnap 2 901 [wi 1 (Just 900), wi 3 (Just 901)]))
  (_, wk2) <- runX conf wk1 (reconcile (wakeSnap 3 901 [wi 1 (Just 900), wi 3 (Just 901)]))
  (_, wk3) <- runX conf wk2 (reconcile (wakeSnap 4 901 [wi 1 (Just 900), wi 3 (Just 901)]))
  (_, wk4) <- runX conf wk3 (reconcile (wakeSnap 5 901 [wi 1 (Just 900), wi 3 (Just 901)]))
  (_, wk5) <- runX conf wk4 (reconcile (wakeSnap 6 901 [wi 1 (Just 900), wi 3 (Just 901)]))
  check "a window missed past the retention grace leaves the window set"
    (not (W.member 2 (windowset wk5)))
  -- The user switches back to the first Space; window 2 comes back with its
  -- Space read not ready, on the workspace in view. It must return to the
  -- workspace it was last on, not join the one in view.
  (_, wk6) <- runX conf wk5
    (reconcile (wakeSnap 7 900 [wi 1 (Just 900), wi 2 Nothing, wi 3 (Just 901)]))
  check "the re-admitted window returns to its remembered workspace"
    (W.findTag 2 (windowset wk6) == Just "2"
      && W.currentTag (windowset wk6) == "1")
  check "the remembered workspace survives the re-admission"
    (lastMembership wk6 == M.fromList [(1, "1"), (2, "2"), (3, "2")])
