# libpandoc.wasm

libpandoc's C ABI (`include/libpandoc.h`) built by GHC's wasm backend as a
WASI reactor, for JavaScript hosts (browser, Node.js) and Python in Pyodide.
It uses the same pandoc entry points as upstream's `pandoc.wasm` and the
same build recipe (`cabal-wasm.project`, the patches in `wasm/patches`, from
pandoc 3.15's `cabal.project`).

```sh
scripts/build-wasm.sh              # dist/wasm/libpandoc.wasm (needs ~/.ghc-wasm)
node --test wasm/test.mjs          # Node.js: convert, query, read_many, Lua and JS filters
PYODIDE=... PANIR_WHEEL=... node wasm/test-pyodide.mjs   # Python filters in Pyodide
```

- **Exports:** `pandoc_init`, `pandoc_abi_version`, `pandoc_convert`,
  `pandoc_convert_args`, `pandoc_convert_filters`,
  `pandoc_convert_args_filters`, `pandoc_read_many`, `pandoc_query`,
  `pandoc_main`, `pandoc_result_free`, `pandoc_buffer_set`,
  `malloc`, `free`, `chdir` (wasi-libc's: pandoc's working directory).
  Call `_initialize` (WASI's reactor start), then `pandoc_init`. Not
  `pandoc_set_num_threads` (one thread) nor `pandoc_shutdown`, nor the
  cancel functions: with one thread nothing can call them while a
  call runs, so a host stops a call from outside (wasmtime's epoch
  interruption, a Worker's `terminate()`), which stops the instance (see
  "When an instance stops"); `"cancel-token"` there names no token. A
  callback's `"sandbox"` is pandoc's own sandbox: the module can't
  know which directories its host opened, so a host running it as a
  directory sandbox tells the filters it runs outside it `true` itself.
- **The command:** `pandoc_main` runs `pandoc ARGS` in the module, on WASI's
  standard input, output and error (the host's to connect: `node.mjs`'s
  are the process's, `browser.mjs`'s an empty input and the console), and
  returns pandoc's exit status; pandoc prints its own warnings and errors,
  honours `--quiet`, `--verbose`, `--log`, `--fail-if-warnings`, writes
  `-o` into a directory the host gave. `core.mjs`: `pandoc.main(args)`.
  Compared with the `pandoc` command (`test-main.mjs`, with `PANDOC` set):
  the same output, messages and exit status, but `--version`'s
  `Features: -server -lua` and empty user data directory. Lua filters run
  inside; JSON filters fail (status 83: no programs), so a host runs a
  wasm filter named `-F x.wasm` itself: `{"query": "parse-args"}` gives
  the filters, and those it runs go to `pandoc_main` as callbacks in
  `filters_json` (`test-main.mjs` does it with `wasm-filter.mjs`). One
  instance runs commands one after another, but standard input once
  (pandoc closes it).

- **Callback filters:** a `pandoc_filter` whose `fn` is `NULL` is the host's
  import `libpandoc.filter(userdata, doc, doc_len, context, context_len, out)`,
  which answers with `pandoc_buffer_set` as a `pandoc_filter_fn` does. A
  filter may call libpandoc again.
- **Files:** pandoc's temporary files go in `/tmp`, which the host must
  provide (a preopened directory, or an in-memory one in the browser).
  Each call makes a directory there for its input, output and log, and
  removes it when it ends, also when it fails or runs out of time; a
  directory it can't remove fails the call. `node.mjs` makes `/tmp`
  a new directory of the system's for each instance (`pandoc.tmp`), and
  removes it with `close()` (or `using`), else when the instance is
  garbage-collected, else when the process exits; `browser.mjs`'s is a
  `Map` in memory, emptied by `close()`. A closed instance throws a
  `StoppedError`.
- **The include step** (the top-level README) is
  [panclude](https://github.com/ickc/panclude)'s `include` attribute run
  inside the conversion: a code block, raw block or div naming a file
  gets the file's content after its own, and an image alone in its
  paragraph a div around the paragraph, so that every filter after the
  step sees the content as if the document held it. A file is read once
  in a conversion. Off unless named in `options.filters`:
  `"panclude"`, or `{ type: "panclude", roots: [...] }`; `main`'s `-F
  panclude` (a host's `parse-args` gives `{ type: "json", path:
  "panclude" }`, which libpandoc runs as the step: a host turns only
  `.wasm` paths into callbacks). One of pandoc's own entries, it ends a
  run of functions. With libpandoc-rs's example filters, given no
  directory:

  ```js
  const parse = await wasmFilter(parseBytes, { name: "parse.wasm" });
  const upper = await wasmFilter(upperBytes, { name: "upper.wasm" });
  pandoc.chdir("/work");    // a directory the host opened, holding part.md
  pandoc.convertWithFilters({ to: "plain", filters: ["panclude", { type: "callback", index: 0 },
    { type: "callback", index: 1 }] }, '```{.parse include="part.md"}\nbefore the part:\n```\n', [parse, upper]);
  // "BEFORE THE PART: HELLO FROM THE PART\n": the block's text, then part.md's, read as
  // markdown, upper-cased, by filters that read no file
  ```

  Its roots are paths as the module sees them, the host's preopens
  (`/work`, `/tmp`), as every path in the options is: by default the main
  document's directory, and for input given the working directory (`/`
  until `chdir`, so every directory the host opened); a root the module
  has no directory for is an option error. A path outside them is not
  read: the element stays as it was, with a warning in the log naming the
  path and the reason (`outside the roots`). Under pandoc's sandbox
  (`sandbox: true`) only roots named count. Untrusted options may name
  the step, not its roots: the host gives them in `untrusted: {
  "panclude-roots": [...] }`, and with `untrusted: true` it reads nothing;
  so a wasm filter's calls to pandoc (`wasm-filter.mjs` writes
  `untrusted: true` over theirs) read nothing through it. It resolves
  symbolic links itself, part by part, so that a link to a directory
  outside its roots is refused although `node:wasi` would follow it
  (`test.mjs`). The syntax and the warnings: panclude's README.
- **Not in it:** threads (`read_many` reads one after another), JSON filters
  (WASI can't start processes), `pandoc lua`, PDF, HTTP.
- **Engines** (tested 2026-09-28 with Playwright's browsers,
  `wasm/test-browser.mjs`): it needs wasm's exnref exception handling (the
  `try_table` opcode, 0x1f), which pandoc's Lua is compiled with, as in
  upstream's pandoc.wasm.

  | engine | runs it | rejects it |
  |---|---|---|
  | Chromium | 138, 153 | 127, 131, 136 |
  | Firefox | 132, 155 | 127 |
  | WebKit (Safari) | 18.2, 18.4, 18.5, 26.6 | 17.4 (times out) |
  | Node | 24, 26 | 22 segfaults on some inputs (early exnref), as upstream's pandoc.wasm does through its exports |

  Loading takes 0.2 s in Chromium and Firefox, and 1.4 s (WebKit 26.6) to
  7.7 s (WebKit 18.2) in WebKit. 800 paragraphs of markdown to HTML: 0.3–0.6
  s, against 0.09 s for native pandoc.
- **Hosts** (not published yet, and may change until they are: use them
  from a checkout, pinned to a commit): `wasm/core.mjs` is the ABI over
  wasm memory: `abi`, byte for
  byte what libpandoc-python's `_core` does (its Pyodide backend calls it),
  and on top `convert`, `convertWithFilters` (JS filters, or `raw` JSON
  text ones), `query`, `read`, `readMany`, `registerFormat` (a format of
  your own, in JS: the README's "Formats of the caller's"). `convert`'s output is text,
  or bytes for the binary writers (docx, odt, epub, pptx, ...), as the
  other bindings' (`{ bytes: true }` or `false` to choose; text that isn't
  UTF-8 is a `TypeError` saying to pass `bytes`). A JS filter is called
  `fn(doc, ctx, pandoc)`: `pandoc` is the instance it runs in, so a filter
  written as a module (a TypeScript port) can read fragments the way the
  conversion reads its input, `pandoc.read(text, ctx)` and
  `pandoc.readMany(texts, ctx)` (also with panir's `Conversion` for
  `ctx`: `readOptions` maps either), in pandoc's sandbox when the
  conversion is sandboxed or doesn't say (options given beside win), or
  call `convert` and the rest: nested calls into the same instance, to
  any depth (tested to 20). `wasm/node.mjs` runs it with `node:wasi`
  (real directories preopened; on Windows, where `node:wasi` can't list a
  directory, the host does, and a path of the module's with a `\`, which
  no file's name has there, names nothing), `wasm/browser.mjs` with
  `@bjorn3/browser_wasi_shim` (`/tmp` in memory, or any directories given;
  run it in a Worker). A browser's bundler takes `browser.mjs` and
  `wasm-filter.mjs` as they are: nothing they import imports a `node:`
  module (`node-dir.mjs`, which wasm-filter.mjs imports in Node, asks
  the process for Node's). Calls are synchronous, one at a time per instance;
  a filter may call the same instance again (nested, not concurrent).
- **Consecutive filters:** pandoc hands a JS filter the whole document as
  its JSON and reads back the one it returns: an exchange. **Consecutive
  entries of `options.filters` naming functions share one exchange, by
  default**: plain functions (given and returning the document as an
  object), `raw` ones (JSON text) and those marked `bytes` (a wasm
  filter's); `main`'s functions alike. Any other entry (a Lua filter, the
  include step) ends a run; `options.filters` may name a function twice, in any order,
  and an index naming no function is a `TypeError` before the call. Within
  a run, from one function to the next: from a plain one to a plain one,
  the very object it returned; from a plain one to the others, written
  once (`JSON.stringify`); from a raw or `bytes` one to a plain one, what
  it wrote parsed once (`JSON.parse`); from a raw or `bytes` one to
  another, the bytes exactly as written, unchecked. Each is given its own
  parse of the context (one changing it doesn't reach the next). A wasm
  filter keeps its own memory limit and directories, and its calls into
  pandoc are as they were. panir's own `libpandocFilter([f1, f2])` runs a
  list on one parse of its own: give it the list to share panir's parse
  too. On a 9.8 MB textbook in Node 26, JSON to HTML (best of 5), three
  plain functions returning the document took 10.3 s and now 8.8 s, what
  one takes (none: 7.9 s); three wasm `identity` filters take 13.5 s apart
  and 12.1 s together (one: 9.8 s): a wasm filter's own run (a fresh
  instance, the document through an in-memory stdin and stdout) costs
  more here than the exchange.

  **The switch:** `{ separateFilters: true }` (convertWithFilters' and
  main's last argument, beside `raw` and `bytes`) makes every function its
  own exchange, so that pandoc reads and checks the document between any
  two. By default, in Node, it is
  `$LIBPANDOC_SEPARATE_FILTERS`: `1` on; unset, empty or `0` off; anything
  else a `TypeError` naming the variable and the value (a safety switch is
  not to be ignored); `separateFilters` given wins over it. In a browser,
  off unless given.

  **The safety side.** Chained, pandoc no longer reads the document between
  two functions: a later one is given exactly what the earlier one wrote,
  and for raw and wasm filters, its bytes. pandoc always checks the final
  document. The switch is for finding which function broke a document, and
  for not letting one filter's bytes reach the next unchecked.

  What changes for a filter's author, against the same functions apart
  (`test.mjs` shows each):
  - the next function is given exactly what the one before returned, not
    pandoc's reading of it: a raw function's text as written (pandoc
    writes its own), and a node put in two places by reference is one
    object, so changed in place it changes in both
    places, where apart they would be two copies;
  - a document pandoc would refuse (a node it doesn't know) is refused
    when the run ends, not after the function that made it: a later
    function may repair it (or one of the run that can't read it fails
    first, below);
  - pandoc's verbose log counts a run as one filter (`main` with
    `--verbose`: one `Running filter libpandoc:callback/0`); a conversion
    here logs no such messages;
  - state in the document's metadata, and a function's own (its closure, a
    module's globals), behave the same either way: the same instance and
    the same document;
  - a function that fails (throws, returns nothing or a Promise) fails the
    run, and those after it don't run; the error names it by its index,
    `fns[1]: ...` (pandoc names the callback, which is the run), and when
    what it failed on went unchecked from a raw or `bytes` function before
    it, says whose it was: `(its input is what fns[0] wrote, unchecked:
    LIBPANDOC_SEPARATE_FILTERS=1 has pandoc check it)`.
- **What a document reaches:** only the directories the host gives the
  module. A path leaving them through `..` or an absolute path elsewhere
  is refused by all three shims (tested in Node for `node:wasi` and the
  in-memory one; `emscripten-fs.mjs` read, not run), and `node:wasi`
  refuses a symbolic link to a file outside. But it follows a symbolic
  link to a *directory* wherever it points, for reading and writing
  (`/work/link/secret` with `link -> /etc`): Node documents it as no
  sandbox. So with `node.mjs`, give a document you don't trust only
  directories without such links, or use wasmtime (libpandoc-rs's directory
  sandbox), which refuses them. The in-memory shim has no links;
  `emscripten-fs.mjs` follows the links of the Emscripten filesystem, all
  of which `pyodide.mjs` gives pandoc anyway.
- **First compile** (wasmtime, as libpandoc-rs's hosts run it; measured
  2026-11-15, wasmtime 50, 32 cores): the module has 651,882 functions
  (median 17 bytes), and compiling it takes 17 s and **7.6 GB** of memory
  at its peak, whatever wasmtime's settings: about 11.7 kB a function.
  wasmtime's cache then makes later runs load it in a fraction of a second
  and about 1 GB. Almost all (627,624) are GHC's continuations, reached only
  through the function table (GHC's wasm code returns to them by index),
  never called directly, so Binaryen can't inline or merge them: the
  flags that could (inlining made aggressive, `--merge-similar-functions`)
  change the count by 0 to 246. `-Oz` (the build's) already removes 86,000
  of the 738,241 GHC writes (peak 9.1 GB unoptimized). `-O1` to `-O3` and
  `-Os` compile in 9.5 s instead of 17 at the same peak memory and the
  same speed, but the module is 107 MB instead of 63 (gzip 19.7 MB instead
  of 17.1): kept at `-Oz`. Winch, wasmtime's baseline compiler, takes 6.8
  s and the same memory, and runs pandoc's manual 26% slower (1.30 s
  against 1.03 s, warm), in wasmtime 49; wasmtime 50 refuses the module
  with Winch (its exception handling needs typed function references,
  which Winch lacks there). V8 (Node, browsers) compiles lazily: loading
  takes 0.2 s, the first conversion of the manual 2 to 4 s, later ones
  1.2 s.
- **Memory:** wasm32 has 4 GiB of linear memory at most. The runtime has
  a heap limit (`-M3584m`), with which GHC compacts instead of copying its
  oldest generation: about 80 MB of markdown still converts (to HTML, in
  5 minutes). Past that, the instance stops: see "When an instance stops"
  below.
- **Wasm filters:** `wasm/wasm-filter.mjs` runs a filter compiled to
  WebAssembly inside a conversion: a pandoc JSON filter built for WASI
  (`wasm32-wasip1`), such as a Rust one with panir, reading the document
  on stdin and writing it to stdout, told the format as its argument and
  the rest in `PANDOC_*` variables as pandoc tells JSON filters. It is
  compiled once and instantiated per run, synchronously, with an in-memory
  stdin and stdout, seeing only the directories given
  (`browser_wasi_shim`, in the browser and Node alike): by default none,
  as a wasm filter is for code not trusted, and none of the process's
  environment variables (below). In Node,
  `LIBPANDOC_WASM_DIRS` gives some, as pandocrs and pandocpy
  take it: directories as `PATH` lists them (`:`, on Windows `;`; unset
  or empty: none), read-only (`node-dir.mjs`: a link or `..` leaving one
  is refused). One that doesn't exist or isn't a directory fails the
  filter before it runs, naming it. The filter sees each under its
  absolute path (on Windows `C:\x` as `/c/x`) and under its path relative
  to the working directory (`.`, `..`, `../common`, `img`), and the working
  directory as `.` when it lies inside one, so that `../common/part.txt`,
  `here.txt` and the absolute name work as for a native filter. The
  filter's own libc (wasi-libc) matches the beginning of a path against
  those names, without normalising it: `img/../../common/x` doesn't work,
  and a leading `./` is not to be relied on (`./../common/x`; `./img/x`
  when only `img` is given): the same Rust filter drops it built without
  link-time optimisation, and keeps it, so fails, built with `lto = true`.
  A symbolic link is refused when it leaves the directory its name is
  opened through, even into another one given. `wasmFilter`'s `preopens` (also
  `[]`) replaces the variable; `node-dir.mjs`'s `hostPreopens(dirs)` makes
  them as the variable does. A filter that fails with no directory says
  so: `(it was given no directory: LIBPANDOC_WASM_DIRS)`. What a filter
  returns is a document pandoc then writes, with the directories the
  instance itself was given (`load`'s `preopens`): a filter given none
  still reaches a file there through an image it names (HTML with
  `embed-resources`, docx), so give an instance that runs a filter not
  trusted only what the document may read. And a filter that reads files
  reads what the document asks for, within its directories: when the
  document isn't trusted either, give the filter no more than the
  instance. The same file runs
  in pandocrs (libpandoc-rs, wasmtime). Tested in Node
  (`test-wasm-filter.mjs`) and in browsers (`WASM_FILTERS=... node
  wasm/test-browser.mjs`: Chromium 153, Firefox 155, WebKit 26.6).
  A filter may call pandoc (libpandoc-rs's `libpandoc::read_many` and the
  like, built for wasm, import them from a `libpandoc` module): those calls
  go to the libpandoc.wasm it runs in (or the one given as `{ pandoc }`),
  marked `"untrusted": true`: libpandoc then allows pandoc's sandbox only, and no
  options that read or write files, fetch resources or run programs (the
  list every host shares, in `LibPandoc.Untrusted`). A filter running
  citeproc on files it reads itself gives them as their contents,
  `"citeproc-files"` (the header), as pandoc reads no file for it.
  The same `"untrusted": true` works in `convert`'s options for untrusted
  documents or options in general.
  `{ maxMemory }` (bytes; in Node, by default `$LIBPANDOC_WASM_MAX_MEMORY`,
  as the other hosts) caps a filter's memory: its module's own maximum is
  lowered before it is compiled. There is no timeout, as the other hosts
  have: a filter runs synchronously on the conversion's thread, which
  nothing can interrupt. For one, run the conversion in a Worker and
  terminate it.

  **Environment variables** configure filters (pandoc-ext's pagebreak
  reads `PANDOC_PAGEBREAK_HTML_CLASS` and `PANDOC_PAGEBREAK_ODT_STYLE`),
  and they also hold tokens and passwords, which a filter run without
  auditing it is not to have. So a wasm filter gets only those pandoc
  gives filters (`PANDOC_VERSION`, `PANDOC_READER_OPTIONS`, and libpandoc's
  `PANDOC_WRITER_OPTIONS`, `PANDOC_INPUT_FORMAT`, `PANDOC_OUTPUT_FORMAT`,
  `PANDOC_SANDBOX`), and none of the process's unless given:
  `wasmFilter`'s `env`, an array of names (in Node; their values the
  process's when the filter runs) or an object of names and values
  (anywhere: a browser has no process environment, so there only names
  with values work, and names alone are an error); `[]` or `{}`: none. In
  Node, by default, `LIBPANDOC_WASM_ENV` names some, as pandocrs
  and pandocpy take it: names separated by commas (empty entries skipped;
  one the process doesn't have is left out), read with their values when
  the filter runs, as `LIBPANDOC_WASM_DIRS` is; an `env` given
  replaces it. A name that can't be a variable's (with `=`, a NUL or
  white space) is an `Error` (in `env` when the filter is made, in the
  variable when it runs), naming it up to an
  `=` (what follows may be a value): `LIBPANDOC_WASM_ENV: not a
  variable's name: "A B"`, `... "TOKEN=..."`, or in `env` `NAME: not a
  variable's name: "A B"` (`NAME` the filter's `name`); so is a value with
  a NUL in `env`, and a value that isn't UTF-8 (a lone surrogate, on
  Windows; elsewhere Node puts U+FFFD for what isn't UTF-8 before the host
  sees it). No message ever shows a value. The variables pandoc gives
  filters are the host's: a grant of one of those names is not passed. A
  filter can't tell a variable not set from one not given, and the host
  can't see what a filter looks up: nothing says a filter missed one. So a
  filter does better to read its configuration from the document's
  metadata, which is in the document for all to see and works in every
  host, with the environment as an override at most. All this is about
  wasm filters only: pandoc in libpandoc.wasm, and its Lua filters, get
  the environment the instance is given (`TMPDIR` and an empty `PATH` in
  Node), whatever `LIBPANDOC_WASM_ENV` says, and JS filters see what the
  page or process sees.
- **Pyodide:** `wasm/emscripten-fs.mjs` makes WASI directories out of
  Pyodide's filesystem, so that Python and pandoc see the same files:
  `load(url, { tmp: emscriptenDirectory(py.FS, "/tmp") })`. `pyodide.mjs`
  does this for libpandoc-python (Pyodide's `/` and `/tmp` as pandoc's),
  and `scripts/bundle-pyodide.sh` bundles it into one file,
  `libpandoc-pyodide.mjs`, which each release carries and
  libpandoc-python's wheel for Pyodide ships. libpandoc-python on Pyodide
  passes its tests on it but the 3 that need threads. `chdir(path)` sets
  pandoc's working directory (wasi-libc's, `/` at first), against which
  relative paths resolve: libpandoc-python sets it to Python's.
