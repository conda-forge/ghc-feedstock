{-# LANGUAGE TemplateHaskell #-}
module Main (main) where
import CrtFFI
import Foreign
import Language.Haskell.TH
import Language.Haskell.TH.Syntax (runIO)
main :: IO ()
main = print ($(do { r <- runIO (allocaBytes 16 (\p -> c_gettimeofday p nullPtr)); s <- runIO (alloca (\ps -> alloca (\pc -> c_sincos 0 ps pc >> peek pc))); litE (integerL (fromIntegral r + round s)) }) :: Integer)
