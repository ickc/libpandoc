{-# LANGUAGE OverloadedStrings #-}
-- | The @metadata@ of a request's options in the order the request gives
-- it. pandoc (3.15 and later) keeps the order of a defaults file's metadata
-- fields; the options are read with aeson, whose 'Data.Aeson.Object' sorts
-- its keys, so the fields are put back in the request's order here, which
-- is read from the JSON's tokens (as pandoc-types' @decodePandoc@ reads a
-- document's metadata). The values are aeson's reading, unchanged.
module LibPandoc.Metadata (orderedMetadata) where

import qualified Data.Aeson.Decoding.ByteString as AD
import Data.Aeson.Decoding.Tokens (TkArray (..), TkRecord (..), Tokens (..))
import qualified Data.Aeson.Key as K
import qualified Data.ByteString as B
import qualified Data.Set as Set
import qualified Data.Text as T
import Text.Pandoc.App (Opt (..))
import Text.Pandoc.Definition (Meta (..), MetaValue (..))
import Text.Pandoc.MetaFields (MetaFields)
import qualified Text.Pandoc.MetaFields as MF

-- | Where a JSON value's object keys are: an object's keys in its order
-- (each with its value's), an array's items', or nothing.
data Order = Keys [(T.Text, Order)] | Items [Order] | Leaf

-- | Put the options' metadata fields in the order the request's JSON gives
-- them, where the metadata is at the given path of keys. Options without
-- metadata are left as they are, and the JSON is then not read again.
orderedMetadata :: [T.Text] -> B.ByteString -> Opt -> Either String Opt
orderedMetadata path json opts
  | optMetadata opts == mempty = Right opts
  | otherwise = do
      (order, _) <- tokens (AD.bsToTokens json)
      pure $ case at path order of
        Just o -> opts { optMetadata = Meta (fields o (unMeta (optMetadata opts))) }
        Nothing -> opts
  where
    at [] o = Just o
    at (k : ks) (Keys kvs) = lookup k kvs >>= at ks
    at _ _ = Nothing

-- | A map's fields in the order given, each value's too; any it doesn't
-- name after them, as they were.
fields :: Order -> MetaFields MetaValue -> MetaFields MetaValue
fields (Keys kvs) m = MF.fromList (given ++ rest)
  where
    given = [(k, value o v) | (k, o) <- kvs, Just v <- [MF.lookup k m]]
    named = Set.fromList (map fst kvs)
    rest = [kv | kv@(k, _) <- MF.toList m, not (Set.member k named)]
fields _ m = m

value :: Order -> MetaValue -> MetaValue
value o (MetaMap m) = MetaMap (fields o m)
value (Items os) (MetaList vs) | length os == length vs = MetaList (zipWith value os vs)
value _ v = v

tokens :: Tokens k String -> Either String (Order, k)
tokens toks = case toks of
  TkLit _ k -> Right (Leaf, k)
  TkText _ k -> Right (Leaf, k)
  TkNumber _ k -> Right (Leaf, k)
  TkArrayOpen arr -> items [] arr
  TkRecordOpen rec -> record [] rec
  TkErr e -> Left e

items :: [Order] -> TkArray k String -> Either String (Order, k)
items acc arr = case arr of
  TkItem ts -> tokens ts >>= \(o, rest) -> items (o : acc) rest
  TkArrayEnd k -> Right (Items (reverse acc), k)
  TkArrayErr e -> Left e

record :: [(T.Text, Order)] -> TkRecord k String -> Either String (Order, k)
record acc rec = case rec of
  TkPair key ts -> tokens ts >>= \(o, rest) -> record ((K.toText key, o) : acc) rest
  TkRecordEnd k -> Right (Keys (reverse acc), k)
  TkRecordErr e -> Left e
