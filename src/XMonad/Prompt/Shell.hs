-- Adapted from xmonad-contrib XMonad.Prompt.Shell (BSD-3-Clause),
-- Copyright (c) 2007 Andrea Rossato and the Xmonad Community.
--
-- Command completion comes from $PATH only. Upstream's bash @compgen@ file
-- and directory completion (compgenFiles, compgenDirectories, safeDirPrompt)
-- is not ported: those are not exported, so a config using them fails to
-- compile. getShellCompl' keeps its upstream signature; its case-sensitivity
-- argument has no effect without compgen, because the command list is already
-- filtered by the config's searchPredicate.
module XMonad.Prompt.Shell
  ( Shell(..)
  , shellPrompt
  , safePrompt
  , unsafePrompt
  , prompt
  , getCommands
  , getBrowser
  , getEditor
  , getShellCompl
  , getShellCompl'
  , split
  ) where
import Control.Exception as E
import Control.Monad (forM)
import System.Directory (getDirectoryContents)
import System.Environment (getEnv)
import Data.List (isPrefixOf, sortBy)
import Data.Char (toLower)
import XMonad hiding (config)
import XMonad.Prompt
import XMonad.Util.Run (safeSpawn, unsafeSpawn)

data Shell = Shell

instance XPrompt Shell where
  showXPrompt Shell = "Run: "

shellPrompt :: XPConfig -> X ()
shellPrompt c = do
  cmds <- io getCommands
  -- One-shot model: completions are computed once, when the prompt opens, so
  -- send every command and let the helper prefix-filter by the word being
  -- typed. Upstream instead recomputes per keystroke through compgen.
  mkXPrompt Shell c (mkComplFunFromList' c cmds) spawn

-- | Run the given program with whatever the user types, through the shell.
unsafePrompt :: FilePath -> XPConfig -> X ()
unsafePrompt c config =
  mkXPrompt Shell config (getShellCompl [c] (searchPredicate config)) run
  where run a = unsafeSpawn $ c ++ " " ++ a

-- | Run the given program with whatever the user types, without a shell.
safePrompt :: FilePath -> XPConfig -> X ()
safePrompt c config =
  mkXPrompt Shell config (getShellCompl [c] (searchPredicate config)) run
  where run = safeSpawn c . pure

-- | An alias for 'unsafePrompt', as upstream.
prompt :: FilePath -> XPConfig -> X ()
prompt = unsafePrompt

getShellCompl :: [String] -> (String -> String -> Bool) -> String -> IO [String]
getShellCompl = getShellCompl' CaseSensitive

getShellCompl' :: ComplCaseSensitivity -> [String]
               -> (String -> String -> Bool) -> String -> IO [String]
getShellCompl' _ cmds p input
  | input == "" || last input == ' ' = pure []
  | otherwise =
      pure . sortBy typedFirst . uniqSort $ commandCompletionFunction cmds p input
  where
    typedFirst :: String -> String -> Ordering
    typedFirst x y
      | x `startsWith` input && not (y `startsWith` input) = LT
      | y `startsWith` input && not (x `startsWith` input) = GT
      | otherwise = x `compare` y
    startsWith :: String -> String -> Bool
    startsWith str ps = map toLower ps `isPrefixOf` map toLower str

-- | Commands whose name matches the filter; an input containing a slash is a
-- path, not a command, and yields nothing.
commandCompletionFunction :: [String] -> (String -> String -> Bool) -> String
                          -> [String]
commandCompletionFunction cmds p str
  | '/' `elem` str = []
  | otherwise      = filter (p str) cmds

-- | Every executable in $PATH, sorted and deduplicated.
getCommands :: IO [String]
getCommands = do
  p <- getEnv "PATH" `E.catch` econst []
  let ds = filter (/= "") $ split ':' p
  es <- forM ds $ \d -> getDirectoryContents d `E.catch` econst []
  return . uniqSort . filter (not . ("." `isPrefixOf`)) . concat $ es

split :: Eq a => a -> [a] -> [[a]]
split _ [] = []
split e l =
    f : split e (drop 1 ls)
        where
          (f,ls) = span (/=e) l

econst :: Monad m => a -> IOException -> m a
econst = const . return

env :: String -> String -> IO String
env variable fallthrough = getEnv variable `E.catch` econst fallthrough

-- | The user's browser: $BROWSER, defaulting to \"firefox\".
getBrowser :: IO String
getBrowser = env "BROWSER" "firefox"

-- | The user's editor: $EDITOR, defaulting to \"emacs\".
getEditor :: IO String
getEditor = env "EDITOR" "emacs"