- **Tests** (`npm install` in `wasm/` first): `test.mjs` (Node),
  `test-main.mjs` (`pandoc_main` in Node; with `PANDOC`, compared with the
  command; with `WASM_FILTERS`, `-F x.wasm`), `../test/panclude.mjs`
  (`PANCLUDE=` a checkout of panclude: its conformance cases against the
  include step, `pandoc_main` in Node; natively with `LIBPANDOC_COMMAND`),
  `test-browser.mjs` (Chromium, Firefox, WebKit with Playwright),
  `test-pyodide.mjs` (Python filters in Pyodide), `test-pyodide-suite.mjs`
  (libpandoc-python's tests in Pyodide; `SHIM=1` through the shared
  filesystem; `WHEEL=` its wheel for Pyodide, loading itself). CI runs them all.
- **Benchmark:** `bench-browser.mjs`: the same filters as Lua, panir JS and
  panir Python (Pyodide), in one conversion, in browsers. On pandoc's
  MANUAL (299 KB, markdown to HTML, about 1 s), a Python filter adds 10–20%,
  a JS one 3–10%; Pyodide costs 1 s to start and 6.3 MB to download.

## When an instance stops

An instance of libpandoc.wasm (what one `load()` returns) can stop for
good in the middle of a call. What happens:

