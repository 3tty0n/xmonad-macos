-- The parts of a config that only make sense on macOS: matching by bundle
-- identifier, and asking the helper to do something to itself.
module XMonad.MacOS
  (bundleId, toggleFloat, reload, recompile, quit, pause
  , createSpace, destroyCurrentSpace) where
import XMonad.Core
import XMonad.ManageHook (resource, doFloat)
import XMonad.MacOS.Spaces (spaceForTag)
import XMonad.Operations (withFocused, windows)
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M

-- The stable identifier for an application, unlike its localized name.
bundleId :: Query String
bundleId = resource

-- Float a tiled window where it currently sits, or tile a floating one.
toggleFloat :: X ()
toggleFloat = withFocused $ \w -> do
  floating <- gets (M.member w . W.floating . windowset)
  if floating then windows (W.sink w) else do
    Endo f <- runQuery doFloat w
    windows f

-- Requests for the helper, carried out after the current plan is applied.
reload, recompile, quit, pause :: X ()
reload = request Reload
recompile = request Recompile
quit = request Quit
pause = request TogglePause

-- Option C control plane: ask the external privileged backend to create a
-- new native Space on the current display, or destroy the Space bound to the
-- current workspace. The backend enforces what the OS allows; this module
-- never disables SIP or injects into Dock.
createSpace :: X ()
createSpace = request CreateSpace

destroyCurrentSpace :: X ()
destroyCurrentSpace = do
  s <- get
  case spaceForTag (spaceBindings s) (W.currentTag (windowset s)) of
    Just sid -> request (DestroySpace sid)
    Nothing -> trace "destroyCurrentSpace: no native Space is bound to this workspace"

request :: NativeCommand -> X ()
request cmd = modify $ \s -> s {commands = commands s ++ [cmd]}
