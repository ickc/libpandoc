// Filters compiled to WebAssembly, run by the JS engine inside a
// libpandoc.wasm conversion, in the browser or Node.
//
// A wasm filter is a pandoc JSON filter built for WASI (`wasm32-wasip1`): a
// command reading the document as pandoc's JSON on stdin and writing the new
// one to stdout, told the output format as its first argument and the rest
// in the environment, as pandoc tells a JSON filter. The same file runs in
// pandocrs (wasmtime) and, through a wasm runtime, under pandoc itself.
//
//   import { wasmFilter } from "./wasm-filter.mjs";
//   const upper = await wasmFilter(await (await fetch("upper.wasm")).arrayBuffer());
//   pandoc.convertWithFilters({ from: "markdown", to: "html" }, "hi", [upper]);
//
// It runs synchronously, as pandoc calls filters: a fresh instance of the
// compiled module per run, with an in-memory stdin and stdout
// (@bjorn3/browser_wasi_shim, pure JS, so the same in Node), and only the
// directories given: by default none (least privilege: a wasm filter is
// for code not trusted). In Node, $LIBPANDOC_WASM_DIRS gives some, as the
// other hosts take it: directories as PATH lists them (":", on Windows
// ";"), read-only, each seen under its absolute path and its path relative
// to the working directory (node-dir.mjs's hostPreopens). A filter that
// fails while it has no directory says so.
//
// Of the environment it gets the host's own variables (PANDOC_VERSION,
// PANDOC_READER_OPTIONS, PANDOC_WRITER_OPTIONS, PANDOC_INPUT_FORMAT,
// PANDOC_OUTPUT_FORMAT, PANDOC_SANDBOX), and by default none of the
// process's: environment variables configure filters, and they also hold
// tokens. `env` gives a filter some: names (in Node, their values the
// process's when the filter runs) or names with values (anywhere: a
// browser has no process environment). In Node, by default, those
// $LIBPANDOC_WASM_ENV names (NAME,NAME), read when the filter runs, as
// $LIBPANDOC_WASM_DIRS is (and as in the other hosts). A
// name with "=", a NUL or white space is an error; no error shows a value.
//
// A filter may call pandoc (libpandoc-rs's `libpandoc::read` and the like,
// built for wasm): its `libpandoc` imports are calls to the libpandoc.wasm
// it runs in (or to `pandoc`, if given: core.mjs's, from node.mjs or
// browser.mjs), marked untrusted (below), so that libpandoc allows them
// only pandoc's sandbox and no options that read or write files or run
// programs.
//
// Limits: `maxMemory` (bytes; in Node, by default $LIBPANDOC_WASM_MAX_MEMORY,
// bytes or with k, m or g, as the other hosts) caps the filter's memory: the
// module's own maximum is lowered to it before it is compiled, so its memory
// can't grow further (so $LIBPANDOC_WASM_MAX_MEMORY, unlike the others, is
// read when the filter is made). There is no timeout here, as the other hosts have: a
// filter runs synchronously on the conversion's thread, which nothing can
// interrupt; run the conversion in a Worker and terminate it for one.

import { ConsoleStdout, File, OpenFile, WASI } from "@bjorn3/browser_wasi_shim";

const fromUtf8 = new TextDecoder("utf-8");
const toUtf8 = new TextEncoder();

class Refused extends Error {}

const PAGE = 65536;

/** A size in bytes, or with k, m or g ($LIBPANDOC_WASM_MAX_MEMORY): null if
 *  empty or 0. */
export function parseMemory(s) {
  s = (s ?? "").trim();
  if (!s) return null;
  const m = /^([0-9]+)([kKmMgG]?)$/.exec(s);
  if (!m) throw new Error(`LIBPANDOC_WASM_MAX_MEMORY: bytes, or with k, m or g, not ${JSON.stringify(s)}`);
  const n = Number(m[1]) * 2 ** { "": 0, k: 10, m: 20, g: 30 }[m[2].toLowerCase()];
  return n || null;
}

const leb = (b, p) => {
  let n = 0, shift = 0, byte;
  do {
    byte = b[p++];
    n += (byte & 0x7f) * 2 ** shift;
    shift += 7;
  } while (byte & 0x80);
  return [n, p];
};
const uleb = (n) => {
  const out = [];
  do {
    let byte = n % 128;
    n = Math.floor(n / 128);
    if (n) byte |= 0x80;
    out.push(byte);
  } while (n);
  return out;
};