- **When:** GHC's runtime runs out of memory (wasm32 has 4 GiB; about
  80 MB of markdown still converts, a bigger document won't) or exits (a
  Lua filter's `os.exit`), the module traps (a `WebAssembly.RuntimeError`,
  such as a stack overflow), or anything else is thrown through the
  module's frames in the middle of a call (a WASI shim's own error), also
  in a call a filter makes from inside another: the outer one stops too.
  Normal failures are not this: a document pandoc can't read, a bad
  option, a JS or wasm filter that throws or traps, or answers with
  something other than bytes or a string (`undefined`, a `Promise`: filters
  run synchronously) all come back as a `PandocError`, and the instance
  goes on; arguments of the wrong type are a `TypeError` before the call
  starts. `close()` stops an instance too.
- **Why for good:** out of memory, the runtime calls `exit` (WASI's
  `proc_exit`), which the host throws as an exception through the running
  conversion. The runtime is left with its heap full and a conversion half
  done, and isn't meant to run again (tried: the next call fails the same
  way). A wasm memory can't shrink either.
- **What you see:** a `StoppedError` (exported by `node.mjs` and
  `browser.mjs`, next to `PandocError`), whose message says why and whose
  `cause` is what the host threw. **Every later call on the same instance
  throws a `StoppedError` too**, at once, without entering wasm. Other
  instances are unaffected.
