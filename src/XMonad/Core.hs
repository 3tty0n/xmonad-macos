{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
-- LayoutClass/Message API derived from xmonad Core.hs (BSD-3-Clause).
-- The X11-dependent execution environment is replaced, not emulated.
module XMonad.Core
  ( module XMonad.Core, module XMonad.MacOS.Types
  , MonadIO(..), MonadState(..), MonadReader(..), gets, modify, asks
  , Endo(..), All(..), Typeable
  ) where
import XMonad.MacOS.Types
import qualified XMonad.StackSet as W
import Control.Monad.IO.Class
import Control.Monad.Reader
import Control.Monad.State.Strict
import qualified Control.Exception as E
import Data.Typeable
import Data.Monoid (Endo(..), All(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Maybe (isJust)
import Data.Time.Clock (UTCTime)
import System.IO (hPutStrLn, stderr)

type WindowSet = W.StackSet WorkspaceId (Layout Window) Window ScreenId ScreenDetail
-- The same aliases upstream uses, so signatures stay readable.
type WindowSpace = W.Workspace WorkspaceId (Layout Window) Window

type WindowScreen = W.Screen WorkspaceId (Layout Window) Window ScreenId ScreenDetail

newtype X a = X { unX :: ReaderT XConf (StateT XState IO) a }
  deriving (Functor, Applicative, Monad, MonadIO, MonadReader XConf, MonadState XState)
newtype Query a = Query { unQuery :: ReaderT Window X a }
  deriving (Functor, Applicative, Monad, MonadIO, MonadReader Window)
instance Semigroup a => Semigroup (Query a) where
  a <> b = (<>) <$> a <*> b
instance Monoid a => Monoid (Query a) where mempty = pure mempty

type ManageHook = Query (Endo WindowSet)

data XConfig l = XConfig
  { terminal :: String
  , modMask :: KeyMask
  , workspaces :: [WorkspaceId]
  , layoutHook :: l Window
  , keys :: XConfig Layout -> M.Map (KeyMask, KeySym) (X ())
  , manageHook :: ManageHook
  -- Matched windows are floated when they are admitted and kept in front of
  -- the tiling, even when another application has the focus. System dialogs
  -- and panels are classified without this; the field marks more, such as a
  -- whole system application: alwaysOnTop = bundleId =? "com.apple.…"
  , alwaysOnTop :: Query Bool
  , startupHook :: X ()
  , logHook :: X ()
  -- Run for a managed window whose title or application differs from the
  -- previous snapshot; the stand-in for upstream's PropertyNotify events.
  , windowChangeHook :: Window -> WindowInfo -> WindowInfo -> X ()
  -- The helper draws the border itself: another application's window cannot be
  -- given one, so it is an overlay following the focused window. Zero is off.
  , borderWidth :: Int
  , focusedBorderColor :: String
  , normalBorderColor :: String
  , focusFollowsMouse :: Bool
  , mouseBindings :: XConfig Layout -> M.Map (KeyMask, Button) MouseAction
  -- Opt-in read-only native Mission Control Spaces integration. The helper
  -- maps AX windows to CGWindowIDs and Space IDs with private SkyLight
  -- symbols; when this is False (the default) virtual workspaces keep the
  -- public-API-only contract documented in docs/DESIGN.md.
  , nativeSpaces :: Bool
  -- Public-API-only tiling mode: one workspace per display, no WM-owned
  -- hiding, and a rebuild from the active Space's visible windows on every
  -- epoch change. Native Spaces are switched with macOS controls.
  , tilingOnly :: Bool
  -- Faster virtual-workspace switching: hidden windows are parked without
  -- AXMinimized. A corner sliver can remain in Mission Control. Valid only in
  -- the default virtual-workspace mode.
  , parkOnlyHides :: Bool
  -- Option C control plane: full native Space control through an external
  -- privileged backend over a Unix socket. This build neither disables SIP
  -- nor injects into Dock; the backend is installed and managed separately,
  -- and the session fails clearly when it is absent.
  , fullSpaces :: Bool
  }
data XConf = XConf { config :: XConfig Layout }

-- | Where a prompt appears on screen. XMonad.Prompt re-exports it; the wire
-- encoding lives in XMonad.MacOS.Protocol.
data XPPosition = Top
                | Bottom
                -- ^ Horizontally centred at the given fraction of the screen
                -- width, vertically at the fraction of the screen height.
                | CenteredAt { xpCenterY :: Rational
                             , xpWidth :: Rational }
                deriving (Show, Read, Eq)
-- | One prompt for the helper to show: the label and initial text, the
-- completion and history lists computed once when the prompt opened, and the
-- appearance the config asked for. The helper answers with a promptResult
-- event carrying the same id and the text, or no text on cancel.
data PromptRequest = PromptRequest
  { prId :: Int
  , prLabel :: String
  , prInitial :: String
  , prCompletions :: [String]
  , prHistory :: [String]  -- ^ Newest first.
  , prPosition :: XPPosition
  , prHeight :: Int
  , prFont :: String
  , prBgColor :: String
  , prFgColor :: String
  , prBorderColor :: String
  , prBorderWidth :: Int
  , prCaseSensitive :: Bool
  } deriving (Eq, Show)

data NativeCommand = Close Window | Reload | Recompile | Quit | TogglePause | GrabKeyboard
  | MovePointer Rectangle Rectangle  -- ^ clip the pointer into this box, unless it is on this window
  | CreateSpace
  | DestroySpace SpaceId
  | ShowPrompt PromptRequest
  deriving (Eq, Show)
-- Everything policy knows: the window set, the last observation of the world,
-- and what the helper still has to be told.
data XState = XState
  { windowset :: WindowSet
  , windowInfo :: M.Map Window WindowInfo
  , ignoredWindows :: S.Set Window
  -- Windows the helper omitted from its latest snapshot but that stay in the
  -- window set for a bounded grace, keyed by the snapshot generation they went
  -- missing. They are not placed, hidden, or focused while unconfirmed.
  , unconfirmed :: M.Map Window Int
  , generation :: Int
  , epoch :: Int
  -- (action id, window) for an explicit focus request; Nothing once acked,
  -- expired, or superseded by a later user focus.
  , pendingFocus :: Maybe (Int, Window)
  -- The window the helper last reported as natively focused. Only a change
  -- from it is the user moving focus; macOS keeping focus on a window policy
  -- moved away from (shifted to another screen's workspace) is not.
  , nativeFocus :: Maybe Window
  , nextActionId :: Int
  -- Display ID -> workspace tag, including displays that are currently gone.
  , displayAffinity :: M.Map Int WorkspaceId
  -- Per-window border width a layout asked for while it was being run. The
  -- next plan carries these and is rebuilt from scratch, so an entry only
  -- lasts as long as the layout keeps asking for it; the configured
  -- borderWidth stays the default for every window not listed here.
  , borderOverrides :: M.Map Window Int
  -- A submap waiting for its next stroke. The helper grabs exactly one key
  -- for it, so a stroke that arrives ungrabbed means the grab is gone.
  , keyGrab :: Maybe ((KeyMask,KeySym) -> X ())
  -- A prompt the helper is showing: its id and the continuation to resume
  -- with the text the user typed. The helper owns the input UI, so nothing
  -- else is sent while this is set; a second prompt replaces it. Cancel
  -- simply drops the continuation.
  , pendingPrompt :: Maybe (Int, String -> X ())
  , commands :: [NativeCommand]
  -- Keyed by the value's type; a Left is a persisted value not yet read back.
  , extensibleState :: M.Map String (Either String StateExtension)
  -- Text a logHook asked the menu bar to show in this pass; Nothing keeps the
  -- helper's own workspace row.
  , menuBarText :: Maybe String
  -- The helper is running the opt-in native-Space integration for this
  -- session, so policy maps windows to spaces instead of parking them.
  , nativeSpacesOn :: Bool
  -- The last good native-Space observation. A failed read keeps this rather
  -- than silently reverting to minimization.
  , nativeSpaceWorld :: Maybe [DisplaySpaces]
  -- Native Space ID -> workspace tag. Stable for the life of a Space; a new
  -- Space gets the next free configured tag or a generated _space_ tag.
  , spaceBindings :: M.Map SpaceId WorkspaceId
  -- The bindings of the previous generation. A tag mismatch that neither the
  -- window's tag nor its Space explains is a Mission Control renumber, not a
  -- user move, and the windows follow their Space instead.
  , spaceBindingsPrev :: M.Map SpaceId WorkspaceId
  -- Spaces a plan asked the helper to select, with the wall-clock instant the
  -- request stops suppressing the active-Space follow.
  , spaceSwitchPending :: M.Map SpaceId UTCTime
  -- Option C: a cross-Space window move asked of the external backend, with
  -- the instant after which a failed move is reverted.
  , spaceMovePending :: M.Map Window (SpaceId, UTCTime)
  -- The last workspace each window the engine ever saw was on. A window the
  -- helper drops during a sleep/wake settle and re-admits later returns here
  -- instead of landing on the workspace in view. Live windows replace their
  -- entry each pass; windows that left the set keep theirs.
  , lastMembership :: M.Map Window WorkspaceId
  }
-- Upstream's extensible state, as used by XMonad.Util.ExtensibleState.
class Typeable a => ExtensionClass a where
  initialValue :: a
  extensionType :: a -> StateExtension
  extensionType = StateExtension

data StateExtension
  = forall a. ExtensionClass a => StateExtension a
  | forall a. (Read a, Show a, ExtensionClass a) => PersistentExtension a

focusRequested :: XState -> Bool
focusRequested = isJust . pendingFocus
runX :: XConf -> XState -> X a -> IO (a, XState)
runX c s (X a) = runStateT (runReaderT a c) s

io :: IO a -> X a
io = liftIO

runQuery :: Query a -> Window -> X a
runQuery (Query q) = runReaderT q

liftX :: X a -> Query a
liftX = Query . lift

catchX :: X a -> X a -> X a
catchX action fallback = X $ ReaderT $ \c -> StateT $ \s ->
  runX c s action `E.catch` \e -> case E.fromException e :: Maybe E.AsyncException of
    Just async -> E.throwIO async
    Nothing -> hPutStrLn stderr ("xmonad-mac action failed: " ++ E.displayException (e :: E.SomeException))
               >> runX c s fallback
trace :: String -> X ()
trace = io . hPutStrLn stderr

whenJust :: Monad m => Maybe a -> (a -> m ()) -> m ()
whenJust = flip $ maybe (pure ())

whenX :: Monad m => m Bool -> m () -> m ()
whenX cond action = cond >>= \ok -> if ok then action else pure ()

-- The upstream layout interface, including stateful runLayout and messages.
data Layout a = forall l. (LayoutClass l a, Read (l a)) => Layout (l a)

readsLayout :: Layout a -> String -> [(Layout a, String)]
readsLayout (Layout l) s = [(Layout (asTypeOf x l), rest) | (x,rest) <- reads s]

class (Show (layout a), Typeable layout) => LayoutClass layout a where
  runLayout :: W.Workspace WorkspaceId (layout a) a -> Rectangle
            -> X ([(a,Rectangle)], Maybe (layout a))
  runLayout (W.Workspace _ l ms) r = maybe (emptyLayout l r) (doLayout l r) ms
  doLayout :: layout a -> Rectangle -> W.Stack a -> X ([(a,Rectangle)],Maybe (layout a))
  doLayout l r s = pure (pureLayout l r s, Nothing)
  pureLayout :: layout a -> Rectangle -> W.Stack a -> [(a,Rectangle)]
  pureLayout _ r s = [(W.focus s,r)]
  emptyLayout :: layout a -> Rectangle -> X ([(a,Rectangle)], Maybe (layout a))
  emptyLayout _ _ = pure ([],Nothing)
  handleMessage :: layout a -> SomeMessage -> X (Maybe (layout a))
  handleMessage l = pure . pureMessage l
  pureMessage :: layout a -> SomeMessage -> Maybe (layout a)
  pureMessage _ _ = Nothing
  description :: layout a -> String
  description = show
instance LayoutClass Layout Window where
  runLayout (W.Workspace t (Layout l) s) r = do
    (rs,ml) <- runLayout (W.Workspace t l s) r
    pure (rs, Layout <$> ml)
  handleMessage (Layout l) m = fmap Layout <$> handleMessage l m
  description (Layout l) = description l
instance Show (Layout a) where show (Layout l) = show l

class Typeable a => Message a

data SomeMessage = forall a. Message a => SomeMessage a

fromMessage :: Message a => SomeMessage -> Maybe a
fromMessage (SomeMessage a) = cast a

data LayoutMessages = Hide | ReleaseResources deriving (Eq, Show)

instance Message LayoutMessages
-- Only a lifecycle message, not a counterfeit X11 Event API.
data WindowRemoved = WindowRemoved Window deriving (Show)

instance Message WindowRemoved
