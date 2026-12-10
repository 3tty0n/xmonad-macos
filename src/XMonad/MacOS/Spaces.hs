{-# LANGUAGE OverloadedStrings #-}
-- Policy for the opt-in native Mission Control Spaces mode.
--
-- The helper (mechanism) reports a stable Space ID per display and per window.
-- This module owns the policy: which Space is bound to which xmonad workspace,
-- which workspaces are on screen for the active Spaces, and which windows are
-- allowed to be moved or hidden. It is deliberately free of IO and macOS
-- calls so the mapping and following rules are unit-tested off the desktop.
module XMonad.MacOS.Spaces
  ( normalSpaces, normalSpaceIds, activeSpaceIds, displaySpacesByDisplay
  , bindSpaces, ordinalBindings, tagForSpace, spaceForTag, desiredSpaces, assignScreenTags
  , screenOnDisplay ) where
import XMonad.MacOS.Types
import qualified XMonad.StackSet as W
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (find)
import Data.Maybe (listToMaybe, mapMaybe)

-- Only ordinary user Spaces become workspaces. A fullscreen Space keeps the
-- old suspend-tiling behavior; Mission Control's "display" Spaces and other
-- managed Space kinds are not user workspaces.
normalSpaces :: DisplaySpaces -> [SpaceInfo]
normalSpaces = filter ((== 0) . spaceType) . spaceList

normalSpaceIds :: DisplaySpaces -> [SpaceId]
normalSpaceIds = map spaceId . normalSpaces

activeSpaceIds :: [DisplaySpaces] -> S.Set SpaceId
activeSpaceIds = S.fromList . map spaceCurrent

displaySpacesByDisplay :: [DisplaySpaces] -> M.Map Int DisplaySpaces
displaySpacesByDisplay = M.fromList . map (\d -> (spaceDisplay d, d))

-- Bind every live Space to a workspace tag, in display order (the main
-- display first, as the helper reports it) and then Mission Control order:
-- the main display's Spaces are workspaces 1..n and the next display's start
-- at n+1, matching Mission Control's Desktop numbering and its Control-N
-- shortcuts. The binding is recomputed from every complete world, so a
-- Mission Control reorder or a change of main display renumbers the Spaces
-- instead of keeping a numbering from an earlier arrangement. Spaces beyond
-- the configured tags get a generated @_space_<id>@ tag.
bindSpaces :: [WorkspaceId] -> M.Map Int WorkspaceId -> [DisplaySpaces]
           -> M.Map SpaceId WorkspaceId
bindSpaces = ordinalBindings

-- Tags on screens this generation could not read, or on a display whose
-- current Space is not an ordinary one, are still in use: never hand them to
-- a Space on another display.
reservedShownTags :: M.Map Int WorkspaceId -> [DisplaySpaces] -> S.Set WorkspaceId
reservedShownTags shownTags ds = S.fromList
  [t | (d, t) <- M.toList shownTags, S.notMember d dataDisplays]
  where
    dataDisplays = S.fromList
      [spaceDisplay d | d <- ds, spaceCurrent d `elem` normalSpaceIds d]

freshGeneratedTag :: S.Set WorkspaceId -> SpaceId -> WorkspaceId
freshGeneratedTag used sid = go (0 :: Int)
  where
    base = "_space_" ++ show sid
    go n =
      let t = if n == 0 then base else base ++ "_" ++ show n
      in if S.notMember t used then t else go (n + 1)

-- Display order, then Mission Control order, into the configured workspace
-- tags in order.
ordinalBindings :: [WorkspaceId] -> M.Map Int WorkspaceId
                -> [DisplaySpaces] -> M.Map SpaceId WorkspaceId
ordinalBindings configured shownTags ds = fst (foldl' assign (M.empty, reserved) slots)
  where
    reserved = reservedShownTags shownTags ds
    slots = [sid | d <- ds, sid <- normalSpaceIds d]
    assign (m, u) sid
      | M.member sid m = (m, u)
      | Just t <- find (`S.notMember` u) configured = (M.insert sid t m, S.insert t u)
      | otherwise =
          let t = freshGeneratedTag (S.union u reserved) sid
          in (M.insert sid t m, S.insert t u)

tagForSpace :: M.Map SpaceId WorkspaceId -> Maybe SpaceId -> Maybe WorkspaceId
tagForSpace bindings = (>>= (`M.lookup` bindings))

spaceForTag :: M.Map SpaceId WorkspaceId -> WorkspaceId -> Maybe SpaceId
spaceForTag bindings t = listToMaybe [s | (s, t') <- M.toList bindings, t' == t]

-- The Spaces the screens are currently showing. Windows on any other Space
-- are already invisible to the user, so policy neither parks nor minimizes
-- them; this is what makes a native Space switch instantaneous.
desiredSpaces :: M.Map SpaceId WorkspaceId
              -> W.StackSet WorkspaceId l a ScreenId ScreenDetail -> S.Set SpaceId
desiredSpaces bindings ws = S.fromList
  (mapMaybe (spaceForTag bindings . W.tag . W.workspace) (W.screens ws))

screenOnDisplay :: Int -> W.StackSet i l a ScreenId ScreenDetail
                -> Maybe (W.Screen i l a ScreenId ScreenDetail)
screenOnDisplay d = find ((== d) . displayID . W.screenDetail) . W.screens

-- Put the workspace bound to each display's active Space on that display.
-- The focused screen stays the focused screen; only its workspace changes,
-- because switching a native Space is not the same as moving focus between
-- displays. A screen without an observation keeps what it shows.
assignScreenTags :: M.Map Int WorkspaceId
                 -> W.StackSet WorkspaceId l a ScreenId ScreenDetail
                 -> W.StackSet WorkspaceId l a ScreenId ScreenDetail
assignScreenTags targets ws = ws
  { W.current = cur
  , W.visible = vis
  , W.hidden = filter ((`S.notMember` onScreens) . W.tag) allWS
  }
  where
    allWS = W.workspaces ws
    byTag = M.fromList [(W.tag w, w) | w <- allWS]
    screens = W.current ws : W.visible ws
    -- A screen with no observation keeps its workspace, so its tag is spoken
    -- for: a target may neither steal it afterwards nor be that same tag.
    reserved = S.fromList
      [W.tag (W.workspace sc) | sc <- screens, M.notMember (displayID (W.screenDetail sc)) targets]
    assignable = M.filter (`S.notMember` reserved) targets
    assign (used, sc) =
      case M.lookup (displayID (W.screenDetail sc)) assignable of
        Just t | S.notMember t used, Just w <- M.lookup t byTag ->
          (S.insert t used, sc {W.workspace = w})
        _ -> (S.insert (W.tag (W.workspace sc)) used, sc)
    (used0, cur) = assign (S.empty, W.current ws)
    (_, vis) = foldl' step (used0, []) (W.visible ws)
    step (used, acc) sc =
      let (used', sc') = assign (used, sc)
      in (used', acc ++ [sc'])
    onScreens = S.fromList (W.tag (W.workspace cur) : map (W.tag . W.workspace) vis)
