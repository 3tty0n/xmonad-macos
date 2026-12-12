-- Adapted from xmonad-contrib XMonad.Prompt.Workspace (BSD-3-Clause),
-- Copyright (c) 2007 Andrea Rossato, David Roundy and the Xmonad Community.
module XMonad.Prompt.Workspace
  ( workspacePrompt
  , Wor(..)
  ) where
import XMonad hiding (workspaces)
import XMonad.Prompt
import qualified XMonad.StackSet as W
import XMonad.Util.WorkspaceCompare (getSortByIndex)

newtype Wor = Wor String

instance XPrompt Wor where
  showXPrompt (Wor x) = x

-- | Prompt for a workspace tag, completing the configured ones, and run the
-- job on the typed tag.
workspacePrompt :: XPConfig -> (String -> X ()) -> X ()
workspacePrompt c job = do
  ws <- gets (W.workspaces . windowset)
  sort <- getSortByIndex
  let ts = map W.tag $ sort ws
  mkXPrompt (Wor "") c (mkComplFunFromList' c ts) job