/** The module `bytes` with its memory's maximum at most `max` bytes. */
export function withMaxMemory(bytes, max, name = "filter.wasm") {
  const b = new Uint8Array(bytes.buffer ?? bytes, bytes.byteOffset ?? 0, bytes.byteLength);
  const pages = Math.floor(max / PAGE);
  const out = [b.subarray(0, 8)];
  let found = false;
  for (let p = 8; p < b.length;) {
    const id = b[p];
    const [size, start] = leb(b, p + 1);
    const end = start + size;
    if (id === 5) {
      let [count, q] = leb(b, start);
      const body = [...uleb(count)];
      for (let i = 0; i < count; i++) {
        const flags = b[q++];
        if (flags & ~1) throw new Error(`${name}: can't limit a shared or 64-bit memory`);
        let min, own = null;
        [min, q] = leb(b, q);
        if (flags & 1) [own, q] = leb(b, q);
        if (min > pages) throw new Error(`${name} needs ${min * PAGE} bytes of memory to start, over its limit of ${max}`);
        body.push(1, ...uleb(min), ...uleb(own === null ? pages : Math.min(own, pages)));
      }
      out.push(Uint8Array.of(5, ...uleb(body.length), ...body));
      found = true;
    } else {
      out.push(b.subarray(p, end));
    }
    p = end;
  }
  if (!found) throw new Error(`${name}: no memory of its own to limit`);
  const all = new Uint8Array(out.reduce((n, a) => n + a.length, 0));
  let at = 0;
  for (const a of out) { all.set(a, at); at += a.length; }
  return all;
}

/** What a filter gives pandoc (`options` or a query), marked for libpandoc
 *  to check (`"untrusted": true`, libpandoc 1.7): it accepts only what reads
 *  and writes no files and runs nothing, with pandoc's sandbox on. */
function untrusted(abi, what) {
  if (abi.abiVersion() < 1007) throw new Refused("a wasm filter calling pandoc needs libpandoc 1.7 (\"untrusted\")");
  if (what === null || typeof what !== "object" || Array.isArray(what))
    throw new Refused("not allowed for untrusted code: options that aren't an object");
  return { ...what, untrusted: true };
}

// The `libpandoc` imports (libpandoc-rs's guest.rs) on core.mjs's abi;
// `memory()` is the filter's.
function libpandocImports(abi, memory) {
  let result = null; // [status, output, kind, message, log], as abi's
  const bytes = (p, n) => new Uint8Array(memory().buffer, p, n).slice();
  const json = (p, n) => JSON.parse(fromUtf8.decode(bytes(p, n)));
  const answer = (f) => {
    try {
      result = f();
    } catch (e) {
      const kind = e instanceof Refused || e instanceof SyntaxError ? "PandocOptionError" : "Exception";
      result = [1, new Uint8Array(), kind, e.message, "[]"];
    }
    return result[0] === 0 ? 0 : 1;
  };
  const part = (i) => {
    if (!result) return new Uint8Array();
    const [status, output, kind, message, log] = result;
    const v = status === 0 ? [output, log, "", ""][i] : ["", "[]", kind ?? "Exception", message ?? ""][i];
    return typeof v === "string" ? toUtf8.encode(v) : (v ?? new Uint8Array());
  };
  return {
    convert(o, on, i, iN, has) {
      return answer(() => {
        const options = untrusted(abi, json(o, on));
        if (!has) throw new Refused("a wasm filter gives convert its input");
        return abi.convert(JSON.stringify(options), bytes(i, iN));
      });
    },
    read_many(p, n) {
      return answer(() => {
        const req = json(p, n);
        req.options = untrusted(abi, req?.options ?? {});
        return abi.readMany(JSON.stringify(req));
      });
    },
    query(p, n) {
      return answer(() => {
        return abi.query(JSON.stringify(untrusted(abi, json(p, n))));
      });
    },
    result_len: (i) => part(i).length,
    result_read(i, to) {
      const b = part(i);
      new Uint8Array(memory().buffer, to, b.length).set(b);
    },
  };
}

/** The directories of $LIBPANDOC_WASM_DIRS: as PATH lists them (empty
 *  entries are none). */
function wasmDirs(s) {
  const delimiter = globalThis.process?.platform === "win32" ? ";" : ":";
  return (s ?? "").split(delimiter).filter((d) => d !== "");
}

// The variables the host sets for a filter: its own, never a grant's.
const OWN_VARS = new Set(["PANDOC_VERSION", "PANDOC_READER_OPTIONS", "PANDOC_WRITER_OPTIONS",
  "PANDOC_INPUT_FORMAT", "PANDOC_OUTPUT_FORMAT", "PANDOC_SANDBOX"]);
