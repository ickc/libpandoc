// node --test wasm/test-wasm-filter.mjs: wasm filters (WASI commands, e.g.
// Rust with panir) inside a libpandoc.wasm conversion. WASM_FILTERS is a
// directory with libpandoc-rs's example filters built for wasm32-wasip1
// (upper.wasm, conversion.wasm, include.wasm).
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { test } from "node:test";
import { File, PreopenDirectory, wasi } from "@bjorn3/browser_wasi_shim";
import { load, PandocError } from "./node.mjs";
import { hostPreopens, nodeDirectory } from "./node-dir.mjs";
import { parseMemory, wasmFilter } from "./wasm-filter.mjs";

// (a bundler for browsers follows every import, a dynamic one too)
test("the files a page's bundle holds import nothing of Node's", () => {
  for (const file of ["core.mjs", "browser.mjs", "wasm-filter.mjs", "node-dir.mjs", "emscripten-fs.mjs", "pyodide.mjs"]) {
    const source = readFileSync(new URL(file, import.meta.url), "utf8");
    assert.doesNotMatch(source, /^\s*(import|export)\b[^\n]*["']node:|\bimport\(\s*["']node:/m, file);
  }
});

const path = process.env.LIBPANDOC_WASM ?? new URL("../dist/wasm/libpandoc.wasm", import.meta.url).pathname;
const dir = process.env.WASM_FILTERS;
if (!dir) throw new Error("WASM_FILTERS: a directory of the example wasm filters");
const pandoc = await load(path);
const version = pandoc.query({ query: "version" });
const filter = (name, opts = {}) =>
  wasmFilter(readFileSync(join(dir, `${name}.wasm`)), { name: `${name}.wasm`, pandocVersion: version, ...opts });

test("a wasm filter inside the conversion", async () => {
  const upper = await filter("upper");
  assert.equal(pandoc.convertWithFilters({ from: "markdown", to: "plain" }, "hello *world*", [upper]),
               "HELLO WORLD\n");
});

test("between JS and Lua filters, in order", async () => {
  const upper = await filter("upper");
  const addPara = (doc) => { doc.blocks.push({ t: "Para", c: [{ t: "Str", c: "js" }] }); return doc; };
  const out = pandoc.convertWithFilters(
    { from: "markdown", to: "plain", filters: [{ type: "callback", index: 0 }, { type: "callback", index: 1 }] },
    "a", [addPara, upper]);
  assert.equal(out, "A\n\nJS\n");
});

test("told the conversion, as pandoc tells a JSON filter", async () => {
  const conv = await filter("conversion");
  const out = pandoc.convertWithFilters({ from: "commonmark_x", to: "html5" }, "x", [conv]);
  const told = JSON.parse(out.split("<code>")[1].split("</code>")[0].replaceAll("&quot;", '"'));
  assert.equal(told.format, "html5");
  assert.match(told["input-format"], /^commonmark_x/);
  assert.match(told["output-format"], /^html5/);
  assert.equal(told["reader-options"], true);
  assert.equal(told["pandoc-version"], version);
});

test("sees only the directories given", async () => {
  const input = "```include\npart.txt\n```\n";
  const files = new PreopenDirectory(".", new Map([["part.txt", new File(new TextEncoder().encode("included"))]]));
  const include = await filter("include", { preopens: [files] });
  assert.equal(pandoc.convertWithFilters({ from: "markdown", to: "plain" }, input, [include]).trim(), "included");
  const blind = await filter("include", { preopens: [], stderr: () => {} });
  assert.throws(() => pandoc.convertWithFilters({ from: "markdown", to: "plain" }, input, [blind]),
                (e) => e instanceof PandocError && e.kind === "PandocFilterError" && /exited with status 3/.test(e.message));
});

test("compiled once, run many times", async () => {
  const upper = await filter("upper");
  for (let i = 0; i < 20; i++) {
    assert.equal(pandoc.convertWithFilters({ from: "markdown", to: "plain" }, `n${i}`, [upper]), `N${i}\n`);
  }
});


test("a filter calling pandoc: read_many, as the document is read", async () => {
  const parse = await filter("parse", { pandoc });
  const input = "```parse\n*a*\n```\n\n```parse\n# b\n```\n";
  assert.equal(pandoc.convertWithFilters({ from: "markdown", to: "html" }, input, [parse]),
               '<p><em>a</em></p>\n<h1 id="b">b</h1>\n');
});

// the `calls` filter answers each request in a code block with class call
const calls = async (requests) => {
  const f = await filter("calls", { pandoc });
  const input = requests.map((r) => "```call\n" + JSON.stringify(r) + "\n```\n").join("\n");
  const doc = JSON.parse(pandoc.convertWithFilters({ from: "markdown", to: "json" }, input, [f]));
  return doc.blocks.map((b) => JSON.parse(b.c[1]));
};

test("a filter calling pandoc: convert, read_many, query", async () => {
  const [conv, read, query] = await calls([
    { convert: [{ from: "markdown", to: "html" }, "*x*"] },
    { read_many: [["a", "*b*"], { from: "markdown" }] },
    { query: ["version", null] },
  ]);
  assert.deepEqual(conv, { ok: "<p><em>x</em></p>\n" });
  assert.equal(read.ok.length, 2);
  assert.deepEqual(read.ok[1].blocks[0].c[0], { t: "Emph", c: [{ t: "Str", c: "b" }] });
  assert.deepEqual(query, { ok: version });
});

test("a filter's calls get no files, programs or Lua", async () => {
  const answers = await calls([
    { convert: [{ from: "markdown", to: "html", filters: ["/bin/sh"] }, "x"] },
    { convert: [{ from: "markdown", to: "html", "output-file": "out.html" }, "x"] },
    { convert: [{ from: "markdown", to: "writer.lua" }, "x"] },
    { convert: [{ from: "markdown", to: "pdf" }, "x"] },
    { convert: [{ from: "markdown", to: "html" }, null] },
    { read_many: [["x"], { from: "markdown", "data-dir": "/" }] },
    { query: ["parse-args", { args: ["-d", "x.yaml"] }] },
  ]);
  for (const a of answers) {
    assert.equal(a.error?.[0], "PandocOptionError", JSON.stringify(a));
  }
  assert.match(answers[0].error[1], /not allowed for untrusted code: filters/);
});

test("a filter calling pandoc: by default, the pandoc it runs in", async () => {
  const parse = await filter("parse");
  assert.equal(pandoc.convertWithFilters({ from: "markdown", to: "html" }, "```parse\n*a*\n```\n", [parse]),
               "<p><em>a</em></p>\n");
  // run outside a conversion: it has none
  const ctx = new TextEncoder().encode(JSON.stringify({ format: "html" }));
  assert.throws(() => parse(new TextEncoder().encode("{}"), ctx), /calls pandoc/);
});

// A tree for the directory tests, the working directory its work/:
//   top/{outside.txt, common/part.txt, work/{part.txt, sub/deep.txt, links}}
// and the variable LIBPANDOC_WASM_DIRS as given (undefined: unset), both
// restored after.
async function inTree(dirs, body) {
  const top = mkdtempSync(join(tmpdir(), "wasm-filter-dirs-"));
  const work = join(top, "work");
  mkdirSync(join(work, "sub"), { recursive: true });
  mkdirSync(join(top, "common"));
  writeFileSync(join(work, "part.txt"), "included");
  writeFileSync(join(work, "sub", "deep.txt"), "deeper");
  writeFileSync(join(top, "common", "part.txt"), "common");
  writeFileSync(join(top, "outside.txt"), "OUTSIDE");
  symlinkSync(join(top, "outside.txt"), join(work, "link.txt"));
  symlinkSync(top, join(work, "linkdir"));
  symlinkSync(join(work, "part.txt"), join(work, "inner-link.txt"));
  const before = process.cwd(), saved = process.env.LIBPANDOC_WASM_DIRS;
  if (dirs === undefined) delete process.env.LIBPANDOC_WASM_DIRS;
  else process.env.LIBPANDOC_WASM_DIRS = typeof dirs === "function" ? dirs(top) : dirs;
  process.chdir(work);
  try {
    // (the variable is read when the filter is made)
    const include = await filter("include", { stderr: () => {} });
    const run = (name) => pandoc.convertWithFilters({ from: "markdown", to: "plain" },
                                                    "```include\n" + name + "\n```\n", [include]).trim();
    await body({ top, work, run });
  } finally {
    process.chdir(before);
    if (saved === undefined) delete process.env.LIBPANDOC_WASM_DIRS;
    else process.env.LIBPANDOC_WASM_DIRS = saved;
    rmSync(top, { recursive: true, force: true });
  }
}
const missing = (run, name, hint = false) =>
  assert.throws(() => run(name), (e) => e instanceof PandocError && /exited with status 3/.test(e.message)
                && /given no directory/.test(e.message) === hint, name);

test("in Node, by default, no directory: an include fails, saying so", async () => {
  await inTree(undefined, ({ run }) => {
    assert.throws(() => run("part.txt"), (e) => e instanceof PandocError
      && /exited with status 3 \(it was given no directory: LIBPANDOC_WASM_DIRS\)$/.test(e.message));
  });
  await inTree("", ({ run }) => missing(run, "part.txt", true));
});

test("LIBPANDOC_WASM_DIRS: the working directory, read-only; nothing outside it", async () => {
  await inTree((top) => join(top, "work"), async ({ top, work, run }) => {
    assert.equal(run("part.txt"), "included");
    assert.equal(run("./part.txt"), "included");
    assert.equal(run("sub/deep.txt"), "deeper");
    assert.equal(run("sub/../part.txt"), "included");
    assert.equal(run(join(work, "part.txt")), "included");
    assert.equal(run("inner-link.txt"), "included"); // a link inside it
    for (const out of ["../outside.txt", join(top, "outside.txt"), "../common/part.txt", "link.txt",
                       "linkdir/outside.txt", "nonesuch"]) missing(run, out);
    // read-only: nothing written, not a new file, not over one
    const writer = await filter("misbehave", { stderr: () => {} });
    for (const name of ["new.txt", "part.txt"]) {
      assert.throws(() => pandoc.convertWithFilters({ from: "markdown", to: "plain" },
                                                    "```write\n" + name + "\n```\n", [writer]),
                    (e) => e instanceof PandocError && /exited with status 3/.test(e.message), name);
    }
    assert.equal(readFileSync(join(work, "part.txt"), "utf8"), "included");
    assert.throws(() => readFileSync(join(work, "new.txt")));
  });
  await inTree(".", ({ run }) => assert.equal(run("part.txt"), "included"));
});

test("LIBPANDOC_WASM_DIRS: the parent, reached through .. as natively; not normalised", async () => {
  await inTree((top) => top, ({ top, run }) => {
    assert.equal(run("../common/part.txt"), "common");
    assert.equal(run(join(top, "common", "part.txt")), "common");
    assert.equal(run("../outside.txt"), "OUTSIDE");
    assert.equal(run("part.txt"), "included"); // the working directory inside it, as .
    assert.equal(run("../work/part.txt"), "included");
    // wasi-libc matches names as written: these match "." (the working
    // directory), which they would leave
    missing(run, "./../common/part.txt");
    missing(run, "sub/../../common/part.txt");
  });
});

test("LIBPANDOC_WASM_DIRS: a sibling, and a list", async () => {
  await inTree("../common", ({ top, run }) => {
    assert.equal(run("../common/part.txt"), "common");
    assert.equal(run(join(top, "common", "part.txt")), "common");
    missing(run, "part.txt");
    missing(run, "../outside.txt");
    missing(run, "../common/../outside.txt");
  });
  await inTree(["../common", "."].join(delimiter), ({ run }) => {
    assert.equal(run("../common/part.txt"), "common");
    assert.equal(run("part.txt"), "included");
  });
});

test("LIBPANDOC_WASM_DIRS: a missing directory, or a file, is an error naming it", async () => {
  await inTree((top) => [join(top, "work"), join(top, "nonesuch")].join(delimiter), ({ top, run }) => {
    assert.throws(() => run("part.txt"), (e) => e instanceof PandocError
      && e.message.includes(`include.wasm: LIBPANDOC_WASM_DIRS: ${join(top, "nonesuch")} does not exist`));
  });
  await inTree("part.txt", ({ run }) => {
    assert.throws(() => run("part.txt"), /LIBPANDOC_WASM_DIRS: part.txt is not a directory/);
  });
});

test("node-dir: a stat that follows gives the file's type, one that doesn't the link's", () => {
  const top = mkdtempSync(join(tmpdir(), "libpandoc-stat-"));
  try {
    const dir = join(top, "dir");
    mkdirSync(dir);
    writeFileSync(join(dir, "file"), "12345");
    writeFileSync(join(top, "outside"), "x");
    symlinkSync("file", join(dir, "link"));
    symlinkSync(join("..", "outside"), join(dir, "out"));
    symlinkSync("nonesuch", join(dir, "dangling"));
    const d = nodeDirectory(dir);
    // (1: WASI's symlink_follow)
    const stat = (flags, name) => {
      const { ret, filestat } = d.path_filestat_get(flags, name);
      return ret || filestat.filetype;
    };
    assert.equal(stat(1, "link"), wasi.FILETYPE_REGULAR_FILE);
    assert.equal(stat(0, "link"), wasi.FILETYPE_SYMBOLIC_LINK);
    assert.equal(stat(1, "out"), wasi.ERRNO_PERM);
    assert.equal(stat(0, "out"), wasi.FILETYPE_SYMBOLIC_LINK);
    assert.equal(stat(1, "dangling"), wasi.ERRNO_NOENT);
    assert.equal(stat(0, "dangling"), wasi.FILETYPE_SYMBOLIC_LINK);
  } finally {
    rmSync(top, { recursive: true, force: true });
  }
});

test("preopens given, also [], replace LIBPANDOC_WASM_DIRS", async () => {
  await inTree(".", async ({ run }) => {
    assert.equal(run("part.txt"), "included");
    const blind = await filter("include", { preopens: [], stderr: () => {} });
    assert.throws(() => pandoc.convertWithFilters({ from: "markdown", to: "plain" }, "```include\npart.txt\n```\n", [blind]),
                  (e) => e instanceof PandocError && /exited with status 3 \(it was given no directory\)$/.test(e.message));
    const sub = await filter("include", { preopens: hostPreopens(["sub"]), stderr: () => {} });
    const runSub = (name) => pandoc.convertWithFilters({ from: "markdown", to: "plain" },
                                                       "```include\n" + name + "\n```\n", [sub]).trim();
    assert.equal(runSub("sub/deep.txt"), "deeper");
    missing(runSub, "part.txt");
  });
});

test("a filter's calls are sandboxed (LaTeX's \\input reads no file)", async () => {
  // a file pandoc itself can read: in its /tmp
  writeFileSync(join(pandoc.tmp, "secret.tex"), "SECRET");
  const tex = "\\input{/tmp/secret.tex}";
  assert.match(JSON.stringify(pandoc.readMany([tex], { from: "latex" })), /SECRET/);
  const answers = await calls([
    { read_many: [[tex], { from: "latex" }] },
    { convert: [{ from: "latex", to: "plain" }, tex] },
  ]);
  for (const a of answers) assert.doesNotMatch(JSON.stringify(a), /SECRET/);
});

test("a memory limit: its memory can't grow past it", async () => {
  const hog = await filter("misbehave", { maxMemory: 64 << 20, stderr: () => {} });
  assert.throws(() => pandoc.convertWithFilters({ from: "markdown", to: "plain" }, "```hog\n```\n", [hog]),
                (e) => e instanceof PandocError && /memory limit: 67108864 bytes/.test(e.message));
  assert.ok(hog.memory <= 64 << 20, `${hog.memory}`);
  // the filter failed, not libpandoc.wasm: the instance goes on
  assert.equal(pandoc.convert({ from: "markdown", to: "plain" }, "*still here*"), "still here\n");
  // within it, as without
  const upper = await filter("upper", { maxMemory: 64 << 20 });
  assert.equal(pandoc.convertWithFilters({ from: "markdown", to: "plain" }, "hi", [upper]), "HI\n");
  await assert.rejects(filter("upper", { maxMemory: 1 }), /over its limit/);
  assert.equal(parseMemory("64m"), 64 << 20);
  assert.equal(parseMemory(""), null);
  assert.throws(() => parseMemory("12x"));
});

// Consecutive filters, wasm ones too, are one exchange with pandoc: what one
// writes the next is given, unchecked, unless separateFilters.
test("wasm filters in a run give what they give apart, mixed with JS ones, in order", async () => {
  const [upper, modify, identity] = await Promise.all(["upper", "modify", "identity"].map((n) => filter(n)));
  const input = "# A head\n\nhello [link](x.md) `code`{.c}\n";
  const run = (fns, separateFilters) => pandoc.convertWithFilters({ from: "markdown", to: "plain" }, input, fns,
                                                                  { separateFilters });
  assert.equal(run([upper, modify], false), run([upper, modify], true));
  const push = (s) => (doc) => { doc.blocks.push({ t: "Para", c: [{ t: "Str", c: s }] }); return doc; };
  const mixed = [push("b"), upper, push("c"), identity, push("d")];
  assert.equal(run(mixed, false), run(mixed, true));
  assert.match(run(mixed, false), /HELLO.*\n\nB\n\nc\n\nd\n$/s);
});

test("what a filter on bytes wrote a wasm filter is given unchecked; failing on it, it says whose it was", async () => {
  const upper = await filter("upper", { stderr: () => {} });
  // (a function marked bytes, as a wasm filter's is, writing what isn't a document)
  const garble = Object.assign(() => "not a document", { bytes: true });
  const run = (separateFilters) => () => pandoc.convertWithFilters({ from: "markdown", to: "plain" }, "x",
                                                                     [garble, upper], { separateFilters });
  assert.throws(run(false), (e) => e instanceof PandocError
    && /fns\[1\]: upper\.wasm exited with status/.test(e.message)
    && /\(its input is what fns\[0\] wrote, unchecked: LIBPANDOC_SEPARATE_FILTERS=1 has pandoc check it\)/.test(e.message));
  // apart, pandoc refuses it after the first
  assert.throws(run(true), (e) => e instanceof PandocError && /invalid document/.test(e.message)
    && !/its input is what/.test(e.message));
});

// -- the environment ------------------------------------------------------------------

// The host's own variables, in a conversion to JSON.
const OWN = ["PANDOC_INPUT_FORMAT", "PANDOC_OUTPUT_FORMAT", "PANDOC_READER_OPTIONS",
  "PANDOC_SANDBOX", "PANDOC_VERSION", "PANDOC_WRITER_OPTIONS"];
// What the example filter `conversion` was told: its report (the names of
// the variables it sees, `env`, and the values of those named
// LIBPANDOC_TEST_..., `test-env`).
const told = (f, instance = pandoc, filtersJson = undefined) => {
  const options = { from: "markdown", to: "json", ...(filtersJson && { filters: filtersJson }) };
  const doc = JSON.parse(instance.convertWithFilters(options, "x", [f]));
  return { doc, told: JSON.parse(doc.blocks.at(-1).c[1]) };
};
// The variables it saw besides the host's own, and the LIBPANDOC_TEST_ values.
const seen = (f) => {
  const t = told(f).told;
  for (const n of OWN) assert.equal(t.env.filter((x) => x === n).length, 1, n);
  return [t.env.filter((n) => !OWN.includes(n)), t["test-env"]];
};
const quoted = (name) => JSON.stringify(name.includes("=") ? `${name.split("=", 1)[0]}=...` : name);
// The variables as given (undefined: unset) while `body` runs, then as they
// were (the tests of a file run one after another).
async function withEnv(vars, body) {
  const saved = Object.fromEntries(Object.keys(vars).map((k) => [k, process.env[k]]));
  const set = (vs) => {
    for (const [k, v] of Object.entries(vs)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  };
  set(vars);
  try {
    return await body();
  } finally {
    set(saved);
  }
}
const TEST_ENV = { LIBPANDOC_WASM_ENV: undefined, LIBPANDOC_TEST_MISSING: undefined, LIBPANDOC_TEST_A: "a",
  LIBPANDOC_TEST_B: "b", LIBPANDOC_TEST_SECRET: "canary" };

test("the environment: none of the process's by default, the host's own only", () => withEnv(TEST_ENV, async () => {
  const t = told(await filter("conversion")).told;
  assert.deepEqual([t.env, t["test-env"]], [OWN, {}]);
}));

test("the environment: given by name (the values when the filter runs) or with values", () => withEnv(TEST_ENV, async () => {
  const f = await filter("conversion", { env: ["LIBPANDOC_TEST_A", "LIBPANDOC_TEST_MISSING", "LIBPANDOC_TEST_A"] });
  await withEnv({ LIBPANDOC_TEST_A: "later" }, () => {
    assert.deepEqual(seen(f), [["LIBPANDOC_TEST_A"], { LIBPANDOC_TEST_A: "later" }]);
  });
  const g = await filter("conversion", { env: { LIBPANDOC_TEST_B: "given", LIBPANDOC_TEST_C: "c" } });
  assert.deepEqual(seen(g), [["LIBPANDOC_TEST_B", "LIBPANDOC_TEST_C"], { LIBPANDOC_TEST_B: "given", LIBPANDOC_TEST_C: "c" }]);
  for (const env of [[], {}]) assert.deepEqual(seen(await filter("conversion", { env })), [[], {}]);
}));

test("LIBPANDOC_WASM_ENV: read when the filter runs; the API's env replaces it", () => withEnv(TEST_ENV, async () => {
  const names = ",LIBPANDOC_TEST_A,,LIBPANDOC_TEST_MISSING,LIBPANDOC_TEST_B,LIBPANDOC_TEST_A,";
  const f = await withEnv({ LIBPANDOC_WASM_ENV: "LIBPANDOC_TEST_SECRET" }, () => filter("conversion"));
  await withEnv({ LIBPANDOC_WASM_ENV: names, LIBPANDOC_TEST_A: "later" }, () => {
    assert.deepEqual(seen(f), [["LIBPANDOC_TEST_A", "LIBPANDOC_TEST_B"], { LIBPANDOC_TEST_A: "later", LIBPANDOC_TEST_B: "b" }]);
  });
  assert.deepEqual(seen(f), [[], {}]); // (run with it unset)
  await withEnv({ LIBPANDOC_WASM_ENV: names }, async () => {
    for (const env of [[], {}]) assert.deepEqual(seen(await filter("conversion", { env })), [[], {}]);
    assert.deepEqual(seen(await filter("conversion", { env: ["LIBPANDOC_TEST_SECRET"] }))[1],
                     { LIBPANDOC_TEST_SECRET: "canary" });
    assert.deepEqual(seen(await filter("conversion", { env: { LIBPANDOC_TEST_C: "c" } }))[1], { LIBPANDOC_TEST_C: "c" });
  });
}));

test("the environment: the host's own variables win over a grant", () => withEnv(
  { ...TEST_ENV, PANDOC_SANDBOX: "yes", PANDOC_VERSION: "0" }, async () => {
    const fs = [await filter("conversion", { env: { PANDOC_VERSION: "0", PANDOC_SANDBOX: "yes" } }),
      await filter("conversion", { env: ["PANDOC_SANDBOX", "PANDOC_VERSION"] }),
      await filter("conversion")];
    for (const f of fs) {
      const t = await withEnv({ LIBPANDOC_WASM_ENV: "PANDOC_SANDBOX,PANDOC_VERSION" }, () => told(f).told);
      assert.deepEqual([t["pandoc-version"], t.sandbox, t.env], [version, "false", OWN]);
    }
  }));

test("the environment: what can't be a name is an error naming it, never a value", () => withEnv(TEST_ENV, async () => {
  for (const [entry, bad] of [["LIBPANDOC_TEST_A,A B", "A B"], [" LIBPANDOC_TEST_A", " LIBPANDOC_TEST_A"],
    ["A\tB", "A\tB"], ["LIBPANDOC_TEST_A=canary,B", "LIBPANDOC_TEST_A=canary"], ["=canary", "=canary"]]) {
    const f = await filter("conversion");
    await withEnv({ LIBPANDOC_WASM_ENV: entry }, () => assert.throws(() => told(f), (e) =>
      e.message.includes(`LIBPANDOC_WASM_ENV: not a variable's name: ${quoted(bad)}`) && !e.message.includes("canary")));
  }
  assert.equal(quoted("A B"), '"A B"');
  assert.equal(quoted("TOKEN=canary"), '"TOKEN=..."');
  for (const name of ["A B", "", "A\0B", " ", "LIBPANDOC_TEST_A=canary"]) {
    for (const env of [[name], { [name]: "canary" }]) {
      await assert.rejects(filter("conversion", { env }),
                           (e) => e.message === `conversion.wasm: not a variable's name: ${quoted(name)}`);
    }
  }
  await assert.rejects(filter("conversion", { env: { LIBPANDOC_TEST_C: "can\0ary" } }),
                       (e) => e.message === "conversion.wasm: LIBPANDOC_TEST_C: its value has a NUL");
  for (const env of ["LIBPANDOC_TEST_A", { LIBPANDOC_TEST_A: 1 }, [1], null]) {
    await assert.rejects(filter("conversion", { env }), (e) => e instanceof TypeError && !e.message.includes("LIBPANDOC_TEST_A"));
  }
}));

test("the environment: pandoc in libpandoc.wasm, and its Lua filters, don't get a grant", () => withEnv(
  { ...TEST_ENV, LIBPANDOC_WASM_ENV: "LIBPANDOC_TEST_A" }, async () => {
    const work = mkdtempSync(join(tmpdir(), "wasm-filter-env-"));
    try {
      writeFileSync(join(work, "env.lua"), "function Pandoc(doc)\n"
        + "  doc.meta.granted = tostring(os.getenv('LIBPANDOC_TEST_A'))\n"
        + "  doc.meta.tmpdir = tostring(os.getenv('TMPDIR'))\n"
        + "  return doc\nend\n");
      const instance = await load(path, { preopens: { "/work": work } });
      try {
        const f = await filter("conversion");
        const { doc, told: t } = told(f, instance, [{ type: "lua", path: "/work/env.lua" }, { type: "callback", index: 0 }]);
        assert.equal(doc.meta.granted.c, "nil");
        assert.notEqual(doc.meta.tmpdir.c, "nil");
        assert.deepEqual(t["test-env"], { LIBPANDOC_TEST_A: "a" });
      } finally {
        instance.close?.();
      }
    } finally {
      rmSync(work, { recursive: true, force: true });
    }
  }));

// The include step (libpandoc 1.15, panclude): "panclude" among
// options.filters, one of pandoc's own entries. An instance seeing `work/`
// as /work (its working directory), with part.md, a canary inside it (which
// the conversion's own step may read, a wasm filter's calls never) and one
// beside it, outside the preopens.
async function pancludeTree(f) {
  const top = mkdtempSync(join(tmpdir(), "wasm-filter-panclude-"));
  try {
    mkdirSync(join(top, "work"));
    writeFileSync(join(top, "work", "part.md"), "hello *from the part*\n");
    writeFileSync(join(top, "work", "inside.txt"), "CANARY-INSIDE\n");
    writeFileSync(join(top, "outside.txt"), "CANARY-OUTSIDE\n");
    const instance = await load(path, { preopens: { "/work": join(top, "work") } });
    instance.chdir("/work");
    try {
      await f(instance);
    } finally {
      instance.close();
    }
  } finally {
    rmSync(top, { recursive: true, force: true });
  }
}
const cb = (index) => ({ type: "callback", index });

test("panclude: then wasm filters given no directory, which see the included text after the block's own", () => pancludeTree(async (p) => {
  const parse = await filter("parse", { preopens: [] });
  const upper = await filter("upper", { preopens: [] });
  const doc = '```{.parse include="part.md"}\nbefore the part:\n```\n\n```{include="../outside.txt"}\nout\n```\n';
  const plain = (filters) => p.convertWithFilters({ to: "plain", filters }, doc, [parse, upper]);
  assert.equal(plain(["panclude", cb(0), cb(1)]), "BEFORE THE PART: HELLO FROM THE PART\n\n    out\n");
  assert.equal(plain([cb(0), cb(1)]), "BEFORE THE PART:\n\n    out\n");
  // roots given, as the module sees them (its preopens), relative or not
  for (const roots of [["/work"], ["."]]) {
    assert.equal(plain([{ type: "panclude", roots }, cb(0), cb(1)]), "BEFORE THE PART: HELLO FROM THE PART\n\n    out\n");
  }
  // pandoc's sandbox: only roots named
  const sandboxed = (filters) => p.abi.convert(JSON.stringify({ to: "plain", sandbox: true, filters }), doc);
  const [, , , , log] = sandboxed(["panclude"]);
  assert.ok(JSON.parse(log).every((m) => m.message.endsWith("there are no roots, so no file is included")), log);
  // a root wider than the preopens is no directory here: an error
  assert.throws(() => plain([{ type: "panclude", roots: ["/"] }, cb(0), cb(1)]),
                (e) => e instanceof PandocError && e.kind === "PandocOptionError" && /is not a directory/.test(e.message));
}));

test("panclude: one of pandoc's own entries, it ends a run of JS filters", () => pancludeTree(async (p) => {
  const seen = [];
  const look = (d) => { seen.push(JSON.stringify(d).includes("from the part")); return d; };
  p.convertWithFilters({ to: "plain", filters: [cb(0), "panclude", cb(1), cb(2)] },
                       '```{include="part.md"}\n```\n', [look, look, look]);
  assert.deepEqual(seen, [false, true, true]);
}));

test("panclude: a wasm filter's own calls name it and read nothing", () => pancludeTree(async (p) => {
  const f = await filter("calls", { pandoc: p, preopens: [] });
  const part = '```{include="/work/inside.txt"}\nPLACEHOLDER\n```\n';
  const requests = [
    { convert: [{ to: "plain", filters: ["panclude"] }, part] },
    { convert: [{ to: "plain", filters: ["panclude"], untrusted: { "panclude-roots": ["/work"] } }, part] },
    { convert: [{ to: "plain", filters: ["panclude"], untrusted: false }, part] },
    { convert: [{ to: "plain", filters: ["panclude"], "panclude-roots": ["/work"] }, part] },
    { convert: [{ to: "plain", filters: [{ type: "panclude", roots: ["/work"] }] }, part] },
  ];
  const input = requests.map((r) => "```call\n" + JSON.stringify(r) + "\n```\n").join("\n");
  // the conversion's own step may read /work: the filter's calls may not
  const out = p.convertWithFilters({ to: "json", filters: [{ type: "panclude", roots: ["/work"] }, cb(0)] }, input, [f]);
  assert.doesNotMatch(out, /CANARY/);
  const answers = JSON.parse(out).blocks.map((b) => JSON.parse(b.c[1]));
  for (const a of answers.slice(0, 3)) assert.equal(a.ok?.trim(), "PLACEHOLDER", JSON.stringify(a));
  for (const a of answers.slice(3)) assert.equal(a.error?.[0], "PandocOptionError", JSON.stringify(a));
}));
