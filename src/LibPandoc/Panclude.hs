{-# LANGUAGE FlexibleContexts     #-}
{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE RankNTypes          #-}
{-# LANGUAGE ScopedTypeVariables #-}
{- |
   Module      : LibPandoc.Panclude
   Copyright   : Copyright (C) 2026 Kolen Cheung
   License     : GNU GPL, version 2 or above

panclude, the include step built into libpandoc: the @include@ attribute
on code blocks, divs and an image alone in its paragraph, as the Lua
filter @panclude.lua@ does it (<https://github.com/ickc/panclude>, whose
SPEC.md and cases are the contract): the file's content appended to the
element's own, which isn't looked at; for the image, a div made around its
paragraph, which includes the file. With what a Lua filter can't do: it
reads only inside its /roots/, directories judged after symbolic links are
resolved, and knows the main reader exactly.

A file is read once in a conversion (one call of 'panclude'), decoded once
for each encoding named, and parsed once for each format it is read as: what was read is kept in the call's own
'Files', looked up only after the roots are checked for the element, by
the file's path with its links resolved, and gone when the call returns.

The roots: the main document's directory (its first input file's; the
working directory for standard input) unless the filter entry names others
(@{"type": "panclude", "roots": [...]}@). Under pandoc's sandbox, and for
untrusted options, there is no default: only roots named explicitly (the
host's, for untrusted options: @"untrusted": {"panclude-roots": [...]}@).
A format's own includes inside an included file (LaTeX's @\\input@, RST's
@include@) read nothing: the file is read in pandoc's sandbox, with no
files.

A failure leaves the element as it was, with a warning in pandoc's log
(a 'ScriptingWarning', as the Lua filter's), which names the path, the
file holding the element and a fixed reason, never the file's content.
-}
module LibPandoc.Panclude
  ( Config (..)
  , Document (..)
  , document
  , panclude
  , entryPath
  , entryPrefix
  , filterEntries
  , hostRoots
  ) where

import Control.Exception (IOException, throwIO, try)
import Control.Monad (unless, when)
import Control.Monad.Except (ExceptT, catchError, runExceptT, throwError)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Control.Monad.Trans.Class (lift)
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Unsafe as BU
import Data.Char (isAlphaNum, isAscii, isAsciiLower, isAsciiUpper, isDigit)
import Data.Data (Data, gmapM)
import Data.Foldable (toList)
import Data.Int (Int64)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Monoid (Any (..))
import qualified Data.Set as Set
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Unsafe as TU
import Data.Typeable (cast)
import Foreign (Ptr, alloca, peek)
import Foreign.C (CChar, CInt (..), CSize (..), CString)
import System.Directory (doesDirectoryExist, getSymbolicLinkTarget, makeAbsolute)
import System.FilePath (hasTrailingPathSeparator, isAbsolute, joinPath, normalise, pathSeparator,
                        splitDirectories, takeDirectory, takeDrive, (</>))
import System.IO.Error (isDoesNotExistError)
import Text.Pandoc.Class (PandocMonad, getMediaBag, report, sandbox, setMediaBag)
import Text.Pandoc.Definition
import Text.Pandoc.Error (PandocError (..))
import Text.Pandoc.Format (formatFromFilePaths, formatName, parseFlavoredFormat)
import Text.Pandoc.Logging (LogMessage (ScriptingWarning))
import Text.Pandoc.MediaBag (mediaDirectory)
import Text.Pandoc.Options (ReaderOptions (..))
import Text.Pandoc.Readers (Reader (..), getReader)
import Text.Pandoc.Shared (tabFilter)
import qualified Text.Pandoc.UTF8 as UTF8
import Text.Pandoc.Walk (query, walk)

-- | What the step runs with.
data Config = Config
  { cfgRoots    :: Maybe [FilePath]
    -- ^ the directories it may read in, as given (relative ones from the
    -- working directory); Nothing: the main document's directory
  , cfgDocument :: Document
  , cfgFormat   :: T.Text
    -- ^ the main reader, with its extensions (@commonmark_x-smart@)
  , cfgReader   :: ReaderOptions
    -- ^ the main reader's options
  , cfgKeepTabs :: Bool
    -- ^ whether the main document's tabs are kept (@preserve-tabs@)
  , cfgRead     :: T.Text -> IO (Maybe (ReaderOptions -> T.Text -> IO (Maybe Pandoc)))
    -- ^ the reader of a format that isn't pandoc's own (one the caller
    -- registered), by its name: it reads the text alone, no file
  , cfgUntrusted :: Bool
    -- ^ whether the document isn't trusted: it then names no @encoding@
  }

-- | The main document: where relative paths start.
data Document
  = File FilePath  -- ^ its first input file, as given
  | Stdin
  | URL FilePath   -- ^ read from a URL: nothing is included

-- | The main document of a conversion with these input files: the first
-- names it; none, @-@, or @stdinFile@ (the file holding the input given
-- to pandoc_convert) is standard input.
document :: Maybe FilePath -> Maybe [FilePath] -> Document
document stdinFile files = case files of
  Just (f : _)
    | f == "-" || Just f == stdinFile -> Stdin
    | isURL (T.pack f) -> URL f
    | otherwise -> File f
  _ -> Stdin

-- | The paths standing for the step among the filters, which libpandoc's
-- engine answers: 'entryPath' with the roots of an entry naming none
-- (@"panclude"@, @-F panclude@), 'entryPrefix' @i@ with the @i@th roots
-- 'filterEntries' found.
entryPath, entryPrefix :: FilePath
entryPath = "libpandoc:panclude"
entryPrefix = "libpandoc:panclude/"

-- | Each @{"type": "panclude", "roots": [...]}@ among the options'
-- @"filters"@ becomes the Lua filter 'entryPrefix' @i@, its roots the
-- @i@th of the list returned; one without @"roots"@ is 'entryPath', as the
-- bare @"panclude"@ (which pandoc's own parse leaves a JSON filter of that
-- name: libpandoc routes it). A field but @"type"@ and @"roots"@, or roots
-- that aren't a list of strings, is an error.
filterEntries :: Aeson.Value -> Either String ([[FilePath]], Aeson.Value)
filterEntries (Aeson.Object o)
  | Just (Aeson.Array fs) <- KM.lookup "filters" o = do
      entries <- traverse entry (toList fs)
      let (given, fs') = place 0 entries
      Right (given, Aeson.Object (KM.insert "filters" (Aeson.toJSON fs') o))
  where
    entry (Aeson.Object f)
      | KM.lookup "type" f == Just (Aeson.String "panclude") =
          case filter (`notElem` ["type", "roots"]) (KM.keys f) of
            k : _ -> Left $ "panclude: unknown field " <> show (K.toText k) <> " (its field: \"roots\")"
            [] -> case KM.lookup "roots" f of
              Nothing -> Right (Right Nothing)
              Just v -> Right . Just <$> directories "panclude: \"roots\"" v
    entry v = Right (Left v)
    -- (Left: another filter, as it is; Right: the step, with its roots)
    place :: Int -> [Either Aeson.Value (Maybe [FilePath])] -> ([[FilePath]], [Aeson.Value])
    place _ [] = ([], [])
    place i (Left v : es) = (v :) <$> place i es
    place i (Right Nothing : es) = (lua entryPath :) <$> place i es
    place i (Right (Just rs) : es) =
      let (g, r) = place (i + 1) es in (rs : g, lua (entryPrefix ++ show i) : r)
    lua p = Aeson.object [("type", Aeson.String "lua"), ("path", Aeson.toJSON p)]
filterEntries v = Right ([], v)

-- | The host's @"panclude-roots"@, which @"untrusted"@ adds to untrusted
-- options ("LibPandoc.Untrusted"): the roots of their @"panclude"@
-- entries, none if the host gave none; and the options without it.
-- Nothing for trusted options, for which it is no option (an error: their
-- entries carry their roots).
hostRoots :: Bool -> Aeson.Value -> Either String (Maybe [FilePath], Aeson.Value)
hostRoots isUntrusted (Aeson.Object o) = case KM.lookup "panclude-roots" o of
  Nothing -> Right (if isUntrusted then Just [] else Nothing, Aeson.Object o)
  Just v
    | isUntrusted -> do
        rs <- directories "\"untrusted\": \"panclude-roots\"" v
        Right (Just rs, Aeson.Object (KM.delete "panclude-roots" o))
    | otherwise -> Left
        "\"panclude-roots\" is the host's, inside \"untrusted\"; a trusted call names the roots in the filter: {\"type\": \"panclude\", \"roots\": [...]}"
hostRoots _ v = Right (Nothing, v)

-- | A list of directories' names.
directories :: String -> Aeson.Value -> Either String [FilePath]
directories what v = case Aeson.fromJSON v of
  Aeson.Success ds -> Right ds
  Aeson.Error _ -> Left $ what <> " is a list of directories, not " <> UTF8.toStringLazy (Aeson.encode v)

------------------------------------------------------------------------
-- The step

-- | Nested includes deeper than this fail.
maxDepth :: Int
maxDepth = 32

-- | How many bytes files included before may add to a conversion in all,
-- and what each such include counts for at least (SPEC.md, "A file included
-- again"): files that each include the next twice double at each level, so
-- a few lines could ask for any amount of memory and time.
maxAgain, leastAgain :: Int64
maxAgain = 20000000
leastAgain = 2000

-- | Where the elements of one file are.
data Ctx = Ctx
  { ctxName  :: T.Text          -- ^ the file, in messages
  , ctxDir   :: FilePath        -- ^ its directory as written: the next file's name
  , ctxReal  :: Maybe FilePath  -- ^ its directory, absolute, links resolved (Nothing: a URL)
  , ctxDepth :: Int
  , ctxChain :: Set.Set FilePath -- ^ the files including it, links resolved
  , ctxPrefix :: T.Text
    -- ^ what goes in front of its relative paths, so that they name the
    -- same files from the main document's directory: the directory parts
    -- of the includes on the way to it, outermost first ("": the main
    -- document, or a file beside it: nothing is rewritten)
  , ctxMedia :: Set.Set T.Text
    -- ^ the names of the media its own reader put in the media bag: no
    -- paths, so not rewritten
  }

data Env = Env
  { envRoots  :: [FilePath]     -- ^ absolute, links resolved
  , envFormat :: T.Text
  , envReader :: ReaderOptions
  , envTabs   :: Int          -- ^ the tab stop; 0: tabs are kept
  , envRead   :: T.Text -> IO (Maybe (ReaderOptions -> T.Text -> IO (Maybe Pandoc)))
  , envFiles  :: IORef Files
  , envAgain  :: IORef Int64  -- ^ what files included before have added
  , envUntrusted :: Bool
  }

-- | What this conversion has read, by the file's path, absolute, links
-- resolved ('real', which 'locate' gives only for a path inside the
-- roots): made by 'panclude' for its one call, so nothing is kept from one
-- conversion to the next.
type Files = Map.Map FilePath Entry

-- | A file read: its bytes or the reason there are none; its text, or the
-- reason there is none, by encoding (the same for every element naming
-- both); and the documents read from it, by encoding and format (Nothing:
-- pandoc can't read it as that), as the reader gave them, their own
-- includes not done; and whether it was included.
data Entry = Entry
  { entryBytes     :: Either T.Text B.ByteString
  , entryIncluded  :: Bool
  , entryTexts     :: Map.Map Encoding (Either T.Text Lined)
  , entryDocuments :: Map.Map (Encoding, T.Text) (Maybe Parsed)
  }

-- | The @encoding@ an element names; Nothing: UTF-8.
type Encoding = Maybe T.Text

-- | A text and, found when first asked for, its lines: many elements may each
-- take a few lines of one large file. (The final newline ends the last
-- line: an empty file has none.)
data Lined = Lined T.Text [T.Text]

-- | A document's blocks, the names of the media its reader put in the
-- media bag, and, found when first asked for, how many bytes its tree is as
-- pandoc's JSON: what it takes, without the images that a notebook holds.
data Parsed = Parsed [Block] (Set.Set T.Text) Int64

parsedOf :: Set.Set T.Text -> [Block] -> Parsed
parsedOf media blocks = Parsed blocks media (BL.length (Aeson.encode (Pandoc nullMeta blocks)))

-- | A file an element names.
data Located = Located
  { opened  :: FilePath  -- ^ as the Lua filter opens it: in messages
  , real    :: FilePath  -- ^ absolute, links resolved: what is read
  , realDir :: FilePath  -- ^ its directory as written, links resolved
  }

-- | The step: every include of the document done, in its metadata too.
-- The roots are checked first (one that isn't a directory is a
-- 'PandocOptionError', also when nothing is included).
panclude :: (PandocMonad m, MonadIO m) => Config -> Pandoc -> m Pandoc
panclude cfg doc = do
  ctx <- liftIO (mainContext (cfgDocument cfg))
  roots <- case cfgRoots cfg of
    Nothing -> pure (maybe [] pure (ctxReal ctx))
    Just rs -> mapM root rs
  -- (this call's own: what it reads is kept until it returns, no longer)
  files <- liftIO (newIORef Map.empty)
  again <- liftIO (newIORef 0)
  let tabs = if cfgKeepTabs cfg then 0 else readerTabStop (cfgReader cfg)
      env = Env roots (cfgFormat cfg) (cfgReader cfg) tabs (cfgRead cfg) files again (cfgUntrusted cfg)
  if hasIncludes doc then expand env ctx doc else pure doc

-- | A root given: absolute, links resolved; one that isn't a directory is
-- an error.
root :: (PandocMonad m, MonadIO m) => FilePath -> m FilePath
root r = do
  resolved <- liftIO (try (resolve =<< makeAbsolute r) :: IO (Either IOException FilePath))
  isDir <- case resolved of
    Right d | not (null r) -> liftIO (doesDirectoryExist d)
    _ -> pure False
  case resolved of
    Right d | isDir -> pure d
    _ -> throwError $ PandocOptionError $
           "panclude: the root " <> T.pack (show r) <> " is not a directory"

mainContext :: Document -> IO Ctx
mainContext = \case
  Stdin -> do
    cwd <- resolve =<< makeAbsolute "."
    pure (Ctx "standard input" "." (Just cwd) 0 Set.empty "" Set.empty)
  URL u -> pure (Ctx (T.pack u) "" Nothing 0 Set.empty "" Set.empty)
  File f -> do
    dir <- resolve =<< makeAbsolute (takeDirectory f)
    self <- resolve =<< makeAbsolute f
    pure (Ctx (T.pack f) (takeDirectory f) (Just dir) 0 (Set.singleton self) "" Set.empty)

hasIncludes :: Pandoc -> Bool
hasIncludes = getAny . query (Any . isInclude)
  where
    isInclude = \case
      CodeBlock a _ -> includes a
      Div a _ -> includes a
      b -> isJust (loneImage b)
    includes (_, _, kvs) = isJust (lookup "include" kvs)

-- | A paragraph ('Para' or 'Plain') whose only inline is an image with
-- @include@: the path; the paragraph with the image without the
-- attributes a div's include reads; and those, the div's.
loneImage :: Block -> Maybe (T.Text, Block, [(T.Text, T.Text)])
loneImage = \case
  Para [i] -> image Para i
  Plain [i] -> image Plain i
  _ -> Nothing
  where
    image para = \case
      Image (ident, classes, kvs) caption target | Just p <- lookup "include" kvs ->
        let (moved, kept) = span' kvs
        in Just (p, para [Image (ident, classes, kept) caption target], moved)
      _ -> Nothing
    span' kvs = ([kv | kv@(k, _) <- kvs, k `elem` divAttributes], [kv | kv@(k, _) <- kvs, k `notElem` divAttributes])

-- | The attributes a div's include reads, and consumes.
divAttributes :: [T.Text]
divAttributes = ["include", "format", "shift-heading-level-by", "encoding"]

-- | Top down, so that included content, already done, isn't walked
-- again; a div's own blocks are walked as any others, after its include,
-- whether it succeeds or fails, and so is what is inside a paragraph
-- holding an image alone. (Generic, so that every place a block can be is
-- reached: notes, table cells, the metadata.)
--
-- In an included file (a context with a prefix) the same walk rewrites the
-- relative paths of the file's own content: an image's, a link's, and the
-- include of an element whose include failed ('failed'). Content the file
-- includes in turn isn't reached (it was rewritten when it was included,
-- with its own prefix), so an image naming media that the file's own
-- reader put in the media bag is told from any other by its name alone.
expand :: forall m a. (PandocMonad m, MonadIO m, Data a) => Env -> Ctx -> a -> m a
expand env ctx = go
  where
    go :: forall d. Data d => d -> m d
    go x
      | Just (b :: Block) <- cast x = case element b of
          Just act -> fromMaybe x . cast <$> act
          Nothing -> gmapM go x
      | not (T.null prefix), Just (i :: Inline) <- cast x = fromMaybe x . cast <$> gmapM go (rewritten i)
      | Just (_ :: T.Text) <- cast x = pure x
      | otherwise = gmapM go x
    rewritten = \case
      Image a c (src, t) | src `Set.notMember` ctxMedia ctx -> Image a c (rebaseTarget prefix src, t)
      Link a c (src, t) -> Link a c (rebaseTarget prefix src, t)
      i -> i
    prefix = ctxPrefix ctx
    failedImage = \case
      Para [Image a c t] -> Para [Image (failed ctx a) c t]
      Plain [Image a c t] -> Plain [Image (failed ctx a) c t]
      b -> b
    element = \case
      CodeBlock a@(_, _, kvs) t | Just p <- lookup "include" kvs -> Just (includeCode env ctx a t p)
      Div a@(_, _, kvs) bs | Just p <- lookup "include" kvs -> Just (includeDiv env ctx a bs p)
      b | Just (p, holder, kvs) <- loneImage b -> Just (includeImage env ctx (gmapM go (failedImage b)) holder kvs p)
      _ -> Nothing

warn :: PandocMonad m => Ctx -> T.Text -> T.Text -> m ()
warn ctx path reason = report $ flip ScriptingWarning Nothing $
  "panclude: cannot include \"" <> path <> "\" in " <> ctxName ctx <> ": " <> reason

------------------------------------------------------------------------
-- A code block: the file's text, after its own

data CodeOptions = CodeOptions
  { startLine :: Maybe Integer
  , endLine   :: Maybe Integer
  , dedent    :: Maybe Integer
  }

includeCode :: (PandocMonad m, MonadIO m)
            => Env -> Ctx -> Attr -> T.Text -> T.Text -> m Block
includeCode env ctx attr@(ident, classes, kvs) own path = do
  r <- runExceptT $ do
    opts <- either throwError pure (codeOptions kvs)
    enc <- encodingOf env kvs
    file <- locate env ctx path
    Lined _ ls <- fileText env file enc
    selected <- either throwError pure (selectLines opts ls)
    countAgain env file (sum [fromIntegral (TU.lengthWord8 l) + 1 | l <- selected])
    pure (opts, map (undent opts) selected)
  case r of
    Left reason -> CodeBlock (failed ctx attr) own <$ warn ctx path reason
    Right (opts, ls) ->
      -- the block's lines, then the file's: an empty text has none, and
      -- so has an empty file
      let text = T.intercalate "\n" ([own | not (T.null own)] ++ ls)
      in pure $ case lookup "raw" kvs of
        Just f -> RawBlock (Format f) text
        Nothing -> CodeBlock (ident, classes, kept opts) text
  where
    -- startFrom: the source's numbers, when the file's lines are the
    -- block's first
    kept opts =
      [kv | kv@(k, _) <- kvs, k `notElem` ["include", "startLine", "endLine", "start-line", "end-line", "dedent", "encoding"]]
      ++ [("startFrom", tshow s) | Just s <- [startLine opts], T.null own, isNothing (lookup "startFrom" kvs)]

-- | The attributes the step reads from a code block, checked: both
-- spellings of the range (the hyphenated one wins, as in
-- include-code-files), then dedent, then raw.
codeOptions :: [(T.Text, T.Text)] -> Either T.Text CodeOptions
codeOptions kvs = do
  s <- line "startLine" "start-line"
  e <- line "endLine" "end-line"
  d <- case lookup "dedent" kvs of
    Nothing -> Right Nothing
    Just t -> maybe (Left ("dedent=\"" <> t <> "\" is not a whole number")) (Right . Just) (whole False t)
  when (lookup "raw" kvs == Just "") $ Left "raw=\"\" names no format"
  Right (CodeOptions s e d)
  where
    line camel hyphen =
      let written = if isJust (lookup hyphen kvs) then hyphen else camel
      in case lookup written kvs of
        Nothing -> Right Nothing
        Just t -> case whole False t of
          Just n | n >= 1 -> Right (Just n)
          _ -> Left (written <> "=\"" <> t <> "\" is not a whole number from 1")

-- | The lines a code block's options select.
selectLines :: CodeOptions -> [T.Text] -> Either T.Text [T.Text]
selectLines opts ls
  | (isJust (startLine opts) || isJust (endLine opts)) && first > final =
      Left ("the range selects none of the file's " <> tshow n <> " lines")
  | otherwise = Right $
      take (fromInteger (final - first + 1)) (drop (fromInteger (first - 1)) ls)
  where
    n = toInteger (length ls)
    first = fromMaybe 1 (startLine opts)
    final = min n (fromMaybe n (endLine opts))

undent :: CodeOptions -> T.Text -> T.Text
undent opts l = case dedent opts of
  Nothing -> l
  Just d -> T.drop (fromInteger (min d (toInteger (T.length (T.takeWhile (== ' ') l))))) l

-- | A whole number in one to nine decimal digits; a minus sign only if
-- @negative@.
whole :: Bool -> T.Text -> Maybe Integer
whole negative t = case T.uncons t of
  Just ('-', ds) | negative -> negate <$> digits ds
  _ -> digits t
  where
    digits ds
      | not (T.null ds) && T.length ds <= 9 && T.all isDigit ds = Just (read (T.unpack ds))
      | otherwise = Nothing

------------------------------------------------------------------------
-- A div: the file as a document, after its own blocks

includeDiv :: (PandocMonad m, MonadIO m)
           => Env -> Ctx -> Attr -> [Block] -> T.Text -> m Block
includeDiv env ctx attr@(ident, classes, kvs) own path = do
  included <- includeDocument env ctx kvs path
  -- the div's own blocks are this file's: their includes are done after
  -- the div's, whether it succeeds or fails
  own' <- expand env ctx own
  pure $ case included of
    Nothing -> Div (failed ctx attr) own'
    Just blocks -> Div (ident, classes, [kv | kv@(k, _) <- kvs, k `notElem` divAttributes]) (own' ++ blocks)

-- | An image alone in its paragraph: a div around the paragraph (@holder@,
-- the image without the attributes that are the div's, @kvs@), which
-- includes the file as a div written so. When the include fails, no div:
-- the paragraph as it was (@asItWas@, which walks what is inside it).
includeImage :: (PandocMonad m, MonadIO m)
             => Env -> Ctx -> m Block -> Block -> [(T.Text, T.Text)] -> T.Text -> m Block
includeImage env ctx asItWas holder kvs path =
  includeDocument env ctx kvs path >>= \case
    Nothing -> asItWas
    Just blocks -> do
      own <- expand env ctx [holder]
      pure (Div nullAttr (own ++ blocks))

-- | What a div's include adds to the div: the file's blocks, read as a
-- document, with their own includes done, their relative paths rewritten
-- and their headings shifted. Nothing, with a warning, when it fails.
includeDocument :: (PandocMonad m, MonadIO m)
                => Env -> Ctx -> [(T.Text, T.Text)] -> T.Text -> m (Maybe [Block])
includeDocument env ctx kvs path = do
  r <- runExceptT $ do
    shift <- case lookup "shift-heading-level-by" kvs of
      Nothing -> pure 0
      Just t -> maybe (throwError ("shift-heading-level-by=\"" <> t <> "\" is not a whole number"))
                      pure (whole True t)
    enc <- encodingOf env kvs
    file <- locate env ctx path
    when (real file `Set.member` ctxChain ctx) $
      throwError "a cycle: the file is already being included"
    Lined text _ <- fileText env file enc
    let fmt = readerFormat env (lookup "format" kvs) path
    parsed <- lift (fileDocument env file enc fmt text)
    doc@(Parsed _ _ size) <- maybe (throwError ("pandoc cannot read it as \"" <> fmt <> "\"")) pure parsed
    countAgain env file size
    pure (file, shift, doc)
  case r of
    Left reason -> Nothing <$ warn ctx path reason
    Right (file, shift, Parsed blocks brought _) -> do
      let inner = Ctx (T.pack (opened file)) (takeDirectory (opened file)) (Just (realDir file))
                      (ctxDepth ctx + 1) (Set.insert (real file) (ctxChain ctx))
                      (innerPrefix (ctxPrefix ctx) path) brought
      -- the file's own content, its includes done and its relative paths
      -- rewritten in the one walk (the blocks kept for the file's next
      -- include aren't changed)
      Just . shiftHeadings shift <$> expand env inner blocks

-- | The format to read a div's file with: the div's own; else the one the
-- file's extension names, if not markdown; else the main document's.
readerFormat :: Env -> Maybe T.Text -> T.Text -> T.Text
readerFormat env given path = case given of
  Just f -> f
  Nothing -> case formatName <$> formatFromFilePaths [T.unpack path] of
    Just name | name /= "markdown" -> name
    _ -> envFormat env

-- | A file's blocks, read as Lua's pandoc.read reads a text (the format's
-- own extensions, the main reader's other options, but not standalone),
-- but in pandoc's sandbox with no files: a format's own includes (LaTeX's
-- @\\input@, RST's @include@) read nothing, as they would read outside
-- the roots. Nothing if it can't be read (pandoc's message, which can
-- quote the file, is not passed on).
--
-- With the names of the media this reader put in the media bag (a
-- notebook's outputs), told from what the bag held by reading with the bag
-- empty; what it held is then put back, but for a name the reader has just
-- used (as inserting it would have replaced it). When it can't be read,
-- the bag is as it was.
readDocument :: (PandocMonad m, MonadIO m) => ReaderOptions -> T.Text -> T.Text -> m (Maybe Parsed)
readDocument ropts fmt text = do
  held <- getMediaBag
  setMediaBag mempty
  blocks <- (Just <$> sandbox [] reading) `catchError` \_ -> pure Nothing
  -- (a file that can't be read brings nothing: the bag is as it was)
  brought <- maybe (pure mempty) (const getMediaBag) blocks
  -- (the union is the left one's where both have a name)
  setMediaBag (brought <> held)
  let names = Set.fromList [T.pack name | (name, _, _) <- mediaDirectory brought]
  pure (parsedOf names <$> blocks)
  where
    reading = do
      (reader, exts) <- getReader =<< parseFlavoredFormat fmt
      let o = ropts { readerExtensions = exts, readerStandalone = False }
      Pandoc _ blocks <- case reader of
        TextReader r -> r o text'
        ByteStringReader r -> r o (BL.fromStrict (TE.encodeUtf8 text'))
      pure blocks
    -- (as pandoc.read's UTF8.toText: a second byte order mark goes too)
    text' = fromMaybe text (T.stripPrefix "\xFEFF" text)

shiftHeadings :: Integer -> [Block] -> [Block]
shiftHeadings 0 = id
shiftHeadings by = walk $ \case
  Header l a c
    | toInteger l + by < 1 -> Para c
    | otherwise -> Header (fromInteger (toInteger l + by)) a c
  b -> b

-- | An element whose include failed: as it was, but for its path, which
-- in an included file is rewritten as the file's other relative paths.
failed :: Ctx -> Attr -> Attr
failed ctx attr@(i, c, kvs)
  | T.null (ctxPrefix ctx) = attr
  | otherwise = (i, c, [(k, if k == "include" then rebaseTarget (ctxPrefix ctx) v else v) | (k, v) <- kvs])

-- | What is put in front of the relative paths of a file included as
-- @path@ by a file whose own prefix is @outer@: the directory parts,
-- outermost first, as rewriting at each level of nesting would give (an
-- absolute directory stands alone).
innerPrefix :: T.Text -> T.Text -> T.Text
innerPrefix outer path
  | T.null dir = outer
  | T.null outer = dir
  | otherwise = rebaseTarget outer dir
  where dir = directoryOf path

rebaseTarget :: T.Text -> T.Text -> T.Text
rebaseTarget prefix target
  | relativeTarget target = prefix <> sep <> fromMaybe target (T.stripPrefix "./" target)
  | otherwise = target
  where sep = if "/" `T.isSuffixOf` prefix then "" else "/"

-- | Not empty, not a fragment or query, not absolute, and no URL (a
-- Windows drive included).
relativeTarget :: T.Text -> Bool
relativeTarget t = case T.uncons t of
  Nothing -> False
  Just (c, rest) -> c `notElem` ("#?/\\" :: String)
    && not (asciiLetter c && ":" `T.isPrefixOf` T.dropWhile schemeChar rest)

-- | The directory part of a path, as written, with @/@ between its parts
-- (on Windows @\\@ counts as @/@), a leading @./@ dropped; "" when it has
-- none.
directoryOf :: T.Text -> T.Text
directoryOf p = case T.breakOnEnd "/" p' of
  ("", _) -> ""
  (pre, _) -> let dir = T.dropEnd 1 pre in if T.null dir then "/" else clean dir
  where
    p' = if pathSeparator == '\\' then T.replace "\\" "/" p else p
    clean d = case T.stripPrefix "./" d of
      Just rest -> clean rest
      Nothing -> if d == "." then "" else d

------------------------------------------------------------------------
-- Paths and files

-- | The file an element names, checked: its path (empty, a URL, in a
-- document read from a URL), the depth, then the roots: the path as
-- written must lie inside one, and so must the file once symbolic links
-- are resolved. One written as a directory (@a.md/@, @a.md/.@) can't be
-- read, whatever is there: resolving it would drop its end. The reason
-- when it names none it may read.
locate :: MonadIO m => Env -> Ctx -> T.Text -> ExceptT T.Text m Located
locate env ctx path = do
  when (T.null path) $ throwError "the path is empty"
  when (isURL path) $ throwError "a URL is not a path"
  base <- maybe (throwError "the document is a URL, so no file is included") pure (ctxReal ctx)
  when (ctxDepth ctx >= maxDepth) $ throwError ("more than " <> tshow maxDepth <> " nested includes")
  when (null (envRoots env)) $ throwError "there are no roots, so no file is included"
  let p = T.unpack path
      -- (</> keeps p when it is absolute)
      written = base </> p
  unless (inside (lexical written)) $ throwError "outside the roots"
  when (hasTrailingPathSeparator (T.unpack (fromMaybe path (T.stripSuffix "." path)))) $ throwError "cannot be read"
  file <- resolved written
  unless (inside file && inside (lexical file)) $
    throwError "a symbolic link leads outside the roots"
  dir <- resolved (takeDirectory written)
  let name | isAbsolute p || ctxDir ctx `elem` [".", ""] = p
           | otherwise = ctxDir ctx </> p
      -- in messages with '/' on every system, as the Lua filter has it
      shown | pathSeparator == '\\' = map (\c -> if c == '\\' then '/' else c) name
            | otherwise = name
  pure (Located shown file dir)
  where
    inside q = any (`within` q) (envRoots env)
    resolved q = liftIO (try (resolve q)) >>= \case
      Left (_ :: IOException) -> throwError "cannot be read"
      Right r -> pure r

-- | What the conversion has read of a file 'locate' found (so: inside
-- the roots, as written and resolved), which is read now if it hasn't been:
-- once, whether it is included once or many times and whatever includes
-- it, so that every include of it sees the same content, or fails for the
-- same reason.
fileEntry :: MonadIO m => Env -> Located -> m Entry
fileEntry env file = liftIO $ do
  files <- readIORef (envFiles env)
  case Map.lookup (real file) files of
    Just entry -> pure entry
    Nothing -> do
      bytes <- readBytes (real file)
      let entry = Entry bytes False Map.empty Map.empty
      modifyIORef' (envFiles env) (Map.insert (real file) entry)
      pure entry

-- | A file is included, which adds this many bytes: the first time they
-- count nothing; then they are counted, or too many.
countAgain :: MonadIO m => Env -> Located -> Int64 -> ExceptT T.Text m ()
countAgain env file size = do
  entry <- fileEntry env file
  if entryIncluded entry
    then do
      before <- liftIO (readIORef (envAgain env))
      -- (the size is not looked at where nothing is left)
      when (before + leastAgain > maxAgain || before + size > maxAgain) $
        throwError "too much is included again"
      liftIO $ writeIORef (envAgain env) $! before + max leastAgain size
    else liftIO $ modifyIORef' (envFiles env) $
      Map.adjust (\e -> e { entryIncluded = True }) (real file)

-- | Its text, decoded once for each encoding, or the reason there is none.
fileText :: MonadIO m => Env -> Located -> Encoding -> ExceptT T.Text m Lined
fileText env file enc = do
  entry <- fileEntry env file
  bytes <- either throwError pure (entryBytes entry)
  either throwError pure =<< case Map.lookup enc (entryTexts entry) of
    Just text -> pure text
    Nothing -> liftIO $ do
      text <- fmap (\t -> Lined t (T.lines t)) <$> textOf enc bytes
      modifyIORef' (envFiles env) $ flip Map.adjust (real file) $ \e ->
        e { entryTexts = Map.insert enc text (entryTexts e) }
      pure text

-- | The document read from its text as a format, read once in a
-- conversion, as the text is. Nothing when pandoc can't read it.
fileDocument :: (PandocMonad m, MonadIO m)
             => Env -> Located -> Encoding -> T.Text -> T.Text -> m (Maybe Parsed)
fileDocument env file enc fmt tabbed = do
  entry <- fileEntry env file
  case Map.lookup (enc, fmt) (entryDocuments entry) of
    Just parsed -> pure parsed
    Nothing -> do
      own <- liftIO (envRead env fmt)
      parsed <- case own of
        Just reader -> liftIO $ fmap (\(Pandoc _ blocks) -> parsedOf mempty blocks) <$>
          reader (envReader env) { readerStandalone = False } text
        Nothing -> readDocument (envReader env) (fromMaybe fmt (T.stripPrefix "pandoc:" fmt)) text
      liftIO $ modifyIORef' (envFiles env) $ flip Map.adjust (real file) $ \e ->
        e { entryDocuments = Map.insert (enc, fmt) parsed (entryDocuments e) }
      pure parsed
  where
    -- its tabs made spaces as pandoc makes the main document's, but for the
    -- formats in which they have a meaning (without the last line ending
    -- that tabFilter adds)
    text | envTabs env < 1 || name `elem` ["t2t", "man", "tsv"] = tabbed
         | otherwise = T.intercalate "\n" . map spaced $ T.splitOn "\n" tabbed
    spaced line | T.any (== '\t') line = T.dropEnd 1 (tabFilter (envTabs env) line)
                | otherwise = line
    name = T.takeWhile (`notElem` ("+-" :: String)) (fromMaybe fmt (T.stripPrefix "pandoc:" fmt))

-- | A file's bytes. The reason when they can't be had: a few fixed phrases,
-- never the system's message.
readBytes :: FilePath -> IO (Either T.Text B.ByteString)
readBytes f = either (Left . reason) Right <$> try (B.readFile f)
  where
    reason e | isDoesNotExistError e = "not found"
             | otherwise = "cannot be read"

-- | The @encoding@ among an element's attributes, if it may have one. Which
-- names there are is the system's, but not iconv's suffixes (@//IGNORE@).
encodingOf :: Monad m => Env -> [(T.Text, T.Text)] -> ExceptT T.Text m Encoding
encodingOf env kvs = case lookup "encoding" kvs of
  Just _ | envUntrusted env -> throwError "encoding is not for an untrusted document"
  Just name | not (isName name) -> throwError ("encoding=\"" <> name <> "\" is not the name of an encoding")
  enc -> pure enc
  where
    isName t = maybe False (alphaNum . fst) (T.uncons t)
      && T.all (\c -> alphaNum c || c `elem` ("._:-" :: String)) t
    alphaNum c = isAscii c && isAlphaNum c

-- | A file's text: UTF-8 checked, or in the encoding named, a byte order
-- mark dropped, line endings as @\\n@; or the reason there is none.
textOf :: Encoding -> B.ByteString -> IO (Either T.Text T.Text)
textOf enc bytes = do
  utf8 <- maybe (pure (Just bytes)) (`decode` bytes) enc
  pure $! case TE.decodeUtf8' <$> utf8 of
    Just (Right text) -> Right $! T.replace "\r" "\n" $ T.replace "\r\n" "\n" $ fromMaybe text (T.stripPrefix "\xFEFF" text)
    _ -> Left (maybe "not UTF-8" (\name -> "cannot be decoded as \"" <> name <> "\"") enc)

-- | Bytes in an encoding that the system knows, as UTF-8 (cbits/decode.c).
-- Nothing: it doesn't know the name, or the bytes aren't in the encoding.
decode :: T.Text -> B.ByteString -> IO (Maybe B.ByteString)
decode name bytes =
  B.useAsCString (TE.encodeUtf8 name) $ \cname ->
  BU.unsafeUseAsCStringLen bytes $ \(from, len) ->
  alloca $ \out -> alloca $ \outLen -> do
    failed <- c_decode cname from (fromIntegral len) out outLen
    if failed /= 0 then pure Nothing else do
      to <- peek out
      n <- peek outLen
      Just <$> BU.unsafePackMallocCStringLen (to, fromIntegral n)

foreign import ccall safe "libpandoc_decode"
  c_decode :: CString -> Ptr CChar -> CSize -> Ptr (Ptr CChar) -> Ptr CSize -> IO CInt

-- | An absolute path with its symbolic links resolved, as realpath does,
-- part by part (so that it works where the system's realpath can't see
-- the whole path: WASI, which opens only some directories). A part that
-- isn't a link, or can't be read as one (it doesn't exist), is kept as it
-- is; @..@ after a part without links is its parent. More than 40 links
-- is an error.
resolve :: FilePath -> IO FilePath
resolve = go (40 :: Int) "" . parts
  where
    go _ done [] = pure done
    go n "" (c : cs) = go n c cs -- the root
    go n done (c : cs)
      | c == "." = go n done cs
      | c == ".." = go n (takeDirectory done) cs
      | otherwise = do
          let p = done </> c
          target <- try (getSymbolicLinkTarget p)
          case target of
            Left (_ :: IOException) -> go n p cs
            Right t
              | n <= 0 -> throwIO (userError "too many symbolic links")
              | otherwise -> go (n - 1) "" (parts (done </> t) ++ cs)

-- | A path with @.@ and @..@ resolved by its text alone (@..@ at the top
-- stays there).
lexical :: FilePath -> FilePath
lexical = joinPath . reverse . foldl step [] . parts
  where
    step acc "." = acc
    step acc@(a : rest) ".."
      | a == takeDrive a = acc -- the root
      | a /= ".." = rest
    step acc part = part : acc

-- | Whether a path lies in a directory (both absolute, links resolved).
within :: FilePath -> FilePath -> Bool
within dir p = parts dir `isPrefixOf` parts p

-- | A path's parts, its root (@/@, @C:\\@) first, spelled one way (on
-- Windows @C:/@ is @C:\\@).
parts :: FilePath -> [FilePath]
parts = splitDirectories . normalise

-- | A URL: a scheme of two letters or more, then a colon. One letter and a
-- colon is a Windows drive.
isURL :: T.Text -> Bool
isURL t = case T.uncons t of
  Just (c, rest) | asciiLetter c ->
    let (scheme, after) = T.span schemeChar rest
    in not (T.null scheme) && ":" `T.isPrefixOf` after
  _ -> False

asciiLetter, schemeChar :: Char -> Bool
asciiLetter c = isAsciiLower c || isAsciiUpper c
schemeChar c = asciiLetter c || isDigit c || c `elem` ("+.-" :: String)

tshow :: Show a => a -> T.Text
tshow = T.pack . show
