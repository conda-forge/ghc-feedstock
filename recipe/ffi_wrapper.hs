{-# LANGUAGE ForeignFunctionInterface #-}
import Foreign
import Foreign.C.Types
foreign import ccall "wrapper" mk :: (CInt -> CInt) -> IO (FunPtr (CInt -> CInt))
foreign import ccall "dynamic" call :: FunPtr (CInt -> CInt) -> CInt -> CInt
main :: IO ()
main = mk (+1) >>= \f -> print (call f 41)
