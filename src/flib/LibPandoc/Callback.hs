{- |
   Module      : LibPandoc.Callback
   Copyright   : Copyright (C) 2026 Kolen Cheung
   License     : GNU GPL, version 2 or above

Calls into the caller's functions (@pandoc_filter@ in @libpandoc.h@): a
callback filter's, and those of the formats it registered
("LibPandoc.Formats").
-}
module LibPandoc.Callback (callBack) where

import Control.Exception (bracket)
import qualified Data.Aeson as Aeson
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Unsafe as BU
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TE
import Foreign
import Foreign.C

-- cbits: the buffer a function answers in, and the call itself. Safe, so
-- that the function may call libpandoc again.
foreign import ccall unsafe "libpandoc_buffer_new" bufferNew :: IO (Ptr ())
foreign import ccall unsafe "libpandoc_buffer_free" bufferFree :: Ptr () -> IO ()
foreign import ccall unsafe "libpandoc_buffer_data" bufferData :: Ptr () -> IO (Ptr CChar)
foreign import ccall unsafe "libpandoc_buffer_len" bufferLen :: Ptr () -> IO CSize
foreign import ccall safe "libpandoc_call_filter"
  callFilter :: Ptr () -> CSize -> Ptr CChar -> CSize -> Ptr CChar -> CSize
             -> Ptr () -> IO CInt

-- | Call function @k@ of an array of @pandoc_filter@ on some bytes, with a
-- context (JSON): what it answers, or its error message.
callBack :: Ptr () -> Int -> B.ByteString -> Aeson.Value -> IO (Either T.Text B.ByteString)
callBack functions k input context = bracket bufferNew bufferFree $ \buf -> do
  -- the bytes themselves, not a copy with a NUL (the header promises
  -- none): a strict ByteString's buffer is pinned, so the collector doesn't
  -- move it while fn runs (a safe call, during which other threads may
  -- collect, and fn may call libpandoc again), and it is kept alive until
  -- the call returns; fn only reads it, and only during the call
  status <- BU.unsafeUseAsCStringLen input $ \(dp, dl) ->
    BU.unsafeUseAsCStringLen (BL.toStrict (Aeson.encode context)) $ \(cp, cl) ->
      callFilter functions (fromIntegral k) dp (fromIntegral dl)
                 cp (fromIntegral cl) buf
  p <- bufferData buf
  out <- if p == nullPtr then pure B.empty
         else B.packCStringLen . (,) p . fromIntegral =<< bufferLen buf
  pure $ if status /= 0
    then Left $ TE.decodeUtf8With TE.lenientDecode out
    else Right out
