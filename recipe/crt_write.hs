import CrtFFI
import Foreign.C

main :: IO ()
main = withCStringLen "ok\n" (\(p, n) -> c_write 1 p (fromIntegral n)) >> return ()
