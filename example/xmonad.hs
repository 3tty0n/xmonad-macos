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
  -- Directional navigation, exactly as xmonad-contrib documents it: the
  -- (up, left, down, right) tuple is on the arrow keys, which the default
  -- keymap leaves free. M-<arrow> focuses the window in that direction,
  -- M-S-<arrow> swaps this window with it, and nothing has to be removed
  -- from the defaults (M-h/j/k/l stay Shrink/Expand and focus).
  $ navigation2DP def
      ("<Up>", "<Left>", "<Down>", "<Right>")
      [ ("M-",   windowGo)
      , ("M-S-", windowSwap) ]
      False  -- True wraps around the edge of the desktop arrangement
  $ additionalKeysP
      def
        { terminal = "open -a Ghostty"
        , modMask = mod1Mask -- Cmd: mod4Mask. You can combine multiple keys with .|.
        -- Ten workspaces: M-1..M-9 then M-0; M-S-N moves the focused window.
        , workspaces = map show ([1..9] :: [Int]) ++ ["0"]
        -- spacing 4 means a four-point inset on each window edge (eight between tiles).
        , borderWidth = 2                -- 0 disables this
        , focusedBorderColor = "#ff0000" -- "#61afef"
        , normalBorderColor = "#dddddd"
        -- Focus follows the mouse, and the pointer follows the focus: moving
        -- onto a window focuses it, and a keyboard focus change brings the
        -- pointer to the centre of the window it landed on.
        , focusFollowsMouse = False
        -- Opt-in: bind native Mission Control Spaces to workspaces one-to-one
        -- instead of paging windows off-screen. Read-only, falls back to the
        -- virtual workspaces above. See docs/SPACES.md.
        -- , nativeSpaces = True
        -- Option B, public APIs only: tile only the active native Space's
        -- visible windows with one workspace per display (no hiding), or
        -- keep virtual workspaces but park hides without minimizing them.
        -- These are mutually exclusive with nativeSpaces and each other.
        -- , tilingOnly = True
        -- , parkOnlyHides = True
        -- Option C control plane: instant switching/create/destroy/moves via
        -- an externally installed privileged backend. No SIP/injection code is
        -- shipped here. Pair with "M-C-n"/"M-C-d" createSpace/destroyCurrentSpace.
        -- , fullSpaces = True
        , logHook = updatePointer (0.5, 0.5) (0, 0)
            >> broadcastMessage (SetMosaicResizeFactor (103/100))
            >> sendMessage RepairMosaicWeights -- one-time repair of old saved shares
        -- smartBorders drops the border when a lone window fills the tile.
        -- M-r flips the current layout left to right.
        , layoutHook = smartBorders $ spacing 15 $ mkToggle (single REFLECTX) $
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
        -- System Settings windows float (above) and stay in front of the
        -- tiling, even when another application has the focus.
        , alwaysOnTop = bundleId =? "com.apple.systempreferences"
        }
      [ ("M-f", toggleFloat)
      , ("M-t", toggleFloat)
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
