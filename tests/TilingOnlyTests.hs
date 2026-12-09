{-# LANGUAGE OverloadedStrings #-}
module TilingOnlyTests (runTilingOnlyTests) where
import XMonad
import XMonad.Layout.Minimize (minimize, MinimizeMsg(..))
import XMonad.MacOS.Engine (checkModes, initialState, makePlan, reconcile)
import XMonad.MacOS.Protocol (Plan(..), Placement(..), Snapshot(..))
import XMonad.Operations (sendMessage)
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import Control.Monad (unless)
import Data.List (sort)

check :: String -> Bool -> IO ()
check name ok = unless ok $ ioError $ userError ("FAIL: " ++ name)

screen :: Rectangle
screen = Rectangle 0 0 1200 800
screen2 :: Rectangle
screen2 = Rectangle 1200 0 800 800

cfg :: XConfig Layout
cfg = def { layoutHook = Layout (Tall 1 0 0.5 :: Tall Window)
          , workspaces = ["1","2"]
          , tilingOnly = True }

conf :: XConf
conf = XConf cfg

plainCfg :: XConfig Layout
plainCfg = def {layoutHook = Layout (Tall 1 0 0.5 :: Tall Window)}

wiAt :: Int -> Rectangle -> Window -> WindowInfo
wiAt d r w = WindowInfo w 123 "Terminal" "com.apple.Terminal" (show w) d
  r False False "AXStandardWindow" False Nothing Nothing False

snap :: Int -> Int -> [WindowInfo] -> Snapshot
snap g ep ws = Snapshot g ep [DisplayInfo 10 screen] ws Nothing Nothing
  False Nothing

snap2 :: Int -> Int -> [WindowInfo] -> Snapshot
snap2 g ep ws = Snapshot g ep [DisplayInfo 10 screen, DisplayInfo 20 screen2]
  ws Nothing Nothing False Nothing

st0 :: XState
st0 = initialState cfg [DisplayInfo 10 screen]

w1, w2, w3 :: WindowInfo
w1 = wiAt 10 (Rectangle 0 0 600 400) 1
w2 = wiAt 10 (Rectangle 0 400 600 400) 2
w3 = wiAt 10 (Rectangle 600 0 600 800) 3

planOf :: XConf -> XState -> IO Plan
planOf c s = fst <$> runX c s makePlan

runTilingOnlyTests :: IO ()
runTilingOnlyTests = do
  check "default mode combination is valid" (checkModes plainCfg == Right ())
  check "native Spaces and tiling-only are mutually exclusive"
    (case checkModes plainCfg {nativeSpaces = True, tilingOnly = True} of
       Left _ -> True
       Right _ -> False)
  check "park-only does not combine with tiling-only"
    (case checkModes plainCfg {tilingOnly = True, parkOnlyHides = True} of
       Left _ -> True
       Right _ -> False)
  check "park-only does not combine with native Spaces"
    (case checkModes plainCfg {nativeSpaces = True, parkOnlyHides = True} of
       Left _ -> True
       Right _ -> False)

  -- Visible windows join the display's single workspace and are all tiled.
  (_, st1) <- runX conf st0 (reconcile (snap 1 1 [w1, w2]))
  check "tiling-only admits visible windows to one workspace"
    (map (W.tag . W.workspace) (W.screens (windowset st1)) == ["1"]
      && W.findTag 1 (windowset st1) == Just "1"
      && W.findTag 2 (windowset st1) == Just "1")
  p1 <- planOf conf st1
  check "tiling-only places every visible window and hides none"
    (sort (map (\(Placement w _) -> w) (planFrames p1)) == [1,2] && planHide p1 == [])

  -- A view to another tag cannot be honored: it would have to hide the
  -- visible windows. The plan puts the screen back before rendering.
  let viewed = st1 {windowset = W.view "2" (windowset st1)}
  (p2, fixed) <- runX conf viewed makePlan
  check "tiling-only refuses to view another workspace"
    (W.currentTag (windowset fixed) == "1"
      && sort (map (\(Placement w _) -> w) (planFrames p2)) == [1,2]
      && planHide p2 == [])

  -- A shift to another workspace is corrected on the next snapshot, and the
  -- immediate plan does not move the window to the wrong display first.
  let shifted = st1 {windowset = W.shiftWin "2" 1 (windowset st1)}
  pShift <- planOf conf shifted
  check "tiling-only leaves a just-shifted window out of the plan"
    (map (\(Placement w _) -> w) (planFrames pShift) == [2] && planHide pShift == [])
  (_, corrected) <- runX conf shifted (reconcile (snap 2 1 [w1, w2]))
  check "tiling-only returns a shifted window to its display's workspace"
    (W.findTag 1 (windowset corrected) == Just "1")

  -- A new epoch rebuilds strictly from the visible windows: old ones are
  -- gone, not hidden, and the new one is tiled.
  (_, st2) <- runX conf st1 (reconcile (snap 2 2 [w3]))
  check "a tiling-only epoch rebuild drops old-Space windows"
    (W.allWindows (windowset st2) == [3]
      && W.findTag 3 (windowset st2) == Just "1")
  p3 <- planOf conf st2
  check "the rebuilt plan places only the new Space's windows"
    (map (\(Placement w _) -> w) (planFrames p3) == [3] && planHide p3 == [])

  -- Floats survive an epoch for windows that are still visible; there is no
  -- per-Space stack or layout memory.
  let floated = st1
        {windowset = W.float 1 (W.RationalRect (1/10) (1/10) (1/3) (1/3))
           (windowset st1)}
  (_, st3) <- runX conf floated (reconcile (snap 2 2 [w1, w2]))
  check "a visible float survives an epoch rebuild"
    (M.member 1 (W.floating (windowset st3)))
  p4 <- planOf conf st3
  check "the surviving float is still placed as a float"
    (length (planFrames p4) == 2)

  -- Logical minimize becomes a no-op: tiling-only must not create a
  -- WM-owned hide, so the window is unplaced but never hidden.
  let miniCfg = cfg {layoutHook = Layout (minimize (Tall 1 0 0.5 :: Tall Window))}
      miniConf = XConf miniCfg
      miniState = initialState miniCfg [DisplayInfo 10 screen]
  (_, minimized) <- runX miniConf miniState
    (reconcile (snap 1 1 [w1, w2]) >> sendMessage (MinimizeWin 1))
  p5 <- planOf miniConf minimized
  check "a tiling-only plan never asks for a hide"
    (planHide p5 == [] && map (\(Placement w _) -> w) (planFrames p5) == [2])

  -- One workspace per display, not one global workspace.
  let twoState = initialState cfg [DisplayInfo 10 screen, DisplayInfo 20 screen2]
      twoWindows = [wiAt 10 (Rectangle 0 0 600 400) 1,
                    wiAt 20 (Rectangle 1200 0 600 400) 2]
  (_, two) <- runX conf twoState (reconcile (snap2 1 1 twoWindows))
  check "two displays keep one workspace each"
    (W.currentTag (windowset two) == "1"
      && map (W.tag . W.workspace) (W.visible (windowset two)) == ["2"])
  p6 <- planOf conf two
  check "both displays' windows are tiled and nothing is hidden"
    (length (planFrames p6) == 2 && planHide p6 == [])

  -- A fixed-size window succeeds its AX writes but never reaches the target
  -- frame. Tiled, it overlaps its neighbors at its own size, so the workspace
  -- looks untiled: policy floats it at the frame it keeps instead.
  let refuser = (wiAt 10 (Rectangle 200 0 600 800) 9) {windowResists = True}
  (_, stF) <- runX conf st0 (reconcile (snap 3 1 [w1, refuser]))
  check "a resize-refusing window is floated at its observed frame"
    (M.member 9 (W.floating (windowset stF))
      && W.findTag 1 (windowset stF) == Just "1"
      && not (M.member 1 (W.floating (windowset stF))))
  pF <- planOf conf stF
  check "the float keeps its own frame while the rest tiles cleanly"
    (map (\(Placement w _) -> w) (planFrames pF) == [1, 9]
      && case [r | Placement w r <- planFrames pF, w == 9] of
           [Rectangle 200 0 600 800] -> True
           _ -> False)
  (_, stG) <- runX conf stF (reconcile (snap 4 1 [w1, refuser]))
  check "a floated refuser stays floated and is not re-floated twice"
    (M.member 9 (W.floating (windowset stG)))
