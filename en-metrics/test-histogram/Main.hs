module Main (main) where

import En.Metrics.Histogram
import Test.Tasty (defaultMain, testGroup)
import Test.Tasty.HUnit (testCase, (@?=))

main :: IO ()
main =
  defaultMain $
    testGroup
      "histogram"
      [ testCase "records elapsed time and only adds to cumulative buckets on observation" do
          let histogram = foldl' (flip observe) empty [500000, 500001, 5000000001]
          totalCount histogram @?= 3
          totalNanos histogram @?= 5001000002
          map snd (cumulativeBuckets histogram) @?= [1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3],
        testCase "picks the closed upper edge of every bucket" do
          let boundaries = [500000, 1000000, 2500000, 5000000, 10000000, 25000000, 50000000, 100000000, 250000000, 500000000, 1000000000, 2500000000, 5000000000]
              histogram = foldl' (flip observe) empty boundaries
          cumulativeBuckets histogram
            @?= zip ["0.0005", "0.001", "0.0025", "0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "5", "+Inf"] ([1 .. 13] <> [13])
      ]