// What a variable's name can't have besides "=": a NUL, white space
// (Unicode's White_Space, as the other hosts take it).
const NOT_IN_A_NAME = /[\0\t\n\v\f\r \u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]/u;

/** Why `name` can't be a variable's (empty, or with "=", a NUL or white
 *  space), or null if it can. It shows the name up to an "=" only, as what
 *  follows may be a value. */
function nameError(name) {
  let shown;
  if (name.includes("=")) shown = `${name.split("=", 1)[0]}=...`;
  else if (!name || NOT_IN_A_NAME.test(name) || !name.isWellFormed()) shown = name;
  else return null;
  return `not a variable's name: ${JSON.stringify(shown)}`;
}

/** This process's value of the variable `name`, if it has one (Node); an
 *  error, naming it, if it isn't UTF-8 (on Windows, a lone surrogate; on
 *  other systems Node has put U+FFFD for what isn't UTF-8 already). */
function processValue(name, prefix) {
  const v = globalThis.process?.env?.[name];
  if (v !== undefined && !v.isWellFormed()) throw new Error(`${prefix}: ${name}: its value is not UTF-8`);
  return v;
}

/** The variables a filter is given besides the host's own, as [name,
 *  value]: `env` (names, their values this process's now, or an object of
 *  names and values), else in Node $LIBPANDOC_WASM_ENV's names (NAME,NAME;
 *  empty entries skipped) with this process's values now; one the process
 *  doesn't have left out; the last of a name kept. An error, naming the
 *  filter or the variable, for a name that can't be a variable's; never
 *  showing a value. */
function givenEnv(env, name) {
  const node = !!globalThis.process?.versions?.node;
  let pairs;
  if (env === undefined) {
    const names = node ? (globalThis.process.env.LIBPANDOC_WASM_ENV ?? "").split(",").filter((n) => n !== "") : [];
    for (const n of names) {
      const e = nameError(n);
      if (e) throw new Error(`LIBPANDOC_WASM_ENV: ${e}`);
    }
    pairs = names.map((n) => [n, processValue(n, "LIBPANDOC_WASM_ENV")]);
  } else if (Array.isArray(env)) {
    if (!env.every((n) => typeof n === "string"))
      throw new TypeError(`${name}: env is a list of names, or an object of names and values (strings)`);
    for (const n of env) {
      const e = nameError(n);
      if (e) throw new Error(`${name}: ${e}`);
    }
    if (env.length && !node)
      throw new Error(`${name}: env names variables of a process, which there is none of here: give names and values ({ NAME: "value" })`);
    pairs = env.map((n) => [n, processValue(n, name)]);
  } else if (env !== null && typeof env === "object") {
    pairs = Object.entries(env);
    if (!pairs.every(([, v]) => typeof v === "string"))
      throw new TypeError(`${name}: env is a list of names, or an object of names and values (strings)`);
    for (const [n, v] of pairs) {
      const e = nameError(n);
      if (e) throw new Error(`${name}: ${e}`);
      if (v.includes("\0")) throw new Error(`${name}: ${n}: its value has a NUL`);
    }
  } else {
    throw new TypeError(`${name}: env is a list of names, or an object of names and values (strings)`);
  }
  const kept = new Map();
  for (const [n, v] of pairs) {
    if (v === undefined || OWN_VARS.has(n)) continue;
    kept.delete(n);
    kept.set(n, v);
  }
  return [...kept];
}

/** A filter from a wasm module (its bytes, or a compiled
 *  WebAssembly.Module, which can't be given a `maxMemory`). `name` is its
 *  first argument (argv[0]); `maxMemory`: the most memory it may have, in
 *  bytes (null: none; by default, in Node, $LIBPANDOC_WASM_MAX_MEMORY);
 *  `preopens`: directories it may see (browser_wasi_shim
 *  PreopenDirectory, node-dir.mjs's; by default none, but in Node
 *  $LIBPANDOC_WASM_DIRS's, as node-dir.mjs's hostPreopens gives them,
 *  found when it runs; a `preopens` given, also [], replaces them);
 *  `env`: variables it is given besides the host's own: an array of names,
 *  their values this process's when the filter runs (Node only), or an
 *  object of names and values (anywhere); by default, in Node, those
 *  $LIBPANDOC_WASM_ENV names (NAME,NAME), read when it runs; [] or {}: none.
 *  `pandocVersion`: for PANDOC_VERSION (by default,
 *  the pandoc's it runs in); `pandoc`: the libpandoc.wasm (core.mjs's) the
 *  filter's calls to pandoc go to (by default, the one it runs in); `stderr`:
 *  where its standard error's lines go. The result is a function on bytes,
 *  as core.mjs's convertWithFilters takes. */
