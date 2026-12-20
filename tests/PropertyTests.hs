module PropertyTests (runPropertyTests) where
import XMonad.Core (LayoutClass(..), Rectangle(..))
import XMonad.Layout (Tall(..), ThreeCol(..))
import XMonad.Layout.ResizableTile (ResizableTall(..))
import XMonad.Layout.ResizableThreeCol (ResizableThreeCol(..))
import qualified XMonad.StackSet as W
import Control.Monad (unless, forM_)
import Data.List (nub)
import Data.Ratio ((%))

check :: String -> Bool -> IO ()
check name ok = unless ok $ ioError $ userError $ "FAIL: " ++ name

-- Deterministic LCG: property cases are reproducible without QuickCheck.
type Seed = Int

next :: Seed -> (Int, Seed)
next s = let s' = s * 6364136223846793005 + 1442695040888963407
         in (fromIntegral (s' `div` 256) :: Int, s')

pick :: (Int, Int) -> Seed -> (Int, Seed)
pick (lo, hi) s = let (v, s') = next s in (lo + v `mod` (hi - lo + 1), s')

frac :: Seed -> (Rational, Seed)
frac s = let (n, s') = pick (1, 19) s in (fromIntegral n / 20, s')

stackOf :: [Int] -> W.Stack Int
stackOf [] = error "empty stack"
stackOf (w:ws) = W.Stack w [] ws

inside :: Rectangle -> Rectangle -> Bool
inside (Rectangle x y w h) (Rectangle px py pw ph) =
  x >= px && y >= py && x + w <= px + pw && y + h <= py + ph && w > 0 && h > 0

-- Every placed window stays inside the screen and the placements tile it
-- exactly: no gaps, no overlaps, no overflow.
tilesExactly :: [(Int, Rectangle)] -> Rectangle -> Bool
tilesExactly placed screen@(Rectangle _ _ sw sh) =
  length (nub (map fst placed)) == length placed
  && all (\( _, r) -> inside r screen) placed
  && sum [w * h | (_, Rectangle _ _ w h) <- placed] == sw * sh

runPropertyTests :: IO ()
runPropertyTests = do
  let go :: Seed -> Int -> IO ()
      go seed i
        | i >= 200 = pure ()
        | otherwise = do
            let (n, s1) = pick (1, 8) seed
                (nm, s2) = pick (0, n) s1
                (f, s3) = frac s2
                (sw, s4) = pick (200, 2000) s3
                (sh, s5) = pick (200, 2000) s4
                (sx, s6) = pick (-1000, 1000) s5
                (sy, s7) = pick (-1000, 1000) s6
                screen = Rectangle sx sy sw sh
                st = stackOf [1 .. n]
                cases =
                  [ ("Tall", pureLayout (Tall nm (1 % 20) f) screen st)
                  , ("ThreeCol", pureLayout (ThreeCol nm (1 % 20) f) screen st)
                  , ("ThreeColMid", pureLayout (ThreeColMid nm (1 % 20) f) screen st)
                  , ("ResizableTall", pureLayout (ResizableTall nm (1 % 20) f (repeat 1)) screen st)
                  , ("ResizableThreeCol", pureLayout (ResizableThreeCol nm (1 % 20) f (repeat 1)) screen st)
                  , ("ResizableThreeColMid", pureLayout (ResizableThreeColMid nm (1 % 20) f (repeat 1)) screen st)
                  ]
            forM_ cases $ \(name, placed) ->
              check ("property " ++ name ++ " tiles screen") (tilesExactly placed screen)
            -- StackSet operations preserve membership, uniqueness and focus.
            let empty = W.new () ["1", "2", "3"] [(), ()] :: W.StackSet String () Int Int ()
                ws = foldl (flip W.insertUp) empty [1 .. n]
                variants =
                  [ ws, W.focusUp ws, W.focusDown ws, W.swapUp ws, W.swapDown ws
                  , W.swapMaster ws, W.shiftMaster ws, W.shift "2" ws
                  , W.greedyView "2" ws, W.focusWindow n ws, W.delete 1 ws
                  ]
            forM_ variants $ \v -> do
              case W.stack (W.workspace (W.current v)) of
                Nothing -> pure ()
                Just s -> check "property focus exists" (W.focus s `elem` W.allWindows v)
              check "property windows unique" (let ids = concatMap (W.integrate' . W.stack) (W.workspaces v)
                                                in length ids == length (nub ids))
              check "property workspace tags unique" (length (nub (map W.tag (W.workspaces v))) == 3)
            go s7 (i + 1)
  go 12345 0
  putStrLn "PASS: property tests (200 seeded layout and StackSet cases)"
