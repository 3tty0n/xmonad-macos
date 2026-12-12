-- Adapted from xmonad-contrib XMonad.Prompt.Input (BSD-style),
-- Copyright (c) 2007 Brent Yorgey and the Xmonad Community.
--
-- @?+@ is specialized to the X monad and String: the action it supplies is
-- attached to the prompt that was just registered, because this port answers
-- prompts from a later event instead of blocking. Upstream's generic
-- @(Monad m) => m (Maybe a) -> (a -> m ()) -> m ()@ cannot express that.
module XMonad.Prompt.Input
  ( inputPrompt
  , inputPromptWithCompl
  , (?+)
  , InputPrompt(..)
  ) where
import Control.Monad (void)
import XMonad.Core
import XMonad.Prompt

newtype InputPrompt = InputPrompt String

instance XPrompt InputPrompt where
  showXPrompt (InputPrompt s) = s ++ ": "

-- | Prompt for a string and return it, or 'Nothing' if the user cancels.
-- See the note on 'mkXPromptWithReturn': the value is delivered to the
-- continuation registered here, so chain with @?+@ rather than pattern
-- matching the result.
inputPrompt :: XPConfig -> String -> X (Maybe String)
inputPrompt c p = inputPromptWithCompl c p (const (return []))

-- | 'inputPrompt' with a completion function.
inputPromptWithCompl :: XPConfig -> String -> (String -> IO [String])
                     -> X (Maybe String)
inputPromptWithCompl c p compl = mkXPromptWithReturn (InputPrompt p) c compl return

infixr 1 ?+

-- | Hook an input prompt up to an action: if the user submits, run the action
-- on the text; on cancel, run nothing. In this port the prompt is answered by
-- a later event, so the action becomes the prompt's continuation instead of
-- receiving the value at the call site.
(?+) :: X (Maybe String) -> (String -> X ()) -> X ()
x ?+ k = x >>= \mv -> case mv of
  Just t -> k t
  Nothing -> void (attachPendingPrompt k)