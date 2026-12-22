{-# LANGUAGE TemplateHaskell #-}
module Main where
import Language.Haskell.TH

main :: IO ()
main = print ($(litE (integerL ((10 ^ (40 :: Int) + 7) `div` 12345678901))) :: Integer)
