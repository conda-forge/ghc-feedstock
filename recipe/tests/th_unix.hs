{-# LANGUAGE TemplateHaskell #-}
-- The splice calls getProcessID inside the compiler, so the GHCi loader
-- has to load the unix package and its extra libraries (rt, dl, ...).
module Main (main) where

import Language.Haskell.TH (integerL, litE, runIO)
import System.Posix.Process (getProcessID)

main :: IO ()
main = print ($(runIO (fmap toInteger getProcessID) >>= litE . integerL) :: Integer)
