{-# LANGUAGE FlexibleInstances #-}
-- Adapted from xmonad-contrib XMonad.Prompt (BSD-3-Clause),
-- Copyright (c) 2007 Andrea Rossato and the Xmonad Community.
--
-- The X11 prompt window is replaced, not emulated: the engine computes the
-- completion and history lists once and sends them to the helper, which owns
-- the input UI and answers with a promptResult event. Divergences from
-- upstream, all deliberate:
--
-- * The X monad cannot block, so a prompt is asynchronous. 'mkXPrompt'
--   registers a continuation that runs when the answer arrives; code that
--   pattern-matches a prompt result at the call site does not work. Chain
--   with @?+@ or pass the action to 'mkXPrompt'.
-- * Completions are computed once, when the prompt opens. The helper cycles
--   the list it was given (filtering it by the typed word); it does not ask
--   for new completions per keystroke.
-- * 'XPrompt' has only 'showXPrompt'. Upstream's nextCompletion,
--   commandToComplete, completionToCommand, completionFunction and modeAction
--   are not honored; an instance defining them fails to compile.
-- * The completion-list window, multiple modes, promptKeymap, completionKey,
--   prevCompletionKey, changeModeKey, autoComplete, showCompletionOnTab,
--   maxComplRows, maxComplColumns and alwaysHighlight are not ported; a
--   config that sets them fails to compile. bgHLight and fgHLight are kept
--   for source compatibility but reserved: there is no completion list.
-- * Prompt history lives in the extensible state (it rides in the restart
--   checkpoint) instead of the cache directory; 'historyCompletion' is not
--   ported.
module XMonad.Prompt
  ( XPConfig(..)
  , XPPosition(..)
  , ComplCaseSensitivity(..)
  , XPrompt(..)
  , mkXPrompt
  , mkXPromptWithReturn
  , mkComplFunFromList
  , mkComplFunFromList'
  , getNextOfLastWord
  , getNextCompletion
  , getLastWord
  , skipLastWord
  , breakAtSpace
  , uniqSort
  , amberXPConfig
  , greenXPConfig
  , attachPendingPrompt
  , XPHistory(..)
  ) where
import XMonad.Core
import XMonad.Config (Default(..))
import qualified XMonad.Util.ExtensibleState as XS
import qualified Data.Map.Strict as M
import Data.Set (toList, fromList)
import Data.List (elemIndex, isPrefixOf)
import Data.Char (isSpace)
import Control.Monad (void)

-- | Case sensitivity of completion matching.
data ComplCaseSensitivity = CaseSensitive | CaseInSensitive
  deriving (Show, Read, Eq)

-- | A prompt type: the label shown in the input UI. The minimal complete
-- definition is 'showXPrompt', as upstream; the other upstream methods are
-- not honored by this port (see the module header).
class XPrompt t where
  showXPrompt :: t -> String

-- | The prompt configuration. Field names and the 'Default' instance match
-- upstream so @def { ... }@ records keep working; the omitted fields are
-- listed in the module header.
data XPConfig = XPC
  { font                  :: String
  , bgColor               :: String
  , fgColor               :: String
  -- ^ Reserved: there is no completion-list window in this port.
  , bgHLight              :: String
  -- ^ Reserved: there is no completion-list window in this port.
  , fgHLight              :: String
  , borderColor           :: String
  , promptBorderWidth     :: !Int
  , position              :: XPPosition
  , height                :: !Int
  , historySize           :: !Int
  , historyFilter         :: [String] -> [String]
  , defaultText           :: String
  , complCaseSensitivity  :: ComplCaseSensitivity
  , searchPredicate       :: String -> String -> Bool
  , defaultPrompter       :: String -> String
  , sorter                :: String -> [String] -> [String]
  }

instance Default XPConfig where
  def = XPC
    { font                  = "xft:monospace-12"
    , bgColor               = "grey22"
    , fgColor               = "grey80"
    , bgHLight              = "grey"
    , fgHLight              = "black"
    , borderColor           = "white"
    , promptBorderWidth     = 1
    , position              = Bottom
    , height                = 18
    , historySize           = 256
    , historyFilter         = id
    , defaultText           = []
    , complCaseSensitivity  = CaseSensitive
    , searchPredicate       = isPrefixOf
    , defaultPrompter       = id
    , sorter                = const id
    }

greenXPConfig :: XPConfig
greenXPConfig = def { bgColor           = "black"
                    , fgColor           = "green"
                    , promptBorderWidth = 0
                    }

amberXPConfig :: XPConfig
amberXPConfig = def { bgColor   = "black"
                    , fgColor   = "#ca8f2d"
                    , fgHLight  = "#eaaf4c"
                    }

-- | Prompt input history, keyed by prompt label, newest entry first. It
-- rides in the restart checkpoint like every PersistentExtension.
newtype XPHistory = XPHistory (M.Map String [String])
  deriving (Read, Show)

instance ExtensionClass XPHistory where
  initialValue = XPHistory M.empty
  extensionType = PersistentExtension

-- | Register a prompt and return immediately: the helper shows it and the
-- answer arrives as a later event, which resumes 'action'. The returned
-- @Maybe a@ is always 'Nothing' here — the result is delivered to the
-- continuation, not to the caller. See 'mkXPrompt' for the blocking-shaped
-- equivalent that covers the common fire-and-forget case.
mkXPromptWithReturn :: XPrompt p => p -> XPConfig
                    -> (String -> IO [String]) -> (String -> X a) -> X (Maybe a)
mkXPromptWithReturn t conf compl action = do
  let label = defaultPrompter conf (showXPrompt t)
      initial = defaultText conf
  cs <- io $ compl initial
  hist <- XS.gets (\(XPHistory m) -> M.findWithDefault [] label m)
  modify $ \s ->
    let promptId = nextActionId s
    in s { nextActionId = promptId + 1
         , pendingPrompt = Just (promptId, \text ->
             recordPromptHistory conf label text >> void (action text))
         , commands = commands s ++ [ShowPrompt (PromptRequest
             { prId = promptId
             , prLabel = label
             , prInitial = initial
             , prCompletions = sorter conf initial cs
             , prHistory = hist
             , prPosition = position conf
             , prHeight = height conf
             , prFont = font conf
             , prBgColor = bgColor conf
             , prFgColor = fgColor conf
             , prBorderColor = borderColor conf
             , prBorderWidth = promptBorderWidth conf
             , prCaseSensitive = complCaseSensitivity conf == CaseSensitive
             })]
         }
  pure Nothing

-- | The fire-and-forget form: 'action' runs when the user submits, and
-- nothing runs on cancel. This is the shape every ported prompt uses.
mkXPrompt :: XPrompt p => p -> XPConfig -> (String -> IO [String])
          -> (String -> X ()) -> X ()
mkXPrompt t conf compl action =
  void $ mkXPromptWithReturn t conf compl (\s -> action s >> pure ())

-- | Attach an action to the prompt that was just registered, after whatever
-- that prompt already does on submit (its history recording). XMonad.Prompt's
-- @?+@ uses this: the action it supplies only exists after the prompt
-- registered itself. False means no prompt is pending, i.e. the first action
-- was not an input prompt.
attachPendingPrompt :: (String -> X ()) -> X Bool
attachPendingPrompt k = do
  s <- get
  case pendingPrompt s of
    Just (promptId, existing) -> do
      put s {pendingPrompt = Just (promptId, \text -> existing text >> k text)}
      pure True
    Nothing -> pure False

recordPromptHistory :: XPConfig -> String -> String -> X ()
recordPromptHistory conf label text = XS.modify $ \(XPHistory m) ->
  let prune = take (historySize conf)
      -- Upstream applies the filter to the merged list; here entries are
      -- newest first, so the filter sees them in that order.
      entries = prune (historyFilter conf (text : M.findWithDefault [] label m))
  in XPHistory (M.insert label entries m)

-- | Completions for a known list: the empty list yields nothing, otherwise
-- the entries matching the typed string.
mkComplFunFromList :: XPConfig -> [String] -> String -> IO [String]
mkComplFunFromList _ _ [] = return []
mkComplFunFromList c l s =
  pure $ filter (searchPredicate c s) l

-- | Like 'mkComplFunFromList', but an empty typed string yields every
-- completion.
mkComplFunFromList' :: XPConfig -> [String] -> String -> IO [String]
mkComplFunFromList' _ l [] = return l
mkComplFunFromList' c l s =
  pure $ filter (searchPredicate c s) l

-- | The next completion for the last word of the command line, as upstream's
-- default 'nextCompletion'. The helper's Tab cycling follows this rule: the
-- completion list freezes at the first Tab after typing, and the position
-- comes from the last word's place in that list. The prompt argument is kept
-- for source compatibility; this port's 'XPrompt' has no completionToCommand,
-- so completions are used as they are.
getNextOfLastWord :: XPrompt t => t -> String -> [String] -> String
getNextOfLastWord _ c [] = c
getNextOfLastWord _ c l = skipLastWord c ++ (l !! ni)
  where ni = case getLastWord c `elemIndex` l of
               Just i -> if i >= length l - 1 then 0 else i + 1
               Nothing -> 0

-- | Cycle through the whole list against the whole command line.
getNextCompletion :: String -> [String] -> String
getNextCompletion c [] = c
getNextCompletion c l = l !! idx
  where idx = case c `elemIndex` l of
                Just i -> if i >= length l - 1 then 0 else i + 1
                Nothing -> 0

-- | The last word of a string, or the whole string if it is one word.
getLastWord :: String -> String
getLastWord = reverse . fst . breakAtSpace . reverse

-- | Everything before the last word, or the whole string if it is one word.
skipLastWord :: String -> String
skipLastWord = reverse . snd . breakAtSpace . reverse

-- | Split at the first space, keeping @\\@-escaped spaces with the word.
breakAtSpace :: String -> (String, String)
breakAtSpace s
  | " \\" `isPrefixOf` s2 = (s1 ++ " " ++ s1', s2')
  | otherwise = (s1, s2)
  where (s1, s2) = break isSpace s
        (s1', s2') = breakAtSpace $ drop 1 s2

-- | Sort and remove duplicates.
uniqSort :: Ord a => [a] -> [a]
uniqSort = toList . fromList