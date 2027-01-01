# Changelog

The versions here are the C interface's (`LIBPANDOC_ABI_VERSION`,
`pandoc_abi_version()`): MAJOR.MINOR, where a MINOR adds something or
changes what something means. The package has a version of its own, and
names the pandoc it embeds.

## 1.21 (package 0.2.0, 2027-01-01)

- Filters are told your names for the input and the output, not those of
  libpandoc's temporary files. In a filter of any kind (Lua, JSON,
  callback, JavaScript, wasm) the variables `sourcefile` and `outputfile`
  are as under the `pandoc` command: input given to `pandoc_convert` is
  `-`, or its `"input-name"`, and output that is returned is `-`. A Lua
  filter's `PANDOC_STATE.output_file` is then nil (`-` if the options say
  `"output-file": "-"`), so a filter that wrote files beside the temporary
  output now sees that there is no output file.
- A template's `$outputfile$` is `-` for output that is returned, no longer
  a temporary file. Its `$sourcefile$` for input given is still the
  temporary file (README, "Filters in the caller's language": pandoc
  appends the files it reads), as are custom Lua readers' and writers'
  names.
- A bundler for browsers takes `wasm/wasm-filter.mjs` as it is: the
  `node-dir.mjs` it imports in Node imports no `node:` module (it asks the
  process for them), so no bundler's setting has to leave it out.
- The include step reads a file that is not UTF-8:
  `include="old.csv" encoding="GBK"`, by any name that the system knows (its
  `iconv`; on Windows its code pages). Untrusted options refuse the
  attribute. (Beside an `include`, an `encoding` was kept on the element; it
  is now read and removed.)
- The include step bounds what files included before may add to a conversion:
  20 MB in all, a notebook's images not counted. Files that each included
  the next twice took any amount of memory and time, for an untrusted
  document too. What is past it is left as it was, with the warning
  `too much is included again`.
- A wasm filter (`wasm/node-dir.mjs`), and pandoc in Pyodide
  (`wasm/emscripten-fs.mjs`), asking for what a symbolic link leads to are
  given that, not the link.
- The Windows archive has an import library, `lib/pandoc.lib`: a program is
  linked without making one from `lib/pandoc.def` first.

## 1.20 (package 0.1.1, 2026-12-24)

Fixes; the interface is as in 0.1.0.

- `wasm/node.mjs` works on Windows: `node:wasi` can't list a directory
  there, so pandoc could not remove the temporary one of a call, and the call
  failed. A `\` in a path of the module's names nothing (`node:wasi` took it
  for a separator, past the include step's roots).
- The include step's warnings name an included file with `/` on Windows too.
- The include step makes the tabs of an included document spaces, as
  pandoc makes the main document's (`"tab-stop"`, unless
  `"preserve-tabs"`). A file included as code keeps its own.
- The `continuous` pre-release, main's newest build, is gone: a download is a
  numbered release's.

## 1.20 (package 0.1.0, 2026-12-22)

The first release. The minor versions below were `main`'s before it, never
released; the bindings check for them, so the number goes on.

- `pandoc_register_format`: a format of the caller's, read and written by a
  function of its own wherever pandoc takes a format. `pandoc:NAME` is always
  pandoc's own.
- `"input-name"`: the file that the input given to `pandoc_convert` stands
  for, for Lua filters (`PANDOC_STATE.input_files`) and the include step.
  Without it Lua filters find `-`, as when pandoc reads its standard input,
  no longer the temporary file holding the input.
- The library's file carries the interface's MAJOR: `libpandoc.so.1`,
  `libpandoc.1.dylib` (with `libpandoc.so`, `libpandoc.dylib` a link to it,
  for the compiler). A program linked with an earlier build looks for the
  name without it, and still finds the link.
- On Linux the library exports the header's functions only, as on macOS and
  Windows.
- Changes of meaning, with pandoc 3.15: the options' `"metadata"` keeps the
  order of its fields (as a defaults file's), and so does a document a JSON
  or callback filter returns.
- The include step as panclude 0.1: a number has at most nine digits, and a
  path ending in `/` or `/.` can't be read.

## Before the first release

- **1.18**: pandoc 3.15.
- **1.17**, the include step: an image alone in its paragraph with `include`
  becomes a div holding the paragraph and the file's blocks (it was left
  alone); an image naming media an included file's reader put in the media
  bag keeps that name (it got the include's directory in front); a file is
  read once in a conversion.
- **1.16**, the include step: the file's content is appended to the
  element's own instead of replacing it.
- **1.15**: the include step, `"panclude"` among the filters, and
  `"untrusted": {"panclude-roots": [...]}`; untrusted options may have
  `"filters"` naming `"panclude"` and `"citeproc"`.
- **1.14**: `"untrusted"` may be an object, `{"cancel-token": N}` giving the
  host's token, and any value of it but true, false or an object is an error
  in `pandoc_query` too (a query took it for trusted); `"citeproc-files"`.
- **1.13**: filters are told whether pandoc's sandbox is on (a callback's
  `"sandbox"`, `PANDOC_SANDBOX`, parse-args's `"sandbox"`);
  `pandoc_cancel_token_new`, `pandoc_cancel`, `pandoc_cancel_token_free`,
  `"cancel-token"` and the error kind `"Cancelled"`; descriptor 0 is
  `/dev/null` after pandoc closed standard input (it stayed free, and the
  next file opened took it).
- **1.12**: SIGPIPE is blocked in the threads that run pandoc (it ended a
  host leaving it at its default); a NUL in an error's message is U+FFFD (the
  text ended there).
- **1.11**: a conversion's temporary files are removed in libpandoc.wasm too,
  and a conversion whose temporary directory can't be removed fails;
  libpandoc.wasm exports `pandoc_main`; `pandoc_main --help` names `argv[0]`.
- **1.10**: `"timeout"` and the error kind `"Timeout"`; `"untrusted"` reads
  nothing of the user data directory; filters are told the writer's options
  (`"writer-options"`, `PANDOC_WRITER_OPTIONS`); a call failing with
  `<<loop>>` is made again.
- **1.9**: `pandoc_set_num_threads` changes nothing once pandoc's threads
  have grown, and returns the number in effect (changing it while
  conversions ran now and then hung GHC's runtime); input given with
  input-files that don't name it is an error (it was ignored); `pandoc_main`
  decodes its arguments as the command does and returns on a broken standard
  output (the process exited); an `"Exception"`'s message has no backtrace; a
  filter whose `fn` is NULL is an error (it crashed); `pandoc_read_many`
  returns its messages in the log instead of printing them.
- **1.8**: `"sandbox"` covers citeproc, `"untrusted"` allows it, and
  `pandoc_set_num_threads` may be called from several threads at once and is
  clamped to the processors.
- **1.1 to 1.7**: callback filters; `pandoc_read_many`; `pandoc_main`;
  `pandoc_set_num_threads`; `pandoc lua` in `pandoc_main`;
  `pandoc_read_many`'s `"sandbox"`; `"untrusted"`.
