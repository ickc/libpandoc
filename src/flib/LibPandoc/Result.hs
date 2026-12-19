{- |
   Module      : LibPandoc.Result
   Copyright   : Copyright (C) 2026 Kolen Cheung
   License     : GNU GPL, version 2 or above

Builds the @pandoc_result@ struct of @libpandoc.h@. The C side fills it
(@libpandoc_result_new@ in @cbits/libpandoc.c@), so the struct is defined in
one place only. (Through hsc2hs until pandoc 3.15: on macOS, Cabal then
gave hsc2hs's link a framework without its @-framework@.)
-}
module LibPandoc.Result
  ( Result (..)
  , newResult
  ) where

import qualified Data.ByteString as B
import qualified Data.ByteString.Unsafe as BU
import Foreign
import Foreign.C

foreign import ccall unsafe "libpandoc_result_new"
  resultNew :: CInt -> Ptr CChar -> CSize -> Ptr CChar -> Ptr CChar -> Ptr CChar -> IO (Ptr ())

data Result = Result
  { resultOutput :: B.ByteString
  , resultError  :: Maybe (B.ByteString, B.ByteString) -- ^ kind, message
  , resultLog    :: B.ByteString                       -- ^ JSON array
  }

-- | Copy a result into a malloc'd @pandoc_result@, which C frees with
-- @pandoc_result_free@.
newResult :: Result -> IO (Ptr ())
newResult r = do
  (out, outLen) <- mallocNul (resultOutput r)
  (kind, msg) <- case resultError r of
    Nothing -> pure (nullPtr, nullPtr)
    Just (k, m) -> (,) <$> (fst <$> mallocNul (noNul k)) <*> (fst <$> mallocNul (noNul m))
  logs <- fst <$> mallocNul (resultLog r)
  resultNew (maybe 0 (const 1) (resultError r)) out (fromIntegral outLen) kind msg logs

-- | A NUL byte as U+FFFD, in text that C reads up to its first NUL (an
-- error's message may name a file whose name has one: it read as empty).
noNul :: B.ByteString -> B.ByteString
noNul s
  | B.elem 0 s = B.intercalate (B.pack [0xEF, 0xBF, 0xBD]) (B.split 0 s)
  | otherwise = s

-- | A malloc'd copy of the bytes followed by a NUL.
mallocNul :: B.ByteString -> IO (Ptr CChar, Int)
mallocNul bs = BU.unsafeUseAsCStringLen bs $ \(src, len) -> do
  dst <- mallocBytes (len + 1)
  copyBytes dst src len
  pokeByteOff dst len (0 :: Word8)
  pure (dst, len)