export async function wasmFilter(source, { name = "filter.wasm", preopens, env, pandoc = null,
  pandocVersion = pandoc?.query({ query: "version" }) ?? null,
  stderr = (line) => console.warn(`[${name}] ${line}`),
  maxMemory = parseMemory(globalThis.process?.env?.LIBPANDOC_WASM_MAX_MEMORY) } = {}) {
  // what can't be given is an error now; the variable is read when it runs
  if (env !== undefined) givenEnv(env, name);
  const asked = env;
  if (maxMemory != null && source instanceof WebAssembly.Module)
    throw new Error(`${name}: maxMemory needs the module's bytes, not a compiled module`);
  if (maxMemory != null) source = withMaxMemory(source, maxMemory, name);
  const module = source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
  const callsPandoc = WebAssembly.Module.imports(module).some((i) => i.module === "libpandoc");
  // in Node, by default, $LIBPANDOC_WASM_DIRS's directories, when it runs
  const hostPreopens = preopens === undefined && globalThis.process?.versions?.node
    ? (await import("./node-dir.mjs")).hostPreopens : null;
  const given = () => {
    if (!hostPreopens) return preopens ?? [];
    const dirs = wasmDirs(globalThis.process.env.LIBPANDOC_WASM_DIRS);
    try {
      return hostPreopens(dirs);
    } catch (e) {
      throw new Error(`${name}: LIBPANDOC_WASM_DIRS: ${e.message}`);
    }
  };
  // the conversion's instance: core.mjs gives a filter its own (third argument)
  function run(doc, context, conversionPandoc = null) {
    const target = pandoc ?? conversionPandoc;
    if (callsPandoc && !target) throw new Error(`${name} calls pandoc: give wasmFilter the pandoc it calls`);
    const version = (pandocVersion ??= target?.query({ query: "version" }) ?? null);
    const ctx = JSON.parse(fromUtf8.decode(context));
    const env = [`PANDOC_READER_OPTIONS=${JSON.stringify(ctx["reader-options"] ?? {})}`];
    // (libpandoc 1.10)
    if (ctx["writer-options"]) env.push(`PANDOC_WRITER_OPTIONS=${JSON.stringify(ctx["writer-options"])}`);
    if (version) env.push(`PANDOC_VERSION=${version}`);
    if (ctx["input-format"]) env.push(`PANDOC_INPUT_FORMAT=${ctx["input-format"]}`);
    if (ctx["output-format"]) env.push(`PANDOC_OUTPUT_FORMAT=${ctx["output-format"]}`);
    // (libpandoc 1.13)
    if (typeof ctx.sandbox === "boolean") env.push(`PANDOC_SANDBOX=${ctx.sandbox}`);
    env.push(...givenEnv(asked, name).map(([k, v]) => `${k}=${v}`));
    const dirsGiven = given();
    const stdout = new File([]);
    const fds = [
      new OpenFile(new File(doc)),
      new OpenFile(stdout),
      ConsoleStdout.lineBuffered(stderr),
      ...dirsGiven,
    ];
    // what may explain a failure: its memory limit, that it has no directory
    const hints = (maxMemory == null ? "" : ` (its memory limit: ${maxMemory} bytes, LIBPANDOC_WASM_MAX_MEMORY)`)
      + (dirsGiven.length ? "" : hostPreopens ? " (it was given no directory: LIBPANDOC_WASM_DIRS)" : " (it was given no directory)");
    // debug: false, or the shim logs every call (its default when omitted)
    const wasi = new WASI([name, ctx.format ?? ""], env, fds, { debug: false });
    const imports = { wasi_snapshot_preview1: wasi.wasiImport };
    let instance;
    if (callsPandoc) imports.libpandoc = libpandocImports(target.abi, () => instance.exports.memory);
    instance = new WebAssembly.Instance(module, imports);
    let status;
    try {
      status = wasi.start(instance);
    } catch (e) {
      if (!hints || !(e instanceof WebAssembly.RuntimeError)) throw e;
      throw new Error(`${name}: ${e.message}${hints}`, { cause: e });
    }
    run.memory = Math.max(run.memory, instance.exports.memory.buffer.byteLength);
    if (status !== 0) throw new Error(`${name} exited with status ${status}${hints}`);
    return stdout.data;
  }
  run.bytes = true;
  run.memory = 0; // the most memory a run's instance had, in bytes
  return run;
}
