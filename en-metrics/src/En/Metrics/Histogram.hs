-- | Bins count individual observations. Prefix sums are computed at scrape time.
module En.Metrics.Histogram
  ( Histogram,
    empty,
    observe,
    totalCount,
    totalNanos,
    cumulativeBuckets,
  )
where

import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (findIndex, mapAccumL)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Word (Word64)

data Histogram = Histogram !Int !Word64 !(IntMap Int)

empty :: Histogram
empty = Histogram 0 0 IntMap.empty

observe :: Word64 -> Histogram -> Histogram
observe nanos (Histogram count total bins) =
  Histogram (count + 1) (total + nanos) (IntMap.insertWith (+) index 1 bins)
  where
    index = fromMaybe (length bounds) (findIndex ((>= nanos) . fst) bounds)

totalCount :: Histogram -> Int
totalCount (Histogram count _ _) = count

totalNanos :: Histogram -> Word64
totalNanos (Histogram _ nanos _) = nanos

cumulativeBuckets :: Histogram -> [(Text, Int)]
cumulativeBuckets (Histogram count _ bins) =
  snd (mapAccumL accumulate 0 (zip [0 ..] bounds)) <> [("+Inf", count)]
  where
    accumulate previous (index, (_, label)) =
      let countThroughBin = previous + IntMap.findWithDefault 0 index bins
       in (countThroughBin, (label, countThroughBin))

bounds :: [(Word64, Text)]
bounds =
  [ (500000, "0.0005"),
    (1000000, "0.001"),
    (2500000, "0.0025"),
    (5000000, "0.005"),
    (10000000, "0.01"),
    (25000000, "0.025"),
    (50000000, "0.05"),
    (100000000, "0.1"),
    (250000000, "0.25"),
    (500000000, "0.5"),
    (1000000000, "1"),
    (2500000000, "2.5"),
    (5000000000, "5")
  ]
