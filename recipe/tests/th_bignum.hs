{-# LANGUAGE TemplateHaskell #-}
-- The splice evaluates Integer arithmetic inside the compiler, so the GHCi
-- loader has to load ghc-bignum.
module Main (main) where

import Language.Haskell.TH (integerL, litE)

main :: IO ()
main = print ($(litE (integerL ((10 ^ 40 + 7) `div` 12345678901))) :: Integer)
