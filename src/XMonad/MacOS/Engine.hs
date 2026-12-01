{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
module XMonad.MacOS.Engine
  ( xmonad, initialState, reconcile, floatObservedWindow, makePlan, rescreen
  , rescreenWith, checkpoint, restoreCheckpoint, handleEvent
  , workspaceSummary, retentionGenerations ) where
import XMonad.Core
import XMonad.MacOS.Protocol
import XMonad.MacOS.CLI (handleCommand)
import XMonad.Operations (broadcastMessage, windows, withWindowSet)
import XMonad.ManageHook ((-->), doFloat, isAccessory)
import XMonad.Hooks.ManageHelpers (isDialog)
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Aeson
import Data.List (find, nub)
import Data.Maybe (fromMaybe, mapMaybe)
import Control.Applicative ((<|>))
import Control.Monad (forM, forM_, when, unless, guard)
import System.IO
import System.Environment (getArgs)
import GHC.Generics (Generic)

initialState :: XConfig Layout -> [DisplayInfo] -> XState
initialState c ds = XState
  { windowset=ws, windowInfo=M.empty, ignoredWindows=S.empty, unconfirmed=M.empty
  , generation=(-1), epoch=(-1)
  , pendingFocus=Nothing, nativeFocus=Nothing, nextActionId=0
  , displayAffinity=M.fromList [(displayID (W.screenDetail sc), W.tag (W.workspace sc))
                               | sc <- W.screens ws]
  , borderOverrides=M.empty, keyGrab=Nothing
  , commands=[], extensibleState=M.empty, menuBarText=Nothing }
  where
    ds' = if null ds then [DisplayInfo 0 (Rectangle 0 0 1 1)] else ds
    configured = nub (filter (not . null) $ workspaces c)
    candidates = configured ++ ["_screen_" ++ show n | n <- [(1::Int)..]
                                , ("_screen_" ++ show n) `notElem` configured]
    tags = take (max (length configured) (length ds')) candidates
    ws=W.new (layoutHook c) tags [SD (usable d) (display d) | d <- ds']

-- Stable physical display identity; preserve existing workspace assignments.
-- A new display cannot steal a workspace from one retained later in the list.
-- Affinity remembers a disconnected display's workspace so a replug restores it.
rescreen :: [DisplayInfo] -> WindowSet -> WindowSet
rescreen ds ws = fst $ rescreenWith ds ws (affinityOf ws)

affinityOf :: WindowSet -> [(Int,String)]
affinityOf ws = [(displayID (W.screenDetail sc), W.tag (W.workspace sc)) | sc <- W.screens ws]

rescreenWith :: [DisplayInfo] -> WindowSet -> [(Int,String)] -> (WindowSet, [(Int,String)])
rescreenWith [] ws aff = (ws, aff)
rescreenWith ds ws aff = (ws { W.current=cur, W.visible=filter ((/=W.screen cur) . W.screen) scrs
                   , W.hidden=filter ((`notElem` selectedTags) . W.tag) allWS }, nextAff)
  where
    original = W.workspaces ws
    template = W.layout (W.workspace $ W.current ws)
    allWS = original ++ take (max 0 $ length ds-length original)
      [W.Workspace t template Nothing | n <- [(1::Int)..]
       , let t="_screen_" ++ show n, not (W.tagMember t ws)]
    attached = S.fromList (map display ds)
    stillShown = [W.tag (W.workspace sc) | sc <- W.screens ws
                 , S.member (displayID $ W.screenDetail sc) attached]
    retain d = case find ((==display d) . displayID . W.screenDetail) (W.screens ws) of
      Just old -> Just (display d, W.workspace old)
      Nothing -> do
        t <- lookup (display d) aff
        w <- find ((==t) . W.tag) allWS
        guard (t `notElem` stillShown)
        Just (display d, w)
    retained = mapMaybe retain ds
    retainedTags = map (W.tag . snd) retained
    pool = filter ((`notElem` retainedTags) . W.tag) allWS
    assignments = fst $ foldl' assign ([],pool) ds
    assign (acc,p) d = case lookup (display d) retained of
      Just w -> (acc ++ [(d,w)],p)
      Nothing -> case p of
        w:rest -> (acc ++ [(d,w)],rest)
        [] -> error "rescreen: impossible empty workspace pool"
    scrs = [W.Screen w n (SD (usable d) (display d)) | (n,(d,w)) <- zip [0..] assignments]
    wanted = displayID (W.screenDetail $ W.current ws)
    cur = fromMaybe (head scrs) $ find ((==wanted) . displayID . W.screenDetail) scrs
    selectedTags = map (W.tag . W.workspace) scrs
    nextAff = [(d,t) | (d,t) <- aff, d `notElem` map display ds]
              ++ [(displayID (W.screenDetail sc), W.tag (W.workspace sc)) | sc <- scrs]

rationalRect :: Rectangle -> Rectangle -> W.RationalRect
rationalRect (Rectangle sx sy sw sh) (Rectangle x y w h) = W.RationalRect
  (toRational (x-sx) / toRational (max 1 sw))
  (toRational (y-sy) / toRational (max 1 sh))
  (toRational w / toRational (max 1 sw)) (toRational h / toRational (max 1 sh))

-- Fold one observation of the world into policy state. Each step is a
-- separate function below, in the order they must run: adopt the snapshot,
-- restore a checkpoint, follow the user's own moves, admit new windows,
-- follow focus, and tell layouts about windows that went away.
reconcile :: Snapshot -> X ()
reconcile snap = do
  c <- asks config
  previous <- get
  let restarted = snapEpoch snap /= epoch previous
      observed = observedWindows snap
  adoptSnapshot snap c previous observed
  when (generation previous < 0) $ restoreSaved snap c observed
  unless restarted $ followFloatDrags previous observed
  admitNewWindows c observed
  unless restarted $ announceChanges c previous observed
  -- A newly opened floating window taking native focus is user takeover.
  -- Do not keep retrying an older hotkey/hover request for the window behind
  -- it. A request for that same new window (an accessory app's panel) stands.
  whenJust (snapFocused snap) $ \w -> do
    ws <- gets windowset
    when (not (W.member w (windowset previous))
          && M.member w (W.floating ws) && onScreenWorkspace w ws) $
      modify $ \s -> case pendingFocus s of
        Just (_, target) | target /= w -> s {pendingFocus=Nothing}
        _ -> s
  followObservedFocus snap observed
  modify $ \s -> s {nativeFocus=snapFocused snap}
  unless restarted $ do
    now <- gets windowset
    announceRemovals previous now

-- Windows worth managing: everything the helper reported, minus the ones the
-- user minimized. A window we hid stays, or its workspace would be forgotten.
observedWindows :: Snapshot -> M.Map Window WindowInfo
observedWindows snap = M.fromList
  [(wid wi,wi) | wi <- snapWindows snap, not (minimized wi) || ownedHidden wi]

-- Replace the state with one that matches the snapshot: a different native
-- Space epoch starts over, displays are re-assigned, and windows that are gone
-- are dropped. A window the helper merely omitted is not gone at once: it keeps
-- its workspace, stack and float for a bounded grace so a slow observation does
-- not rebuild its configuration. While unconfirmed it stays out of every plan.
retentionGenerations :: Int
retentionGenerations = 3

adoptSnapshot :: Snapshot -> XConfig Layout -> XState
              -> M.Map Window WindowInfo -> X ()
adoptSnapshot snap c previous observed = put base
  { windowset = surviving
  , windowInfo = observed
  , unconfirmed = pending
  , ignoredWindows = S.intersection live (ignoredWindows base)
  , generation = snapGeneration snap
  , epoch = snapEpoch snap
  , pendingFocus = case pendingFocus base of
      Just (aid,w) | snapEpoch snap == epoch previous, S.member w live -> Just (aid,w)
      _ -> Nothing
  , displayAffinity = M.fromList affinity
  , commands = []
  , extensibleState = extensibleState previous
  }
  where
    restarted = snapEpoch snap /= epoch previous
    base | restarted =
             carryWorlds previous (initialState c (snapDisplays snap))
         | otherwise = previous
    live = M.keysSet observed
    (rescreened, affinity) = rescreenWith (snapDisplays snap) (windowset base)
      (M.toList $ displayAffinity base)
    -- A window the helper reports as user-minimized is excluded from the
    -- observation on purpose: drop it at once, exactly as before.
    minimizedNow = S.fromList [wid wi | wi <- snapWindows snap
                              , minimized wi, not (ownedHidden wi)]
    -- Absent from the observation and not deliberately minimized, so possibly a
    -- transient omission. The stored generation is when it disappeared.
    missing = S.fromList [w | w <- W.allWindows rescreened
                        , S.notMember w live, S.notMember w minimizedNow]
    prior = M.filterWithKey (\w _ -> S.member w missing)
              (if restarted then M.empty else unconfirmed previous)
    stamped = M.union (M.fromList [(w, snapGeneration snap) | w <- S.toList missing
                                     , M.notMember w prior]) prior
    expired = M.filter (\seen -> snapGeneration snap - seen > retentionGenerations)
                       stamped
    pending = M.difference stamped expired
    -- Only a user-minimized window or one whose grace has run out leaves now.
    -- A window whose workspace vanished is absent from @rescreened@, so it is
    -- not in @missing@ and its entry clears without touching the stack.
    dropped = S.union minimizedNow (M.keysSet expired)
    surviving = foldr W.delete rescreened
      [w | w <- W.allWindows rescreened, S.member w dropped]

-- A native Space change or a display wake makes the helper re-announce the
-- active Space, which bumps the epoch and rebuilds the world. The rebuild sees
-- only the windows that are on a screen, so re-assigning them by display would
-- pile every window onto one workspace. Which workspace each window is on, and
-- which one the user is on, belongs to the user rather than to that world, so
-- carry them across together with the layout each workspace had.
carryWorlds :: XState -> XState -> XState
carryWorlds previous fresh = fresh {windowset = kept}
  where
    prior = windowset previous
    adopted = W.mapWorkspace adopt (windowset fresh)
    adopt ws = fromMaybe ws (M.lookup (W.tag ws) byTag)
    byTag = M.fromList [(W.tag w, w) | w <- W.workspaces prior]
    viewed = W.view (W.currentTag prior) adopted
    kept = viewed {W.floating = M.filterWithKey (\w _ -> W.member w viewed)
                                             (W.floating prior)}

-- A checkpoint from the previous engine, replayed once at startup.
restoreSaved :: Snapshot -> XConfig Layout -> M.Map Window WindowInfo -> X ()
restoreSaved snap c observed = whenJust (snapRestore snap) $ \saved -> do
  s <- get
  case (restoreCheckpoint c (snapEpoch snap) (snapDisplays snap) observed saved
       ,parseSaved saved) of
    (Right restored,Right sv) -> put s
      {windowset=restored
      ,displayAffinity=M.fromList (savedDisplays sv)
      -- Read back lazily, by the first get of each type, as upstream does.
      ,extensibleState=M.union (extensibleState s) $
         M.fromList [(k,Left v) | (k,v) <- fromMaybe [] (savedExtensions sv)]}
    (Left problem,_) -> trace $ "Checkpoint ignored: " ++ problem
    (_,Left problem) -> trace $ "Checkpoint ignored: " ++ problem

-- A floating window the user dragged keeps its new geometry, and joins the
-- workspace of the display it landed on. Only an actually changed frame
-- counts, so a queued, unchanged snapshot cannot undo our own W.float.
followFloatDrags :: XState -> M.Map Window WindowInfo -> X ()
followFloatDrags previous observed = forM_ (M.elems observed) $ \wi -> do
  s <- get
  let w = wid wi
      wasFloating = M.member w (W.floating $ windowset s)
      onScreen = not (ownedHidden wi) && not (minimized wi)
      frameChanged = maybe False ((/=frame wi) . frame)
        (M.lookup w (windowInfo previous))
  when (wasFloating && onScreen && frameChanged) $
    whenJust (screenFor wi (windowset s)) $ \sc -> modify $ \st ->
      let moved = W.shiftWin (W.tag $ W.workspace sc) w (windowset st)
          spot = rationalRect (screenRect $ W.screenDetail sc) (frame wi)
      in st {windowset=W.float w spot moved}

-- A window we have not seen before joins the workspace of its display, and
-- manageHook decides where it really belongs. A hook that removes it means
-- "ignore this window", which we remember so it is not adopted again.
admitNewWindows :: XConfig Layout -> M.Map Window WindowInfo -> X ()
admitNewWindows c observed = forM_ (M.elems observed) $ \wi -> do
  s <- get
  let w = wid wi
  unless (W.member w (windowset s) || S.member w (ignoredWindows s)) $ do
    let ws = windowset s
        here = W.currentTag ws
        target = maybe here (W.tag . W.workspace) (screenFor wi ws)
    put s {windowset=W.view here . W.insertUp w . W.view target $ ws}
    -- Dialogs float by default, and so does a window the config marks
    -- alwaysOnTop. The user's manageHook runs afterwards, so doIgnore still
    -- removes them and doSink can put one in the tiling.
    Endo hook <- runQuery
      (manageHook c <> (isDialog --> doFloat) <> (isAccessory --> doFloat)
       <> (alwaysOnTop c --> doFloat)) w
    modify $ \st ->
      let managed = hook (windowset st)
      in st { windowset = managed
            , ignoredWindows = if W.member w managed then ignoredWindows st
                               else S.insert w (ignoredWindows st) }
    -- A window of an accessory app has no ordinary activation path: the app
    -- has no Dock icon and macOS may leave its panel behind the active app.
    -- A system dialog opened while another app is focused may stay behind in
    -- the same way. Both are overlays, so ask the helper to activate and
    -- raise the newly shown float. A dialog the system already brought to
    -- the front loses nothing: the request keeps it there.
    ws <- gets windowset
    when (isOverlayWindow wi && W.member w ws && M.member w (W.floating ws)) $
      modify $ \st -> st
        { pendingFocus = Just (nextActionId st + 1, w)
        , nextActionId = nextActionId st + 1 }

-- A window seen in both snapshots whose title or application changed. One
-- that is new, or that a manageHook ignored, has nothing to re-manage.
announceChanges :: XConfig Layout -> XState -> M.Map Window WindowInfo -> X ()
announceChanges c previous observed =
  forM_ (M.toList observed) $ \(w,new) -> do
    managed <- gets (W.member w . windowset)
    whenJust (M.lookup w (windowInfo previous)) $ \old ->
      when (managed && changed old new) $ windowChangeHook c w old new
  where changed a b = titleText a /= titleText b || app a /= app b
                      || bundle a /= bundle b

-- Follow the focus the helper observed, unless a request of our own is still
-- outstanding for a different window. A window being hidden must not drag us
-- back to its workspace.
followObservedFocus :: Snapshot -> M.Map Window WindowInfo -> X ()
followObservedFocus snap observed = whenJust (snapFocused snap) $ \w -> do
  s <- get
  let known = W.member w (windowset s)
      visible = maybe False (\wi -> not (minimized wi) && not (ownedHidden wi))
        (M.lookup w observed)
      ours = maybe True ((==w) . snd) (pendingFocus s)
      moved = nativeFocus s /= Just w
  when (known && visible && ours && moved && onScreenWorkspace w (windowset s)) $
    put s {windowset=W.focusWindow w (windowset s),pendingFocus=Nothing}

-- Layouts that track windows need to hear about the ones that really closed:
-- a user-minimized window, or an omission whose grace has run out. A window
-- still inside its grace stays in the set, so it is not announced yet.
announceRemovals :: XState -> WindowSet -> X ()
announceRemovals previous now = forM_ gone (broadcastMessage . WindowRemoved)
  where gone = [w | w <- W.allWindows (windowset previous)
                  , w `notElem` W.allWindows now]

screenFor :: WindowInfo -> WindowSet -> Maybe WindowScreen
screenFor wi ws =
  find ((==onDisplay wi) . displayID . W.screenDetail) (W.screens ws)

-- A window is on screen when its workspace is one of the screens. W.focusWindow
-- calls view, so following a window the helper reports parked on another
-- workspace would drag the current workspace along with it.
onScreenWorkspace :: Window -> WindowSet -> Bool
onScreenWorkspace w ws = maybe False (`elem` onScreens) (W.findTag w ws)
  where onScreens = map (W.tag . W.workspace) (W.screens ws)

fromRationalRect :: Rectangle -> W.RationalRect -> Rectangle
fromRationalRect (Rectangle x y w h) (W.RationalRect rx ry rw rh) = Rectangle
  (x+round (rx*toRational w)) (y+round (ry*toRational h))
  (max 1 $ round (rw*toRational w)) (max 1 $ round (rh*toRational h))

floatObservedWindow :: Window -> X ()
floatObservedWindow w = do
  s <- get
  case M.lookup w (windowInfo s) of
    Nothing -> pure ()
    Just wi | W.member w (windowset s) ->
      whenJust (find ((==onDisplay wi) . displayID . W.screenDetail)
                (W.screens $ windowset s)) $ \sc ->
        put s {windowset=W.focusWindow w $ W.float w
                  (rationalRect (screenRect $ W.screenDetail sc) (frame wi)) (windowset s)
              ,pendingFocus=Just (nextActionId s+1,w),nextActionId=nextActionId s+1}
    _ -> pure ()

-- Turn the current policy state into instructions for the helper: where the
-- visible windows go, what to hide, what to focus, and what a status bar
-- should show.
makePlan :: X Plan
makePlan = do
  -- A plan states every border it wants, so the overrides a layout asked for
  -- during this pass start from nothing.
  modify $ \s -> s {borderOverrides = M.empty, menuBarText = Nothing}
  screens <- gets (W.screens . windowset)
  placements <- concat <$> mapM placeScreen screens
  c <- asks config
  catchX (logHook c) (pure ())
  s <- get
  let ws = windowset s
      shown = [w | Placement w _ <- placements]
      pending = M.keysSet (unconfirmed s)
      floats = [w | w <- shown, M.member w (W.floating ws)]
  -- Floating windows that must stay in front of the tiling: system dialogs
  -- and panels by classification, plus whatever the config marks.
  overlayList <- fmap concat $ forM floats $ \w -> do
    marked <- runQuery (alwaysOnTop c) w
    pure [w | marked || maybe False isOverlayWindow (M.lookup w (windowInfo s))]
  pure Plan
    { planGeneration = generation s
    , planEpoch = epoch s
    , planFrames = placements
    , planBorders = [BorderWidth w n | (w,n) <- M.toList (borderOverrides s)]
    , planFloating = floats
    , planOverlay = overlayList
    , planHide = [w | w <- W.allWindows ws, w `notElem` shown
                 , S.notMember w pending]
    , planFocus = requestedFocus s shown
    , planAction = case requestedFocus s shown of
        Just _ -> fst <$> pendingFocus s
        Nothing -> Nothing
    , planFocusForMs = 400
    , planWorkspace = W.currentTag ws
    , planScreen = displayID . W.screenDetail . W.current $ ws
    , planLayout = description . W.layout . W.workspace $ W.current ws
    , planCheckpoint = checkpoint s
    , planWorkspaces = workspaceSummary c ws
    , planStatus = menuBarText s
    }

-- Run one screen's layout, keep any layout state it returns, and add the
-- floating windows, whose geometry is relative to that screen.
placeScreen :: WindowScreen -> X [Placement]
placeScreen sc = do
  floats <- gets (W.floating . windowset)
  -- A window whose absence is still unconfirmed is not actionable: leave it out
  -- of both the tiled stack and the floating rectangles, so the plan neither
  -- places nor hides it until it is observed again or its grace runs out.
  pending <- gets (M.keysSet . unconfirmed)
  let ws = W.workspace sc
      area = screenRect (W.screenDetail sc)
      tiled = ws {W.stack = W.stack ws >>= W.filter (\w -> M.notMember w floats
                                                        && S.notMember w pending)}
  (tiledRects,newLayout) <- runLayout tiled area
  whenJust newLayout $ \l -> modify $ \s -> s {windowset = W.mapWorkspace
    (\cw -> if W.tag cw == W.tag ws then cw {W.layout=l} else cw) (windowset s)}
  let floatRects = [(w,fromRationalRect area rr)
                   | w <- W.integrate' (W.stack ws), Just rr <- [M.lookup w floats]
                   , S.notMember w pending]
  pure [Placement w rect | (w,rect) <- tiledRects ++ floatRects]

-- Focus is only ever requested for a window a key binding asked for, and only
-- while that window is actually being shown.
requestedFocus :: XState -> [Window] -> Maybe Window
requestedFocus s shown = case pendingFocus s of
  Just (_,w) | w `elem` shown -> Just w
  _ -> Nothing

-- One entry per workspace for the status bar, in config order, with any
-- generated tags after them.
workspaceSummary :: XConfig Layout -> WindowSet -> [WorkspaceInfo]
workspaceSummary c ws =
  [ WorkspaceInfo (W.tag w) (length $ W.integrate' $ W.stack w)
      (W.tag w == W.currentTag ws) (W.tag w `elem` onScreens)
  | w <- configured ++ generated ]
  where
    onScreens = map (W.tag . W.workspace) (W.screens ws)
    configured = [w | t <- workspaces c
                 , Just w <- [find ((==t) . W.tag) (W.workspaces ws)]]
    generated = [w | w <- W.workspaces ws, W.tag w `notElem` workspaces c]

-- A bridge-session checkpoint. AX handles are never persisted across a new
-- native process. read-layout failures fall back to the new config's layout.
data SavedWorkspace = SavedWorkspace
  { savedTag :: String, savedLayout :: String, savedWindows :: [Window]
  , savedFocus :: Maybe Window } deriving (Generic,Show)
instance ToJSON SavedWorkspace
instance FromJSON SavedWorkspace
data SavedFloat = SavedFloat Window Double Double Double Double deriving (Generic,Show)
instance ToJSON SavedFloat
instance FromJSON SavedFloat
data Saved = Saved
  { savedVersion :: Int, savedEpoch :: Int, savedCurrent :: String
  , savedWorkspaces :: [SavedWorkspace], savedDisplays :: [(Int,String)]
  , savedFloats :: [SavedFloat]
  -- Show-encoded PersistentExtension values; absent from older checkpoints.
  , savedExtensions :: Maybe [(String,String)] } deriving (Generic,Show)
instance ToJSON Saved
instance FromJSON Saved
checkpoint :: XState -> Value
checkpoint s = toJSON $ Saved 1 (epoch s) (W.currentTag ws)
  [SavedWorkspace (W.tag w) (show $ W.layout w) (W.integrate' $ W.stack w)
                  (W.focus <$> W.stack w) | w <- W.workspaces ws]
  (nub (M.toList (displayAffinity s)
        ++ [(displayID $ W.screenDetail sc,W.tag $ W.workspace sc) | sc <- W.screens ws]))
  [SavedFloat w (fromRational x) (fromRational y) (fromRational rw) (fromRational rh)
    | (w,W.RationalRect x y rw rh) <- M.toList (W.floating ws)]
  (Just [(k,v) | (k,Just v) <- M.toList (M.map persisted (extensibleState s))])
  where ws=windowset s
        persisted (Left v) = Just v
        persisted (Right (PersistentExtension a)) = Just (show a)
        persisted (Right (StateExtension _)) = Nothing

parseSaved :: Value -> Either String Saved
parseSaved value = case fromJSON value of
  Error e -> Left e
  Success saved -> Right saved
-- Rebuild policy state from a checkpoint. Rejected outright if it describes a
-- different protocol version or a different native Space epoch; otherwise
-- every window in it must still exist, and each may appear on one workspace.
restoreCheckpoint :: XConfig Layout -> Int -> [DisplayInfo]
                  -> M.Map Window WindowInfo -> Value -> Either String WindowSet
restoreCheckpoint c ep ds live value = case parseSaved value of
  Left e -> Left e
  Right saved
    | savedVersion saved /= 1 -> Left "unsupported version"
    | savedEpoch saved /= ep -> Left "different native Space epoch"
    | otherwise -> Right (rebuild c ds live saved)

rebuild :: XConfig Layout -> [DisplayInfo] -> M.Map Window WindowInfo
        -> Saved -> WindowSet
rebuild c ds live saved = W.view (savedCurrent saved) placed {W.floating=floats}
  where
    base = windowset (initialState c ds)
    tags = map W.tag (W.workspaces base)
    workspaces' = restoreWorkspaces c live saved tags
    placed = assignScreens base ds saved tags workspaces'
    floats = restoreFloats saved placed

-- One workspace per known tag, holding the windows the checkpoint listed that
-- are still alive. A window claimed by two workspaces stays on the first.
restoreWorkspaces :: XConfig Layout -> M.Map Window WindowInfo -> Saved
                  -> [WorkspaceId] -> [WindowSpace]
restoreWorkspaces c live saved tags = snd (foldl' step (S.empty,[]) tags)
  where
    step (claimed,acc) t = case find ((==t) . savedTag) (savedWorkspaces saved) of
      Nothing -> (claimed,acc ++ [W.Workspace t (layoutHook c) Nothing])
      Just sw -> (S.union claimed (S.fromList ids)
                 ,acc ++ [W.Workspace t (savedLayoutOr c sw) (stackOf sw ids)])
        where ids = nub [w | w <- savedWindows sw
                       , M.member w live, S.notMember w claimed]
    stackOf sw ids = case savedFocus sw of
      Just f | (before,_:after) <- break (==f) ids -> Just (W.Stack f (reverse before) after)
      _ -> W.differentiate ids

-- A layout that no longer parses falls back to the config's layout.
savedLayoutOr :: XConfig Layout -> SavedWorkspace -> Layout Window
savedLayoutOr c sw = case readsLayout (layoutHook c) (savedLayout sw) of
  [(l,"")] -> l
  _ -> layoutHook c

-- Give each display the workspace it had, provided that display is still
-- attached and no other display has already taken that workspace.
assignScreens :: WindowSet -> [DisplayInfo] -> Saved -> [WorkspaceId]
              -> [WindowSpace] -> WindowSet
assignScreens base ds saved tags workspaces' = case screens of
  [] -> base
  sc:rest -> base {W.current=sc,W.visible=rest,W.hidden=offScreen}
  where
    requested = [(d,t) | (d,t) <- savedDisplays saved, t `elem` tags]
    attached = S.fromList (map display ds)
    spokenFor = [t | (d,t) <- requested, S.member d attached]
    unclaimed = filter ((`notElem` spokenFor) . W.tag) workspaces'
    (_,screens) = foldl' alloc (unclaimed,[]) (zip [0..] ds)
    alloc (pool,acc) (n,d) = (filter ((/=W.tag chosen) . W.tag) pool
                             ,acc ++ [W.Screen chosen n (SD (usable d) (display d))])
      where
        taken = map (W.tag . W.workspace) acc
        preferred = lookup (display d) requested >>= \t ->
          find (\w -> W.tag w == t && t `notElem` taken) workspaces'
        chosen = fromMaybe (error "checkpoint display allocation")
          (preferred <|> find ((`notElem` taken) . W.tag) (pool ++ workspaces'))
    onScreen = map (W.tag . W.workspace) screens
    offScreen = filter ((`notElem` onScreen) . W.tag) workspaces'

-- Float rectangles are relative, so only finite, positive ones are usable.
restoreFloats :: Saved -> WindowSet -> M.Map Window W.RationalRect
restoreFloats saved ws = M.fromList
  [ (w,W.RationalRect (toRational x) (toRational y) (toRational rw) (toRational rh))
  | SavedFloat w x y rw rh <- savedFloats saved, W.member w ws
  , all (\a -> not (isNaN a || isInfinite a)) [x,y,rw,rh], rw > 0, rh > 0 ]

emit :: ToJSON a => a -> IO ()
emit a = BL.hPutStrLn stdout (encode a) >> hFlush stdout

-- The engine's entry point, called from the user's xmonad.hs. It announces
-- its key bindings, then answers every event with a plan until stdin closes.
xmonad :: (LayoutClass l Window, Read (l Window)) => XConfig l -> IO ()
xmonad user = do
  mapM_ (`hSetBuffering` LineBuffering) [stdin,stdout,stderr]
  hSetEncoding stderr utf8
  -- A control command never starts an engine, and must work even when the
  -- config it was compiled from is one this build would reject.
  args <- getArgs
  handleCommand args
  let c = user {layoutHook = Layout (layoutHook user)}
      conf = XConf c
      keymap = keys c c
  either (ioError . userError) pure (checkWorkspaces c)
  emit (handshake c keymap)
  unless ("--check-config" `elem` args) $ do
    (_,initial) <- runX conf (initialState c [])
      (unless ("--no-startup" `elem` args) $ catchX (startupHook c) (pure ()))
    loop conf keymap initial

-- Workspace tags name things the user types and the helper displays, so they
-- have to exist and be distinguishable.
checkWorkspaces :: XConfig Layout -> Either String ()
checkWorkspaces c
  | null tags = Left "workspaces must not be empty"
  | any null tags = Left "workspace names must not be empty"
  | length (nub tags) /= length tags = Left "workspace names must be distinct"
  | otherwise = Right ()
  where tags = workspaces c

handshake :: XConfig Layout -> M.Map (KeyMask,KeySym) (X ()) -> Value
handshake c keymap = object
  ["type" .= ("configure" :: String),"protocol" .= (1::Int)
  ,"keys" .= [object ["mask" .= m,"sym" .= k] | (m,k) <- M.keys keymap]
  ,"mouseMask" .= modMask c
  ,"mouse" .= [object ["mask" .= m,"button" .= b,"action" .= mouseActionName a]
              | ((m,b),a) <- M.toList (mouseBindings c c)]
  ,"borderWidth" .= borderWidth c,"borderColor" .= focusedBorderColor c
  ,"normalBorderColor" .= normalBorderColor c
  ,"focusFollowsMouse" .= focusFollowsMouse c]

mouseActionName :: MouseAction -> String
mouseActionName MouseMove = "move"
mouseActionName MouseResize = "resize"
mouseActionName MouseRaise = "raise"

-- One line in, one plan out. A protocol error is reported and skipped rather
-- than fatal, so a single bad line cannot take the session down.
loop :: XConf -> M.Map (KeyMask,KeySym) (X ()) -> XState -> IO ()
loop conf keymap s = do
  eof <- hIsEOF stdin
  unless eof $ do
    line <- BS.hGetLine stdin
    when (BS.length line > maxLine) $
      ioError (userError "Protocol line exceeds 1 MiB")
    case eitherDecodeStrict' line of
      Left e -> hPutStrLn stderr ("Protocol error: " ++ e) >> loop conf keymap s
      Right ExitEvent ->
        () <$ runX conf s (catchX (broadcastMessage ReleaseResources) (pure ()))
      Right PingEvent -> do
        emit (object ["type" .= ("pong" :: String)])
        loop conf keymap s
      Right event -> do
        (_,s') <- runX conf s (catchX (handleEvent keymap event) (pure ()))
        -- Before the first snapshot there is no world to plan for.
        if generation s' < 0 then loop conf keymap s' else do
          (plan,s'') <- runX conf s' makePlan
          emit plan
          mapM_ (emit . commandJSON) (commands s'')
          loop conf keymap (s'' {commands=[]})
  where maxLine = 1048576

handleEvent :: M.Map (KeyMask,KeySym) (X ()) -> InputEvent -> X ()
handleEvent keymap event = case event of
  SnapshotEvent snap -> reconcile snap
  MouseFloatEvent w -> floatObservedWindow w
  -- Focus follows the mouse only when the helper is configured to report it.
  -- A hover over the window that already has policy focus is not a request:
  -- raising it would activate its app and push an unmanaged panel in front
  -- (Box Drive's integration window) to the back.
  PointerFocusEvent w -> do
    s <- get
    let known = W.member w (windowset s)
        onScreen = onScreenWorkspace w (windowset s)
        alreadyFocused = W.peek (windowset s) == Just w
    when (known && onScreen && not alreadyFocused) $ windows (W.focusWindow w)
  -- A click on the desktop focuses that screen, as a click on the root window
  -- does in xmonad, so M-<n> then acts on it even when it shows no window.
  ScreenFocusEvent d -> withWindowSet $ \ws ->
    whenJust (find ((==d) . displayID . W.screenDetail) (W.screens ws)) $ \sc ->
      let t = W.tag (W.workspace sc)
      in when (t /= W.currentTag ws) $ windows (W.view t)
  -- A bound key is the one thing that may ask the helper to change focus.
  KeyEvent m k grabbed -> do
    pending <- gets keyGrab
    modify $ \s -> s {keyGrab=Nothing}
    if grabbed then whenJust pending ($ (m,k))
      else whenJust (M.lookup (m,k) keymap) id
  AckEvent aid focused expired -> do
    s <- get
    case pendingFocus s of
      Just (n, wanted) | n == aid -> do
        put s {pendingFocus=Nothing}
        -- A stale AX observation of the window we just left is not a takeover.
        -- Only a different, non-expired focused window is the user clicking away.
        case (expired, focused) of
          (False, Just w)
            | w /= wanted, nativeFocus s /= Just w, W.member w (windowset s)
            , onScreenWorkspace w (windowset s) ->
              modify $ \st -> st {windowset=W.focusWindow w (windowset st)}
          _ -> pure ()
      _ -> pure ()
  _ -> pure ()
