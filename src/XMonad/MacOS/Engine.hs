{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
module XMonad.MacOS.Engine
  ( xmonad, initialState, reconcile, floatObservedWindow, makePlan, rescreen
  , rescreenWith, checkpoint, restoreCheckpoint, handleEvent
  , workspaceSummary, retentionGenerations, checkModes, applyWorkspaceStyle ) where
import XMonad.Core
import XMonad.MacOS.Protocol
import XMonad.MacOS.Spaces (normalSpaceIds, activeSpaceIds, displaySpacesByDisplay,
                            bindSpaces, tagForSpace, spaceForTag, desiredSpaces,
                            assignScreenTags, screenOnDisplay)
import XMonad.MacOS.CLI (handleCommand)
import XMonad.Operations (broadcastMessage, windows, withWindowSet)
import XMonad.ManageHook ((-->), doFloat, isAccessory)
import XMonad.Hooks.ManageHelpers (isDialog)
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Aeson
import Data.List (find, nub)
import Data.Maybe (fromMaybe, mapMaybe, isJust)
import Control.Applicative ((<|>))
import Control.Monad (forM, forM_, when, unless, guard)
import Data.Time.Clock (UTCTime, getCurrentTime, addUTCTime)
import System.IO
import System.Environment (getArgs, lookupEnv)
import GHC.Generics (Generic)

initialState :: XConfig Layout -> [DisplayInfo] -> XState
initialState c ds = XState
  { windowset=ws, windowInfo=M.empty, ignoredWindows=S.empty, unconfirmed=M.empty
  , generation=(-1), epoch=(-1)
  , pendingFocus=Nothing, nativeFocus=Nothing, nextActionId=0
  , displayAffinity=M.fromList [(displayID (W.screenDetail sc), W.tag (W.workspace sc))
                               | sc <- W.screens ws]
  , borderOverrides=M.empty, keyGrab=Nothing, pendingPrompt=Nothing
  , commands=[], extensibleState=M.empty, menuBarText=Nothing
  , nativeSpacesOn=False, nativeSpaceWorld=Nothing
  , spaceBindings=M.empty, spaceBindingsPrev=M.empty
  , spaceSwitchPending=M.empty, spaceMovePending=M.empty
  , lastMembership=M.empty }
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
    assignments = reverse . fst $ foldl' assign ([],pool) ds
    assign (acc,p) d = case lookup (display d) retained of
      Just w -> ((d,w):acc,p)
      Nothing -> case p of
        w:rest -> ((d,w):acc,rest)
        -- The pool is sized to cover every unretained display, so this is
        -- unreachable while display ids stay unique. Mint a fresh workspace
        -- instead of aborting the session if that invariant is ever broken.
        [] -> ((d,W.Workspace (freshTag (map W.tag allWS ++ map (W.tag . snd) acc))
                  template Nothing):acc,p)
    scrs = [W.Screen w n (SD (usable d) (display d)) | (n,(d,w)) <- zip [0..] assignments]
    wanted = displayID (W.screenDetail $ W.current ws)
    cur = case find ((==wanted) . displayID . W.screenDetail) scrs of
            Just s -> s
            Nothing -> case scrs of
                         s:_ -> s
                         [] -> W.current ws
    selectedTags = map (W.tag . W.workspace) scrs
    nextAff = [(d,t) | (d,t) <- aff, d `notElem` map display ds]
              ++ [(displayID (W.screenDetail sc), W.tag (W.workspace sc)) | sc <- scrs]

-- A tag no used list already claims, for the defensive allocation fallbacks.
freshTag :: [String] -> String
freshTag used = case [ "_screen_" ++ show n | n <- [(1::Int)..]
                      , ("_screen_" ++ show n) `notElem` used ] of
                  t:_ -> t
                  [] -> "_screen_1"

rationalRect :: Rectangle -> Rectangle -> W.RationalRect
rationalRect (Rectangle sx sy sw sh) (Rectangle x y w h) = W.RationalRect
  (toRational (x-sx) / toRational (max 1 sw))
  (toRational (y-sy) / toRational (max 1 sh))
  (toRational w / toRational (max 1 sw)) (toRational h / toRational (max 1 sh))

-- Clamp a float rectangle the helper may have reported slightly off-screen
-- (or with zero size) into the screen it is placed on.
clampedRect :: W.RationalRect -> W.RationalRect
clampedRect (W.RationalRect x y w h) = W.RationalRect
  (max 0 (min (1-w') x')) (max 0 (min (1-h') y'))
  (max 0.05 (min 1 w)) (max 0.05 (min 1 h))
  where w' = toRational w; h' = toRational h
        x' = toRational x; y' = toRational y

-- A window whose AX writes succeed but whose frame never reaches the target
-- is fixed-size (Tailscale's status window and other SwiftUI apps). Tiled it
-- overlaps its neighbors at its own size, so the tiling looks broken: xmonad's
-- answer for windows with fixed size hints is the floating layer. Float it at
-- the frame it keeps; the rest of the workspace tiles cleanly, and M-t
-- re-tiles by hand (it floats again until the app allows a resize).
floatResizeRefusers :: X ()
floatResizeRefusers = do
  infos <- gets windowInfo
  ws <- gets windowset
  pending <- gets (M.keysSet . unconfirmed)
  forM_ (M.toList infos) $ \(w, wi) ->
    when (windowResists wi && W.member w ws && not (M.member w (W.floating ws))
          && S.notMember w pending) $
      whenJust (screenFor wi ws) $ \sc -> do
        let area = screenRect (W.screenDetail sc)
        trace $ "Window " ++ show w
             ++ " refuses every planned frame; floating it at its own size"
             ++ " (M-t re-tiles it)"
        modify $ \st -> st {windowset = W.float w (clampedRect
          (rationalRect area (frame wi))) (windowset st)}

workspaceMembers :: WindowSet -> M.Map WorkspaceId (S.Set Window)
workspaceMembers ws = M.fromList
  [ (W.tag workspace, S.fromList (W.integrate' (W.stack workspace)))
  | workspace <- W.workspaces ws ]

fullScreenFloat :: W.RationalRect -> Bool
fullScreenFloat (W.RationalRect x y w h) =
  w >= 9/10 && h >= 9/10 && x <= 1/10 && y <= 1/10
  && x + w >= 9/10 && y + h >= 9/10

retileGainedWorkspaces :: M.Map WorkspaceId (S.Set Window) -> X ()
retileGainedWorkspaces before = do
  c <- asks config
  ws <- gets windowset
  infos <- gets windowInfo
  pending <- gets (M.keysSet . unconfirmed)
  let after = workspaceMembers ws
      gained workspace =
        case M.lookup (W.tag workspace) after of
          Nothing -> False
          Just members ->
            let active = S.filter (`S.notMember` pending) members
                old = fromMaybe S.empty (M.lookup (W.tag workspace) before)
            in S.size active > 1 && not (S.isSubsetOf members old)
      candidates = nub
        [ w
        | workspace <- W.workspaces ws
        , gained workspace
        , w <- W.integrate' (W.stack workspace)
        , Just rr <- [M.lookup w (W.floating ws)]
        , fullScreenFloat rr
        , S.notMember w pending
        , Just wi <- [M.lookup w infos]
        , not (windowResists wi)
        ]
  stale <- fmap concat $ forM candidates $ \w -> do
    pinned <- runQuery (alwaysOnTop c) w
    pure [w | not pinned]
  unless (null stale) $
    modify $ \st -> st {windowset = foldr W.sink (windowset st) stale}

-- Fold one observation of the world into policy state. Each step is a
-- separate function below, in the order they must run: adopt the snapshot,
-- restore a checkpoint, follow the user's own moves, admit new windows,
-- follow focus, and tell layouts about windows that went away.
reconcile :: Snapshot -> X ()
reconcile snap = do
  c <- asks config
  previous <- get
  let beforeMembers = workspaceMembers (windowset previous)
  now <- io getCurrentTime
  let restarted = snapEpoch snap /= epoch previous
      observed = observedWindows snap
      -- The helper must support the mode and policy must have asked for it.
      -- An older helper omits the flag, which keeps virtual workspaces.
      native = (nativeSpaces c || fullSpaces c) && snapNativeSpaces snap
      tiling = tilingOnly c
      -- A failed or partial Space read keeps the previous world: reverting
      -- to minimization for one generation would journal hides the user did
      -- not ask for, and a missing display would freeze that display's
      -- windows. A complete read replaces it.
      completeWorld = case snapSpaces snap of
        Just ds -> all (\d -> any ((== display d) . spaceDisplay) ds) (snapDisplays snap)
        Nothing -> False
      world = if native
                then (if completeWorld then snapSpaces snap else Nothing)
                     <|> nativeSpaceWorld previous
                else Nothing
      -- initialState c [] before the first snapshot creates a placeholder
      -- screen 0. Its workspace tag must not reserve a real tag and shift
      -- every Space by one.
      realDisplays = S.fromList (map display (snapDisplays snap))
      shownTags = M.fromList
        [(d, W.tag (W.workspace sc))
        | sc <- W.screens (windowset previous)
        , let d = displayID (W.screenDetail sc)
        , d /= 0 || S.member d realDisplays]
      bindings
        | not native = M.empty
        | otherwise = case snapSpaces snap of
            Just ds | completeWorld ->
              bindSpaces (workspaces c) shownTags ds
            _ -> spaceBindings previous
      -- The Space each window was on last generation: a window whose own
      -- Space changed while its tag did not was moved by hand, in Mission
      -- Control or by drag, and the tag follows that Space.
      prevSpaces = M.map windowSpace (windowInfo previous)
  when ((nativeSpaces c || fullSpaces c) && not (snapNativeSpaces snap)
        && generation previous < 0) $
    trace "native Space support is unavailable from this helper; using virtual workspaces"
  adoptSnapshot snap c previous observed native world bindings tiling now
  when (generation previous < 0 && not tiling) $ restoreSaved snap c observed
  when tiling $ do
    fixTilingOnlyView
    reconcileTilingMembership observed
  when native $ ensureSpaceTags c =<< gets spaceBindings
  unless restarted $ followFloatDrags previous observed
  when native $ do
    b <- gets spaceBindings
    prev <- gets spaceBindingsPrev
    reconcileSpaceMembership b prev prevSpaces native now observed
    pruneSpaceMoves b now observed
    followNativeSpaces b
  admitNewWindows c observed
  -- Remember every window's last workspace, so one the helper drops during a
  -- wake settle and re-admits later returns home instead of joining the
  -- workspace in view. Windows that left the set keep their entry until the
  -- engine itself forgets them.
  modify $ \s -> s {lastMembership =
    M.fromList [ (w, W.tag wspace)
               | wspace <- W.workspaces (windowset s)
               , w <- W.integrate' (W.stack wspace) ]
    `M.union` lastMembership s}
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
  floatResizeRefusers
  retileGainedWorkspaces beforeMembers
  modify $ \s -> s {nativeFocus=snapFocused snap}
  unless restarted $ do
    now' <- gets windowset
    announceRemovals previous now'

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
              -> M.Map Window WindowInfo -> Bool -> Maybe [DisplaySpaces]
              -> M.Map SpaceId WorkspaceId -> Bool -> UTCTime -> X ()
adoptSnapshot snap c previous observed native world bindings tiling now = put base
  { windowset = surviving
  , windowInfo = observed
  , unconfirmed = pending
  , ignoredWindows = S.intersection live (ignoredWindows base)
  , generation = snapGeneration snap
  , epoch = snapEpoch snap
  , pendingFocus = case pendingFocus base of
      Just (aid,w) | snapEpoch snap == epoch previous, S.member w live -> Just (aid,w)
      _ -> Nothing
  -- A prompt cannot survive a new session: the helper closed its panel when
  -- the epoch changed, so the continuation would never be answered.
  , pendingPrompt = if snapEpoch snap == epoch previous
                      then pendingPrompt base else Nothing
  , displayAffinity = M.fromList affinity
  , commands = []
  , extensibleState = extensibleState previous
  , nativeSpacesOn = native
  , nativeSpaceWorld = world
  , spaceBindings = bindings
  , spaceBindingsPrev = spaceBindings previous
  , spaceSwitchPending = M.filterWithKey
      (\sid untilTime -> sid `S.notMember` active && untilTime > now)
      (spaceSwitchPending previous)
  , spaceMovePending =
      if fullSpaces c && native
        then M.filterWithKey (\w _ -> S.member w live)
          (spaceMovePending previous)
        else M.empty
  }
  where
    active = maybe S.empty activeSpaceIds world
    restarted = snapEpoch snap /= epoch previous
    base | restarted =
             if tiling then initialState c (snapDisplays snap)
                       else carryWorlds previous (initialState c (snapDisplays snap))
         | otherwise = previous
    live = M.keysSet observed
    (rescreened, affinity) = rescreenWith (snapDisplays snap) (windowset base)
      (M.toList $ if tiling then displayAffinity previous else displayAffinity base)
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
    pending
      | tiling = M.empty
      | otherwise = M.difference stamped expired
    -- Only a user-minimized window or one whose grace has run out leaves now.
    -- A window whose workspace vanished is absent from @rescreened@, so it is
    -- not in @missing@ and its entry clears without touching the stack.
    dropped
      -- Tiling-only keeps no hidden workspace, so a window the latest
      -- snapshot no longer shows (closed, user-minimized, or moved to
      -- another native Space) leaves the window set immediately instead of
      -- being re-placed for a grace.
      | tiling = S.fromList
          [w | w <- W.allWindows rescreened, S.notMember w live]
      | otherwise = S.union minimizedNow (M.keysSet expired)
    surviving0 = foldr W.delete rescreened
      [w | w <- W.allWindows rescreened, S.member w dropped]
    -- Tiling-only has one workspace per display, but a window the user
    -- floated should stay floating if it survived the epoch. No layout or
    -- per-Space stack memory is carried.
    surviving
      | tiling && restarted =
          surviving0 {W.floating = M.restrictKeys (W.floating (windowset previous)) live}
      | otherwise = surviving0

-- A native Space change or a display wake makes the helper re-announce the
-- active Space, which bumps the epoch and rebuilds the world. The rebuild sees
-- only the windows that are on a screen, so re-assigning them by display would
-- pile every window onto one workspace. Which workspace each window is on, and
-- which one the user is on, belongs to the user rather than to that world, so
-- carry them across together with the layout each workspace had.
-- The fresh world numbers its screens from scratch, so the main display's
-- second workspace can sit on another display there: each display gets back
-- the workspace it was showing, and focus stays on the display it was on.
carryWorlds :: XState -> XState -> XState
carryWorlds previous fresh = fresh {windowset = kept}
  where
    prior = windowset previous
    adopted = W.mapWorkspace adopt (windowset fresh)
    adopt ws = fromMaybe ws (M.lookup (W.tag ws) byTag)
    byTag = M.fromList [(W.tag w, w) | w <- W.workspaces prior]
    displayOf = displayID . W.screenDetail
    shownBefore = M.fromList [(displayOf sc, W.tag (W.workspace sc)) | sc <- W.screens prior]
    reshown = assignScreenTags
      (M.restrictKeys shownBefore (S.fromList (map displayOf (W.screens adopted))))
      adopted
    viewed = case find ((== displayOf (W.current prior)) . displayOf) (W.screens reshown) of
      Just sc -> W.view (W.tag (W.workspace sc)) reshown
      Nothing -> W.view (W.currentTag prior) reshown
    kept = viewed {W.floating = M.filterWithKey (\w _ -> W.member w viewed)
                                             (W.floating prior)}

-- A checkpoint from the previous engine, replayed once at startup.
-- Ordinal Space -> workspace binding scheme. Older checkpoints kept the
-- numbering of an earlier display arrangement, which could put workspace 1
-- on a secondary display.
spaceBindingSchemeVersion :: Int
spaceBindingSchemeVersion = 4

restoreSaved :: Snapshot -> XConfig Layout -> M.Map Window WindowInfo -> X ()
restoreSaved snap c observed = whenJust (snapRestore snap) $ \saved -> do
  s <- get
  case (restoreCheckpoint c (snapEpoch snap) (snapDisplays snap) observed saved
       ,parseSaved saved) of
    (Right restored,Right sv) -> do
      put s
        {windowset=restored
        ,displayAffinity=M.fromList (savedDisplays sv)
        ,spaceBindings =
            if savedSpaceBindingScheme sv == Just spaceBindingSchemeVersion
              then fromMaybe (spaceBindings s) (M.fromList <$> savedSpaceBindings sv)
              else spaceBindings s
        -- Read back lazily, by the first get of each type, as upstream does.
        ,extensibleState=M.union (extensibleState s) $
           M.fromList [(k,Left v) | (k,v) <- fromMaybe [] (savedExtensions sv)]}
      when (nativeSpacesOn s
            && savedSpaceBindingScheme sv /= Just spaceBindingSchemeVersion) $
        trace "Space bindings migrated to display and Mission Control order (workspace 1 is the main display's first Space)"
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
      native = nativeSpacesOn s
      tiling = tilingOnly c
      bound = tagForSpace (spaceBindings s) (windowSpace wi)
      tilingTag = M.lookup (onDisplay wi) (displayAffinity s)
      -- The last workspace this window was on, from an earlier pass. A window
      -- the helper dropped and re-admitted during a settle keeps its home
      -- when its Space read is not ready, instead of joining the workspace in
      -- view.
      remembered = M.lookup w (lastMembership s)
  unless (W.member w (windowset s) || S.member w (ignoredWindows s)) $ do
    let ws = windowset s
        here = W.currentTag ws
        onDisplayTag = maybe here (W.tag . W.workspace) (screenFor wi ws)
        -- A window on a native Space joins the workspace bound to that
        -- Space; when the read is uncertain, the workspace it was last on is
        -- the better guess, and the display's workspace stays the fallback
        -- for a window the user can actually see opening.
        target
          | native = fromMaybe onDisplayTag (bound <|> remembered)
          | tiling = fromMaybe onDisplayTag tilingTag
          | otherwise = fromMaybe onDisplayTag remembered
    put s {windowset=
      if (native || tiling) && W.tagMember target ws
        then W.insertUpIn target w ws
        else W.view here . W.insertUp w . W.view target $ ws}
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
    -- Read-only native Spaces cannot move a window to another Space, so a
    -- manageHook (or a later shift) that puts a window on a different
    -- workspace than its Space is corrected at the next reconciliation.
    -- Say so now instead of silently letting the window sit in a hidden
    -- workspace until the next snapshot.
    ws' <- gets windowset
    when native $ case bound >>= \t ->
           if W.member w ws' && W.findTag w ws' /= Just t then Just t else Nothing of
      Just t -> trace $ "Native Space policy: window " ++ show w
                ++ " belongs on workspace " ++ show t
                ++ "; read-only Spaces cannot move it across native Spaces"
      Nothing -> pure ()
    when tiling $ case tilingTag of
      Just t | W.member w ws', W.findTag w ws' /= Just t -> do
        trace $ "Tiling-only: manageHook moved window " ++ show w
             ++ "; keeping it on workspace " ++ show t
        modify $ \st -> st {windowset = W.shiftWin t w (windowset st)}
      _ -> pure ()
    -- A window of an accessory app has no ordinary activation path: the app
    -- has no Dock icon and macOS may leave its panel behind the active app.
    -- A system dialog opened while another app is focused may stay behind in
    -- the same way. Both are overlays, so ask the helper to activate and
    -- raise the newly shown float. A dialog the system already brought to
    -- the front loses nothing: the request keeps it there.
    wsNow <- gets windowset
    when (isOverlayWindow wi && W.member w wsNow && M.member w (W.floating wsNow)) $
      modify $ \st -> st
        { pendingFocus = Just (nextActionId st + 1, w)
        , nextActionId = nextActionId st + 1 }

-- Tiling-only: one workspace per display, chosen once and remembered by
-- display affinity. No per-Space stacks, layouts or hiding.
tilingTargets :: XState -> M.Map Int WorkspaceId
tilingTargets s = M.fromList
  [ (displayID (W.screenDetail sc), t)
  | sc <- W.screens (windowset s)
  , Just t <- [M.lookup (displayID (W.screenDetail sc)) (displayAffinity s)]
  ]

-- Put every screen back on its display's single workspace. Landing on any
-- other tag through M-1..0 or a programmatic view cannot show that tag's
-- windows without hiding the visible ones, which tiling-only mode forbids.
fixTilingOnlyView :: X ()
fixTilingOnlyView = do
  s <- get
  let targets = tilingTargets s
      screens = W.screens (windowset s)
      changed = any (\sc ->
        M.lookup (displayID (W.screenDetail sc)) targets
          /= Just (W.tag (W.workspace sc))) screens
  when (changed && not (M.null targets)) $ do
    trace "Tiling-only: workspace switching is unavailable; use native Mission Control Spaces"
    modify $ \st -> st {windowset = assignScreenTags targets (windowset st)}

-- A window moved to another workspace by M-S-n, doShift or a layout is put
-- back on its display's single workspace. No native Space is moved.
reconcileTilingMembership :: M.Map Window WindowInfo -> X ()
reconcileTilingMembership infos = forM_ (M.toList infos) $ \(w, wi) -> do
  s <- get
  case M.lookup (onDisplay wi) (displayAffinity s) of
    Just target -> case W.findTag w (windowset s) of
      Just from | from /= target -> do
        trace $ "Tiling-only: window " ++ show w ++ " belongs on workspace "
             ++ show target ++ " (was " ++ show from ++ ")"
        modify $ \st -> st {windowset = W.shiftWin target w (windowset st)}
      _ -> pure ()
    Nothing -> pure ()

-- New Spaces can be created after startup, and an overflow Space gets a
-- generated tag. Both need a workspace before a window can join them.
ensureSpaceTags :: XConfig Layout -> M.Map SpaceId WorkspaceId -> X ()
ensureSpaceTags c bindings = modify $ \s ->
  let ws = windowset s
      missing = [t | t <- nub (M.elems bindings), not (W.tagMember t ws)]
      add w t = w {W.hidden = W.hidden w
                    ++ [W.Workspace t (layoutHook c) Nothing]}
  in s {windowset = foldl' add ws missing}

-- Space membership is authoritative. A window that policy moved to another
-- logical workspace (M-S-n, doShift, a layout message) still lives on its
-- native Space, so it is moved back rather than left visible outside every
-- layout. When nativeSpaces is enabled, moves are requested through the
-- private SkyLight API; when fullSpaces is enabled, moves go through the
-- external backend. The reverse holds for a mismatch the window itself did
-- not cause: a Mission Control reorder renumbered the bindings, or the user
-- moved the window's Space by hand; there the tag follows the Space.
reconcileSpaceMembership :: M.Map SpaceId WorkspaceId -> M.Map SpaceId WorkspaceId
                         -> M.Map Window (Maybe SpaceId)
                         -> Bool -> UTCTime
                         -> M.Map Window WindowInfo -> X ()
reconcileSpaceMembership bindings bindingsPrev prevSpaces native now infos =
  forM_ (M.toList infos) $ \(w, wi) -> do
    s <- get
    -- A window the helper has not confirmed yet keeps its remembered
    -- workspace until the observation is back; correcting it now would move
    -- it on a read that may still be wrong.
    case (windowSpace wi, M.member w (unconfirmed s)) of
      (Just sid, False) -> case M.lookup sid bindings of
        Just bound -> case W.findTag w (windowset s) of
          Just from | from /= bound -> do
            let targetSpace = spaceForTag bindings from
                canMove = native && maybe False (`M.member` bindings) targetSpace
                expired = maybe False (\(_, untilTime) -> untilTime <= now)
                  (M.lookup w (spaceMovePending s))
                -- Neither the window's tag nor the bindings explain the
                -- mismatch, so the Space is authoritative and the tag follows
                -- it: either the bindings were renumbered by a Mission Control
                -- reorder, or the window's own Space changed under an
                -- unchanged tag because the user moved it by hand. Either way
                -- the window joins the workspace of its Space, exactly as an
                -- M-S-n move to a tag without a Space does, instead of being
                -- dragged back to whatever Space wore its old tag.
                renumbered = M.lookup sid bindingsPrev /= Just bound
                movedByHand = maybe True (/= Just sid) (M.lookup w prevSpaces)
                followed = native
                  && M.lookup w (lastMembership s) == Just from
                  && (renumbered || movedByHand)
            if followed
              then do
                trace $ (if renumbered
                          then "Native Spaces: reorder renumbered the bindings;"
                          else "Native Spaces: hand-moved window;")
                     ++ " window " ++ show w
                     ++ " follows its Space to workspace " ++ show bound
                modify $ \st -> st {windowset = W.shiftWin bound w (windowset st)}
              else if canMove && not expired
                then pure ()  -- the plan asks for the move (private API or backend)
                else do
                  trace $ if native && canMove
                    then "Native Spaces: move for window " ++ show w
                         ++ " did not complete; returning it to workspace " ++ show bound
                    else "Native Space policy: window " ++ show w
                         ++ " belongs on workspace " ++ show bound ++ " (was " ++ show from
                         ++ "); this mode cannot move a window across native Spaces"
                  modify $ \st -> st {windowset = W.shiftWin bound w (windowset st)}
          _ -> pure ()
        Nothing -> pure ()
      (_, _) -> pure ()

-- Drop move deadlines that succeeded or became irrelevant; keep a failed
-- move until reconciliation has had a chance to revert it.
pruneSpaceMoves :: M.Map SpaceId WorkspaceId -> UTCTime
                -> M.Map Window WindowInfo -> X ()
pruneSpaceMoves bindings now infos = modify $ \st ->
  let resolved w = case M.lookup w infos >>= windowSpace of
        Nothing -> True
        Just sid -> case M.lookup sid bindings of
          Nothing -> True
          Just t -> W.findTag w (windowset st) == Just t
      keep w (_, untilTime) = untilTime > now && not (resolved w)
  in st {spaceMovePending = M.filterWithKey keep (spaceMovePending st)}

-- Follow the active Space of every display: put the workspace bound to that
-- Space on the screen. A Space switch only changes which workspace is shown;
-- nothing is minimized or parked. While a plan is waiting for a forwarded
-- Mission Control shortcut, the screen showing that Space's workspace is left
-- alone so the one-second poll cannot undo the user's request.
followNativeSpaces :: M.Map SpaceId WorkspaceId -> X ()
followNativeSpaces bindings = do
  s <- get
  now <- io getCurrentTime
  case nativeSpaceWorld s of
    Nothing -> pure ()
    Just ds -> do
      let active = activeSpaceIds ds
          pending = M.filterWithKey
            (\sid untilTime -> sid `S.notMember` active && untilTime > now)
            (spaceSwitchPending s)
          targets = M.filterWithKey (\d _ ->
            case screenOnDisplay d (windowset s) of
              Just sc -> not (followBlocked pending (W.tag (W.workspace sc)))
              Nothing -> False)
            (nativeTargets ds bindings (windowset s))
          followBlocked pendingMap shownTag =
            maybe False (`M.member` pendingMap) (spaceForTag bindings shownTag)
      modify $ \st -> st
        {windowset = assignScreenTags targets (windowset st)
        ,spaceSwitchPending = pending}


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
  where nowSet = S.fromList (W.allWindows now)
        gone = [w | w <- W.allWindows (windowset previous)
                  , S.notMember w nowSet]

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
  c <- asks config
  -- Tiling-only has one workspace per display; a view to another tag cannot
  -- be honored without hiding the visible windows.
  when (tilingOnly c) fixTilingOnlyView
  -- A configured workspace can be bound to another display's Space, and a
  -- configured tag beyond the last Space has no Space at all. Native Spaces
  -- are read-only, so the workspace cannot be brought to this screen: put the
  -- screen back on the workspace of its own active Space before planning.
  fixForeignWorkspace
  -- A plan states every border it wants, so the overrides a layout asked for
  -- during this pass start from nothing.
  modify $ \s -> s {borderOverrides = M.empty, menuBarText = Nothing}
  s0 <- get
  now <- io getCurrentTime
  let native = nativeSpacesOn s0
      bindings = spaceBindings s0
      desired = if native
                  then desiredSpaces bindings (windowset s0)
                  else S.empty
      -- Only the Space a display is actually showing may be written to. A
      -- workspace tag can outlive its active Space (a pending M-2 request,
      -- another display's fullscreen Space), and writes there would move
      -- windows the user cannot see.
      activeNow = maybe S.empty activeSpaceIds (nativeSpaceWorld s0)
      -- Nothing may be moved or hidden on a Space the user is not looking
      -- at. An uncertain Space is left alone too: a stale tile is cheaper
      -- than a window that jumps to the wrong desktop. A window that policy
      -- has just moved to another workspace (M-S-n is impossible in
      -- read-only mode) waits for the next reconciliation instead of being
      -- parked and restored, which would flicker and journal a hide.
      currentTags = M.fromList
        [(w, t) | wspace <- W.workspaces (windowset s0)
                , let t = W.tag wspace
                , w <- W.integrate' (W.stack wspace)]
      -- A window the user shifted to a workspace bound to another Space can
      -- really move there through the private SkyLight API when nativeSpaces
      -- is enabled, or through the Option C backend when fullSpaces is enabled.
      moveRequests
        | not native = []
        | otherwise =
            [ WindowMove w target
            | (w, wi) <- M.toList (windowInfo s0)
            , Just bound <- [windowSpace wi >>= (`M.lookup` bindings)]
            , Just from <- [M.lookup w currentTags]
            , from /= bound
            , Just target <- [spaceForTag bindings from]
            ]
      allowed w
        | tilingOnly c = case M.lookup w (windowInfo s0) of
            Just wi -> case M.lookup (onDisplay wi) (displayAffinity s0) of
              Just t -> M.lookup w currentTags == Just t
              Nothing -> True
            Nothing -> False
        | native = case M.lookup w (windowInfo s0) of
            Just wi -> case windowSpace wi of
              Just sid -> S.member sid desired && S.member sid activeNow
                && M.lookup sid (spaceBindings s0) == M.lookup w currentTags
              Nothing -> False
            Nothing -> False
        | otherwise = True
  screens <- gets (W.screens . windowset)
  placements <- concat <$> mapM (placeScreen native allowed) screens
  catchX (logHook c) (pure ())
  s <- get
  let ws = windowset s
      shown = [w | Placement w _ <- placements]
      shownSet = S.fromList shown
      pending = M.keysSet (unconfirmed s)
      floats = [w | w <- shown, M.member w (W.floating ws)]
      focusReq = requestedFocus s shownSet
      switchReq = if native then spaceSwitchTarget s else Nothing
  -- Warm a pending Space switch before the plan reaches the helper. The
  -- deadline lets a failed shortcut (Mission Control shortcuts disabled)
  -- fall back to the active Space instead of blocking the follow forever.
  case switchReq of
    Just req | M.notMember (switchSpace req) (spaceSwitchPending s) ->
      modify $ \st -> st {spaceSwitchPending =
        M.insert (switchSpace req) (addUTCTime 3 now) (spaceSwitchPending st)}
    _ -> pure ()
  -- Start the failure deadline for each move. A repeat for the same
  -- target does not extend it, so an unavailable backend or API cannot keep
  -- a window stuck off its workspace forever.
  forM_ moveRequests $ \m -> do
    pendingMove <- gets (M.lookup (moveWindow m) . spaceMovePending)
    when (maybe True ((/= moveSpace m) . fst) pendingMove) $
      modify $ \st -> st {spaceMovePending = M.insert (moveWindow m)
        (moveSpace m, addUTCTime 3 now) (spaceMovePending st)}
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
    , planHide =
        if tilingOnly c then []
        else [w | w <- W.allWindows ws, S.notMember w shownSet
               , S.notMember w pending
               , not native || allowed w]
    , planFocus = focusReq
    , planAction = case focusReq of
        Just _ -> fst <$> pendingFocus s
        Nothing -> Nothing
    , planFocusForMs = 400
    , planWorkspace = W.currentTag ws
    , planScreen = displayID . W.screenDetail . W.current $ ws
    , planLayout = description . W.layout . W.workspace $ W.current ws
    , planCheckpoint = checkpoint s
    , planWorkspaces = workspaceSummary c ws
    , planStatus = menuBarText s
    , planActivateSpace = switchReq
    , planMoveWindows = moveRequests
    }

-- The workspace each screen should show for its display's current Space.
-- Displays without an observation, or a fullscreen Space, are absent.
nativeTargets :: [DisplaySpaces] -> M.Map SpaceId WorkspaceId -> WindowSet
              -> M.Map Int WorkspaceId
nativeTargets ds bindings ws = M.fromList
  [ (spaceDisplay d, t)
  | d <- ds
  , spaceCurrent d `elem` normalSpaceIds d
  , Just t <- [M.lookup (spaceCurrent d) bindings]
  , Just _ <- [screenOnDisplay (spaceDisplay d) ws]
  ]

-- Leave the focused screen on a workspace its own active Space can show. A
-- Space switch for a workspace on this display is allowed (the plan carries
-- activateSpace); a workspace bound to another display, or to no Space, is
-- refused with a log entry.
fixForeignWorkspace :: X ()
fixForeignWorkspace = do
  s <- get
  when (nativeSpacesOn s) $ case nativeSpaceWorld s of
    Nothing -> pure ()
    Just ds -> case W.current (windowset s) of
      sc -> case M.lookup (displayID (W.screenDetail sc)) (displaySpacesByDisplay ds) of
        Nothing -> pure ()
        Just disp -> do
          let here = normalSpaceIds disp
              tag = W.tag (W.workspace sc)
              target = spaceForTag (spaceBindings s) tag
              d = displayID (W.screenDetail sc)
              targets = nativeTargets ds (spaceBindings s) (windowset s)
          -- An unbound tag (a configured workspace with no native Space)
          -- cannot be shown either: there is nothing to switch to.
          when (maybe True (`notElem` here) target) $
            case M.lookup d targets of
              Just t | t /= tag -> do
                trace $ "Native Space policy: workspace " ++ show tag
                     ++ " is not on this display's active Space; staying on " ++ show t
                modify $ \st -> st {windowset = assignScreenTags targets (windowset st)}
              _ -> pure ()

-- The workspace in view on the focused screen is bound to a native Space the
-- display is not showing: the user asked for it with M-1..0, and read-only
-- Option A can only forward the Mission Control shortcut.
spaceSwitchTarget :: XState -> Maybe SpaceSwitch
spaceSwitchTarget s = do
  guard (nativeSpacesOn s)
  ds <- nativeSpaceWorld s
  let ws = windowset s
      sc = W.current ws
      d = displayID (W.screenDetail sc)
  target <- spaceForTag (spaceBindings s) (W.tag (W.workspace sc))
  disp <- M.lookup d (displaySpacesByDisplay ds)
  guard (target `elem` normalSpaceIds disp)
  guard (spaceCurrent disp /= target)
  pure (SpaceSwitch d target)

-- Run one screen's layout, keep any layout state it returns, and add the
-- floating windows, whose geometry is relative to that screen.
placeScreen :: Bool -> (Window -> Bool) -> WindowScreen -> X [Placement]
placeScreen native allowed sc = do
  floats <- gets (W.floating . windowset)
  -- A window whose absence is still unconfirmed is not actionable: leave it out
  -- of both the tiled stack and the floating rectangles, so the plan neither
  -- places nor hides it until it is observed again or its grace runs out.
  pending <- gets (M.keysSet . unconfirmed)
  let ws = W.workspace sc
      area = screenRect (W.screenDetail sc)
      tiled = ws {W.stack = W.stack ws >>= W.filter (\w -> M.notMember w floats
                                                        && S.notMember w pending
                                                        && allowed w)}
  (tiledRects,newLayout) <- catchX (runLayout tiled area) (do
    trace $ "Layout " ++ show (W.layout tiled)
         ++ " failed to place windows; using its pure geometry for this plan"
    pure (case W.layout tiled of
            Layout l -> maybe [] (pureLayout l area) (W.stack tiled)
          , Nothing))
  whenJust newLayout $ \l -> modify $ \s -> s {windowset = W.mapWorkspace
    (\cw -> if W.tag cw == W.tag ws then cw {W.layout=l} else cw) (windowset s)}
  let floatRects = [(w,fromRationalRect area rr)
                   | w <- W.integrate' (W.stack ws), Just rr <- [M.lookup w floats]
                   , S.notMember w pending
                   , not native || allowed w]
  pure [Placement w rect | (w,rect) <- tiledRects ++ floatRects]

-- Focus is only ever requested for a window a key binding asked for, and only
-- while that window is actually being shown.
requestedFocus :: XState -> S.Set Window -> Maybe Window
requestedFocus s shown = case pendingFocus s of
  Just (_,w) | S.member w shown -> Just w
  _ -> Nothing

-- One entry per workspace for the status bar, in config order, with any
-- generated tags after them.
workspaceSummary :: XConfig Layout -> WindowSet -> [WorkspaceInfo]
workspaceSummary c ws =
  [ WorkspaceInfo (W.tag w) (length $ W.integrate' $ W.stack w)
      (W.tag w == W.currentTag ws) (S.member (W.tag w) onScreens)
  | w <- configured ++ generated ]
  where
    onScreens = S.fromList (map (W.tag . W.workspace) (W.screens ws))
    byTag = M.fromList [(W.tag w, w) | w <- W.workspaces ws]
    cfgTags = S.fromList (workspaces c)
    configured = mapMaybe (`M.lookup` byTag) (workspaces c)
    generated = [w | w <- W.workspaces ws, S.notMember (W.tag w) cfgTags]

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
  , savedExtensions :: Maybe [(String,String)]
  -- Native Space bindings from the opt-in mode; absent from checkpoints
  -- written in virtual-workspace mode.
  , savedSpaceBindings :: Maybe [(SpaceId, WorkspaceId)]
  -- 3 means the ordinal scheme (workspace 1 is the first Space, with the
  -- pre-snapshot placeholder excluded). Absent or older values are migrated
  -- instead of restoring a shifted/reversed mapping.
  , savedSpaceBindingScheme :: Maybe Int } deriving (Generic,Show)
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
  (if nativeSpacesOn s then Just (M.toList (spaceBindings s)) else Nothing)
  (if nativeSpacesOn s then Just spaceBindingSchemeVersion else Nothing)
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
    tags = nub (map W.tag (W.workspaces base)
                ++ map snd (fromMaybe [] (savedSpaceBindings saved)))
    workspaces' = restoreWorkspaces c live saved tags
    placed = assignScreens c base ds saved tags workspaces'
    floats = restoreFloats saved placed

-- One workspace per known tag, holding the windows the checkpoint listed that
-- are still alive. A window claimed by two workspaces stays on the first.
restoreWorkspaces :: XConfig Layout -> M.Map Window WindowInfo -> Saved
                  -> [WorkspaceId] -> [WindowSpace]
restoreWorkspaces c live saved tags = reverse . snd $ foldl' step (S.empty,[]) tags
  where
    savedByTag = M.fromList [(savedTag sw, sw) | sw <- savedWorkspaces saved]
    step (claimed,acc) t = case M.lookup t savedByTag of
      Nothing -> (claimed, W.Workspace t (layoutHook c) Nothing : acc)
      Just sw -> (S.union claimed (S.fromList ids)
                 , W.Workspace t (savedLayoutOr c sw) (stackOf sw ids) : acc)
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
assignScreens :: XConfig Layout -> WindowSet -> [DisplayInfo] -> Saved
              -> [WorkspaceId] -> [WindowSpace] -> WindowSet
assignScreens c base ds saved tags workspaces' = case screens of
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
        -- workspaces' covers every display, so this fallback is unreachable
        -- while that invariant holds; mint a fresh workspace rather than
        -- aborting the restore if it ever does not.
        chosen = fromMaybe (W.Workspace (freshTag (map W.tag workspaces' ++ taken))
                            (layoutHook c) Nothing)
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
  style <- lookupEnv "XMONAD_MAC_WORKSPACES"
  let c = applyWorkspaceStyle style (user {layoutHook = Layout (layoutHook user)})
      conf = XConf c
      keymap = keys c c
  either (ioError . userError) pure (checkModes c >> checkWorkspaces c)
  emit (handshake c keymap)
  unless ("--check-config" `elem` args) $ do
    (_,initial) <- runX conf (initialState c [])
      (unless ("--no-startup" `elem` args) $ catchX (startupHook c) (pure ()))
    loop conf keymap initial

-- The workspace style picked in the helper's menu overrides xmonad.hs:
-- "virtual" is XMonadMac's own workspaces, "native" binds them to macOS
-- Spaces (keeping fullSpaces when the config asks for its backend). The
-- override clears the options that cannot be combined with the chosen style.
applyWorkspaceStyle :: Maybe String -> XConfig l -> XConfig l
applyWorkspaceStyle style c = case style of
  Just "virtual" -> c {nativeSpaces = False, fullSpaces = False, tilingOnly = False}
  Just "native" -> c {nativeSpaces = not (fullSpaces c), tilingOnly = False
                     , parkOnlyHides = False}
  _ -> c

-- Workspace tags name things the user types and the helper displays, so they
-- have to exist and be distinguishable.
-- Modes have different hiding and Space assumptions; combining them would
-- be a silent no-op for one of the fields, so it is a hard configuration
-- error as upstream's unsupported APIs are.
checkModes :: XConfig Layout -> Either String ()
checkModes c
  | nativeSpaces c && tilingOnly c =
      Left "nativeSpaces and tilingOnly are mutually exclusive"
  | tilingOnly c && parkOnlyHides c =
      Left "parkOnlyHides does not apply to tilingOnly mode"
  | nativeSpaces c && parkOnlyHides c =
      Left "parkOnlyHides does not apply to nativeSpaces mode"
  | fullSpaces c && tilingOnly c =
      Left "fullSpaces and tilingOnly are mutually exclusive"
  | fullSpaces c && parkOnlyHides c =
      Left "parkOnlyHides does not apply to fullSpaces mode"
  | otherwise = Right ()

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
  ,"focusFollowsMouse" .= focusFollowsMouse c
  -- Opt-in: the helper loads read-only SkyLight symbols only when this is
  -- true, so the default build keeps the public-API-only contract.
  ,"nativeSpaces" .= nativeSpaces c
  -- Public-API-only tiling mode and park-only hides; both are opt-in.
  ,"tilingOnly" .= tilingOnly c
  ,"parkOnly" .= parkOnlyHides c
  -- Option C control plane. The helper talks to an external privileged
  -- backend; it never disables SIP or injects into Dock itself.
  ,"fullSpaces" .= fullSpaces c]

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
    line <- BSC.hGetLine stdin
    -- NDJSON is line-delimited, so an over-long line is reported and skipped
    -- like any other protocol error; the stream stays in sync.
    if BS.length line > maxLine
      then do hPutStrLn stderr "Protocol error: line exceeds 1 MiB; skipped"
              loop conf keymap s
      else case eitherDecodeStrict' line of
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
handleEvent keymap event = do
  before <- gets (workspaceMembers . windowset)
  dispatchEvent keymap event
  retileGainedWorkspaces before

dispatchEvent :: M.Map (KeyMask,KeySym) (X ()) -> InputEvent -> X ()
dispatchEvent keymap event = case event of
  SnapshotEvent snap -> reconcile snap
  -- While a prompt is open the user's attention belongs to it: a hover, a
  -- click on another window, or a mod-drag must not raise, float or refocus
  -- anything. The helper passes keyboard input to the prompt itself.
  MouseFloatEvent w -> promptIdle $ floatObservedWindow w
  -- Focus follows the mouse only when the helper is configured to report it.
  -- A hover over the window that already has policy focus is not a request:
  -- raising it would activate its app and push an unmanaged panel in front
  -- (Box Drive's integration window) to the back.
  PointerFocusEvent w -> promptIdle $ do
    s <- get
    let known = W.member w (windowset s)
        onScreen = onScreenWorkspace w (windowset s)
        alreadyFocused = W.peek (windowset s) == Just w
    when (known && onScreen && not alreadyFocused) $ windows (W.focusWindow w)
  -- A click on the desktop focuses that screen, as a click on the root window
  -- does in xmonad, so M-<n> then acts on it even when it shows no window.
  ScreenFocusEvent d -> promptIdle $ withWindowSet $ \ws ->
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
  -- The answer to a showPrompt request. Only the matching id resumes the
  -- continuation; a result for a prompt that was replaced or cleared with a
  -- new session is dropped. Cancel (no text) drops the action entirely.
  PromptResultEvent promptId mtext -> do
    s <- get
    case pendingPrompt s of
      Just (n, k) | n == promptId -> do
        put s {pendingPrompt=Nothing}
        whenJust mtext k
      _ -> pure ()
  _ -> pure ()

-- | Run an action only while no prompt is waiting for its answer.
promptIdle :: X () -> X ()
promptIdle act = do
  busy <- gets (isJust . pendingPrompt)
  unless busy act
