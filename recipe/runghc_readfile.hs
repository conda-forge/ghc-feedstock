main = readFile "runghc_readfile.hs" >>= putStr . take 40
