# libpandoc

[pandoc](https://pandoc.org) as a C library: a shared library with a small,
stable C ABI (`include/libpandoc.h`) for converting documents in process,
without running the `pandoc` executable.

```c
#include <libpandoc.h>

const char *opts = "{\"from\": \"markdown\", \"to\": \"html\"}";
pandoc_result *r = pandoc_convert(opts, strlen(opts), "*hi*", 4);
if (r->status == 0)
    fwrite(r->output, 1, r->output_len, stdout);   /* <p><em>hi</em></p> */
else
    fprintf(stderr, "%s: %s\n", r->error_kind, r->error_message);
pandoc_result_free(r);
```

Bindings: [libpandoc-rs](https://github.com/ickc/libpandoc-rs)
(with pandocrs), [libpandoc-python](https://github.com/ickc/libpandoc-python)
on it (with pandocpy), and JavaScript on libpandoc.wasm ([`wasm/`](wasm/README.md)).

## The ABI

| Function | Does |
|---|---|
| `pandoc_convert(options, input)` | a conversion; `options` is a JSON object in [defaults-file](https://pandoc.org/MANUAL.html#defaults-files) format, `input` is stdin |
| `pandoc_convert_args(argc, argv, input)` | the same with command-line arguments, parsed by pandoc itself |
| `pandoc_convert_filters(options, input, filters, n)` | a conversion with filters implemented by the caller, run in process (below) |
| `pandoc_convert_args_filters(argc, argv, input, filters, n)` | the same with command-line arguments |
| `pandoc_buffer_set(out, data, len)` | a filter's answer |
| `pandoc_read_many(request)` | many texts read at once, each on its own, in parallel: for filters parsing many fragments |
| `pandoc_query(query)` | formats, extensions, templates, versions, what command-line arguments ask for, as JSON |
| `pandoc_main(argc, argv, filters_json, filters, n)` | the `pandoc` command in process (standard input and output, pandoc's exit status), `pandoc lua` too |
| `pandoc_result_free(r)` | frees a result: output bytes, typed error, and pandoc's log as JSON |
| `pandoc_set_num_threads(n)` | the number of threads pandoc grows to (below) |
| `pandoc_cancel_token_new()`, `pandoc_cancel(t)`, `pandoc_cancel_token_free(t)` | stop a running call from another thread (below) |
| `pandoc_init()`, `pandoc_shutdown()` | start the runtime (implicit), stop it (at the end, optional) |
| `pandoc_abi_version()` | the loaded library's interface version |

The Haskell runtime starts on first use, without installing signal
handlers, and every Haskell exception becomes an error result (or
`pandoc_main`'s status): a pandoc error, a bad option or argument, or a
broken pipe doesn't end the host process (SIGPIPE, from a JSON filter or
another program pandoc writes to that exits early, is blocked in the
threads that run pandoc: at `pandoc_init`). What can still end it: running out
of memory (the runtime can't recover from that inside a library, and there
is no memory limit per call: below), and a Lua filter's or script's
`os.exit`; and what stays the host's (Lua's `print` writes to standard
output, standard output and error must be open, a callback must return
rather than unwind) is listed at the top of the header. Calls may be made
from any thread, concurrently, and run in parallel: pandoc runs on one
thread per logical core the process may use (its CPU affinity), or
`LIBPANDOC_NUM_THREADS` (like `OMP_NUM_THREADS`), or what
`pandoc_set_num_threads` says, never more than one per logical core the
process may use (more help nobody). Threads beyond the first start once,
when pandoc first runs something in parallel (a call while another
thread's call runs, or `pandoc_read_many` with several inputs), so a
program converting one document at a time doesn't pay for them. The number
is fixed from then on: `pandoc_set_num_threads` sets it only before (from
any thread, also from several at once), and afterwards returns the number
in effect. `{"query": "num-threads"}` tells it. On a 16-core, 32-thread
CPU, 16 threads were as fast as 32 or faster: set it to the number of
physical cores for throughput. Several first calls at once in a process
now and then fail with `Exception: <<loop>>` although nothing loops (GHC
9.10's runtime loses a wakeup: GHC #26324, fixed in 9.12.5 and 9.14.2), so
libpandoc makes such a call again, up to three times, unless it was
given no input; a callback filter may then run twice.

Versions: `LIBPANDOC_ABI_VERSION_MAJOR`/`_MINOR` (and
`pandoc_abi_version()`) are this C interface's own, 1.21 now; the embedded
pandoc's version and its AST's are `pandoc_query` "version" and
"api-version". Packages of libpandoc have a version of their own, and name
the pandoc they embed. The rule: a binding built for MAJOR.MINOR works with
a library of the same MAJOR and a MINOR at least as large, and checks it
when it loads the library (or libpandoc.wasm), against the MINOR it relies
on; MINOR also marks changes of meaning, listed in
[`CHANGELOG.md`](CHANGELOG.md). MAJOR is in the library's file name, so a
program linked with one never loads another. `pandoc_shutdown` is optional
and has hazards (the header): most programs never call it.

The ABI doesn't change with pandoc. What changes with pandoc crosses it
as formats pandoc itself defines: defaults-file options, and the JSON AST
(`to: json` / `from: json`) versioned by `pandoc-api-version`. The Haskell
side uses only what upstream's own `pandoc.wasm` uses (`Opt`'s JSON
decoder, `defaultOpts`, `convertWithOpts`, the Lua engine), plus
`parseOptionsFromArgs`, so upstream keeps it working. Callback filters add
one more public interface: the Lua engine's `engineApplyFilter`.

### Untrusted input

`"untrusted": true` (libpandoc's key, not pandoc's) in `pandoc_convert`'s
options, `pandoc_read_many`'s `"options"` or a `pandoc_query` is for
options from code you don't trust (a wasm filter calling pandoc): about
what the options may do, not about documents (below). libpandoc then accepts
only options that read no files, write none, fetch nothing and run
nothing (the reading ones, and those that only shape the output: `to`,
`standalone`, `toc`, `variables`, ...), formats by name (no Lua readers or
writers, no `pdf`), input given rather than files, and pandoc's sandbox
on. Anything else fails with a `PandocOptionError` naming it: filters
(but the include step and citeproc, by name: below), templates, output
files, `data-dir`, `bibliography`, `csl`, ... So only
pandoc's own code runs, and it reads nothing but the input and pandoc's
own data: not the user data directory's templates, reference documents,
abbreviations, translations or styles. `PANDOC_DATA_DIRS` is
honoured, by design: the environment is the host's own configuration, not
something untrusted options choose (the header says what is read from it);
a host that wants none of it doesn't set it. `citeproc` is
allowed, sandboxed as below, with the references in the document's
metadata, or files given as their contents (`"citeproc-files"`:
below). Wasm filters' calls to pandoc are always untrusted. The list is
`src/LibPandoc/Untrusted.hs`.

The host writes `"untrusted"` itself, over whatever the code wrote, so
its value is the host's. It may be an object of what the host adds
to the code's options: `"untrusted": {"cancel-token": N}` gives the host's
cancel token (below), which a top-level `"cancel-token"` can't (the code
could have written it: refused), and `{"panclude-roots": [...]}`
the include step's roots (below). `{}` is the same as `true`. Any other
field, and any value but `true`, `false` or an object, is an error,
in `pandoc_query` too: nothing but `false` or no key is trusted.

`"untrusted"` limits what the options may do, not how long or how much
memory pandoc takes over a document: a few kilobytes of markdown can keep
it busy for minutes, and a Typst loop or a zip bomb can take all memory.
`"timeout": seconds` (`pandoc_convert`, `pandoc_read_many`) stops a
call past its time with the error kind `"Timeout"`, and the process goes
on. It stops pandoc's own code and JSON filters (terminated and reaped),
but not code in a foreign call: a callback filter runs to its end first,
and Lua (filters, custom readers and writers) isn't stopped at all. There
is no memory limit per call, and can't be in a native library: running
out of memory ends the process, and so does a heap limit (`+RTS -M`)
inside a library. So for documents from someone you don't trust, give the
conversion memory of its own (libpandoc.wasm, whose heap is capped and
whose instance alone ends; a separate process; a container with a memory
limit) and a `"timeout"`. A host running a wasm filter passes the
filter's remaining time as the `"timeout"` of the filter's calls to
pandoc.

So: for **untrusted options**, `"untrusted": true`; for **untrusted
documents**, the conversion in libpandoc.wasm (its memory capped, the
directories it sees chosen: the bindings' directory sandbox), or a
separate process or container, with a `"timeout"`, and `"sandbox": true`
(or `"untrusted"`) so that pandoc reads nothing the document names.

"Sandbox" means three things, by where it is (the header lists them):
`"sandbox": true` in `pandoc_convert`'s options is pandoc's `--sandbox`
plus citeproc (below); in `pandoc_read_many`'s, readers that read no
files; and `"sandbox": {"read": [...], "write": [...]}`, the bindings'
directory sandbox, is the whole conversion in libpandoc.wasm seeing only
those directories (libpandoc itself refuses an object there, so a host
without it fails rather than ignores it).

`"sandbox": true` alone is pandoc's `--sandbox`, plus citeproc:
pandoc runs its readers and writers in a sandbox, reading only the files
the options name, but runs citeproc outside it, so a document's metadata
(or LaTeX's `\bibliography`) could make it read any bibliography, CSL
style or abbreviations file, or fetch a URL (`UPSTREAM.md` in the
project). libpandoc runs citeproc in pandoc's sandbox too, with the
`bibliography`, `csl` and `citation-abbreviations` the options name: any
other file is missing, with a missing file's message, and nothing is
fetched. So a bibliography given as metadata (`-M`, a metadata file, a
filter) isn't read either, nor the data directory's `csl/`; name them
in those options.

Or give them as their contents: `"citeproc-files": {"refs.bib":
"@book{...}", "style.csl": "<style ...>"}`, for a caller that reads the
files itself (a wasm filter running citeproc: its calls to pandoc read no
file). citeproc finds each as a file of that name, the name the
document's metadata (or a trusted caller's options) gives, compared as
pandoc's sandbox does (`refs.bib` serves `./refs.bib` too); nothing is
read from the disk for them, and a name not given is missing as before,
also when such a file exists. pandoc's own lookups decide the name: `csl:
style` looks up `style.csl`, `citation-abbreviations: abbr` looks up
`abbr.json`, LaTeX's `\bibliography{refs}` looks up `refs.bib`, a
dependent style's parent `apa.csl` for `.../styles/apa`. It needs the
sandbox (`"sandbox": true` or `"untrusted"`; else an option error, as
citeproc would read the disk instead), and untrusted options may give it,
while their `bibliography`, `csl` and `citation-abbreviations` stay
refused. A trusted caller's files named in those options are still read
from the disk, given contents of the same name winning. Not in
`pandoc_read_many` (an option error). URLs and the data directory's
`csl/` still find nothing. The header has the rules.

In libpandoc.wasm under a host that opens only some directories to it
(the bindings' directory sandbox), a path leaving them through `..` or a
symbolic link fails with "permission denied" where a missing file fails
with "does not exist", and pandoc prints some such errors as they are
(AsciiDoc and Typst includes, images): a document can thus learn that a
path it names lies outside those directories, though nothing of what is
there. Where even that must stay hidden, run the conversion where only
those directories exist: a container, or a virtual machine.

### The include step: panclude

`"panclude"` among the filters is
[panclude](https://github.com/ickc/panclude): the `include` attribute of
code blocks, divs and an image alone in its paragraph, run inside
the conversion, so that every filter after it sees the files' content as
if the document held it.

````markdown
```{.haskell include="src/Main.hs" startLine=10 endLine=24}
```

::: {include="chapters/intro.md" shift-heading-level-by=1}
:::

![The fit, and its bands](#fig-bands){include="analysis.ipynb"}
````

The file's content goes after the element's own : a code block keeps its
text (say, a YAML header of options for the filter owning its class) and
gets the file's text after it; with `raw="latex"` it becomes raw content; a
div keeps its blocks and gets the file's, read as a document, after them.
What the element holds isn't looked at. A paragraph whose only inline is an
image with `include` becomes a div holding the paragraph, which includes the
file as a div written so does (the image keeps its target and its other
attributes; an image among other text is left alone); the media an included
file's reader puts in pandoc's media bag (a notebook's outputs) keep the
names it gave them, at every level, so the writer and `--extract-media` find
them; and a file is read once in a conversion, however many elements include
it, and parsed once for each format it is read as: every include of it sees
the same content, or fails for the same reason. Nothing read is kept from
one conversion to the next. A file that isn't UTF-8 is read with `encoding="GBK"`
on the element, by any name that the system knows (its `iconv`; on Windows
its code pages). Its specification (`SPEC.md` there, version 0.1)
is the contract, and its cases run in this repository's CI against the step
built in (`test/panclude.mjs`, natively and in libpandoc.wasm), as do random
documents against the Lua filter (`test/panclude-compare.py`). Under stock
pandoc, its Lua filter `panclude.lua` is the same behaviour, with what a Lua
filter can do: it reads whatever the process can, and doesn't know the main
reader's name (libpandoc tells it, `PANDOC_INPUT_FORMAT`).

Turning it on: the name `panclude` among the filters, as `citeproc` is one:
`"filters": ["panclude", "other.lua"]`, `-F panclude` on a command line
(`pandoc_main`, `pandoc_convert_args`). The name is reserved: a program
called `panclude` isn't run (name it `./panclude`). It belongs first, so
that the filters after it see the content; it runs where it is put
(libpandoc neither moves it nor warns), so filters before it see the
elements as the reader made them. Off unless named.

What it reads: only inside its **roots**, directories and what is below
them.
- By default the main document's directory: its first input file's, the
  working directory for standard input and for input given to
  `pandoc_convert` (unless `"input-name": "posts/a.md"` says which file
  that input is: then `posts`; Lua filters see the name too, in
  `PANDOC_STATE.input_files`).
- `{"type": "panclude", "roots": ["chapters", "/srv/shared"]}` names them
  instead (relative ones from the working directory; in `pandoc_convert`'s
  options and `pandoc_main`'s `filters_json`). A root that isn't a
  directory, any field but `"type"` and `"roots"`, is a
  `PandocOptionError`.
- A path must lie inside a root as written (`..` taken by its text) and
  once its symbolic links are resolved: `../x`, `/etc/passwd` and a link
  leading out are failures, whether the file exists or not. The file so
  resolved is what is read. URLs never.
- A file included as a document is read in pandoc's sandbox, with no
  files: its own includes (LaTeX's `\input`, RST's `include`) read
  nothing.

An include that fails leaves the element as it was, with a
`ScriptingWarning` in the log naming the path, the file holding it and the
reason (`outside the roots`, `a symbolic link leads outside the roots`,
`not found`, ...; never the file's content), so `"fail-if-warnings"`
makes it an error.

**pandoc's sandbox** (`"sandbox": true`, `--sandbox`): pandoc's sandbox
reads only the files the options name, and the step likewise only roots
named in its entry: `"panclude"` alone has none, and every include fails
(`there are no roots, so no file is included`). **Untrusted options** may
name the step, `"filters": ["panclude"]` (and `"citeproc"`, no other
filter, nor roots of their own): it then reads only inside the roots the
host gives, `"untrusted": {"panclude-roots": [...]}`, and without them
nothing (and `encoding` is refused). So a host gives code it doesn't trust exactly the directories it
may include from, and that code's filters, run after the step, need no
files at all: a wasm filter given no directory sees the content. **In
libpandoc.wasm** (the bindings' directory sandbox) the step is the same,
inside the directories the host opened.

### Cancelling a call

So that a binding can stop a long conversion (Ctrl-C, a cancel button),
there are cancel tokens: `pandoc_cancel_token_new()` makes one (a number),
a call takes it as `"cancel-token": N` in its options (`pandoc_convert`,
`pandoc_read_many`), and `pandoc_cancel(N)`, from any other thread, stops
every call using it: they fail with the error kind `"Cancelled"`, as a
`"timeout"` makes `"Timeout"` (temporary files removed, a JSON filter
terminated, the library usable), `pandoc_read_many` as a whole. A token
stays cancelled (a cancel just before the call starts isn't lost), serves
any number of calls until then, and is freed with
`pandoc_cancel_token_free`; a number that is no token is an option error,
and cancelling or freeing it does nothing. Untrusted options can't name a
token (libpandoc can't tell the host's number from the code's); the host
gives its own inside `"untrusted"`, which it writes itself:
`"untrusted": {"cancel-token": N}`. Calls a callback filter makes
on its thread are cancelled with its conversion. The limits are
`"timeout"`'s: not a callback (it runs to its end, then the call fails),
not Lua, not a loop of pandoc's that doesn't allocate. These functions
are not async-signal-safe: a signal handler wakes a normal thread that
cancels (Python's handlers run on one already; Rust's `ctrlc` runs its handler on a thread of its own).
libpandoc.wasm doesn't export them (one thread: a host stops the instance
from outside). The header has the rest.

### Filters in the caller's language

`pandoc_convert_filters` runs filters the caller implements (a C function
pointer and its data), placed among pandoc's own filters in the options as
`{"type": "callback", "index": i}`. pandoc calls them as it would a JSON
filter, with the document as JSON, the output format and the reader's
and writer's options, but in process, on the calling thread, and within
one conversion: what a reader keeps in memory, such as images embedded in
a docx, reaches the writer. A callback may call libpandoc again, for example to parse a
fragment of text.

JSON filters, and callbacks, are also told the input and output formats
with extensions (`PANDOC_INPUT_FORMAT=commonmark_x-smart`,
`PANDOC_OUTPUT_FORMAT=html5+smart`), which pandoc doesn't tell JSON filters
yet; this follows a proposal to upstream (jgm/pandoc#11016), and will follow
upstream's names if they differ. And the writer's options
(`PANDOC_WRITER_OPTIONS`, a callback's `"writer-options"`), which pandoc
gives Lua filters only: Lua's fields and values, keyed as pandoc's JSON
keys the reader's options (`number-sections`, `top-level-division`,
`math-method`), so that a filter ported from Lua (`-N`,
`--top-level-division`) finds what it read there. And whether pandoc's
sandbox is on (`PANDOC_SANDBOX=true`, a callback's `"sandbox":
true`, also in `{"query": "parse-args"}`'s answer), however it was set
(options, `--sandbox`, a defaults file, `"untrusted"`), so that a filter
parsing the document's text through pandoc (`pandoc_read_many`) does it
in the sandbox too, as a Lua filter's `pandoc.read` runs inside the
conversion. In libpandoc.wasm it says the same, pandoc's own sandbox: the
module can't know which directories its host opened to it, so a host
running a conversion in its directory sandbox tells the filters it runs
outside the module `true` itself.

The names filters are told are the caller's, not those of the temporary files
`pandoc_convert` holds input and output in: the variables `sourcefile` and
`outputfile` (in the writer's options) and Lua's
`PANDOC_STATE.input_files` and `output_file` are as under the `pandoc`
command, `-` for the input given (or its `"input-name"`), `-` for output
that is returned (`output_file`: nil, unless the options say `"-"`).

**Known limit:** in a template, `$sourcefile$` for the input given is still
the temporary file's path. pandoc appends the files it reads to that
variable (after any value of the caller's), and libpandoc reads the input
from that file. (`$outputfile$` is right.) The same path is still told to
a custom Lua reader or writer (`PANDOC_STATE`, its variables) and to a
registered format's writer (its `"writer-options"`): those are the
reader's and writer's own options, not a filter's. A caller whose template
shows the source gives the file itself (`"input-files"`).

```c
static int shout(void *data, const char *doc, size_t len,
                 const char *context, size_t context_len, pandoc_buffer *out)
{
    /* ... change the JSON document ... */
    pandoc_buffer_set(out, new_doc, new_len);
    return 0;  /* nonzero: out holds an error message */
}

pandoc_filter filters[] = {{shout, NULL}};
const char *opts = "{\"to\": \"html\", \"filters\": [\"a.lua\", {\"type\": \"callback\", \"index\": 0}]}";
pandoc_result *r = pandoc_convert_filters(opts, strlen(opts), md, strlen(md), filters, 1);
```

### Formats of the caller's

`pandoc_register_format(name, fn, userdata)`, once in a process, makes
`name` a format: `fn` is given a text and answers with its document (pandoc's
JSON), or is given a document and answers with its text. It is then a format
as any other in the options, the command's arguments, `pandoc_read_many` and
the include step, so a parser of your own (or a faster one for a format pandoc
has) runs inside pandoc's conversions, with its filters, templates and other
formats. Its extensions (`name+ext-ext`) are `fn`'s to read or refuse.

A name may be one of pandoc's, which it then replaces; `pandoc:commonmark` is
always pandoc's own. Not reached: Lua's `pandoc.read` and `pandoc.write`,
which look formats up inside pandoc. Writing a standalone document, `fn` writes
its metadata too; with a template or something to include (`--template`,
`--include-before-body`, ...) its text and metadata block are put in the
template, by default pandoc's markdown one. The header has the details.

### The AST

Documents cross the ABI as pandoc's JSON (`to: json`, `from: json`),
versioned by `pandoc-api-version` (`{"query": "api-version"}`). For the AST
as types in other languages, generated from pandoc-types, see
[panir](https://github.com/ickc/panir), which needs no
libpandoc.

## Building

`pins.env` fixes the pandoc version, the Hackage snapshot (upstream's
release time) and the GHC and cabal versions, as in
[pandoc-feedstock](https://github.com/pandoc-forge/pandoc-feedstock).

```sh
# ghc and cabal of the pinned versions on PATH (e.g. from ghcup), and gmp
bash scripts/build.sh dist
cc test/smoke.c -Idist/include -Ldist/lib -lpandoc -Wl,-rpath,'$ORIGIN/lib' -o dist/smoke && dist/smoke
```

`dist/` is then a relocatable prefix: `include/libpandoc.h`,
`lib/libpandoc.so.1` with the link `libpandoc.so` for the compiler
(`libpandoc.1.dylib` and `libpandoc.dylib` on macOS; `bin/pandoc.dll` on
Windows) and `share/libpandoc/api-version.json`. A package that carries the
library beside a program needs the numbered name only.

On Linux, `scripts/merge-link.sh` (GHC's linker in the build) links the
Haskell packages into `libpandoc.so` from their static archives, built
position-independent, but GHC's 11 libraries that come only shared
(base, ghc-internal, template-haskell, ...): `scripts/stage.sh` copies
those and GHC's libffi into `lib/libpandoc/` (12 files, 32 MB, beside
176 MB of `libpandoc.so`, stripped) with relative RPATHs. On macOS all of
them are linked in, leaving GHC's libffi; the Windows DLL is standalone. A
release's tarball is 36 to 40 MB. `lib/pkgconfig/libpandoc.pc`'s version
is the ABI's (`pkg-config --atleast-version=1.21 libpandoc`).

CI builds and tests linux-64, linux-aarch64, osx-64, osx-arm64 and win-64,
and linux-64-musl and linux-aarch64-musl (Alpine and the like: built in the
musllinux_1_2 container with GHC's Alpine bindist, smoke-tested on plain
Alpine); a tag makes a release of what it built.
What the build takes from outside (actions, container images, GHC, cabal,
ghcup, ghc-wasm-meta, npm packages) is pinned by commit, digest or
SHA-256: the list is at the top of `.github/workflows/ci.yml`, and what a
pandoc bump must update at the top of `pins.env`.

### Verifying a download

Each release has a `SHA256SUMS` covering its assets, and every asset (and
`SHA256SUMS`) has a build provenance attestation: signed (Sigstore) by
this repository's CI workflow, naming the commit and the run that built it.

```sh
gh release download v0.1.1 -R ickc/libpandoc -p 'libpandoc-linux-64.tar.gz' -p SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify libpandoc-linux-64.tar.gz -R ickc/libpandoc
```

The checksum only shows the file arrived whole: `SHA256SUMS` comes from the
same place. The attestation shows it was built by this repository's
workflow (`--signer-workflow ickc/libpandoc/.github/workflows/ci.yml`
narrows it to that workflow). Pushing the tag `vX.Y.Z`, the version in
`libpandoc.cabal`, makes a release from that workflow; it is never replaced,
so a binding pins it by its SHA-256.

## License

libpandoc's own code is GPL-2.0-or-later, as pandoc (`COPYING.md`). Its
builds link pandoc and about 200 other Haskell packages, GHC's runtime and
a few C libraries, each under its own licence: every release archive has
a `THIRD-PARTY-NOTICES` beside `COPYING.md`, and libpandoc.wasm its
`libpandoc-wasm-THIRD-PARTY-NOTICES.txt`, written by the build from cabal's
plan (`scripts/notices.py`: each package's licence and the files it ships,
then the C libraries, whether the archive has each or takes the system's,
and their texts from `licenses/`), so they can't fall behind it; a
package or library whose licence can't be found fails the build. Some of
those packages are GPL-2.0-only (pandoc's skylighting and texmath), so a
build as a whole is under the GPL, version 2, as pandoc's own binaries.

The source: everything a release is built from is this repository at the
commit its build provenance attestation names (`gh attestation verify`,
above), which pins the rest: `pins.env` (pandoc, the Hackage index state,
GHC, cabal, ghc-wasm-meta), `cabal.project` and `cabal-wasm.project` (the
git packages by commit, and `wasm/patches`), and the CI workflow (the
build scripts, container images by digest). The Haskell packages are
Hackage's at that index state, at the versions the notices list. Not
pinned there: the C libraries an archive includes come with GHC's
toolchain (libffi; on Windows, statically, GMP and the rest) or the build
machine (GMP from Homebrew on macOS); the notices name them, not their
sources' versions.

What a binding that redistributes libpandoc carries: the release's
`COPYING.md` and `THIRD-PARTY-NOTICES` (or the module's notices), which
also have the texts of the C libraries the archive takes from the system
(on Linux: GMP, zlib, libstdc++ and libgcc), for a package that bundles
them anyway (auditwheel grafts GMP into a manylinux wheel, and whatever its
policy doesn't allow into a musllinux one: `auditwheel show` lists them).
