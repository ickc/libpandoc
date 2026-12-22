{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes        #-}
{- |
   Module      : LibPandoc.Formats
   Copyright   : Copyright (C) 2026 Kolen Cheung
   License     : GNU GPL, version 2 or above

Formats the caller registered (@pandoc_register_format@): each read and
written by a function of the caller's, wherever pandoc takes a format.

pandoc runs a format named by a Lua file through the scripting engine
('engineLoadCustom'), for reading and writing alike. So a registered format
becomes such a name, a reserved path holding the format as it was written
('route'), which the engine given to pandoc answers itself ('custom'). The
format's extensions are not pandoc's: the function is told them as they were
written, and accepts or refuses them.

@pandoc:NAME@ is pandoc's own NAME ('pandocs').
-}
module LibPandoc.Formats
  ( Format
  , Setup (..)
  , custom
  , find
  , pandocs
  , readText
  , route
  , routed
  , shortName
  ) where

import Control.Monad.Except (throwError)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Data.Aeson ((.=))
import qualified Data.Aeson as Aeson
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Unsafe as BU
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Foreign
import Foreign.C
import Text.DocLayout (render)
import Text.Pandoc.App (Opt (..))
import Text.Pandoc.Class (PandocMonad)
import Text.Pandoc.Definition (Pandoc (..), decodePandoc, nullMeta)
import Text.Pandoc.Error (PandocError (..))
import Text.Pandoc.Options (ReaderOptions, WriterOptions (..))
import Text.Pandoc.Readers (Reader (..))
import Text.Pandoc.Scripting (CustomComponents (..))
import Text.Pandoc.Sources (Sources (..), toSources)
import Text.Pandoc.Templates (getDefaultTemplate, renderTemplate)
import Text.Pandoc.Writers (Writer (..))
import Text.Pandoc.Writers.Shared (defField)
import Text.Parsec.Pos (sourceName)

import LibPandoc.Callback (callBack)
import LibPandoc.WriterOptions (writerOptionsJSON)

-- cbits: the function registered for a name, as an array of one
-- @pandoc_filter@ (never freed), or NULL
foreign import ccall unsafe "libpandoc_format"
  registered :: Ptr CChar -> CSize -> IO (Ptr ())

-- | A registered format's function.
newtype Format = Format (Ptr ())

-- | What the engine knows of the conversion.
data Setup = Setup
  { setupPlain    :: Bool
    -- ^ standalone output is the document with its metadata, as the
    -- function writes it: no template given, nothing to include
  , setupCiteproc :: Bool
    -- ^ citations are rendered: the writer writes them as they are
  , setupSource   :: FilePath -> FilePath
    -- ^ an input file's name, for the function
  }

-- | A format's name: as written, without its extensions.
name :: T.Text -> T.Text
name = T.takeWhile (`notElem` ("+-" :: String)) . T.toLower

-- | The name filters are told (Lua's @FORMAT@): without what says whose it
-- is (@engine:commonmark@).
shortName :: T.Text -> T.Text
shortName = T.takeWhileEnd (/= ':') . name

-- | The function registered for a format, if any. (Not for a path to a Lua
-- file, whatever it begins with.)
find :: T.Text -> IO (Maybe Format)
find format
  | ".lua" `T.isSuffixOf` format = pure Nothing
  | otherwise = do
      p <- BU.unsafeUseAsCStringLen (TE.encodeUtf8 (name format)) $ \(s, n) ->
        registered s (fromIntegral n)
      pure $ if p == nullPtr then Nothing else Just (Format p)

-- | A format without the @pandoc:@ that says it is pandoc's own.
pandocs :: T.Text -> T.Text
pandocs format = fromMaybe format (T.stripPrefix "pandoc:" format)

prefix :: T.Text
prefix = "libpandoc:format/"

-- | The format a reserved path stands for.
routed :: T.Text -> Maybe T.Text
routed path = T.stripSuffix ".lua" =<< T.stripPrefix prefix path

-- | The options with each registered format as its reserved path, and
-- pandoc's own by the names pandoc knows.
route :: Opt -> IO Opt
route opts = do
  from <- traverse one (optFrom opts)
  to <- traverse one (optTo opts)
  pure opts { optFrom = from, optTo = to }
  where
    one format = maybe (pandocs format) (const (prefix <> format <> ".lua")) <$> find format

-- | What pandoc's engine loads for a reserved path: the format's reader and
-- writer, and pandoc's own markdown template for a standalone document
-- with things around it.
custom :: (PandocMonad m, MonadIO m) => Setup -> T.Text -> m (CustomComponents m)
custom setup format = do
  function <- liftIO (find format) >>=
    maybe (throwError (PandocFormatError format "no such format is registered")) pure
  template <- getDefaultTemplate "markdown"
  pure CustomComponents
    { customReader = Just $ TextReader $ \opts input -> do
        let Sources pieces = toSources input
            starts = scanl (+) (1 :: Int) (map (T.count "\n" . snd) pieces)
            sources = [ (setupSource setup (sourceName pos), line)
                      | ((pos, _), line) <- zip pieces starts ]
        orThrow =<< liftIO (readText function format opts sources (T.concat (map snd pieces)))
    , customWriter = Just $ TextWriter $ \opts doc ->
        orThrow =<< liftIO (writeText setup function format opts doc)
    , customTemplate = Just template
    , customExtensions = Nothing
    }
  where
    orThrow :: PandocMonad m => Either T.Text a -> m a
    orThrow = either (throwError . PandocFormatError format) pure

-- | Read a text with a registered format's function, or why not. The
-- sources: each file in the text and the line it begins at.
readText :: Format -> T.Text -> ReaderOptions -> [(FilePath, Int)] -> T.Text
         -> IO (Either T.Text Pandoc)
readText (Format f) format opts sources text = do
  answer <- callBack f 0 (TE.encodeUtf8 text) $ Aeson.object
    [ "call" .= ("read" :: T.Text)
    , "format" .= format
    , "reader-options" .= opts
    , "sources" .= [ Aeson.object ["name" .= file, "line" .= line] | (file, line) <- sources ]
    ]
  pure $ case decodePandoc . BL.fromStrict <$> answer of
    Left e -> Left e
    Right (Left e) -> Left ("its reader returned an invalid document: " <> T.pack e)
    Right (Right doc) -> Right doc

-- | Write a document with a registered format's function, which writes the
-- metadata it is given: none for a fragment. A standalone document is the
-- function's whole, unless there is a template or something to include:
-- then its text and its metadata block are put in the template (pandoc's
-- markdown one by default).
writeText :: Setup -> Format -> T.Text -> WriterOptions -> Pandoc -> IO (Either T.Text T.Text)
writeText setup (Format f) format opts doc@(Pandoc meta blocks) = case writerTemplate opts of
  Nothing -> write (Pandoc nullMeta blocks)
  Just _ | setupPlain setup -> write doc
  Just template -> do
    body <- write (Pandoc nullMeta blocks)
    block <- if meta == nullMeta then pure (Right "") else write (Pandoc meta [])
    let trimmed = T.dropWhileEnd (== '\n')
    pure $ do
      b <- trimmed <$> body
      m <- trimmed <$> block
      let context = defField "body" b
            $ (if T.null m then id else defField "titleblock" m)
            $ writerVariables opts
      Right (trimmed (render Nothing (renderTemplate template context)) <> "\n")
  where
    write d = (utf8 =<<) <$> callBack f 0 (BL.toStrict (Aeson.encode d)) (Aeson.object
      [ "call" .= ("write" :: T.Text)
      , "format" .= format
      , "writer-options" .= writerOptionsJSON opts
      , "citeproc" .= setupCiteproc setup
      ])
    utf8 :: B.ByteString -> Either T.Text T.Text
    utf8 = either (const (Left "its writer returned text that is not UTF-8")) Right . TE.decodeUtf8'