- **What to do:** drop the instance and `load()` a new one, from the old
  one's `module` (its compiled `WebAssembly.Module`; `load` takes one as
  well as a path, URL or bytes): 40–60 ms in Node, against 120–140 ms from
  the file, and in a browser no second download. The new instance starts
  a fresh runtime, and the old one's memory is freed once nothing refers
  to it. There's no automatic reload or retry: the same input will most
  likely stop the new instance too, and what the old one held (its `/tmp`)
  is gone, so the application decides.

```js
import { load, StoppedError } from "./node.mjs"; // or browser.mjs

let pandoc = load(wasmPath); // an instance, as a promise

async function convert(options, input) {
  const instance = await pandoc;
  try {
    return instance.convert(options, input);
  } catch (e) {
    if (e instanceof StoppedError) {
      // this instance is gone: a fresh one (no recompiling) for later calls
      pandoc = load(instance.module);
      // and this input most likely can't be converted here: say so, don't retry
      throw new Error("the document is too large to convert here", { cause: e });
    }
    throw e; // a PandocError: about this document; the instance is fine
  }
}
```

In a browser, run conversions in a Worker (worth it anyway: a conversion
can take seconds, and would block the page). Then a stopped instance, or
a conversion running too long, can also be ended from outside with
`worker.terminate()`, and a new Worker started.

- **Pyodide** (libpandoc-python's prototype backend): the call raises
  Pyodide's `JsException` with `e.name == "StoppedError"`. The package
  holds the instance the host registered (`libpandoc_wasm`), so recovering
  means loading and registering a new one and importing the package again;
  for now, restart Pyodide.
- **Native libpandoc** has none of this: no 4 GiB ceiling, and memory
  exhaustion there is the operating system's to handle.

