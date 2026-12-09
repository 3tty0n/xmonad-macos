{-# LANGUAGE OverloadedStrings #-}
module FullSpacesTests (runFullSpacesTests) where
import XMonad
import XMonad.MacOS (createSpace, destroyCurrentSpace)
import XMonad.MacOS.Engine (checkModes, initialState, makePlan, reconcile)
import XMonad.MacOS.Protocol
  (InputEvent(..), Plan(..), Placement(..), Snapshot(..), WindowMove(..),
   commandJSON)
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import Control.Monad (unless)
import Data.Aeson (Value(..), eitherDecode, encode)
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Time.Clock (addUTCTime, getCurrentTime)

check :: String -> Bool -> IO ()
check name ok = unless ok $ ioError $ userError ("FAIL: " ++ name)

screen :: Rectangle
screen = Rectangle 0 0 1200 800

cfg :: XConfig Layout
cfg = def { layoutHook = Layout (Tall 1 0 0.5 :: Tall Window)
          , workspaces = ["1","2","3"]
          , fullSpaces = True }

conf :: XConf
conf = XConf cfg

plainCfg :: XConfig Layout
plainCfg = def {layoutHook = Layout (Tall 1 0 0.5 :: Tall Window)}

wi :: Window -> Maybe SpaceId -> WindowInfo
wi w sid = WindowInfo w 123 "Terminal" "com.apple.Terminal" (show w) 10
  (Rectangle 0 0 600 800) False False "AXStandardWindow" False sid Nothing False

spaces :: [DisplaySpaces]
spaces = [DisplaySpaces 10 900
  [SpaceInfo 900 0, SpaceInfo 901 0, SpaceInfo 902 0]]

snap :: Int -> [WindowInfo] -> Snapshot
snap g ws = Snapshot g 1 [DisplayInfo 10 screen] ws (Just 1) Nothing
  True (Just spaces)

st0 :: XState
st0 = initialState cfg [DisplayInfo 10 screen]

planOf :: XState -> IO Plan
planOf s = fst <$> runX conf s makePlan

runFullSpacesTests :: IO ()
runFullSpacesTests = do
  check "fullSpaces does not combine with tiling-only"
    (case checkModes plainCfg {fullSpaces = True, tilingOnly = True} of
       Left _ -> True
       Right _ -> False)
  check "fullSpaces does not combine with park-only"
    (case checkModes plainCfg {fullSpaces = True, parkOnlyHides = True} of
       Left _ -> True
       Right _ -> False)
  check "fullSpaces may use the read-only native-Spaces layer"
    (checkModes plainCfg {fullSpaces = True, nativeSpaces = True} == Right ())

  (_, s1) <- runX conf st0 (reconcile (snap 1 [wi 1 (Just 900)]))
  check "fullSpaces binds the active Space like nativeSpaces"
    (M.lookup 900 (spaceBindings s1) == Just "1"
      && W.findTag 1 (windowset s1) == Just "1")

  -- The user shifts the window to workspace 2, bound to Space 901. Policy
  -- must not revert it; the plan asks the backend to move it.
  let shifted = s1 {windowset = W.shiftWin "2" 1 (windowset s1)}
  p1 <- planOf shifted
  check "a cross-Space shift becomes a backend move request"
    (planMoveWindows p1 == [WindowMove 1 901]
      && null (planFrames p1) && planHide p1 == [])
  (_, asked) <- runX conf shifted makePlan
  check "the move request starts a bounded pending entry"
    (M.lookup 1 (spaceMovePending asked) /= Nothing)

  -- The backend reports success in the next snapshot: the window is on
  -- Space 901, whose workspace is 2, and no further move is requested.
  (_, moved) <- runX conf shifted
    (reconcile (snap 2 [wi 1 (Just 901)]))
  check "a completed backend move is accepted"
    (W.findTag 1 (windowset moved) == Just "2")
  p2 <- planOf moved
  check "a completed move stops asking the backend"
    (planMoveWindows p2 == [])

  -- If the backend cannot move it, the deadline expires and policy returns
  -- the window to the workspace bound to its observed Space.
  now <- getCurrentTime
  let stale = shifted {spaceMovePending =
        M.singleton 1 (901, addUTCTime (-10) now)}
  (_, reverted) <- runX conf stale (reconcile (snap 3 [wi 1 (Just 900)]))
  check "a failed backend move is reverted after its deadline"
    (W.findTag 1 (windowset reverted) == Just "1")
  p3 <- planOf reverted
  check "a reverted move is no longer requested"
    (planMoveWindows p3 == [])

  -- Create/destroy are helper commands; the engine never changes Spaces.
  (_, commanded) <- runX conf s1 (createSpace >> destroyCurrentSpace)
  check "createSpace and destroyCurrentSpace queue backend commands"
    (commands commanded == [CreateSpace, DestroySpace 900])

  -- Protocol shape: moves and both commands are on the wire only in the
  -- mode that can execute them.
  case eitherDecode (encode p1) :: Either String Value of
    Right (Object o) -> check "a plan carries moveWindows"
      (case KM.lookup "moveWindows" o of
         Just (Array rows) -> length rows == 1
         _ -> False)
    _ -> ioError (userError "FAIL: move plan did not encode")
  case commandJSON CreateSpace of
    Object o -> check "createSpace command JSON" (KM.lookup "name" o == Just (String "createSpace"))
    _ -> ioError (userError "FAIL: createSpace command did not encode")
  case commandJSON (DestroySpace 900) of
    Object o -> check "destroySpace command carries the Space ID"
      (KM.lookup "name" o == Just (String "destroySpace")
        && KM.lookup "space" o == Just (Number 900))
    _ -> ioError (userError "FAIL: destroySpace command did not encode")
