main :: IO ()
main = readFile "runghc_t.hs" >>= putStr . take 40
