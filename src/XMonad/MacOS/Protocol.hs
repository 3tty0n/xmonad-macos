{-# LANGUAGE OverloadedStrings #-}
-- The NDJSON contract with the native helper: what it tells us about the
-- world, and what we tell it to do. docs/PROTOCOL.md is the reference.
module XMonad.MacOS.Protocol where
import XMonad.Core
import Data.Aeson
import Data.Aeson.Types (Parser)

-- One observation of every managed window, and the displays they are on.
data Snapshot = Snapshot
  { snapGeneration :: Int, snapEpoch :: Int, snapDisplays :: [DisplayInfo]
  , snapWindows :: [WindowInfo], snapFocused :: Maybe Window
  , snapRestore :: Maybe Value
  -- True when the helper is running the opt-in read-only native-Space
  -- integration. Older helpers omit it, which keeps virtual workspaces.
  , snapNativeSpaces :: Bool
  -- Mission Control Spaces per display. Nothing means the helper could not
  -- read them this generation (or is not in native mode); policy keeps the
  -- last good observation instead of toggling modes.
  , snapSpaces :: Maybe [DisplaySpaces]
  } deriving (Show)
-- Everything the helper can send us.
data InputEvent
  = SnapshotEvent Snapshot     -- the world changed
  | KeyEvent KeyMask KeySym Bool  -- a bound or grabbed key was pressed
  | MouseFloatEvent Window     -- a mod-drag started on this window
  | PointerFocusEvent Window   -- the pointer moved onto this window
  | ScreenFocusEvent Int       -- a click on no window, on this display
  | AckEvent Int (Maybe Window) Bool  -- ^ action id, observed focus, expired
  -- The answer to a showPrompt request: its id and the text, or no text when
  -- the user cancelled.
  | PromptResultEvent Int (Maybe String)
  | PingEvent                  -- liveness check
  | ExitEvent                  -- shut down
  deriving (Show)
instance FromJSON InputEvent where
  parseJSON = withObject "InputEvent" $ \o -> do
    t <- o .: "type" :: Parser String
    case t of
      "snapshot" -> SnapshotEvent <$> (Snapshot
        <$> o .: "generation" <*> o .: "epoch" <*> o .: "screens"
        <*> o .: "windows" <*> o .:? "focused" <*> o .:? "restore"
        <*> o .:? "nativeSpaces" .!= False <*> o .:? "spaces")
      "key" -> KeyEvent <$> o .: "mask" <*> o .: "sym" <*> o .:? "grabbed" .!= False
      "mouseFloat" -> MouseFloatEvent <$> o .: "wid"
      "pointerFocus" -> PointerFocusEvent <$> o .: "wid"
      "screenFocus" -> ScreenFocusEvent <$> o .: "display"
      "ack" -> AckEvent <$> o .: "action" <*> o .:? "focused" <*> o .:? "expired" .!= False
      "promptResult" -> PromptResultEvent <$> o .: "id" <*> o .:? "text"
      "ping" -> pure PingEvent
      "exit" -> pure ExitEvent
      _ -> fail $ "Unknown input type: " ++ t

-- One entry per workspace, in config order, for a status bar.
data WorkspaceInfo = WorkspaceInfo
  { wsTag :: String, wsWindows :: Int, wsCurrent :: Bool, wsVisible :: Bool }
  deriving (Show,Eq)
instance ToJSON WorkspaceInfo where
  toJSON w = object ["tag" .= wsTag w,"windows" .= wsWindows w
                    ,"current" .= wsCurrent w,"visible" .= wsVisible w]
data Placement = Placement Window Rectangle deriving (Show,Eq)
instance ToJSON Placement where
  toJSON (Placement w r) = object ["wid" .= w,"frame" .= r]
-- A window whose border width the layout asked for. Anything not listed here
-- is drawn at the width the config gives, so a helper that does not know this
-- field draws exactly what it drew before.
data BorderWidth = BorderWidth
  { borderWindow :: Window, borderPixels :: Int } deriving (Show,Eq)
instance ToJSON BorderWidth where
  toJSON b = object ["wid" .= borderWindow b,"width" .= borderPixels b]
-- Ask the helper to select a native Space by forwarding the configured
-- Mission Control shortcut. Read-only CGS cannot switch Spaces itself.
data SpaceSwitch = SpaceSwitch
  { switchDisplay :: !Int, switchSpace :: !SpaceId }
  deriving (Show, Eq)
instance ToJSON SpaceSwitch where
  toJSON s = object ["display" .= switchDisplay s, "space" .= switchSpace s]
-- A window the policy wants moved to another native Space. Only the Option C
-- control plane can execute it; the helper resolves the session handle to its
-- CGWindowID and asks the external backend.
data WindowMove = WindowMove
  { moveWindow :: !Window, moveSpace :: !SpaceId }
  deriving (Show, Eq)
instance ToJSON WindowMove where
  toJSON m = object ["wid" .= moveWindow m, "space" .= moveSpace m]
-- What the helper should make true: place these, hide the rest, focus at most
-- one, and show this workspace row.
data Plan = Plan
  { planGeneration :: Int, planEpoch :: Int
  , planFrames :: [Placement], planHide :: [Window], planFocus :: Maybe Window
  , planBorders :: [BorderWidth]
  -- The placed windows that are floating, in planFrames order.
  , planFloating :: [Window]
  -- The floating windows that must stay in front of the tiling: system
  -- dialogs and panels, plus what the config marks. A subset of planFloating
  -- the helper may only keep above other applications by activating them.
  , planOverlay :: [Window]
  , planAction :: Maybe Int, planFocusForMs :: Int
  , planWorkspace :: String, planLayout :: String, planCheckpoint :: Value
  -- The display the current screen sits on, so the helper can follow it.
  , planScreen :: Int
  , planWorkspaces :: [WorkspaceInfo]
  -- Menu bar text from a logHook (Hooks.StatusBar.macMenuBarPP).
  , planStatus :: Maybe String
  -- Opt-in native Spaces: the workspace in view belongs to a different
  -- native Space than the one on screen, so the helper should forward the
  -- native switch shortcut. Nothing in ordinary virtual-workspace mode.
  , planActivateSpace :: Maybe SpaceSwitch
  -- Option C: cross-Space moves to ask the external backend. Empty in every
  -- other mode, and omitted from the wire when empty.
  , planMoveWindows :: [WindowMove]
  } deriving (Show)
instance ToJSON Plan where
  toJSON p = object $
    ["type" .= ("plan" :: String),"generation" .= planGeneration p,"epoch" .= planEpoch p
    ,"frames" .= planFrames p,"hide" .= planHide p,"focus" .= planFocus p
    ,"borders" .= planBorders p,"floating" .= planFloating p
    ,"overlay" .= planOverlay p
    ,"action" .= planAction p,"focusForMs" .= planFocusForMs p
    ,"workspace" .= planWorkspace p,"layout" .= planLayout p,"checkpoint" .= planCheckpoint p
    ,"screen" .= planScreen p
    ,"workspaces" .= planWorkspaces p]
    ++ maybe [] (\t -> ["status" .= t]) (planStatus p)
    ++ maybe [] (\s -> ["activateSpace" .= s]) (planActivateSpace p)
    ++ if null (planMoveWindows p) then [] else ["moveWindows" .= planMoveWindows p]
commandJSON :: NativeCommand -> Value
commandJSON c = case c of
  Close w -> object ["type" .= ("command" :: String),"name" .= ("close" :: String),"wid" .= w]
  Reload -> named "reload"
  Recompile -> named "recompile"
  Quit -> named "quit"
  TogglePause -> named "pause"
  GrabKeyboard -> named "grab"
  CreateSpace -> named "createSpace"
  DestroySpace sid ->
    object ["type" .= ("command" :: String),"name" .= ("destroySpace" :: String)
           ,"space" .= sid]
  MovePointer bounds focus ->
    object ["type" .= ("movePointer" :: String), "bounds" .= bounds, "focus" .= focus]
  ShowPrompt r ->
    object [ "type" .= ("prompt" :: String)
           , "id" .= prId r
           , "text" .= prLabel r
           , "initial" .= prInitial r
           , "completions" .= prCompletions r
           , "history" .= prHistory r
           , "position" .= positionJSON (prPosition r)
           , "height" .= prHeight r
           , "font" .= prFont r
           , "bgColor" .= prBgColor r
           , "fgColor" .= prFgColor r
           , "borderColor" .= prBorderColor r
           , "borderWidth" .= prBorderWidth r
           , "caseSensitive" .= prCaseSensitive r ]
  where named n = object ["type" .= ("command" :: String),"name" .= (n :: String)]

-- | The on-screen placement of a prompt, as the helper reads it. The
--   fractions go as plain numbers: aeson would otherwise serialize a
--   Rational as a numerator/denominator object.
positionJSON :: XPPosition -> Value
positionJSON Top = object ["kind" .= ("top" :: String)]
positionJSON Bottom = object ["kind" .= ("bottom" :: String)]
positionJSON (CenteredAt y w) =
  object [ "kind" .= ("centered" :: String)
         , "centerY" .= (fromRational y :: Double)
         , "width" .= (fromRational w :: Double) ]
