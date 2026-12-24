module CrtFFI where
import Foreign
import Foreign.C
foreign import ccall unsafe "gettimeofday" c_gettimeofday :: Ptr () -> Ptr () -> IO CInt
foreign import ccall unsafe "write" c_write :: CInt -> Ptr CChar -> CUInt -> IO CInt
foreign import ccall unsafe "sincos" c_sincos :: CDouble -> Ptr CDouble -> Ptr CDouble -> IO ()
