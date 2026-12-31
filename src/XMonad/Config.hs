-- The default config, and the key bindings it installs. Everything here can
-- be replaced field by field from your own xmonad.hs.
{-# LANGUAGE TypeFamilies, TypeOperators #-}
module XMonad.Config (Default(..), defaultConfig, defaultKeys, defaultMouse) where
import XMonad.Core
import XMonad.Layout
import XMonad.MacOS (quit, recompile)
import XMonad.Operations
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import Data.Bits ((.|.))
import Data.Function (on)
import Data.List (nubBy)

-- data-default's class, so `def` also builds a PP as it does upstream.
class Default a where def :: a
instance a ~ Choose Tall (Choose (Mirror Tall) Full) => Default (XConfig a) where
  def = defaultConfig

defaultConfig :: XConfig (Choose Tall (Choose (Mirror Tall) Full))
defaultConfig = XConfig
  { terminal = "open -a Terminal"
  , modMask = mod1Mask
  , workspaces = map show ([1..9] :: [Int]) ++ ["0"]
  , layoutHook = Tall 1 (3/100) (1/2) ||| Mirror (Tall 1 (3/100) (1/2)) ||| Full
  , keys = defaultKeys
  , manageHook = mempty
  , alwaysOnTop = pure False
  , startupHook = pure ()
  , logHook = pure ()
  , windowChangeHook = \_ _ _ -> pure ()
  , borderWidth = 1
  , focusedBorderColor = "#ff0000"
  , normalBorderColor = "#dddddd"
  , focusFollowsMouse = True
  , mouseBindings = defaultMouse
  , nativeSpaces = False
  , tilingOnly = False
  , parkOnlyHides = False
  , fullSpaces = False
  }

defaultMouse :: XConfig Layout -> M.Map (KeyMask, Button) MouseAction
defaultMouse c = M.fromList
  [ ((modMask c, button1), MouseMove)
  , ((modMask c, button3), MouseResize)
  ]

-- Upstream's bindings, with the same keys doing the same things: mod-Return
-- makes the focused window the master, mod-shift-Return launches a terminal.
defaultKeys :: XConfig Layout -> M.Map (KeyMask,KeySym) (X ())
-- When shift is already in modMask, the plain and shifted variants are
-- the same chord, so keep the plain action rather than letting the
-- shifted one overwrite it.
defaultKeys c = M.fromList (nubBy ((==) `on` fst)
                            (windowKeys ++ layoutKeys ++ sessionKeys
                             ++ workspaceKeys ++ screenKeys))
  where
    m = modMask c
    shift = m .|. shiftMask

    windowKeys =
      [ ((m,xK_Return),windows W.swapMaster)
      , ((m,xK_j),windows W.focusDown)
      , ((m,xK_k),windows W.focusUp)
      , ((m,xK_Tab),windows W.focusDown)
      , ((m,xK_m),windows W.focusMaster)
      , ((shift,xK_j),windows W.swapDown)
      , ((shift,xK_k),windows W.swapUp)
      , ((shift,xK_c),kill)
      , ((m,xK_t),withFocused $ windows . W.sink)
      ]

    layoutKeys =
      [ ((m,xK_h),sendMessage Shrink)
      , ((m,xK_l),sendMessage Expand)
      , ((m,xK_comma),sendMessage $ IncMasterN 1)
      , ((m,xK_period),sendMessage $ IncMasterN (-1))
      , ((m,xK_space),sendMessage NextLayout)
      , ((shift,xK_space),setLayout $ layoutHook c)
      , ((m,xK_n),refresh)
      ]

    sessionKeys =
      [ ((shift,xK_Return),spawn $ terminal c)
      , ((m,xK_q),recompile)
      , ((shift,xK_q),quit)
      ]

    -- View a workspace, or send the focused window to it.
    workspaceKeys =
      [ ((m .|. extra,key),windows (action tag))
      | (tag,key) <- zip (workspaces c) ([xK_1..xK_9] ++ [xK_0])
      , (action,extra) <- [(W.greedyView,0),(W.shift,shiftMask)]
      ]

    -- The same, for the workspace showing on another screen. Screen 0 is
    -- the main display; screens after it follow the physical arrangement,
    -- left to right then top to bottom.
    screenKeys =
      [ ((m .|. extra,key),screenWorkspace sc >>= flip whenJust (windows . action))
      | (sc,key) <- zip [0..] [xK_w,xK_e,xK_r]
      , (action,extra) <- [(W.view,0),(W.shift,shiftMask)]
      ]
