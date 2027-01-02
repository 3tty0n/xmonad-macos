import XMonad
import qualified XMonad.StackSet as W
import XMonad.Util.EZConfig
import XMonad.Actions.Navigation2D
import XMonad.Actions.UpdatePointer
import XMonad.Layout.NoBorders
import XMonad.Layout.Spacing
import XMonad.Layout.MultiToggle
import XMonad.Layout.Reflect
import XMonad.Layout.Mosaic
import XMonad.Layout.ThreeColumns()
import XMonad.MacOS

main :: IO ()
main = xmonad
  $ navigation2DP def
      ("<Up>", "<Left>", "<Down>", "<Right>")
      [ ("M-",   windowGo)
      , ("M-S-", windowSwap) ]
      False  -- True wraps around the edge of the desktop arrangement
  $ additionalKeysP
      def
        { terminal = "open -a Ghostty"
        , modMask = mod4Mask -- Cmd: mod4Mask. You can combine multiple keys with .|.
        , workspaces = map show ([1..9] :: [Int]) ++ ["0"]
        , borderWidth = 2                -- 0 disables this
        , focusedBorderColor = "#ff0000" -- "#61afef"
        , normalBorderColor = "#dddddd"
        , focusFollowsMouse = False
        , logHook = updatePointer (0.5, 0.5) (0, 0)
            >> broadcastMessage (SetMosaicResizeFactor (103/100))
            >> sendMessage RepairMosaicWeights -- one-time repair of old saved shares
        , layoutHook = smartBorders $ spacing 2 $ mkToggle (single REFLECTX) $
            Tall 1 (3/100) (1/2)
            ||| ThreeColMid 1 (3/100) (1/2)     -- ThreeColMid for a centred master
            ||| Circle
            ||| Mirror (Tall 1 (3/100) (1/2))
            ||| mosaic (103/100) [1,1,1]
            ||| Full
        , manageHook = composeAll
            [ bundleId =? "com.apple.systempreferences" --> doFloat
            -- , bundleId =? "com.mitchellh.ghostty" --> doShift "2"
            -- , title =? "A window to leave alone" --> doIgnore
            ]
        , alwaysOnTop = bundleId =? "com.apple.systempreferences"
        }
      [ ("M-t", toggleFloat)
      , ("M-S-p", pause)
      , ("M-S-m", windows W.shiftMaster)
      , ("M-r", sendMessage (Toggle REFLECTX))
      , ("M-C-m", sendMessage ResetMosaicWeights) -- equalize Mosaic shares only
      -- Arrows stay on one layer, so this crosses to the floating layer and
      -- back. M-C-Space is not bound by default.
      , ("M-C-<Space>", switchLayer)
      -- Directional display focus is left out: the default M-w / M-e / M-r
      -- already pick a display by name. To add it, use M-C-<arrow>, which is
      -- also free:
      -- , ("M-C-<Up>", screenGo U False)
      -- , ("M-C-<Down>", screenGo D False)
      -- , ("M-C-<Left>", screenGo L False)
      -- , ("M-C-<Right>", screenGo R False)
      ]
  `additionalMouseBindings`
    [ ((mod1Mask, button2), MouseRaise) ]
