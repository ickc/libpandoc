{-# LANGUAGE CPP                 #-}
{-# LANGUAGE FlexibleContexts    #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE FlexibleInstances   #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE RankNTypes          #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeOperators       #-}
{- |
   Module      : LibPandoc
   Copyright   : Copyright (C) 2026 Kolen Cheung
   License     : GNU GPL, version 2 or above

The functions behind @libpandoc.h@.

This deliberately uses only the interface upstream's own pandoc.wasm build
uses ('Opt' decoded from defaults-file JSON, 'defaultOpts',
'convertWithOpts', the Lua engine's 'getEngine') plus 'parseOptionsFromArgs'
for the argv form. Upstream keeps those working for wasm, so this module
should rarely need changes when pandoc does.

'convertWithOpts' reads files and writes a file, so stdin and stdout are
temporary files, as the wasm build uses a virtual file system.

Filters use one more public interface: the engine's 'engineApplyFilter',
which pandoc calls for every Lua filter. Three kinds of filter become Lua
filters with reserved paths, which the engine given to 'convertWithOpts'
answers itself:

* callback filters (@pandoc_convert_filters@): by calling the caller's
  function;
* JSON filters: by running them as pandoc does ('runJSONFilter'), but also
  telling them the input and output formats, in @PANDOC_INPUT_FORMAT@ and
  @PANDOC_OUTPUT_FORMAT@, as proposed upstream (jgm/pandoc#11016);
* citeproc, with the sandbox on: by running it inside pandoc's sandbox
  ('citeprocSandboxed'), which pandoc itself doesn't do.
-}
module LibPandoc () where

import qualified Control.Exception as E
import Control.Exception (Exception (..), SomeAsyncException, SomeException (..),
                          asyncExceptionFromException, asyncExceptionToException,
                          bracket, evaluate, fromException, displayException,
                          throwIO, try)
import Control.Concurrent (forkFinally, forkIOWithUnmask, killThread, mkWeakThreadId,
                           myThreadId, rtsSupportsBoundThreads, setNumCapabilities,
                           threadDelay, throwTo)
import Data.Unique (Unique, newUnique)
import GHC.Clock (getMonotonicTime)
import System.Mem.Weak (deRefWeak)
import Control.Monad (foldM, forM_, unless, when, (<=<))
import GHC.Conc (getNumProcessors)
import Control.Concurrent.MVar (MVar, isEmptyMVar, newEmptyMVar, newMVar, putMVar, readMVar,
                                takeMVar, tryPutMVar, withMVar)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import System.IO.Unsafe (unsafePerformIO)
import Control.Monad.Except (catchError, throwError)
import Control.Monad.IO.Class (MonadIO, liftIO)
import Data.Aeson ((.=))
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.Aeson.Types as Aeson (parseEither)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import Data.Char (toLower)
import Data.List (intersperse, stripPrefix)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe, maybeToList)
import Data.Scientific (FPFormat (Fixed), formatScientific, fromFloatDigits, toBoundedInteger,
                        toRealFloat)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TE
import Foreign
import Foreign.C
import GHC.Generics
import qualified GHC.Foreign as GHC
import GHC.IO.Encoding (TextEncoding, getFileSystemEncoding, utf8)
import System.Directory (createDirectory, doesDirectoryExist, doesFileExist, executable,
                         findExecutable, getPermissions, listDirectory, pathIsSymbolicLink,
                         removeDirectory, removeFile)
import System.Environment (getEnvironment, lookupEnv, withProgName)
import System.Exit (ExitCode (..))
import System.FilePath ((</>), takeBaseName, takeExtension)
import System.IO (hClose, hFlush, hPutStrLn, stderr, stdout)
import System.IO.Error (ioeGetHandle, ioeSetLocation, isResourceVanishedError, modifyIOError)
import System.IO.Temp (createTempDirectory, getCanonicalTemporaryDirectory, withSystemTempFile)
import Text.Pandoc.App (LineEnding (..), Opt (..), OptInfo (..),
                        convertWithOpts, handleOptInfo,
                        defaultOpts,
                        options, parseOptionsFromArgs, versionInfo)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Text.Pandoc.Data (readDataFile)
import Text.Pandoc.Citeproc (processCitations)
import Text.Pandoc.Class (FileInfo (..), PandocIO, PandocMonad, addToFileTree,
                          findFileWithDataFallback, getCurrentTime,
                          getInputFiles, getLog, getOutputFile, setOutputFile, insertInFileTree, readFileStrict,
                          runIO, runIOorExplode,
                          runPure, sandbox, sandboxWithFileTree, setInputFiles,
                          setResourcePath,
                          setUserDataDir, setVerbosity)
import Text.Pandoc.Options (ReaderOptions (..), WriterOptions (..), def)
import Text.Pandoc.Writers.Shared (defField)
import Text.Pandoc.Readers (Reader (..), getReader)
import Text.Pandoc.Shared (tabFilter)
import Text.Pandoc.Sources (sourcesToText, toSources)
import Text.Pandoc.Definition (Pandoc, decodePandoc)
import Text.Pandoc.Error (PandocError (..), handleError, renderError)
import Text.Pandoc.Extensions (Extension (Ext_citations), disableExtension,
                               enableExtension, extensionEnabled,
                               extensionsToList, showExtension)
import Text.Pandoc.Filter (Environment (..), Filter (..))
import qualified Text.Pandoc.Format as Format
import Text.Pandoc.Logging (LogMessage, Verbosity (ERROR), encodeLogMessages)
#if defined(wasm32_HOST_ARCH)
import Text.Pandoc.Lua (getEngine)
#else
import Text.Pandoc.Lua (getEngine, runLua, runLuaNoEnv)
#endif
#if !defined(wasm32_HOST_ARCH)
import HsLua.CLI (EnvBehavior (..), Settings (..), runStandalone)
#endif
import Text.Pandoc.Process (pipeProcess)
import Text.Pandoc.Scripting (CustomComponents, ScriptingEngine (..))
import qualified Text.Pandoc.UTF8 as UTF8
import Text.Pandoc.Version (pandocVersionText)

import LibPandoc.Callback (callBack)
import qualified LibPandoc.Formats as Formats
import LibPandoc.Metadata (orderedMetadata)
import qualified LibPandoc.Panclude as Panclude
import LibPandoc.Query (query)
import LibPandoc.Untrusted (Call (..), untrusted, untrustedQuery)
import LibPandoc.WriterOptions (writerOptionsJSON, writerOptionsVariable)
import LibPandoc.Result

foreign export ccall "libpandoc_hs_convert"
  hsConvert :: Ptr CChar -> CSize -> Ptr CChar -> CSize -> CInt -> IO (Ptr ())
foreign export ccall "libpandoc_hs_convert_args"
  hsConvertArgs :: CInt -> Ptr CString -> Ptr CChar -> CSize -> CInt -> IO (Ptr ())
foreign export ccall "libpandoc_hs_query"
  hsQuery :: Ptr CChar -> CSize -> IO (Ptr ())
foreign export ccall "libpandoc_hs_convert_args_filters"
  hsConvertArgsFilters :: CInt -> Ptr CString -> Ptr CChar -> CSize -> CInt
                       -> Ptr () -> CSize -> IO (Ptr ())
foreign export ccall "libpandoc_hs_expand_threads"
  hsExpandThreads :: IO ()
foreign export ccall "libpandoc_hs_set_num_threads"
  hsSetNumThreads :: CInt -> IO CInt
foreign export ccall "libpandoc_hs_main"
  hsMain :: CInt -> Ptr CString -> Ptr CChar -> CSize -> Ptr () -> CSize -> IO CInt
foreign export ccall "libpandoc_hs_read_many"
  hsReadMany :: Ptr CChar -> CSize -> IO (Ptr ())
foreign export ccall "libpandoc_hs_convert_filters"
  hsConvertFilters :: Ptr CChar -> CSize -> Ptr CChar -> CSize -> CInt
                   -> Ptr () -> CSize -> IO (Ptr ())
foreign export ccall "libpandoc_hs_cancel_token_new"
  hsCancelTokenNew :: IO Int64
foreign export ccall "libpandoc_hs_cancel"
  hsCancel :: Int64 -> IO CInt
foreign export ccall "libpandoc_hs_cancel_token_free"
  hsCancelTokenFree :: Int64 -> IO ()

-- cbits: the cancel tokens of the conversion whose callback filter is
-- running on this OS thread (a StablePtr, or NULL), which a call the filter
-- makes inherits
foreign import ccall unsafe "libpandoc_cancel_scope" getCancelScope :: IO (Ptr ())
foreign import ccall unsafe "libpandoc_set_cancel_scope" setCancelScope :: Ptr () -> IO ()

hsConvert :: Ptr CChar -> CSize -> Ptr CChar -> CSize -> CInt -> IO (Ptr ())
hsConvert optPtr optLen inPtr inLen hasIn =
  hsConvertFilters optPtr optLen inPtr inLen hasIn nullPtr 0

hsConvertFilters :: Ptr CChar -> CSize -> Ptr CChar -> CSize -> CInt
                 -> Ptr () -> CSize -> IO (Ptr ())
hsConvertFilters optPtr optLen inPtr inLen hasIn filters nFilters = respond $ do
  json <- peekBytes optPtr optLen
  input <- peekInput inPtr inLen hasIn
  let parsed = do
        v0 <- Aeson.eitherDecodeStrict json
        (limit, v1) <- timeLimit v0
        (isUntrusted, v2) <- untrusted Convert v1
        -- untrusted code doesn't read the process's stdin
        when (isUntrusted && isNothing input) $
          Left "untrusted code gives pandoc_convert its input"
        -- (after untrusted, which refuses the code's own cancel token and
        -- panclude roots, and adds the host's)
        (token, v3) <- cancelToken v2
        (hostRoots, v3') <- Panclude.hostRoots isUntrusted v3
        (given, v4) <- citeprocFiles v3'
        (name, v4a) <- inputName v4
        when (isJust name && isNothing input) $
          Left "\"input-name\" names the input given to pandoc_convert, and none is"
        (named, v4') <- Panclude.filterEntries v4a
        v5 <- callbackFilters (fromIntegral nFilters) v4'
        f <- Aeson.parseEither Aeson.parseJSON v5
        opts <- orderedMetadata ["metadata"] json (f defaultOpts)
        when (isJust given && not (optSandbox opts)) $
          Left "\"citeproc-files\" needs pandoc's sandbox (\"sandbox\": true, or \"untrusted\"): without it citeproc reads the files from the disk"
        pure (limit, token, isUntrusted, fromMaybe [] given, name, (hostRoots, named), opts)
  case parsed of
    Left e -> throwIO $ PandocOptionError $ T.pack e
    Right (limit, token, noUserData, given, name, roots, opts) -> do
      cs <- cancelScope token
      limited limit $ cancellable cs $
        convert (withHooks cs given name roots filters (fromIntegral nFilters)) noUserData opts input

-- | The path standing for callback filter @i@: a Lua filter's, so that
-- pandoc hands it to the engine, where 'withCallbacks' catches it.
callbackPath :: Int -> FilePath
callbackPath i = callbackPrefix ++ show i

callbackPrefix :: String
callbackPrefix = "libpandoc:callback/"

-- | Replace each @{"type": "callback", "index": i}@ in the options' filters
-- by a Lua filter with 'callbackPath' @i@.
callbackFilters :: Int -> Aeson.Value -> Either String Aeson.Value
callbackFilters n (Aeson.Object o)
  | Just (Aeson.Array fs) <- KM.lookup "filters" o = do
      fs' <- traverse one fs
      pure $ Aeson.Object $ KM.insert "filters" (Aeson.Array fs') o
  where
    one (Aeson.Object f)
      | KM.lookup "type" f == Just (Aeson.String "callback") =
          case KM.lookup "index" f of
            Just (Aeson.Number x)
              | Just i <- toBoundedInteger x, i >= 0, i < n ->
                  Right $ Aeson.object [ "type" .= ("lua" :: T.Text)
                                       , "path" .= callbackPath i ]
            _ -> Left $ "a callback filter needs an \"index\" below " ++ show n
              ++ " (the number of filters given)"
    one v = Right v
callbackFilters _ v = Right v

-- | The path standing for JSON filter @f@, which 'withHooks' runs.
jsonPrefix :: String
jsonPrefix = "libpandoc:json/"

-- | The path standing for citeproc run in the sandbox ('citeprocSandboxed').
citeprocPath :: FilePath
citeprocPath = "libpandoc:citeproc"

-- | Route JSON filters through the engine, as Lua filters with reserved
-- paths, so that 'withHooks' runs them. (Not @pandoc-citeproc@, which pandoc
-- itself looks for among the JSON filters, to warn that it's deprecated.)
-- The JSON filter @panclude@ (@-F panclude@, @"panclude"@ in the options) is
-- the include step ("LibPandoc.Panclude"), not a program of that name. With
-- the sandbox on, citeproc too, where it stands among the filters.
routeFilters :: Opt -> Opt
routeFilters opts
  | optSandbox opts && CiteprocFilter `elem` optFilters opts =
      withoutCitations routed
  | otherwise = routed
  where
    routed = opts { optFilters = map route (optFilters opts) }
    route (JSONFilter "panclude") = LuaFilter Panclude.entryPath
    route (JSONFilter f)
      | takeBaseName f /= "pandoc-citeproc" = LuaFilter (jsonPrefix ++ f)
    route CiteprocFilter | optSandbox opts = LuaFilter citeprocPath
    route f = f

-- | Citeproc as pandoc runs it, but inside pandoc's pure sandbox, with only
-- the files the caller named in the options, and those given as their
-- contents (@citeproc-files@: 'citeprocFiles'; these win over a file of the
-- same name the options name, which is read from the disk all the same, by
-- pandoc for its own sandbox too): pandoc's @--sandbox@ runs the
-- reader and the writer so, but not citeproc (jgm/pandoc's App.hs), which
-- would otherwise read, or fetch, whatever bibliography, CSL style or
-- abbreviations a document names (in its metadata, or with LaTeX's
-- bibliography commands). Anything else is missing, as a file that
-- doesn't exist is: nothing else is read from the disk, nothing is fetched
-- (a CSL style's parent neither), and the data directory's styles aren't
-- looked in (pandoc's own are). The list is the citeproc part of what
-- pandoc's sandbox gives its reader and writer (@sandbox'@ in
-- Text.Pandoc.App.OutputSettings), so not a @bibliography@ given as
-- metadata (@-M@, a metadata file), as there. As pandoc's 'sandbox', which
-- takes only files to read.
citeprocSandboxed :: (PandocMonad m, MonadIO m)
                  => Opt -> [(FilePath, B.ByteString)] -> Pandoc -> m Pandoc
citeprocSandboxed opts given doc = do
  fromDisk <- liftIO $ foldM addToFileTree mempty files
  now <- getCurrentTime
  let tree = foldr (\(name, text) -> insertInFileTree name (FileInfo now text)) fromDisk given
  sandboxWithFileTree tree (processCitations doc)
  where
    files = maybeToList (optCSL opts) ++ maybeToList (optCitationAbbreviations opts)
              ++ optBibliography opts

-- | pandoc turns the writer's @citations@ extension off when citeproc is
-- among the filters (so that markdown, org and typst write the citations
-- as citeproc rendered them, not their own citation syntax:
-- jgm/pandoc#10662), looking for 'CiteprocFilter' there; routed through
-- the engine, it isn't, so the output format says it instead. Not for PDF
-- output without a format named, whose writer pandoc picks by the PDF
-- engine (typst's would write its own citations).
withoutCitations :: Opt -> Opt
withoutCitations opts = case writerFormat of
  Just (Format.FlavoredFormat name diff)
    -- (a registered format's writer is told of citeproc)
    | isNothing (Formats.routed name)
    , extensionEnabled Ext_citations
        (Format.extsSupported (Format.getExtensionsConfig name)) ->
        opts { optTo = Just $ renderFormat $ Format.FlavoredFormat name diff
                 { Format.extsToEnable = disableExtension Ext_citations (Format.extsToEnable diff)
                 , Format.extsToDisable = enableExtension Ext_citations (Format.extsToDisable diff) } }
  _ -> opts
  where
    -- as pandoc's optToOutputSettings decides it
    writerFormat = case optTo opts of
      Just "pdf" -> Nothing
      Just f -> either (const Nothing) Just (runPure (Format.parseFlavoredFormat f))
      Nothing
        | map toLower (takeExtension (fromMaybe "" (optOutputFile opts))) == ".pdf" -> Nothing
        | otherwise -> Format.formatFromFilePaths (maybeToList (optOutputFile opts))

-- | The engine, answering the reserved paths: the formats the caller
-- registered ("LibPandoc.Formats"), callback filters by calling
-- them (calls they make inherit the cancel tokens @cs@), JSON filters by
-- running them, citeproc in the sandbox (with the files @given@), the
-- include step (with its @roots@: the host's for untrusted options, and
-- those its entries name, 'Panclude.filterEntries'). @stdinFile@: the file
-- holding pandoc_convert's input, which is standard input to the step and
-- to Lua filters, or the file the options say it is (@inName@: 'inputName').
-- @returned@: the file holding the output to be returned, and the
-- output-file the options named for that (none, or @-@). Filters are told
-- neither file: the names the caller knows them by.
withHooks :: [MVar ()] -> [(FilePath, B.ByteString)] -> Maybe FilePath
          -> (Maybe [FilePath], [[FilePath]])
          -> Ptr () -> Int -> Opt -> Maybe FilePath -> Maybe (FilePath, Maybe FilePath)
          -> ScriptingEngine -> ScriptingEngine
withHooks cs given inName (hostRoots, named) filters n opts stdinFile returned engine =
  engine { engineApplyFilter = \env args -> apply (shownTo env) (map told args)
         , engineLoadCustom = load }
  where
    load :: (PandocMonad m, MonadIO m) => FilePath -> m (CustomComponents m)
    load path = maybe (engineLoadCustom engine path) (Formats.custom setup)
                      (Formats.routed (T.pack path))
    setup = Formats.Setup
      { Formats.setupPlain = isNothing (optTemplate opts)
          && null (optIncludeInHeader opts) && null (optIncludeBeforeBody opts)
          && null (optIncludeAfterBody opts)
      , Formats.setupCiteproc = CiteprocFilter `elem` optFilters opts
      , Formats.setupSource = \f -> if Just f == stdinFile then fromMaybe "-" inName else f
      }
    -- the writer's options a filter is told: in the variable "sourcefile",
    -- which pandoc fills from the input files, the input's name in place of
    -- the file holding it. The writer keeps its own (so a template's
    -- $sourcefile$ names that file: README). "outputfile" is set before.
    shownTo env = case stdinFile of
      Nothing -> env
      Just held ->
        let w = envWriterOptions env
            shown t = if t == T.pack held then T.pack (fromMaybe "-" inName) else t
        in env { envWriterOptions = w { writerVariables = fmap shown (writerVariables w) } }
    -- the output format a filter is told: a registered one by its name
    told arg = maybe arg (T.unpack . Formats.shortName) (Formats.routed (T.pack arg))
    apply :: (PandocMonad m, MonadIO m)
          => Environment -> [String] -> FilePath -> Pandoc -> m Pandoc
    apply env args path doc
      | Just i <- stripPrefix callbackPrefix path
      , [(k, "")] <- reads i, k >= 0, k < n, filters /= nullPtr = do
          r <- liftIO $ do
            r <- withCancelScope cs $ runCallback filters k opts env args doc
            -- (cancelled while the callback ran: fail now, not if the
            -- watcher's exception happens to arrive before the end)
            stop <- isCancelled cs
            when stop $ throwIO Cancelled
            pure r
          either (throwError . PandocFilterError (T.pack ("callback " ++ show k)))
                 pure r
      | Just f <- stripPrefix jsonPrefix path = do
          -- as pandoc's expandFilterPath does for JSON filters
          f' <- fromMaybe f <$> findFileWithDataFallback "filters" f
          liftIO (runJSONFilter opts env args f' doc) >>= either throwError pure
      | path == citeprocPath = citeprocSandboxed opts given doc
      | path == Panclude.entryPath = include bare env doc
      | Just i <- stripPrefix Panclude.entryPrefix path
      , [(k, "")] <- reads i, k >= 0, k < length named = include (Just (named !! k)) env doc
      | otherwise = withOutputName (withInputName (engineApplyFilter engine env args path doc))
    -- an entry naming no roots: the main document's directory; for
    -- untrusted options the host's roots, under pandoc's sandbox none
    bare = case hostRoots of
      Just rs -> Just rs
      Nothing | optSandbox opts -> Just []
              | otherwise -> Nothing
    include :: (PandocMonad m, MonadIO m) => Maybe [FilePath] -> Environment -> Pandoc -> m Pandoc
    include roots env = Panclude.panclude Panclude.Config
      { Panclude.cfgRoots = roots
      , Panclude.cfgDocument = case (inName, stdinFile) of
          (Just name, Just f) | (g : _) <- fromMaybe [] (optInputFiles opts), g == f ->
            Panclude.document Nothing (Just [name])
          _ -> Panclude.document stdinFile (optInputFiles opts)
      , Panclude.cfgFormat = inputFormat opts
      , Panclude.cfgRead = \format -> fmap (\f ropts text -> either (const Nothing) Just <$>
          Formats.readText f format ropts [] text) <$> Formats.find format
      , Panclude.cfgReader = envReaderOptions env
      , Panclude.cfgKeepTabs = optPreserveTabs opts
      -- (the host's roots: untrusted options alone have them)
      , Panclude.cfgUntrusted = isJust hostRoots
      }
    -- a Lua filter's PANDOC_STATE.input_files: the input's name, or "-" as
    -- for pandoc's standard input, in place of the file holding it, while the filter runs. (A URL is then also what
    -- the filter's own relative fetches start from, as for an input file
    -- that is one. Untrusted options have no Lua filters.)
    withInputName :: PandocMonad m => m a -> m a
    withInputName run = case stdinFile of
      Nothing -> run
      Just held -> do
        files <- getInputFiles
        setInputFiles [if f == held then fromMaybe "-" inName else f | f <- files]
        run <* setInputFiles files
    -- PANDOC_STATE.output_file likewise: nil for output that is returned, as
    -- for pandoc's standard output ("-" if the options say so)
    withOutputName :: PandocMonad m => m a -> m a
    withOutputName run = case returned of
      Nothing -> run
      Just (held, asked) -> do
        file <- getOutputFile
        when (file == Just held) $ setOutputFile asked
        run <* setOutputFile file

-- | Run a JSON filter as pandoc's own Text.Pandoc.Filter.JSON does (the
-- interpreter by file extension, the same environment), and also tell it
-- the input and output formats, the writer's options, as pandoc tells
-- only Lua filters ("LibPandoc.WriterOptions"), and whether pandoc's
-- sandbox is on (so that what it reads through pandoc is sandboxed too).
runJSONFilter :: Opt -> Environment -> [String] -> FilePath -> Pandoc
              -> IO (Either PandocError Pandoc)
#if defined(wasm32_HOST_ARCH)
-- WASI starts no programs: a filter that is one is the host's to run, as a
-- callback filter (and a wasm filter compiled for WASI is one)
runJSONFilter _ _ _ f _ = pure $ Left $ PandocFilterError (T.pack f)
  "libpandoc.wasm runs no programs: a JSON filter can't run inside it (a host may run it, as a callback filter)"
#else
runJSONFilter opts fenv args f doc = do
  exists <- doesFileExist f
  isExecutable <- if exists
                     then executable <$> getPermissions f
                     else return True
  let (f', args') = if exists
        then case map toLower (takeExtension f) of
               _      | isExecutable -> ("." </> f, args)
               ".py"  -> ("python", f:args)
               ".hs"  -> ("runhaskell", f:args)
               ".pl"  -> ("perl", f:args)
               ".rb"  -> ("ruby", f:args)
               ".php" -> ("php", f:args)
               ".js"  -> ("node", f:args)
               ".r"   -> ("Rscript", f:args)
               _      -> (f, args)
        else (f, args)
      failed = Left . PandocFilterError (T.pack f)
  mbExe <- if exists && isExecutable then pure (Just f') else findExecutable f'
  if isNothing mbExe
    then pure $ failed $ T.pack $ "Could not find executable " <> f'
    else do
      env <- getEnvironment
      let env' = ("PANDOC_VERSION", T.unpack pandocVersionText)
               : ("PANDOC_READER_OPTIONS",
                  UTF8.toStringLazy (Aeson.encode (envReaderOptions fenv)))
               : ("PANDOC_WRITER_OPTIONS",
                  UTF8.toStringLazy (writerOptionsVariable (envWriterOptions fenv)))
               : ("PANDOC_INPUT_FORMAT", T.unpack (inputFormat opts))
               : ("PANDOC_OUTPUT_FORMAT", T.unpack (outputFormat opts))
               : ("PANDOC_SANDBOX", if optSandbox opts then "true" else "false")
               : env
      -- (not the time limit's exception, which ends the filter: pipeProcess
      -- sends it SIGTERM and reaps it)
      r <- trySync $ pipeProcess (Just env') f' args' (Aeson.encode doc)
      pure $ case r of
        Left (e :: SomeException) -> failed (T.pack (show e))
        Right (ExitSuccess, out) -> either (failed . T.pack) Right (decodePandoc out)
        Right (ExitFailure ec, _) ->
          failed ("Filter returned error status " <> T.pack (show ec))
#endif

-- | Call callback filter @k@ on a document, as a JSON filter is run, and
-- also tell it the input and output formats (with extensions), which JSON
-- filters aren't told, and the writer's options.
runCallback :: Ptr () -> Int -> Opt -> Environment -> [String] -> Pandoc
            -> IO (Either T.Text Pandoc)
runCallback filters k opts env args doc = do
  answer <- callBack filters k (BL.toStrict (Aeson.encode doc)) $ Aeson.object
    [ "format" .= listToMaybe args
    , "input-format" .= inputFormat opts
    , "output-format" .= outputFormat opts
    , "reader-options" .= envReaderOptions env
    , "writer-options" .= writerOptionsJSON (envWriterOptions env)
    , "sandbox" .= optSandbox opts ]
  pure $ case decodePandoc . BL.fromStrict <$> answer of
    Left e -> Left e
    Right (Left e) -> Left $ "the filter returned an invalid document: " <> T.pack e
    Right (Right d) -> Right d

hsConvertArgs :: CInt -> Ptr CString -> Ptr CChar -> CSize -> CInt -> IO (Ptr ())
hsConvertArgs argc argv inPtr inLen hasIn =
  hsConvertArgsFilters argc argv inPtr inLen hasIn nullPtr 0

-- | The argv form with callback filters, named in the arguments as the Lua
-- filters @--lua-filter=libpandoc:callback/i@.
hsConvertArgsFilters :: CInt -> Ptr CString -> Ptr CChar -> CSize -> CInt
                     -> Ptr () -> CSize -> IO (Ptr ())
hsConvertArgsFilters argc argv inPtr inLen hasIn filters nFilters = respond $ do
  args <- mapM (GHC.peekCString utf8) =<< peekArray (fromIntegral argc) argv
  input <- peekInput inPtr inLen hasIn
  parsed <- parseOptionsFromArgs options defaultOpts "pandoc" args
  cs <- cancelScope Nothing
  case parsed of
    Right opts -> cancellable cs $
      convert (withHooks cs [] Nothing (Nothing, []) filters (fromIntegral nFilters)) False opts input
    Left (OptError e) -> throwIO e
    Left info -> throwIO $ PandocOptionError $
      "informational option (" <> T.pack (takeWhile (/= ' ') (show info)) <>
      ") is not supported by pandoc_convert_args; use pandoc_query"

-- | Read many texts, each on its own, in parallel (@pandoc_read_many@).
hsReadMany :: Ptr CChar -> CSize -> IO (Ptr ())
hsReadMany ptr len = respond $ do
  json <- peekBytes ptr len
  let parsed = do
        v <- Aeson.eitherDecodeStrict json
        (optsV, o) <- flip Aeson.parseEither v $ Aeson.withObject "read_many request" $ \o ->
          (\opts -> (fromMaybe (Aeson.object []) opts, o)) <$> o Aeson..:? "options"
        (limit, optsV1) <- timeLimit optsV
        (token, optsV') <- cancelToken . snd =<< untrusted ReadMany optsV1
        (f, inputs) <- flip Aeson.parseEither optsV' $ \_ ->
          (,) <$> Aeson.parseJSON optsV' <*> o Aeson..: "inputs"
        opts <- orderedMetadata ["options", "metadata"] json (f defaultOpts)
        pure (limit, token, opts, inputs)
  case parsed of
    Left e -> throwIO $ PandocOptionError $ T.pack e
    Right (limit, token, opts, inputs) -> do
      cs <- cancelScope token
      deadline <- traverse (\s -> (,) s . (+ s) <$> getMonotonicTime) limit
      (out, logs) <- readMany cs deadline opts inputs
      pure $ Result (B.concat ("[" : intersperse "," out ++ ["]"])) Nothing
                    (BL.toStrict (encodeLogMessages logs))

-- | The reader and its options, as 'convertWithOpts' sets them up for a
-- fragment (not standalone), then every input read with them in its own
-- thread, which also encodes the result (so that all of the work, reading
-- being lazy, happens in parallel). A failure is that input's result, as an
-- error object. pandoc's messages, as a conversion's, are returned (the
-- setup's, then each input's in order) rather than printed. With a time
-- limit (its seconds, and the deadline it makes), the call ends by the
-- deadline: the setup past it fails the call, an input not read by then
-- is a "Timeout" in its place. Cancelled (@cs@: 'cancellable'), the setup
-- and every reader stop, and the call fails with 'Cancelled' once they
-- have.
readMany :: [MVar ()] -> Maybe (Double, Double) -> Opt -> [T.Text]
         -> IO ([B.ByteString], [LogMessage])
readMany cs deadline opts inputs = do
  -- one text needs no threads (a filter's read_as)
  when (length inputs > 1) hsExpandThreads
  setup <- untilDeadline $ whileNotCancelled cs $ runIO $ do
    prepare
    let format = fromMaybe "markdown" (optFrom opts)
    -- a format the caller registered, which reads no file, else pandoc's
    ours <- liftIO (Formats.find format)
    flvrd <- maybe (Format.parseFlavoredFormat (Formats.pandocs format))
                   (const (pure (Format.FlavoredFormat format mempty))) ours
    (reader, exts) <- maybe (getReader flvrd) (\f -> pure (registered f format, mempty)) ours
    abbrevs <- readAbbreviations (optAbbreviations opts)
    setupLog <- getLog
    -- as Text.Pandoc.App.Input prepares a text input
    let spaces | optPreserveTabs opts
                 || Format.formatName flvrd `elem` ["t2t", "man", "tsv"] = 0
               | otherwise = optTabStop opts
        prepared = tabFilter spaces . T.filter (/= '\r')
    pure (setupLog, optSandbox opts && isNothing ours, flvrd, reader, prepared, def
      { readerColumns = optColumns opts
      , readerTabStop = optTabStop opts
      , readerIndentedCodeClasses = optIndentedCodeClasses opts
      , readerDefaultImageExtension = optDefaultImageExtension opts
      , readerTrackChanges = optTrackChanges opts
      , readerAbbreviations = abbrevs
      , readerExtensions = exts
      , readerStripComments = optStripComments opts
      , readerTypstInputs = optTypstInputs opts
      })
  (setupLog, sandboxed, flvrd, reader, prepared, ropts) <-
    either throwIO pure =<< maybe (throwIO (TimeLimitExceeded seconds)) pure setup
  -- with "sandbox", as pandoc's --sandbox: a reader reads no file (LaTeX's
  -- \input, RST's include, ...), for texts that aren't trusted
  let readOne t
        | sandboxed = sandbox [] $ do
            (r, _) <- getReader flvrd
            readWith r ropts (prepared t)
        | otherwise = readWith reader ropts (prepared t)
      -- the document or the error, encoded here, and the messages (also
      -- those logged before an error)
      readEncoded t = do
        (r, logs) <- either throwIO pure <=< runIO $ do
          prepare
          r <- (Right <$> readOne t) `catchError` (pure . Left)
          (,) r <$> getLog
        out <- evaluate $ BL.toStrict $ either (Aeson.encode . errorValue) Aeson.encode r
        pure (out, logs)
      -- whatever happens in the thread, its MVar gets an answer
      answer stop v = putMVar v <=< \case
        Right x -> pure x
        Left e -> do
          when (isJust (fromException e :: Maybe Cancelled)) $ writeIORef stop True
          out <- tryAll (evaluate (BL.toStrict (Aeson.encode (errorValue (toPandocError e)))))
          pure (either (const failed) id out, [])
      failed = "{\"error\":{\"kind\":\"Exception\",\"message\":\"(a message that failed)\"}}"
  -- (whether a reader was stopped by a cancel)
  stopped <- newIORef False
  vars <- mapM (\t -> do
                  v <- newEmptyMVar
                  _ <- forkFinally (untilDeadline (whileNotCancelled cs (readEncoded t)))
                                   (answer stopped v . fmap (fromMaybe timedOut))
                  pure v) inputs
  (out, logs) <- unzip <$> mapM takeMVar vars
  cancelled <- readIORef stopped
  when cancelled $ throwIO Cancelled
  pure (out, setupLog ++ concat logs)
  where
    -- the action, if it ends before the deadline
    untilDeadline :: IO a -> IO (Maybe a)
    untilDeadline act = case deadline of
      Nothing -> Just <$> act
      Just (_, end) -> do
        now <- getMonotonicTime
        if now >= end then pure Nothing else within (end - now) act
    timedOut = ( BL.toStrict $ Aeson.encode $ Aeson.object [ "error" .= Aeson.object
                   [ "kind" .= ("Timeout" :: T.Text)
                   , "message" .= timeLimitMessage "reading" seconds ] ]
               , [] )
    seconds = maybe 0 fst deadline
    prepare :: PandocIO ()
    prepare = do
      -- messages are returned in the log rather than printed on stderr
      setVerbosity ERROR
      setUserDataDir (optDataDir opts)
      setResourcePath (optResourcePath opts)
    registered :: Formats.Format -> T.Text -> Reader PandocIO
    registered f format = TextReader $ \ro t ->
      either (throwError . PandocFormatError format) pure
        =<< liftIO (Formats.readText f format ro [] (sourcesToText (toSources t)))
    readWith :: PandocMonad m => Reader m -> ReaderOptions -> T.Text -> m Pandoc
    readWith (TextReader r) ro t = r ro t
    readWith (ByteStringReader r) ro t = r ro (BL.fromStrict (TE.encodeUtf8 t))
    toPandocError :: SomeException -> PandocError
    toPandocError e = fromMaybe (PandocSomeError (T.pack (message e))) (fromException e)
    errorValue :: PandocError -> Aeson.Value
    errorValue e = Aeson.object
      [ "error" .= Aeson.object [ "kind" .= conNameOf e, "message" .= renderError e ] ]

-- | As pandoc's own (Text.Pandoc.App), which isn't exported.
readAbbreviations :: PandocMonad m => Maybe FilePath -> m (Set.Set T.Text)
readAbbreviations mbfilepath =
  Set.fromList . filter (not . T.null) . T.lines . TE.decodeUtf8With TE.lenientDecode <$>
    maybe (readDataFile "abbreviations") readFileStrict mbfilepath

hsQuery :: Ptr CChar -> CSize -> IO (Ptr ())
hsQuery ptr len = respond $ do
  json <- peekBytes ptr len
  out <- case Aeson.decodeStrict json of
    Just (Aeson.Object o)
      | Left e <- untrustedQuery o -> throwIO $ PandocOptionError $ T.pack e
      | KM.lookup "query" o == Just (Aeson.String "parse-args") -> parseArgsQuery o
      | KM.lookup "query" o == Just (Aeson.String "num-threads") ->
          BL.toStrict . Aeson.encode <$> numThreads
    _ -> query json
  pure $ Result out Nothing "[]"

-- | @pandoc_set_num_threads@: the number of capabilities the runtime grows
-- to (at least 1, at most one per processor: 'withinProcessors'), until it
-- has grown ('hsExpandThreads'); returns that number. Once it has grown,
-- nothing: returns the number in effect. Changing the number of
-- capabilities while conversions run hangs GHC's runtime now and then (a
-- thread stuck in 'setNumCapabilities', the others waiting for a
-- capability: 6 of 44,000 stress runs); the one growth never hung (0 of
-- 168,000). (The @<<loop>>@ the threads test met in CI is another bug,
-- which the growth doesn't change: several first conversions at once in
-- a fresh process.) dev/libpandoc-review and its sequel in the project.
hsSetNumThreads :: CInt -> IO CInt
hsSetNumThreads n = handleAll (const (pure 0)) $ withMVar capabilitiesLock $ \() -> do
  expanded <- readIORef threadsExpanded
  fromIntegral <$> if expanded then numThreads else do
    n' <- withinProcessors (fromIntegral n)
    writeIORef threadsSet (Just n')
    pure n'

-- | The runtime starts with one capability; the others come, once, when
-- first used in parallel: by 'readMany' with more than one text, or a
-- second caller while one call runs (not a call from inside it, by a
-- filter). The number is then fixed: 'numThreads' answers it from now on.
hsExpandThreads :: IO ()
hsExpandThreads = handleAll (const (pure ())) $ withMVar capabilitiesLock $ \() -> do
  done <- readIORef threadsExpanded
  unless done $ do
    n <- numThreads
    writeIORef threadsSet (Just n)
    writeIORef threadsExpanded True
    -- (not in the non-threaded runtime, which has one: wasm)
    when rtsSupportsBoundThreads $ setNumCapabilities n

-- | Held around the whole of 'hsSetNumThreads' and 'hsExpandThreads', so
-- that the number is set either before the growth, which uses it, or after
-- it, when it changes nothing. (It also kept two calls of GHC's
-- 'setNumCapabilities' apart, when the number could change at any time:
-- it reads the number of capabilities before it takes its own lock, so a
-- call made while another adds capabilities releases too few of them, and
-- the runtime hangs or crashes: GHC 9.10.3, and its master in 2026-11;
-- UPSTREAM.md in the project.) Neither body calls back into the host or
-- takes the lock again.
capabilitiesLock :: MVar ()
capabilitiesLock = unsafePerformIO (newMVar ())
{-# NOINLINE capabilitiesLock #-}

-- | The number of capabilities: as set (or fixed by the growth), else
-- @LIBPANDOC_NUM_THREADS@, else one per processor this process may use.
-- The only number 'setNumCapabilities' is given (besides the runtime's
-- first, 1).
numThreads :: IO Int
numThreads = readIORef threadsSet >>= \case
  Just n -> pure n
  Nothing -> do
    env <- lookupEnv "LIBPANDOC_NUM_THREADS"
    case reads <$> env of
      Just [(n, "")] | n > 0 -> withinProcessors n
      _ -> withinProcessors maxBound

-- | At least 1, at most the number of processors this process may use (its
-- CPU affinity, as GHC counts them). More capabilities than processors
-- help nobody, and changed while conversions ran they crashed GHC's
-- parallel garbage collector with @-qi1@ (GHC 9.10.3; UPSTREAM.md in the
-- project).
withinProcessors :: Int -> IO Int
withinProcessors n = do
  processors <- getNumProcessors
  pure (max 1 (min (max 1 processors) n))

threadsSet :: IORef (Maybe Int)
threadsSet = unsafePerformIO (newIORef Nothing)
{-# NOINLINE threadsSet #-}

threadsExpanded :: IORef Bool
threadsExpanded = unsafePerformIO (newIORef False)
{-# NOINLINE threadsExpanded #-}

-- | @{"query": "parse-args", "args": [...]}@: what pandoc makes of these
-- command-line arguments (defaults files included): the filters it would
-- run, or that they ask for information (@--version@, @--list-*@, ...).
parseArgsQuery :: Aeson.Object -> IO B.ByteString
parseArgsQuery o = do
  args <- case KM.lookup "args" o of
    Just v | Aeson.Success xs <- Aeson.fromJSON v -> pure (xs :: [String])
    _ -> throwIO $ PandocOptionError "parse-args needs \"args\", a list of strings"
  case subcommand args of
    Just sub -> pure $ BL.toStrict $ Aeson.encode $ Aeson.object [ "subcommand" .= sub ]
    Nothing -> parseArgs args

parseArgs :: [String] -> IO B.ByteString
parseArgs args = do
  parsed <- parseOptionsFromArgs options defaultOpts "pandoc" args
  case parsed of
    Right opts -> pure $ BL.toStrict $ Aeson.encode $
      Aeson.object [ "filters" .= optFilters opts, "sandbox" .= optSandbox opts ]
    Left (OptError e) -> throwIO e
    Left info -> pure $ BL.toStrict $ Aeson.encode $
      Aeson.object [ "informational" .= takeWhile (/= ' ') (show info) ]

-- | @pandoc_main@: the pandoc command, in this process. As pandoc-cli's
-- main (parseOptionsFromArgs, then handleOptInfo or convertWithOpts, errors
-- through handleError), with its exit as the returned status rather than
-- the process's. @filters@ (JSON), if given, replaces the filters found in
-- the arguments, and may name callback filters. Nothing escapes it: an
-- exception escaping a foreign export goes to GHC's top-level handler,
-- which ends the process.
hsMain :: CInt -> Ptr CString -> Ptr CChar -> CSize -> Ptr () -> CSize -> IO CInt
hsMain argc argv fPtr fLen filters nFilters = handleAll (const (pure 1)) $ do
  progName <- newIORef "pandoc"
  r <- try $ do
    enc <- argvEncoding
    (prg, args) <- do
      all' <- mapM (GHC.peekCString enc) =<< peekArray (fromIntegral argc) argv
      pure $ case all' of
        p : as -> (p, as)
        [] -> ("pandoc", [])
    writeIORef progName prg
    mainWith prg args
  -- what pandoc wrote, as GHC's top-level handler flushes it at the end
  flushed <- try (hFlush stdout)
  _ <- tryAll (hFlush stderr)
  case r >> flushed of
    Right () -> pure 0
    Left (e :: SomeException)
      | Just ExitSuccess <- fromException e -> pure 0
      | Just (ExitFailure c) <- fromException e -> pure (fromIntegral c)
        -- standard output's reader went away: as the command, which GHC's
        -- top-level handler ends with status 0, silently
      | Just io <- fromException e, isResourceVanishedError io
      , ioeGetHandle io == Just stdout -> pure 0
      | otherwise -> do
          -- as GHC's top-level handler reports it for pandoc
          prg <- readIORef progName
          _ <- tryAll $ do
            hPutStrLn stderr (takeBaseName prg ++ ": " ++ message e)
            hFlush stderr
          pure 1
  where
    mainWith prg args = do
      (override, named) <- if fPtr == nullPtr then pure (Nothing, []) else do
        json <- peekBytes fPtr fLen
        let parsed = do
              v <- Aeson.eitherDecodeStrict json
              (named, entries) <- Panclude.filterEntries (Aeson.object ["filters" .= (v :: Aeson.Value)])
              wrapped <- callbackFilters (fromIntegral nFilters) entries
              case wrapped of
                Aeson.Object o | Just fs <- KM.lookup "filters" o ->
                  (\x -> (Just x, named)) <$> Aeson.parseEither Aeson.parseJSON fs
                _ -> Left "filters: expected a list"
        either (throwIO . PandocOptionError . T.pack) pure parsed
      E.handle (handleError . Left) $ case (takeBaseName prg, subcommand args) of
        ("pandoc-lua", _) -> runLuaInterpreter prg args
        (_, Just "lua") -> runLuaInterpreter (prg ++ " lua") (drop 1 args)
        (_, Just _) -> do
          hPutStrLn stderr $ "Server mode unsupported.\n" <>
                             "libpandoc runs pandoc in process; run pandoc server for a server."
          E.throwIO (ExitFailure 4)
        _ -> do
          engine <- getEngine
          res <- parseOptionsFromArgs options defaultOpts prg args
          case res of
            -- as pandoc-cli's, which says what it was built with
            Left VersionInfo -> versionInfo features (Just (T.unpack (engineName engine))) ""
            -- (--help names the program by the process's name: here argv[0],
            -- set for the process while it prints; only --help reads it)
            Left Help -> withProgName prg (handleOptInfo engine Help)
            Left info -> handleOptInfo engine info
            Right opts0 -> do
              let opts = maybe opts0 (\fs -> opts0 { optFilters = fs }) override
              -- (a call from a callback filter: cancelled with its conversion)
              cs <- cancelScope Nothing
              whileNotCancelled cs $
                convertWithOpts (withHooks cs [] Nothing (Nothing, named) filters (fromIntegral nFilters)
                                           opts Nothing Nothing engine)
                  . routeFilters =<< Formats.route opts
    -- pandoc-cli's, for what pandoc_main does: no server, pandoc lua but
    -- in the wasm build
    features =
#if defined(wasm32_HOST_ARCH)
      ["-server", "-lua"]
#else
      ["-server", "+lua"]
#endif

-- | The encoding of pandoc_main's arguments: as the command's getArgs, the
-- file system's, which gives bytes that aren't text back unchanged when
-- used as a path (a file named in Latin-1 on Linux). On Windows, where the
-- command reads its arguments as UTF-16, the header's UTF-8.
argvEncoding :: IO TextEncoding
#if defined(mingw32_HOST_OS)
argvEncoding = pure utf8
#else
argvEncoding = getFileSystemEncoding
#endif

-- | pandoc's subcommands: @lua@ and @server@, as the first argument.
subcommand :: [String] -> Maybe String
subcommand (a : _) | a `elem` ["lua", "server"] = Just a
subcommand _ = Nothing

-- | @pandoc lua@: pandoc as a Lua interpreter, compatible with @lua@. From
-- pandoc-cli's PandocCLI.Lua (GPL-2.0-or-later, © 2022-2024 Albert
-- Krewinkel), which is in no library. The REPL's history goes to
-- @PANDOC_REPL_HISTORY@, else to a temporary file.
runLuaInterpreter :: String -> [String] -> IO ()
#if defined(wasm32_HOST_ARCH)
-- no REPL in the wasm build (hslua-cli isn't built for it), as in pandoc.wasm
runLuaInterpreter progName _ = do
  hPutStrLn stderr $ progName <> ": the Lua interpreter is not in libpandoc.wasm"
  E.throwIO (ExitFailure 4)
#else
runLuaInterpreter progName args = do
  mbhistfile <- lookupEnv "PANDOC_REPL_HISTORY"
  case mbhistfile of
    Just histfile -> runWithHistory histfile
    Nothing -> withSystemTempFile "pandoc-hist" $ \fp handle -> do
      hClose handle
      runWithHistory fp
  where
    runWithHistory histfile =
      runStandalone Settings
        { settingsVersionInfo =
            "\nEmbedded in pandoc " <> pandocVersionText <>
            "  Copyright (C) 2006-2024 John MacFarlane"
        , settingsRunner = runner
        , settingsHistory = Just histfile
        } progName args
    runner envBehavior =
      let runLua' = case envBehavior of
                      IgnoreEnvVars  -> runLuaNoEnv
                      ConsultEnvVars -> runLua
      in handleError <=< runIOorExplode . runLua'
#endif

peekBytes :: Ptr CChar -> CSize -> IO B.ByteString
peekBytes ptr len = B.packCStringLen (ptr, fromIntegral len)

peekInput :: Ptr CChar -> CSize -> CInt -> IO (Maybe B.ByteString)
peekInput ptr len has
  | has == 0  = pure Nothing
  | otherwise = Just <$> peekBytes ptr len

-- | The input format pandoc reads with these options, as 'convertWithOpts'
-- decides it: @from@, else from the input files' names, else markdown.
inputFormat :: Opt -> T.Text
inputFormat opts = maybe deduced Formats.pandocs (optFrom opts)
  where
    deduced = maybe "markdown" renderFormat $ Format.formatFromFilePaths $
      fromMaybe ["-"] (optInputFiles opts)

-- | The output format: @to@, else from the output file's name, else html.
outputFormat :: Opt -> T.Text
outputFormat opts = maybe deduced Formats.pandocs (optTo opts)
  where
    deduced = maybe "html" renderFormat $ Format.formatFromFilePaths $
      maybe [] pure (optOutputFile opts)

renderFormat :: Format.FlavoredFormat -> T.Text
renderFormat (Format.FlavoredFormat name diff) =
  name <> exts "+" (Format.extsToEnable diff) <> exts "-" (Format.extsToDisable diff)
  where
    exts sign = T.concat . map ((sign <>) . showExtension) . extensionsToList

-- | Run a conversion as the pandoc CLI would, but with @input@ (if given) as
-- stdin and stdout captured, filters routed through the engine
-- ('routeFilters'), and the Lua engine adapted by @engineWith@ (told the
-- file that holds the input given, which is standard input, and the one for
-- the output to return). With
-- @noUserData@ (untrusted options), the user data directory is an empty
-- one: templates and their partials, abbreviations, reference documents,
-- translations, CSL styles come from pandoc's own data. (Not those in
-- @PANDOC_DATA_DIRS@'s directories that pandoc reads before its sandbox,
-- through the process's environment: the template, its partials,
-- dzslides' template, the abbreviations. Only the environment says where
-- they are, which other threads read: the header.)
convert :: (Opt -> Maybe FilePath -> Maybe (FilePath, Maybe FilePath)
            -> ScriptingEngine -> ScriptingEngine)
        -> Bool -> Opt -> Maybe B.ByteString -> IO Result
convert engineWith noUserData opts input = withTempDirectory $ \tmp -> do
  let stdinFile = tmp </> "stdin"
      -- an extension, so that zip output (chunkedhtml) is written as bytes
      -- rather than extracted into a directory, as for stdout
      stdoutFile = tmp </> "stdout.out"
      logFile = maybe (tmp </> "log.json") id (optLogFile opts)
      -- no input files are standard input, as for pandoc
      fromStdin = case optInputFiles opts of
                    Just fs | not (null fs) -> fs == ["-"]
                    _ -> True
      toStdout = maybe True (== "-") (optOutputFile opts)
      noData = tmp </> "data"
  when noUserData $ createDirectory noData
  inputFiles <- case input of
    Nothing -> pure (optInputFiles opts)
    Just bytes -> do
      files <- case optInputFiles opts of
        Just fs | not (null fs) ->
          if "-" `elem` fs then pure (map (\f -> if f == "-" then stdinFile else f) fs)
          else throwIO $ PandocOptionError
            "input is given, but the input files don't name it: add \"-\" to them, or give no input"
        _ -> pure [stdinFile]
      B.writeFile stdinFile bytes
      pure (Just files)
  let opts' = opts
        { optInputFiles = inputFiles
        , optOutputFile = if toStdout then Just stdoutFile else optOutputFile opts
          -- or pandoc would name that file in the variable
        , optVariables = (if toStdout then defField "outputfile" ("-" :: T.Text) else id)
            (optVariables opts)
        , optDataDir = if noUserData then Just noData else optDataDir opts
        , optLogFile = Just logFile
          -- messages are returned in the log rather than printed on stderr
        , optVerbosity = ERROR
          -- captured output is an in-memory string: \n, as in Python or
          -- C text, rather than the platform's line ending; files keep
          -- pandoc's default (native)
        , optEol = case optEol opts of
            Native | toStdout -> LF
            e -> e
          -- the formats pandoc assumes for stdin and stdout, which it
          -- can't deduce from the temporary files' names
        , optFrom = case optFrom opts of
            Nothing | fromStdin && input /= Nothing -> Just "markdown"
            f -> f
        , optTo = case optTo opts of
            Nothing | toStdout -> Just "html"
            t -> t
        }
  let returned = if toStdout then Just (stdoutFile, optOutputFile opts) else Nothing
  engine <- engineWith opts' (stdinFile <$ input) returned <$> getEngine
  done <- trySync (convertWithOpts engine . routeFilters =<< Formats.route opts')
  -- the log, also of a conversion that failed after writing it (as
  -- --fail-if-warnings does, its warnings being the reason); but not the
  -- caller's own log file then, which may be an earlier conversion's
  logged <- doesFileExist logFile
  let fresh = either (const (isNothing (optLogFile opts))) (const True) done
  logRead <- if logged && fresh then B.readFile logFile else pure "[]"
  -- (not JSON when the options name the same file for the log and the
  -- output, which pandoc writes last)
  let logJson = if isJust (Aeson.decodeStrict logRead :: Maybe [Aeson.Value]) then logRead else "[]"
  case done of
    Left (e :: SomeException) -> pure $ Result B.empty (Just (describe e)) logJson
    Right () -> do
      out <- if toStdout then B.readFile stdoutFile else pure B.empty
      pure $ Result out Nothing logJson

-- | A call's temporary directory (in TMPDIR, as temporary's
-- 'System.IO.Temp.withSystemTempDirectory' makes it), removed afterwards
-- with all it holds, also when the call fails or is stopped. Failing to
-- remove it fails the call, so that a document left behind is said, not
-- kept quietly ("Exception", naming the directory).
withTempDirectory :: (FilePath -> IO a) -> IO a
withTempDirectory = bracket
  (getCanonicalTemporaryDirectory >>= (`createTempDirectory` "libpandoc"))
  (\dir -> modifyIOError (`ioeSetLocation` ("removing the call's temporary directory " ++ dir))
                         (removeTree dir))

-- | Remove a directory and what is in it (a symbolic link, not what it
-- points to). Not the directory package's 'removeDirectoryRecursive' (which
-- temporary uses, ignoring its failure): under WASI it fails before removing
-- anything, as it @dup@s the directory's descriptor and WASI has no @dup@
-- (directory 1.3.10, unix 2.8.8), so libpandoc.wasm kept every call's
-- files.
removeTree :: FilePath -> IO ()
removeTree dir = do
  names <- listDirectory dir
  forM_ names $ \name -> do
    let p = dir </> name
    link <- pathIsSymbolicLink p
    isDir <- if link then pure False else doesDirectoryExist p
    if isDir then removeTree p else removeFile p
  removeDirectory dir

-- | Run an action and hand the result to C, turning any exception into an
-- error result: nothing may escape into the host process, as GHC's
-- top-level handler, which every foreign export runs under, would end it.
-- So the whole result is evaluated here (a lazy part of it, or of an
-- error's message, may throw too); NULL only if memory runs out.
respond :: IO Result -> IO (Ptr ())
respond act = handleAll (const (pure nullPtr)) $ do
  r <- try (forced =<< act)
  res <- case r of
    Right res -> pure res
    Left e -> do
      d <- try (forcedPair (describe e))
      pure $ Result B.empty
        (Just (either (\(_ :: SomeException) -> ("Exception", "(a message that failed)")) id d)) "[]"
  newResult res
  where
    forced (Result o e l) = Result <$> evaluate o <*> traverse forcedPair e <*> evaluate l
    forcedPair (k, m) = (,) <$> evaluate k <*> evaluate m

describe :: SomeException -> (B.ByteString, B.ByteString)
describe e = case fromException e of
  Just (pe :: PandocError) ->
    (B8.pack (conNameOf pe), TE.encodeUtf8 (renderError pe))
  Nothing
    | Just (TimeLimitExceeded s) <- fromException e ->
        ("Timeout", TE.encodeUtf8 (timeLimitMessage "the call" s))
    | Just Cancelled <- fromException e -> ("Cancelled", B8.pack (show Cancelled))
    | otherwise -> ("Exception", TE.encodeUtf8 (T.pack (message e)))

-- | A call's time limit (libpandoc's option @"timeout"@, not pandoc's): its
-- seconds (0 or absent: none), and the options without it.
timeLimit :: Aeson.Value -> Either String (Maybe Double, Aeson.Value)
timeLimit (Aeson.Object o) = case KM.lookup "timeout" o of
  Nothing -> Right (Nothing, Aeson.Object o)
  Just (Aeson.Number x)
    | x == 0 -> Right (Nothing, rest)
    | x > 0 -> Right (Just (toRealFloat x), rest)
  Just v -> Left ("\"timeout\" is a number of seconds, 0 or more (0: none), not "
                  <> UTF8.toStringLazy (Aeson.encode v))
  where rest = Aeson.Object (KM.delete "timeout" o)
timeLimit v = Right (Nothing, v)

-- | A call that ran past its time limit.
newtype TimeLimitExceeded = TimeLimitExceeded Double
  deriving Show
instance Exception TimeLimitExceeded

timeLimitMessage :: T.Text -> Double -> T.Text
timeLimitMessage what s = what <> " took longer than its time limit (\"timeout\": "
  <> T.pack (formatScientific Fixed Nothing (fromFloatDigits s)) <> " s)"

-- | A call under its time limit, if any: past it, the call is stopped and
-- fails with 'TimeLimitExceeded' (its temporary files removed, a JSON
-- filter it runs terminated). Also a call that failed once its time was up:
-- pandoc's code or a library may have caught the exception, and made an
-- error of its own of it.
limited :: Maybe Double -> IO Result -> IO Result
limited Nothing act = act
limited (Just s) act = do
  start <- getMonotonicTime
  r <- within s act
  end <- getMonotonicTime
  case r of
    Just res | isNothing (resultError res) || end - start < s -> pure res
    _ -> throwIO (TimeLimitExceeded s)

-- | System.Timeout's 'System.Timeout.timeout' (as in base 4.6, before its
-- event manager variant), but holding the thread it stops only by a weak
-- reference: a thread that nothing else can wake (a deadlock; GHC 9.10's
-- lost wakeup, cbits/libpandoc.c) is then still found unreachable by the
-- garbage collector and fails at once (BlockedIndefinitely..., NonTermination),
-- rather than waiting for the limit. Not in a foreign call (a callback
-- filter, Lua): the exception arrives when the call returns.
within :: Double -> IO a -> IO (Maybe a)
within s act = do
  me <- mkWeakThreadId =<< myThreadId
  u <- newUnique
  let micros | s * 1e6 >= fromIntegral (maxBound :: Int) = maxBound
             | otherwise = max 1 (ceiling (s * 1e6))
      stop = deRefWeak me >>= mapM_ (`throwTo` TimeUp u)
  E.handleJust (\(TimeUp u') -> if u == u' then Just () else Nothing) (\() -> pure Nothing) $
    bracket (forkIOWithUnmask $ \unmask -> unmask (threadDelay micros >> stop))
            (E.uninterruptibleMask_ . killThread)
            (\_ -> Just <$> act)

-- | The exception 'within' stops a thread with: asynchronous, so that
-- 'trySync' doesn't take it for the conversion's own failure.
newtype TimeUp = TimeUp Unique
instance Show TimeUp where show _ = "<<time limit>>"
instance Exception TimeUp where
  toException = asyncExceptionToException
  fromException = asyncExceptionFromException

-- | Cancel tokens (@pandoc_cancel_token_new@): the last number given, and
-- the tokens not freed, each an MVar that is full once it is cancelled.
-- Numbers are never reused, so a stale one names no token.
cancelTokens :: IORef (Int64, Map.Map Int64 (MVar ()))
cancelTokens = unsafePerformIO (newIORef (0, Map.empty))
{-# NOINLINE cancelTokens #-}

hsCancelTokenNew :: IO Int64
hsCancelTokenNew = handleAll (const (pure 0)) $ do
  v <- newEmptyMVar
  atomicModifyIORef' cancelTokens $ \(n, m) ->
    let m' = Map.insert (n + 1) v m in m' `seq` ((n + 1, m'), n + 1)

-- | Cancel a token: 0, or -1 if there is no such token. Nothing but a
-- 'tryPutMVar', which wakes the watchers of the calls using it
-- ('whileNotCancelled').
hsCancel :: Int64 -> IO CInt
hsCancel k = handleAll (const (pure (-1))) $ do
  t <- Map.lookup k . snd <$> readIORef cancelTokens
  case t of
    Nothing -> pure (-1)
    Just v -> 0 <$ tryPutMVar v ()

hsCancelTokenFree :: Int64 -> IO ()
hsCancelTokenFree k = handleAll (const (pure ())) $
  atomicModifyIORef' cancelTokens $ \(n, m) -> let m' = Map.delete k m in m' `seq` ((n, m'), ())

-- | libpandoc's option @"cancel-token"@ (a number from
-- @pandoc_cancel_token_new@), and the options without it.
cancelToken :: Aeson.Value -> Either String (Maybe Int64, Aeson.Value)
cancelToken (Aeson.Object o) = case KM.lookup "cancel-token" o of
  Nothing -> Right (Nothing, Aeson.Object o)
  Just (Aeson.Number x) | Just k <- toBoundedInteger x, k > 0 ->
    Right (Just k, Aeson.Object (KM.delete "cancel-token" o))
  Just v -> Left ("\"cancel-token\" is a token from pandoc_cancel_token_new, not "
                  <> UTF8.toStringLazy (Aeson.encode v))
cancelToken v = Right (Nothing, v)

-- | libpandoc's option @"citeproc-files"@ (@pandoc_convert@): files for
-- citeproc given as their contents, @{"name": "text"}@, which
-- 'citeprocSandboxed' puts among the files it may read; and the options
-- without it. Nothing is read from the disk for them, and no name is
-- checked: they are text in memory.
citeprocFiles :: Aeson.Value -> Either String (Maybe [(FilePath, B.ByteString)], Aeson.Value)
citeprocFiles (Aeson.Object o) = case KM.lookup "citeproc-files" o of
  Nothing -> Right (Nothing, Aeson.Object o)
  Just (Aeson.Object fs) -> do
    given <- traverse file (KM.toList fs)
    Right (Just given, Aeson.Object (KM.delete "citeproc-files" o))
  Just v -> Left ("\"citeproc-files\" is an object of file names and their text, not "
                  <> UTF8.toStringLazy (Aeson.encode v))
  where
    file (k, Aeson.String text) = Right (T.unpack (K.toText k), TE.encodeUtf8 text)
    file (k, _) = Left ("\"citeproc-files\": the contents of " <> show (K.toText k) <> " are not text")
citeprocFiles v = Right (Nothing, v)

-- | libpandoc's option @"input-name"@ (@pandoc_convert@): the file the
-- input given stands for, and the options without it. Nothing is read by
-- that name.
inputName :: Aeson.Value -> Either String (Maybe FilePath, Aeson.Value)
inputName (Aeson.Object o) = case KM.lookup "input-name" o of
  Nothing -> Right (Nothing, Aeson.Object o)
  Just (Aeson.String name) | not (T.null name) ->
    Right (Just (T.unpack name), Aeson.Object (KM.delete "input-name" o))
  Just v -> Left ("\"input-name\" is a file's name, not " <> UTF8.toStringLazy (Aeson.encode v))
inputName v = Right (Nothing, v)

-- | The tokens a call stops for: its own, and those of the calls it runs
-- inside (it was made by a callback filter of theirs, on its thread). An
-- unknown token (freed, or never made) is the caller's mistake: an error,
-- rather than a call that can't be cancelled.
cancelScope :: Maybe Int64 -> IO [MVar ()]
cancelScope token = do
  own <- case token of
    Nothing -> pure []
    Just k -> Map.lookup k . snd <$> readIORef cancelTokens >>= \case
      Just v -> pure [v]
      Nothing -> throwIO $ PandocOptionError $ "\"cancel-token\": " <> T.pack (show k)
        <> " is no token (freed, or not from pandoc_cancel_token_new)"
  p <- getCancelScope
  inherited <- if p == nullPtr then pure [] else deRefStablePtr (castPtrToStablePtr p)
  pure (own ++ inherited)

-- | Run a callback with @cs@ as the tokens that calls it makes on its thread
-- inherit (the C side keeps them per thread, as a StablePtr).
withCancelScope :: [MVar ()] -> IO a -> IO a
withCancelScope [] act = act
withCancelScope cs act = bracket
  (do old <- getCancelScope
      sp <- newStablePtr cs
      setCancelScope (castStablePtrToPtr sp)
      pure (old, sp))
  (\(old, sp) -> setCancelScope old >> freeStablePtr sp)
  (const act)

isCancelled :: [MVar ()] -> IO Bool
isCancelled = fmap or . mapM (fmap not . isEmptyMVar)

-- | A call that was cancelled.
data Cancelled = Cancelled
instance Show Cancelled where show _ = "the call was cancelled (pandoc_cancel)"
instance Exception Cancelled

-- | The exception a watcher stops its call with: asynchronous, as 'TimeUp'.
newtype CancelUp = CancelUp Unique
instance Show CancelUp where show _ = "<<cancelled>>"
instance Exception CancelUp where
  toException = asyncExceptionToException
  fromException = asyncExceptionFromException

-- | Run an action until one of the tokens @cs@ is cancelled: then it is
-- stopped, as by a time limit ('within', the same way: a watcher thread per
-- token, holding this one by a weak reference, killed when the action
-- ends, so that nothing arrives after), and fails with 'Cancelled', at once
-- if a token already is. Not in a foreign call (a callback filter, Lua):
-- the exception arrives when the call returns.
whileNotCancelled :: [MVar ()] -> IO a -> IO a
whileNotCancelled [] act = act
whileNotCancelled cs act = do
  already <- isCancelled cs
  when already $ throwIO Cancelled
  me <- mkWeakThreadId =<< myThreadId
  u <- newUnique
  let watch v = forkIOWithUnmask $ \unmask ->
        unmask (readMVar v >> deRefWeak me >>= mapM_ (`throwTo` CancelUp u))
  E.handleJust (\(CancelUp u') -> if u == u' then Just () else Nothing) (\() -> throwIO Cancelled) $
    bracket (mapM watch cs) (E.uninterruptibleMask_ . mapM_ killThread) (const act)

-- | A conversion under 'whileNotCancelled'; also one that failed once
-- cancelled (pandoc's code may have caught the exception and made an error
-- of its own of it) fails with 'Cancelled'. One that ended well is kept.
cancellable :: [MVar ()] -> IO Result -> IO Result
cancellable cs act = do
  r <- whileNotCancelled cs act
  stopped <- if isJust (resultError r) then isCancelled cs else pure False
  if stopped then throwIO Cancelled else pure r

-- | 'try', but not for asynchronous exceptions (a time limit, a thread
-- killed), which aren't the action's failure: they go on.
trySync :: IO a -> IO (Either SomeException a)
trySync act = try act >>= \case
  Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
  r -> pure r

-- | An exception's message, without the context GHC adds to it from 9.10
-- (a backtrace of the runtime's own code, which tells a reader nothing).
message :: SomeException -> String
message (SomeException e) = displayException e

-- | Catch everything, asynchronous exceptions too: for the outermost
-- layer of what a foreign export runs.
tryAll :: IO a -> IO (Either SomeException a)
tryAll = try

handleAll :: (SomeException -> IO a) -> IO a -> IO a
handleAll = E.handle

-- | The name of a value's constructor, e.g. "PandocParseError".
conNameOf :: (Generic a, ConName (Rep a)) => a -> String
conNameOf = conName' . from

class ConName f where
  conName' :: f p -> String
instance ConName f => ConName (D1 c f) where
  conName' (M1 x) = conName' x
instance (ConName f, ConName g) => ConName (f :+: g) where
  conName' (L1 x) = conName' x
  conName' (R1 x) = conName' x
instance Constructor c => ConName (C1 c f) where
  conName' = conName
