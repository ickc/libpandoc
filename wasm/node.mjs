// libpandoc.wasm in Node.js, with node:wasi.
//
//   import { load } from "./node.mjs";
//   const pandoc = await load("dist/wasm/libpandoc.wasm");
//   pandoc.convert({ from: "markdown", to: "html" }, "*hi*");
//   pandoc.close(); // or `using pandoc = await load(...)`
//
// pandoc writes its temporary files in /tmp, a real directory preopened for
// it (pandoc.tmp), made for this instance and removed with it: by close(),
// else when the instance is garbage-collected, else at the process's exit.
// `preopens` adds others, e.g. { "/work": process.cwd() }.

import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { isAbsolute, join, posix, relative, resolve, sep } from "node:path";
import { WASI } from "node:wasi";
import { start } from "./core.mjs";

export { PandocError, StoppedError } from "./core.mjs";

// the instances' directories not removed yet
const live = new Set();
const remove = (dir) => {
  if (!live.delete(dir)) return;
  try {
    rmSync(dir, { recursive: true, force: true });
  } catch {
    // at exit, or a directory someone else holds: nothing more to do
  }
};
// an instance dropped without close()
const dropped = new FinalizationRegistry(remove);
process.once("exit", () => [...live].forEach(remove));

// What node:wasi needs on Windows, around its imports.
//
// It can't list a directory (its fd_readdir fails), so pandoc couldn't
// remove the temporary one it makes for each call, and the call would fail:
// it is listed here, the directory each open descriptor names kept from the
// calls that open and close them (preopens take the descriptors from 3, in
// order).
//
// And it takes `\` in a path of the module's for a separator, where the
// module (which has POSIX paths) takes it for a character of a name: the
// include step's roots would be judged on another path than the one opened.
// No file's name has one on Windows, so such a path names nothing. A link's
// target is given to the module in its own terms: `/` between names, and an
// absolute one under the preopen holding it, else at no name the module has.
const NOENT = 44;
function windows(imports, preopens, memory) {
  const wasi = imports.wasi_snapshot_preview1;
  const original = { ...wasi };
  const hosts = Object.entries(preopens).map(([guest, host]) => [guest, resolve(host)]);
  const paths = new Map(hosts.map(([, host], i) => [3 + i, host]));
  const view = () => new DataView(memory().buffer);
  const bytes = (at, length) => new Uint8Array(memory().buffer, at, length);
  const string = (at, length) => new TextDecoder().decode(bytes(at, length).slice());

  // the calls that take paths, and where their arguments have them
  for (const [call, ...at] of [["path_open", 2], ["path_filestat_get", 2], ["path_filestat_set_times", 2],
    ["path_readlink", 1], ["path_create_directory", 1], ["path_remove_directory", 1], ["path_unlink_file", 1],
    ["path_rename", 1, 4], ["path_symlink", 3], ["path_link", 2, 5]]) {
    wasi[call] = (...args) =>
      at.some((i) => string(args[i], args[i + 1]).includes("\\")) ? NOENT : original[call](...args);
  }

  const open = wasi.path_open;
  wasi.path_open = (...args) => {
    const [fd, , at, length] = args;
    const name = string(at, length);
    const error = open(...args);
    if (error === 0 && paths.has(fd))
      paths.set(view().getUint32(args[8], true), resolve(paths.get(fd), name));
    return error;
  };
  wasi.fd_close = (fd) => {
    paths.delete(fd);
    return original.fd_close(fd);
  };
  wasi.fd_renumber = (from, to) => {
    const error = original.fd_renumber(from, to);
    if (error === 0) {
      if (paths.has(from)) paths.set(to, paths.get(from));
      else paths.delete(to);
      paths.delete(from);
    }
    return error;
  };

  const readlink = wasi.path_readlink;
  wasi.path_readlink = (...args) => {
    const [, , , at, length, used] = args;
    const error = readlink(...args);
    if (error !== 0) return error;
    let target = string(at, view().getUint32(used, true)).replace(/^\\\\\?\\/, "");
    if (isAbsolute(target)) {
      const inside = hosts.map(([guest, host]) => [guest, relative(host, target)])
        .find(([, rest]) => rest !== ".." && !rest.startsWith(`..${sep}`) && !isAbsolute(rest));
      target = inside ? posix.join(inside[0], inside[1].replaceAll("\\", "/")) : `/${target}`;
    }
    const link = new TextEncoder().encode(target.replaceAll("\\", "/")).subarray(0, length);
    bytes(at, link.length).set(link);
    view().setUint32(used, link.length, true);
    return 0;
  };

  wasi.fd_readdir = (fd, at, length, cookie, used) => {
    if (!paths.has(fd)) return 8; // EBADF
    let entries;
    try {
      entries = readdirSync(paths.get(fd), { withFileTypes: true });
    } catch (e) {
      return e.code === "ENOENT" ? NOENT : e.code === "ENOTDIR" ? 54 : 29; // else EIO
    }
    // each entry: the next one's cookie, inode (0: not known), name's
    // length and type, in 24 bytes, then the name; the last one may be cut
    // off, which tells the caller to ask for more
    let filled = 0;
    for (let i = Number(cookie); i < entries.length && filled < length; i++) {
      const e = entries[i];
      const name = new TextEncoder().encode(e.name);
      const entry = new Uint8Array(24 + name.length);
      const fields = new DataView(entry.buffer);
      fields.setBigUint64(0, BigInt(i + 1), true);
      fields.setUint32(16, name.length, true);
      fields.setUint8(20, e.isDirectory() ? 3 : e.isFile() ? 4 : e.isSymbolicLink() ? 7 : 0);
      entry.set(name, 24);
      const part = entry.subarray(0, length - filled);
      bytes(at + filled, part.length).set(part);
      filled += part.length;
    }
    view().setUint32(used, filled, true);
    return 0;
  };
}

/** `source`: the module's path, or a compiled WebAssembly.Module (a
 *  previous instance's `module`: loading again from it skips compiling).
 *  `preopens`: more directories, as node:wasi's (node:wasi follows
 *  symbolic links in them wherever they point: README.md). */
export async function load(source, { preopens } = {}) {
  const module = source instanceof WebAssembly.Module
    ? source
    : await WebAssembly.compile(await readFile(source));
  const tmp = mkdtempSync(join(tmpdir(), "libpandoc-wasm-"));
  live.add(tmp);
  let pandoc;
  try {
    const opened = { "/tmp": tmp, ...preopens };
    const wasi = new WASI({
      version: "preview1",
      args: ["libpandoc"],
      // PATH: none (pandoc looks for programs, such as a PDF engine, on it;
      // WASI runs none)
      env: { TMPDIR: "/tmp", PATH: "" },
      preopens: opened,
      returnOnExit: true,
    });
    const imports = wasi.getImportObject();
    let memory;
    if (process.platform === "win32") windows(imports, opened, () => memory);
    pandoc = await start(module, {
      imports,
      initialize: (instance) => {
        memory = instance.exports.memory;
        wasi.initialize(instance);
      },
    });
  } catch (e) {
    remove(tmp);
    throw e;
  }
  // (the exports are what every function of the instance holds)
  dropped.register(pandoc.exports, tmp, pandoc.exports);
  /** Stop this instance and remove its /tmp: every later call throws a
   *  StoppedError. */
  const close = () => {
    pandoc.close();
    dropped.unregister(pandoc.exports);
    remove(tmp);
  };
  return { ...pandoc, tmp, module, close, [Symbol.dispose]: close };
}
