-- Adapted from xmonad-contrib XMonad.Actions.RotSlaves (BSD-3-Clause),
-- Copyright (c) Hans Philipp Annen, Mischa Dieterle and the Xmonad Community.
module XMonad.Actions.RotSlaves
  (rotSlaves', rotSlavesUp, rotSlavesDown, rotAll', rotAllUp, rotAllDown
  ,rotUp, rotDown) where
import XMonad.Core
import XMonad.Operations (windows)
import qualified XMonad.StackSet as W

rotSlavesUp, rotSlavesDown, rotAllUp, rotAllDown :: X ()
rotSlavesUp = windows $ W.modify' (rotSlaves' rotUp)
rotSlavesDown = windows $ W.modify' (rotSlaves' rotDown)
rotAllUp = windows $ W.modify' (rotAll' rotUp)
rotAllDown = windows $ W.modify' (rotAll' rotDown)

-- Rotate everything except the master window.
rotSlaves' :: ([a] -> [a]) -> W.Stack a -> W.Stack a
rotSlaves' _ s@(W.Stack _ [] []) = s
rotSlaves' f (W.Stack t [] rs) = W.Stack t [] (f rs)
rotSlaves' f s = case W.integrate s of
  [] -> s
  master:rest -> case splitAt (length (W.up s)) (master : f rest) of
    (revls', t':rs') -> W.Stack t' (reverse revls') rs'
    _ -> s

-- Rotate the whole stack, master included.
rotAll' :: ([a] -> [a]) -> W.Stack a -> W.Stack a
rotAll' f s = case splitAt (length (W.up s)) (f (W.integrate s)) of
  (revls, focus':rs) -> W.Stack focus' (reverse revls) rs
  _ -> s

-- The one list rotation both this module and CycleWindows rotate with.
rotUp, rotDown :: [a] -> [a]
rotUp [] = []
rotUp (x:xs) = xs ++ [x]
rotDown [] = []
rotDown xs = last xs : init xs
