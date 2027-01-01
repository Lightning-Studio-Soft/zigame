// The page's runtime for a zigame web build (docs/WEB.md -> "The page").
//
//   <canvas id="zigame"></canvas> <div id="zigame-message" hidden></div>
//   <script type="module">import { startGame } from "./zigame.js"; startGame();</script>
//
// startGame() does, in order: check for WebGPU (a plain sentence when there is none) -> fetch
// game.tar and zigame.wasm while the page acquires the adapter and device -> unpack the archive
// into an in-memory file system preopened at /game (read-only) and the player's saves at /saves
// (kept in localStorage) -> instantiate the module over this file's WASI and the WebGPU bridge
// -> zigame_web_start(width, height) -> one zigame_web_frame(dt) per requestAnimationFrame,
// with the keyboard (KeyboardEvent.code, mapped through the module's own key table), the
// pointer, the Gamepad API (Standard mapping), resizes (devicePixelRatio aware) and focus loss
// (every held key released) fed to the module in between, and the screens and the HUD painted
// over the canvas after every frame from `zigame_web_ui()` (web/zigame-ui.js, the design
// system's faces from `fonts/` beside the page), and the sound: an AudioContext at the rate the
// module mixes at (made before the start, resumed by the player's first key or click), the
// engine's mix pulled into an AudioWorklet (web/zigame-audio.js) after every frame, 80 ms ahead of
// the audio clock. Any failure stops the loop and says what happened on the page.
//
// Nothing here needs a bundler or npm; every export below is also usable (and tested) in Node
// (`node tools/web/page-tests.mjs`).
import { acquireGpu, createWebGpuBridge } from "./zigame-webgpu.js";
import { loadFaces, paintUi, imageLoader } from "./zigame-ui.js";
import { connectTouch, readTouchLayout } from "./zigame-touch.js";
import { connectTyping } from "./zigame-typing.js";
import { connectNet, joinTarget } from "./zigame-net.js";

/** The ABI version this page speaks (`zigame_web_version()`, src/web/web.zig). */
export const abiVersion = 1;

/** Where the page mounts the game and the saves (the module opens exactly these). */
export const gameMount = "/game";
export const savesMount = "/saves";

/** What `zigame_web_start` answers, in words (src/web/host.zig). */
export const startErrors = {
  [-1]: "the game's files are missing or project.json is broken",
  [-2]: "this game simulates 3D physics, and this build of it has no Jolt (it was built with -Dweb-jolt=false)",
  [-3]: "the game could not start",
  [-4]: "the game was already started",
};

// ---- WASI preview1 constants (lib/std/os/wasi.zig) -----------------------------------------
const E = {
  SUCCESS: 0, ACCES: 2, BADF: 8, EXIST: 20, FAULT: 21, INVAL: 28, IO: 29, ISDIR: 31, NAMETOOLONG: 37,
  NOENT: 44, NOSPC: 51, NOSYS: 52, NOTDIR: 54, NOTEMPTY: 55, NOTSUP: 58, PERM: 63, ROFS: 69, SPIPE: 70,
  XDEV: 75, NOTCAPABLE: 76,
};
/** The WASI errno values the shim answers with, by name (tests read them). */
export const wasiErrno = Object.freeze({ ...E });
const FILETYPE = { UNKNOWN: 0, CHARACTER_DEVICE: 2, DIRECTORY: 3, REGULAR_FILE: 4 };
const OFLAGS = { CREAT: 1, DIRECTORY: 2, EXCL: 4, TRUNC: 8 };
const FDFLAGS_APPEND = 1;
const ALL_RIGHTS = (1n << 29n) - 1n; // every rights_t flag, FD_DATASYNC .. SOCK_ACCEPT

/** Thrown by `proc_exit`: the module asked to end with `code`. */
export class WasiExit extends Error {
  constructor(code) {
    super(`the game module exited (${code})`);
    this.name = "WasiExit";
    this.code = code;
  }
}

// ---- ustar (src/package/archive.zig writes it) -------------------------------------------------
const BLOCK = 512;
const decoder = new TextDecoder();
const encoder = new TextEncoder();

function field(block, offset, length) {
  let end = offset;
  while (end < offset + length && block[end] !== 0) end++;
  return decoder.decode(block.subarray(offset, end));
}

function octal(block, offset, length) {
  const text = field(block, offset, length).trim();
  if (text.length === 0) return 0;
  if (!/^[0-7]+$/.test(text)) throw new Error("game.tar is damaged (a size or checksum is not a number)");
  return parseInt(text, 8);
}

/** A path an archive may carry: relative, `/`-separated, no `..`, no drive letter (archive.zig). */
export function safeArchivePath(path) {
  if (path.length === 0 || path.startsWith("/") || path.includes("\\") || /^[A-Za-z]:/.test(path)) return false;
  return !path.split("/").includes("..");
}

/**
 * Every entry of a ustar archive: `[{ path, kind: "file" | "directory" | "other", data }]`.
 * Throws a sentence for a damaged archive or an unsafe path (a "zip slip").
 */
export function readTar(bytes) {
  const entries = [];
  let at = 0;
  for (;;) {
    // Every archive ends in zero blocks; running out of bytes first is a cut-short download.
    if (at + BLOCK > bytes.length) throw new Error("game.tar is cut short (the download did not finish?)");
    const block = bytes.subarray(at, at + BLOCK);
    if (block.every((byte) => byte === 0)) break;
    let sum = 0;
    for (let index = 0; index < BLOCK; index++) sum += index >= 148 && index < 156 ? 32 : block[index];
    if (sum !== octal(block, 148, 8)) throw new Error("game.tar is damaged (a header's checksum does not match)");
    const name = field(block, 0, 100);
    const prefix = field(block, 345, 155);
    const path = prefix ? `${prefix}/${name}` : name;
    const size = octal(block, 124, 12);
    const type = String.fromCharCode(block[156] || 48);
    const kind = type === "0" ? "file" : type === "5" ? "directory" : "other";
    const clean = kind === "directory" ? path.replace(/\/+$/, "") : path;
    if (!safeArchivePath(clean)) throw new Error(`game.tar holds an unsafe path: ${path}`);
    at += BLOCK;
    // Every entry's data is skipped by its size: a pax or GNU long-name header ('x', 'L')
    // carries data too, and reading its first block as a header was "checksum does not match".
    if (at + size > bytes.length) throw new Error("game.tar is cut short (the download did not finish?)");
    entries.push({ path: clean, kind, data: kind === "file" ? bytes.slice(at, at + size) : new Uint8Array(0) });
    at += Math.ceil(size / BLOCK) * BLOCK;
  }
  return entries;
}

/** Name of the launch file inside game.tar (src/package/launch.zig). */
export const launchFileName = "zigame-launch.json";

/**
 * game.tar as the page uses it: the single-file payload's layout (`zigame-launch.json` first,
 * then the project under `game/`). Returns `{ launch, files }` — the launch file parsed (or
 * null) and the project's files by their path under `game/`.
 */
export function unpackGame(bytes) {
  const files = new Map();
  let launch = null;
  for (const entry of readTar(bytes)) {
    if (entry.kind !== "file") continue;
    if (entry.path === launchFileName) {
      try {
        launch = JSON.parse(decoder.decode(entry.data));
      } catch {
        throw new Error(`game.tar's ${launchFileName} is not JSON`);
      }
    } else if (entry.path.startsWith("game/")) {
      files.set(entry.path.slice("game/".length), entry.data);
    }
  }
  if (!files.has("project.json")) throw new Error("game.tar holds no game (there is no game/project.json in it)");
  return { launch, files };
}

// ---- the in-memory file system ------------------------------------------------------------------
let nextInode = 1n;
const nowNs = () => BigInt(Date.now()) * 1000000n;

function directoryNode() {
  return { type: "dir", children: new Map(), ino: nextInode++, mtime: nowNs() };
}

function fileNode(data = new Uint8Array(0)) {
  return { type: "file", data, size: data.length, ino: nextInode++, mtime: nowNs() };
}

/** A tree of directories and files in memory, read-only unless `writable`. */
export class MemoryFs {
  constructor({ writable = false } = {}) {
    this.root = directoryNode();
    this.writable = writable;
  }

  /** A file system holding `files` (a Map of `a/b.txt` -> bytes). */
  static fromFiles(files, options = {}) {
    const fs = new MemoryFs(options);
    for (const [path, data] of files) fs.writeFile(path.split("/"), data);
    return fs;
  }

  /** The node at `parts` (path components), or null. */
  lookup(parts) {
    let node = this.root;
    for (const part of parts) {
      if (node.type !== "dir") return null;
      node = node.children.get(part);
      if (!node) return null;
    }
    return node;
  }

  /** Every directory on the way to `parts` (created), returning the last. */
  makeDirectories(parts) {
    let node = this.root;
    for (const part of parts) {
      let child = node.children.get(part);
      if (!child) {
        child = directoryNode();
        node.children.set(part, child);
      }
      if (child.type !== "dir") throw new Error(`${parts.join("/")}: ${part} is a file`);
      node = child;
    }
    return node;
  }

  /** Create or replace the file at `parts` (parents created). */
  writeFile(parts, data) {
    const parent = this.makeDirectories(parts.slice(0, -1));
    parent.children.set(parts[parts.length - 1], fileNode(data));
  }

  /** The bytes of the file at `parts` (path components or `a/b`), or null. */
  readFile(parts) {
    const node = this.lookup(typeof parts === "string" ? parts.split("/") : parts);
    return node && node.type === "file" ? node.data.subarray(0, node.size) : null;
  }

  /** `[path, node]` for everything below the root, parents first, names sorted. */
  *walk(node = this.root, prefix = "") {
    for (const name of [...node.children.keys()].sort()) {
      const child = node.children.get(name);
      const path = prefix ? `${prefix}/${name}` : name;
      yield [path, child];
      if (child.type === "dir") yield* this.walk(child, path);
    }
  }
}

// ---- saves: a writable MemoryFs kept in localStorage ---------------------------------------------
function toBase64(bytes) {
  let binary = "";
  for (let at = 0; at < bytes.length; at += 0x8000) binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
  return btoa(binary);
}

function fromBase64(text) {
  const binary = atob(text);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

/**
 * The player's saves in a `Storage` (localStorage, or anything with its five members): one key
 * per file, `zigame-saves:<path under /saves>` holding the bytes in base64, and one per empty
 * folder (`…/` -> ""). `load` fills a MemoryFs from it; `save` writes what changed.
 *
 * **Only the keys this page read or wrote are its to change**: every game on
 * an origin (a jam host, GitHub Pages, `serve.mjs`) and a second tab of the same one share this
 * storage, and `save` used to delete every key its own fs did not hold — another game's saves
 * included — and to write back its stale copy over a newer one. A key it cannot read (not base64)
 * is skipped on load and left alone, instead of failing the whole load and being deleted after.
 */
export function storageSaves(storage, prefix = "zigame-saves:") {
  /** key -> the value this page last read or wrote there. */
  const known = new Map();
  const ownKeys = () => {
    const keys = [];
    for (let index = 0; index < storage.length; index++) {
      const key = storage.key(index);
      if (key !== null && key.startsWith(prefix)) keys.push(key);
    }
    return keys;
  };
  return {
    prefix,
    load(fs) {
      for (const key of ownKeys()) {
        const path = key.slice(prefix.length);
        const value = storage.getItem(key) ?? "";
        try {
          if (path.endsWith("/")) {
            const parts = path.slice(0, -1).split("/");
            if (!parts.every((part) => part && part !== "." && part !== "..")) continue;
            fs.makeDirectories(parts);
          } else if (safeArchivePath(path)) {
            fs.writeFile(path.split("/"), fromBase64(value));
          } else continue;
          known.set(key, value);
        } catch {
          // Unreadable here: not this page's to load, so not its to delete.
        }
      }
      return fs;
    },
    save(fs) {
      const wanted = new Map();
      for (const [path, node] of fs.walk()) {
        if (node.type === "file") wanted.set(path, toBase64(node.data.subarray(0, node.size)));
        else if (node.children.size === 0) wanted.set(`${path}/`, "");
      }
      for (const key of [...known.keys()]) {
        if (wanted.has(key.slice(prefix.length))) continue;
        storage.removeItem(key);
        known.delete(key);
      }
      for (const [path, value] of wanted) {
        const key = prefix + path;
        if (known.get(key) === value) continue;
        storage.setItem(key, value);
        known.set(key, value);
      }
    },
  };
}

/**
 * The page's localStorage, or null when the browser will not hand one over. A person who blocks
 * site data (for every site, or for the game's — itch.io's CDN) makes READING `localStorage`
 * throw a SecurityError; the game must still start, its saves kept for this visit only. `warn`
 * hears why, once.
 */
export function browserStorage(scope = globalThis, warn = (text) => console.warn(text)) {
  try {
    return scope.localStorage ?? null;
  } catch (error) {
    warn(`this browser does not let the game keep saved games (${error.message}); they last until this tab closes`);
    return null;
  }
}

// ---- WASI preview1 over those file systems -----------------------------------------------------

/** `a/./b/../c` -> ["a", "c"]; null when it climbs above the root. */
function normalize(path) {
  const parts = [];
  for (const part of path.split("/")) {
    if (part === "" || part === ".") continue;
    if (part === "..") {
      if (parts.length === 0) return null;
      parts.pop();
    } else parts.push(part);
  }
  return parts;
}

/**
 * A `wasi_snapshot_preview1` implementation for one module instance.
 *
 * `preopens` is `[{ path: "/game", fs: MemoryFs, onChange?: () => void }]` — fds 3, 4, … in
 * that order; `onChange` runs after anything under that mount was written (the saves persist
 * there). stdout and stderr go to `log(line, fd)` a line at a time. Returns `{ imports(module),
 * setMemory(memory), missing }`: `imports(module)` answers every WASI function the module names,
 * the ones this shim lacks with ENOSYS (listed in `missing`).
 */
export function createWasi({ args = ["zigame"], env = {}, preopens = [], log = (line) => console.log(line) } = {}) {
  let memory = null;
  let view = null;
  let bytes = null;
  const mem = () => {
    if (view === null || view.buffer !== memory.buffer) {
      view = new DataView(memory.buffer);
      bytes = new Uint8Array(memory.buffer);
    }
    return view;
  };
  const u8 = () => (mem(), bytes);
  const setU32 = (address, value) => mem().setUint32(address, value >>> 0, true);
  const setU64 = (address, value) => mem().setBigUint64(address, BigInt(value), true);
  const getU32 = (address) => mem().getUint32(address, true);
  // Addresses are wasm32 `u32`s: a JS number from an `i32` parameter is negative past 2 GiB, and
  // `subarray` of a negative start reads from the END of memory — another path. Out of range is
  // null (E.FAULT), never a wrong file.
  const readString = (address, length) => {
    const start = address >>> 0;
    const count = length >>> 0;
    if (start + count > u8().length) return null;
    return decoder.decode(u8().subarray(start, start + count));
  };

  const mounts = preopens.map((preopen) => ({ ...preopen, parts: normalize(preopen.path) ?? [] }));
  const byDepth = [...mounts].sort((left, right) => right.parts.length - left.parts.length);
  const fds = new Map();
  const lines = { 1: "", 2: "" };
  const streams = { 1: new TextDecoder(), 2: new TextDecoder() };
  for (const fd of [0, 1, 2]) fds.set(fd, { kind: "stdio" });
  mounts.forEach((mount, index) => fds.set(3 + index, { kind: "dir", node: mount.fs.root, mount, parts: [], preopen: true }));
  let nextFd = 3 + mounts.length;
  const argBytes = args.map((arg) => encoder.encode(`${arg}\0`));
  const envBytes = Object.entries(env).map(([key, value]) => encoder.encode(`${key}=${value}\0`));

  const changed = (mount) => {
    if (mount.onChange) mount.onChange();
  };

  /** `{ mount, parts }` for `path` seen from directory fd `dir`, or an errno. */
  function resolve(dir, path) {
    if (path.length === 0) return E.NOENT;
    const absolute = path.startsWith("/");
    const full = normalize(absolute ? path : [...dir.mount.parts, ...dir.parts, path].join("/"));
    if (full === null) return E.NOTCAPABLE;
    const mount = byDepth.find((candidate) => candidate.parts.every((part, index) => full[index] === part));
    if (!mount) return E.NOTCAPABLE;
    // A relative path never leaves the mount its directory is in (the WASI capability rule).
    if (!absolute && mount !== dir.mount) return E.NOTCAPABLE;
    return { mount, parts: full.slice(mount.parts.length) };
  }

  function directoryFd(fd) {
    const entry = fds.get(fd);
    if (!entry) return E.BADF;
    if (entry.kind !== "dir") return E.NOTDIR;
    return entry;
  }

  function resolveAt(fd, pointer, length) {
    const dir = directoryFd(fd);
    if (typeof dir === "number") return dir;
    const path = readString(pointer, length);
    if (path === null) return E.FAULT;
    return resolve(dir, path);
  }

  function writeStat(address, node, kind) {
    u8().fill(0, address, address + 64);
    setU64(address + 8, node ? node.ino : 0n);
    mem().setUint8(address + 16, kind === "stdio" ? FILETYPE.CHARACTER_DEVICE : node.type === "dir" ? FILETYPE.DIRECTORY : FILETYPE.REGULAR_FILE);
    setU64(address + 24, 1n);
    setU64(address + 32, node && node.type === "file" ? BigInt(node.size) : 0n);
    const time = node ? node.mtime : 0n;
    setU64(address + 40, time);
    setU64(address + 48, time);
    setU64(address + 56, time);
  }

  function iovecs(pointer, count) {
    const list = [];
    for (let index = 0; index < count; index++) list.push({ base: getU32(pointer + index * 8), length: getU32(pointer + index * 8 + 4) });
    return list;
  }

  function readInto(node, position, vectors) {
    let total = 0;
    for (const { base, length } of vectors) {
      const available = Math.max(0, Math.min(length, node.size - position - total));
      u8().set(node.data.subarray(position + total, position + total + available), base);
      total += available;
      if (available < length) break;
    }
    return total;
  }

  function ensureCapacity(node, size) {
    if (size <= node.data.length) return;
    const grown = new Uint8Array(Math.max(size, node.data.length * 2, 64));
    grown.set(node.data.subarray(0, node.size));
    node.data = grown;
  }

  function writeFrom(node, position, vectors) {
    let total = 0;
    for (const { length } of vectors) total += length;
    ensureCapacity(node, position + total);
    let at = position;
    for (const { base, length } of vectors) {
      node.data.set(u8().subarray(base, base + length), at);
      at += length;
    }
    if (position > node.size) node.data.fill(0, node.size, position);
    node.size = Math.max(node.size, position + total);
    node.mtime = nowNs();
    return total;
  }

  function writeOut(fd, vectors) {
    let total = 0;
    for (const { base, length } of vectors) {
      lines[fd] += streams[fd].decode(u8().subarray(base, base + length), { stream: true });
      total += length;
    }
    let newline;
    while ((newline = lines[fd].indexOf("\n")) >= 0) {
      log(lines[fd].slice(0, newline), fd);
      lines[fd] = lines[fd].slice(newline + 1);
    }
    return total;
  }

  function openFile(fd) {
    const entry = fds.get(fd);
    if (!entry) return E.BADF;
    if (entry.kind === "dir") return E.ISDIR;
    return entry;
  }

  const wasi = {
    args_sizes_get(countPointer, sizePointer) {
      setU32(countPointer, argBytes.length);
      setU32(sizePointer, argBytes.reduce((sum, arg) => sum + arg.length, 0));
      return E.SUCCESS;
    },
    args_get(argvPointer, bufferPointer) {
      let at = bufferPointer;
      argBytes.forEach((arg, index) => {
        setU32(argvPointer + index * 4, at);
        u8().set(arg, at);
        at += arg.length;
      });
      return E.SUCCESS;
    },
    environ_sizes_get(countPointer, sizePointer) {
      setU32(countPointer, envBytes.length);
      setU32(sizePointer, envBytes.reduce((sum, entry) => sum + entry.length, 0));
      return E.SUCCESS;
    },
    environ_get(environPointer, bufferPointer) {
      let at = bufferPointer;
      envBytes.forEach((entry, index) => {
        setU32(environPointer + index * 4, at);
        u8().set(entry, at);
        at += entry.length;
      });
      return E.SUCCESS;
    },
    clock_res_get(id, resolutionPointer) {
      setU64(resolutionPointer, 1000n);
      return E.SUCCESS;
    },
    clock_time_get(id, precision, timePointer) {
      const nanoseconds = id === 0 ? nowNs() : BigInt(Math.round(performance.now() * 1e6));
      setU64(timePointer, nanoseconds);
      return E.SUCCESS;
    },
    random_get(pointer, length) {
      for (let at = 0; at < length; at += 65536) crypto.getRandomValues(u8().subarray(pointer + at, pointer + Math.min(length, at + 65536)));
      return E.SUCCESS;
    },
    sched_yield() {
      return E.SUCCESS;
    },
    proc_exit(code) {
      throw new WasiExit(code);
    },
    poll_oneoff(inPointer, outPointer, count, eventsPointer) {
      // A page cannot block: every clock and fd subscription is answered at once.
      for (let index = 0; index < count; index++) {
        const subscription = inPointer + index * 48;
        const event = outPointer + index * 32;
        u8().fill(0, event, event + 32);
        setU64(event, mem().getBigUint64(subscription, true));
        mem().setUint8(event + 10, mem().getUint8(subscription + 8));
      }
      setU32(eventsPointer, count);
      return E.SUCCESS;
    },

    fd_prestat_get(fd, pointer) {
      const entry = fds.get(fd);
      if (!entry || !entry.preopen) return E.BADF;
      mem().setUint8(pointer, 0);
      setU32(pointer + 4, encoder.encode(entry.mount.path).length);
      return E.SUCCESS;
    },
    fd_prestat_dir_name(fd, pointer, length) {
      const entry = fds.get(fd);
      if (!entry || !entry.preopen) return E.BADF;
      const name = encoder.encode(entry.mount.path);
      if (length < name.length) return E.NAMETOOLONG;
      u8().set(name, pointer);
      return E.SUCCESS;
    },
    fd_fdstat_get(fd, pointer) {
      const entry = fds.get(fd);
      if (!entry) return E.BADF;
      u8().fill(0, pointer, pointer + 24);
      mem().setUint8(pointer, entry.kind === "stdio" ? FILETYPE.CHARACTER_DEVICE : entry.kind === "dir" ? FILETYPE.DIRECTORY : FILETYPE.REGULAR_FILE);
      mem().setUint16(pointer + 2, entry.append ? FDFLAGS_APPEND : 0, true);
      setU64(pointer + 8, ALL_RIGHTS);
      setU64(pointer + 16, ALL_RIGHTS);
      return E.SUCCESS;
    },
    fd_fdstat_set_flags(fd, flags) {
      const entry = fds.get(fd);
      if (!entry) return E.BADF;
      entry.append = (flags & FDFLAGS_APPEND) !== 0;
      return E.SUCCESS;
    },
    fd_fdstat_set_rights(fd) {
      return fds.has(fd) ? E.SUCCESS : E.BADF;
    },
    fd_filestat_get(fd, pointer) {
      const entry = fds.get(fd);
      if (!entry) return E.BADF;
      writeStat(pointer, entry.node ?? null, entry.kind);
      return E.SUCCESS;
    },
    fd_filestat_set_size(fd, size) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind !== "file") return E.INVAL;
      if (!entry.mount.fs.writable) return E.ROFS;
      const length = Number(size);
      ensureCapacity(entry.node, length);
      if (length > entry.node.size) entry.node.data.fill(0, entry.node.size, length);
      entry.node.size = length;
      entry.node.mtime = nowNs();
      entry.dirty = true;
      return E.SUCCESS;
    },
    fd_filestat_set_times(fd) {
      return fds.has(fd) ? E.SUCCESS : E.BADF;
    },
    fd_advise(fd) {
      return fds.has(fd) ? E.SUCCESS : E.BADF;
    },
    fd_allocate(fd, offset, length) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind !== "file") return E.INVAL;
      if (!entry.mount.fs.writable) return E.ROFS;
      const size = Number(offset) + Number(length);
      ensureCapacity(entry.node, size);
      if (size > entry.node.size) {
        entry.node.data.fill(0, entry.node.size, size);
        entry.node.size = size;
      }
      return E.SUCCESS;
    },
    fd_read(fd, iovs, count, readPointer) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind === "stdio") {
        if (fd !== 0) return E.BADF;
        setU32(readPointer, 0); // stdin: always at its end
        return E.SUCCESS;
      }
      const read = readInto(entry.node, entry.position, iovecs(iovs, count));
      entry.position += read;
      setU32(readPointer, read);
      return E.SUCCESS;
    },
    fd_pread(fd, iovs, count, offset, readPointer) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind !== "file") return E.SPIPE;
      setU32(readPointer, readInto(entry.node, Number(offset), iovecs(iovs, count)));
      return E.SUCCESS;
    },
    fd_write(fd, iovs, count, writtenPointer) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind === "stdio") {
        if (fd !== 1 && fd !== 2) return E.BADF;
        setU32(writtenPointer, writeOut(fd, iovecs(iovs, count)));
        return E.SUCCESS;
      }
      if (!entry.mount.fs.writable) return E.ROFS;
      const position = entry.append ? entry.node.size : entry.position;
      const written = writeFrom(entry.node, position, iovecs(iovs, count));
      entry.position = position + written;
      entry.dirty = true;
      setU32(writtenPointer, written);
      return E.SUCCESS;
    },
    fd_pwrite(fd, iovs, count, offset, writtenPointer) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind !== "file") return E.SPIPE;
      if (!entry.mount.fs.writable) return E.ROFS;
      setU32(writtenPointer, writeFrom(entry.node, Number(offset), iovecs(iovs, count)));
      entry.dirty = true;
      return E.SUCCESS;
    },
    fd_seek(fd, offset, whence, positionPointer) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind !== "file") return E.SPIPE;
      const base = whence === 0 ? 0 : whence === 1 ? entry.position : whence === 2 ? entry.node.size : NaN;
      const position = base + Number(offset);
      if (!Number.isFinite(position) || position < 0) return E.INVAL;
      entry.position = position;
      setU64(positionPointer, BigInt(position));
      return E.SUCCESS;
    },
    fd_tell(fd, positionPointer) {
      const entry = openFile(fd);
      if (typeof entry === "number") return entry;
      if (entry.kind !== "file") return E.SPIPE;
      setU64(positionPointer, BigInt(entry.position));
      return E.SUCCESS;
    },
    fd_sync(fd) {
      const entry = fds.get(fd);
      if (!entry) return E.BADF;
      if (entry.dirty) {
        entry.dirty = false;
        changed(entry.mount);
      }
      return E.SUCCESS;
    },
    fd_datasync(fd) {
      return wasi.fd_sync(fd);
    },
    fd_close(fd) {
      const entry = fds.get(fd);
      if (!entry) return E.BADF;
      fds.delete(fd);
      if (entry.dirty) changed(entry.mount);
      return E.SUCCESS;
    },
    fd_renumber(from, to) {
      const entry = fds.get(from);
      if (!entry || !fds.has(to)) return E.BADF;
      fds.set(to, entry);
      fds.delete(from);
      return E.SUCCESS;
    },
    fd_readdir(fd, pointer, length, cookie, usedPointer) {
      const entry = fds.get(fd);
      if (!entry) return E.BADF;
      if (entry.kind !== "dir") return E.NOTDIR;
      const names = [...entry.node.children.keys()].sort();
      let used = 0;
      for (let index = Number(cookie); index < names.length && used < length; index++) {
        const child = entry.node.children.get(names[index]);
        const name = encoder.encode(names[index]);
        const record = new Uint8Array(24 + name.length);
        const header = new DataView(record.buffer);
        header.setBigUint64(0, BigInt(index + 1), true);
        header.setBigUint64(8, child.ino, true);
        header.setUint32(16, name.length, true);
        header.setUint8(20, child.type === "dir" ? FILETYPE.DIRECTORY : FILETYPE.REGULAR_FILE);
        record.set(name, 24);
        // The last record may be cut: a full buffer tells the caller to ask again.
        const fits = Math.min(record.length, length - used);
        u8().set(record.subarray(0, fits), pointer + used);
        used += fits;
      }
      setU32(usedPointer, used);
      return E.SUCCESS;
    },

    path_open(fd, lookupFlags, pathPointer, pathLength, oflags, rightsBase, rightsInheriting, fdflags, fdPointer) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      const { mount, parts } = target;
      let node = mount.fs.lookup(parts);
      let wrote = false;
      if (node) {
        if ((oflags & OFLAGS.CREAT) && (oflags & OFLAGS.EXCL)) return E.EXIST;
        if ((oflags & OFLAGS.DIRECTORY) && node.type !== "dir") return E.NOTDIR;
        if (node.type === "dir" && (oflags & OFLAGS.TRUNC)) return E.ISDIR;
        if (node.type === "file" && (oflags & OFLAGS.TRUNC)) {
          if (!mount.fs.writable) return E.ROFS;
          node.size = 0;
          node.mtime = nowNs();
          wrote = true;
        }
      } else {
        if (!(oflags & OFLAGS.CREAT)) return E.NOENT;
        if (!mount.fs.writable) return E.ROFS;
        if (oflags & OFLAGS.DIRECTORY) return E.INVAL;
        if (parts.length === 0) return E.ISDIR;
        const parent = mount.fs.lookup(parts.slice(0, -1));
        if (!parent) return E.NOENT;
        if (parent.type !== "dir") return E.NOTDIR;
        node = fileNode();
        parent.children.set(parts[parts.length - 1], node);
        wrote = true;
      }
      const handle = nextFd++;
      fds.set(handle, {
        kind: node.type === "dir" ? "dir" : "file",
        node,
        mount,
        parts,
        position: 0,
        append: (fdflags & FDFLAGS_APPEND) !== 0,
        dirty: wrote,
      });
      setU32(fdPointer, handle);
      return E.SUCCESS;
    },
    path_filestat_get(fd, flags, pathPointer, pathLength, pointer) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      const node = target.mount.fs.lookup(target.parts);
      if (!node) return E.NOENT;
      writeStat(pointer, node, node.type);
      return E.SUCCESS;
    },
    path_filestat_set_times(fd, flags, pathPointer, pathLength) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      return target.mount.fs.lookup(target.parts) ? E.SUCCESS : E.NOENT;
    },
    path_create_directory(fd, pathPointer, pathLength) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      const { mount, parts } = target;
      if (parts.length === 0 || mount.fs.lookup(parts)) return E.EXIST;
      if (!mount.fs.writable) return E.ROFS;
      const parent = mount.fs.lookup(parts.slice(0, -1));
      if (!parent) return E.NOENT;
      if (parent.type !== "dir") return E.NOTDIR;
      parent.children.set(parts[parts.length - 1], directoryNode());
      changed(mount);
      return E.SUCCESS;
    },
    path_remove_directory(fd, pathPointer, pathLength) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      const { mount, parts } = target;
      const node = mount.fs.lookup(parts);
      if (!node) return E.NOENT;
      if (node.type !== "dir") return E.NOTDIR;
      if (!mount.fs.writable || parts.length === 0) return parts.length === 0 ? E.PERM : E.ROFS;
      if (node.children.size > 0) return E.NOTEMPTY;
      mount.fs.lookup(parts.slice(0, -1)).children.delete(parts[parts.length - 1]);
      changed(mount);
      return E.SUCCESS;
    },
    path_unlink_file(fd, pathPointer, pathLength) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      const { mount, parts } = target;
      const node = mount.fs.lookup(parts);
      if (!node) return E.NOENT;
      if (node.type === "dir") return E.ISDIR;
      if (!mount.fs.writable) return E.ROFS;
      mount.fs.lookup(parts.slice(0, -1)).children.delete(parts[parts.length - 1]);
      changed(mount);
      return E.SUCCESS;
    },
    path_rename(fd, oldPointer, oldLength, newFd, newPointer, newLength) {
      const from = resolveAt(fd, oldPointer, oldLength);
      if (typeof from === "number") return from;
      const to = resolveAt(newFd, newPointer, newLength);
      if (typeof to === "number") return to;
      if (from.mount !== to.mount) return E.XDEV;
      const { mount } = from;
      const node = mount.fs.lookup(from.parts);
      if (!node) return E.NOENT;
      if (!mount.fs.writable || from.parts.length === 0 || to.parts.length === 0) return E.ROFS;
      const parent = mount.fs.lookup(to.parts.slice(0, -1));
      if (!parent) return E.NOENT;
      if (parent.type !== "dir") return E.NOTDIR;
      const existing = parent.children.get(to.parts[to.parts.length - 1]);
      if (existing === node) return E.SUCCESS;
      if (existing) {
        if (existing.type === "dir" && node.type !== "dir") return E.ISDIR;
        if (existing.type !== "dir" && node.type === "dir") return E.NOTDIR;
        if (existing.type === "dir" && existing.children.size > 0) return E.NOTEMPTY;
      }
      // A directory may not move inside itself.
      if (node.type === "dir" && to.parts.length > from.parts.length && from.parts.every((part, index) => to.parts[index] === part)) return E.INVAL;
      mount.fs.lookup(from.parts.slice(0, -1)).children.delete(from.parts[from.parts.length - 1]);
      parent.children.set(to.parts[to.parts.length - 1], node);
      changed(mount);
      return E.SUCCESS;
    },
    path_readlink(fd, pathPointer, pathLength) {
      const target = resolveAt(fd, pathPointer, pathLength);
      if (typeof target === "number") return target;
      return target.mount.fs.lookup(target.parts) ? E.INVAL : E.NOENT; // nothing here is a link
    },
    path_link() {
      return E.NOTSUP;
    },
    path_symlink() {
      return E.NOTSUP;
    },
  };

  const missing = [];
  return {
    /** Every WASI function this shim implements (the import object for any module). */
    functions: wasi,
    /** WASI functions a module imported that this shim answers with ENOSYS. */
    missing,
    /** The `wasi_snapshot_preview1` import object for `module`. */
    imports(module) {
      const imports = {};
      for (const entry of WebAssembly.Module.imports(module)) {
        if (entry.module !== "wasi_snapshot_preview1" || entry.kind !== "function") continue;
        if (entry.name in wasi) {
          imports[entry.name] = wasi[entry.name];
        } else {
          missing.push(entry.name);
          imports[entry.name] = () => E.NOSYS;
        }
      }
      return imports;
    },
    /** Point the shim at the instance's memory (call before the module runs). */
    setMemory(instanceMemory) {
      memory = instanceMemory;
      view = null;
    },
    /** Open descriptors (tests read them). */
    fds,
  };
}

// ---- input -------------------------------------------------------------------------------------

function cString(memory, pointer) {
  if (!pointer) return null;
  const all = new Uint8Array(memory.buffer);
  let end = pointer;
  while (all[end] !== 0) end++;
  return decoder.decode(all.subarray(pointer, end));
}

/**
 * The module's key table: `KeyboardEvent.code` -> the index `zigame_web_key` takes. Read from
 * the module itself (`zigame_web_key_count` / `_key_code`), so the page and the engine can never
 * disagree about it.
 */
export function readKeyTable(exports) {
  const table = new Map();
  const count = exports.zigame_web_key_count();
  for (let index = 0; index < count; index++) {
    const code = cString(exports.memory, exports.zigame_web_key_code(index));
    if (code) table.set(code, index);
  }
  return table;
}

/** Standard Gamepad buttons (0-16), and the one some have after them (17), as the ABI's bit mask. */
export function gamepadButtons(gamepad) {
  let mask = 0;
  gamepad.buttons.forEach((button, index) => {
    if (index < 32 && (button.pressed || button.value > 0.5)) mask |= 1 << index;
  });
  return mask >>> 0;
}

/**
 * One pad's report in `zigame_web_gamepad`'s argument order after the pad index: buttons, left
 * x/y, right x/y (down is positive, as the Gamepad API gives it), left and right trigger 0..1.
 */
export function gamepadReport(gamepad) {
  const axis = (index) => gamepad.axes[index] ?? 0;
  const trigger = (index) => gamepad.buttons[index]?.value ?? 0;
  return [gamepadButtons(gamepad), axis(0), axis(1), axis(2), axis(3), trigger(6), trigger(7)];
}

/**
 * Who made a controller, as `zigame_web_gamepad_about` takes it: 0 nobody can tell, 1 Xbox,
 * 2 PlayStation, 3 Nintendo, 4 Steam Deck. The game draws its buttons as they are printed on it.
 * A browser puts the maker's number in the id ("Vendor: 054c Product: 0ce6" in Chromium,
 * "054c-0ce6-…" in Firefox) or only a name (Safari).
 */
export function gamepadMaker(gamepad) {
  const id = String(gamepad.id ?? "");
  const vendor = (/vendor: *([0-9a-f]{1,4})/i.exec(id) ?? /^([0-9a-f]{1,4})-[0-9a-f]{1,4}-/i.exec(id))?.[1].toLowerCase().padStart(4, "0");
  const makers = { "045e": 1, "054c": 2, "057e": 3, "28de": 4 };
  if (makers[vendor]) return makers[vendor];
  if (/steam deck/i.test(id)) return 4;
  if (/playstation|dualsense|dualshock/i.test(id)) return 2;
  if (/nintendo|switch|joy-con/i.test(id)) return 3;
  return /xbox|xinput/i.test(id) ? 1 : 0;
}

/** The motors the browser can reach: 1 those in the hands, 2 those in the triggers, 3 both. */
export function gamepadMotors(gamepad) {
  const actuator = gamepad.vibrationActuator;
  if (typeof actuator?.playEffect !== "function") return 0;
  // Before a browser said which effects there are, there was one.
  const effects = Array.from(actuator.effects ?? ["dual-rumble"]);
  return (effects.includes("dual-rumble") ? 1 : 0) | (effects.includes("trigger-rumble") ? 2 : 0);
}

/**
 * A rumble of the game's on this controller: each motor 0..1 (low is the heavy one) and the
 * seconds, nothing to stop. A page may ask for five seconds at a time and no more; one that has
 * gone, or a page that is hidden, says no, which is nobody's error.
 */
export function playRumble(gamepad, [low, high, left, right, seconds]) {
  const motors = gamepadMotors(gamepad);
  if (motors === 0) return;
  const actuator = gamepad.vibrationActuator;
  const quiet = seconds <= 0 || (low <= 0 && high <= 0 && left <= 0 && right <= 0);
  const effect = { startDelay: 0, duration: quiet ? 0 : Math.min(seconds * 1000, 5000), strongMagnitude: quiet ? 0 : low, weakMagnitude: quiet ? 0 : high };
  try {
    const told = quiet && typeof actuator.reset === "function"
      ? actuator.reset()
      : (motors & 2) !== 0
        ? actuator.playEffect("trigger-rumble", { ...effect, leftTrigger: quiet ? 0 : left, rightTrigger: quiet ? 0 : right })
        : actuator.playEffect("dual-rumble", effect);
    told?.catch?.(() => {});
  } catch {
    // As above.
  }
}

/**
 * The game's menus in this person's own voice, for a player who turned "read menus aloud" on: what
 * the game wants said is asked for after every frame. `!` cuts the last line short, alone it is
 * only quiet; `+` waits for it, here: a browser would say every line it was ever given. The newest
 * four wait. A browser without a voice says nothing.
 *
 * Only a voice of this machine: some browsers list others that speak through a server, and a game's
 * words stay here (docs/PRIVACY.md).
 */
export function readAloud({ exports, decoder = new TextDecoder(), speech = globalThis.speechSynthesis, Utterance = globalThis.SpeechSynthesisUtterance, activation = globalThis.navigator?.userActivation, language = globalThis.navigator?.language ?? "" }) {
  let waiting = [];
  let spoke = false;
  const stop = () => {
    waiting = [];
    if (spoke) speech.cancel();
    // What is said next waits for nobody, whatever the browser says it is still at.
    spoke = false;
  };
  const ownVoice = () => {
    const local = speech.getVoices().filter((voice) => voice.localService);
    const spoken = (tag) => tag.split(/[-_]/)[0].toLowerCase();
    return local.find((voice) => voice.default) ?? local.find((voice) => spoken(voice.lang) === spoken(language)) ?? local[0];
  };
  const frame = () => {
    if (typeof exports.zigame_web_spoken !== "function") return;
    for (let pointer = exports.zigame_web_spoken() >>> 0; pointer !== 0; pointer = exports.zigame_web_spoken() >>> 0) {
      const line = decoder.decode(new Uint8Array(exports.memory.buffer, pointer, exports.zigame_web_spoken_len() >>> 0));
      if (line[0] !== "+") stop();
      if (line.length > 1) waiting = [...waiting.slice(-3), line.slice(1)];
    }
    if (waiting.length === 0 || typeof speech?.speak !== "function" || typeof Utterance !== "function") return;
    // No page speaks before the first key or click, and a browser finds its voices only after the
    // page has begun: a title screen's words wait for both.
    if (activation?.hasBeenActive === false) return;
    if (spoke && (speech.speaking || speech.pending)) return;
    const voice = ownVoice();
    if (!voice) return;
    const said = new Utterance(waiting.shift());
    said.voice = voice;
    said.lang = voice.lang;
    speech.speak(said);
    spoke = true;
  };
  return { frame, stop };
}

let colorFilters = 0;

/**
 * **A player's own change of the picture's colours** (docs/CONTROLS.md → "Colours"), over everything
 * the game shows: `pieces()` is its canvas, the one with its screens and the controls on the glass, as
 * they are now. `show(colors)` once a frame with the frame's `colors`, three rows of what the new red,
 * green and blue take of the old ones and what is added, over linear light, or nothing. The page's own
 * filters do the work, and it has none until somebody asks for one.
 */
export function colorFilter({ page, canvas, pieces }) {
  const space = "http://www.w3.org/2000/svg";
  let svg = null;
  let matrix = null;
  let id = "";
  let shown = "";
  const changed = new Set();
  const show = (colors) => {
    const values = Array.isArray(colors) && colors.length === 12 && colors.every(Number.isFinite)
      ? [0, 4, 8].map((row) => `${colors[row]} ${colors[row + 1]} ${colors[row + 2]} 0 ${colors[row + 3]}`).join(" ") + " 0 0 0 1 0"
      : "";
    if (!values && changed.size === 0) return;
    if (values && !svg) {
      id = `zigame-colors-${++colorFilters}`;
      svg = page.createElementNS(space, "svg");
      // Nothing to see, and not `display: none`: some browsers then have no filter either.
      svg.setAttribute("width", "0");
      svg.setAttribute("height", "0");
      svg.setAttribute("aria-hidden", "true");
      svg.style.position = "absolute";
      const filter = page.createElementNS(space, "filter");
      filter.setAttribute("id", id);
      filter.setAttribute("color-interpolation-filters", "linearRGB");
      for (const [name, value] of [["x", "0"], ["y", "0"], ["width", "100%"], ["height", "100%"]]) filter.setAttribute(name, value);
      matrix = page.createElementNS(space, "feColorMatrix");
      matrix.setAttribute("type", "matrix");
      filter.appendChild(matrix);
      svg.appendChild(filter);
      canvas.insertAdjacentElement("afterend", svg);
    }
    if (!values) {
      for (const piece of changed) piece.style.filter = "";
      changed.clear();
    } else {
      if (values !== shown) matrix.setAttribute("values", values);
      for (const piece of pieces()) {
        if (!piece || changed.has(piece)) continue;
        piece.style.filter = `url("#${id}")`;
        changed.add(piece);
      }
    }
    shown = values;
  };
  const remove = () => {
    show(null);
    svg?.remove();
    svg = null;
  };
  return { show, remove };
}

const modifierCodes = new Set(["ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight", "MetaLeft", "MetaRight"]);

/** How long a finger is held on a thing that has a menu before the menu opens, and how far it may stray. */
const holdMs = 500;
const holdSlack = 10;

/**
 * What is printed on this person's keys, for the game's prompts: a key's place is the same
 * everywhere, but where a US keyboard has W a French one has Z. The browser's own list tells it
 * where there is one (`keyboard`, Chromium's `navigator.keyboard`; a frame of another site may be
 * refused), and every key tells its own from its first press. Answers `tell(code, text)`.
 */
export function keyPrints({ exports, keys, keyboard = null }) {
  const told = new Map();
  const tell = (code, text) => {
    const index = keys.get(code);
    if (index === undefined || typeof text !== "string" || typeof exports.zigame_web_key_print !== "function") return;
    const capital = [...text.toLocaleUpperCase()];
    const print = capital.length === 1 ? capital[0] : text;
    // A name (`Enter`) and a dead key (`Dead`) are not what is printed there.
    if ([...print].length !== 1 || told.get(code) === print) return;
    told.set(code, print);
    exports.zigame_web_key_print(index, print.codePointAt(0));
  };
  try {
    keyboard?.getLayoutMap?.().then((map) => map.forEach((text, code) => tell(code, text)), () => {});
  } catch {
    // The presses tell.
  }
  return tell;
}

/**
 * Feed the keyboard, the pointer and the page's focus to the module. `target` receives keyboard,
 * blur and visibility events (the window), `canvas` the pointer; `typing` (zigame-typing.js) says
 * when the keys are a text field's. Returns `{ held, releaseAll, pollGamepads(getGamepads), follow,
 * afterFrame, detach }`.
 *
 * A finger has no right button. On a thing that has a menu (`menus` of the document `follow` takes)
 * its press waits: lifted it is a tap, moved it is a drag, and held still for `holdMs` it is the
 * right button. Anywhere else a touch presses at once.
 */
export function connectInput({ exports, keys, target, canvas, document: page = null, typing = null, keyboard = null, warn = (text) => console.warn(text), now = () => performance.now() }) {
  const held = new Set();
  /** Which key was sent for one that is down in a field: Ctrl+A is a letter, not a place. */
  const sentFor = new Map();
  const tellPrint = keyPrints({ exports, keys, keyboard });
  // A finger on the picture, not a mouse: the game's prompts then show what is on the glass. A
  // page that is never touched never says a word about it.
  let isTouched = false;
  const tellFinger = (down) => {
    if (down === isTouched || typeof exports.zigame_web_finger !== "function") return;
    isTouched = down;
    exports.zigame_web_finger(0, down ? 1 : 0);
  };
  let pointerButtons = 0;
  let menus = [];
  /** The finger whose press waits, or that is the right button. */
  let finger = null;
  let warnedNonStandard = false;
  let gamepadsRefused = false;
  // What the game was told each controller is, by its index.
  const told = new Map();
  const tellAbout = (pad) => {
    if (typeof exports.zigame_web_gamepad_about !== "function") return;
    const about = [gamepadMaker(pad), gamepadMotors(pad)];
    if (told.get(pad.index) === about.join()) return;
    told.set(pad.index, about.join());
    exports.zigame_web_gamepad_about(pad.index, ...about);
  };
  const rumble = (pad) => {
    const asked = exports.zigame_web_rumble?.(pad.index);
    if (asked) playRumble(pad, new Float32Array(exports.memory.buffer, asked, 5));
  };
  const listeners = [];
  const listen = (on, type, handler, options) => {
    on.addEventListener(type, handler, options);
    listeners.push(() => on.removeEventListener(type, handler, options));
  };
  const key = (code, down) => {
    const index = keys.get(code);
    if (index === undefined) return false;
    if (down) held.add(code);
    else held.delete(code);
    exports.zigame_web_key(index, down ? 1 : 0);
    return true;
  };
  const releaseAll = () => {
    for (const code of [...held]) key(code, false);
    finger = null;
    if (pointerButtons !== 0) {
      pointerButtons = 0;
      exports.zigame_web_pointer(-1, -1, 0);
      tellFinger(false);
    }
  };
  const canvasPoint = (event) => {
    const rect = canvas.getBoundingClientRect();
    const scaleX = rect.width > 0 ? canvas.width / rect.width : 1;
    const scaleY = rect.height > 0 ? canvas.height / rect.height : 1;
    return [(event.clientX - rect.left) * scaleX, (event.clientY - rect.top) * scaleY];
  };
  const report = (x, y, buttons) => {
    pointerButtons = buttons;
    exports.zigame_web_pointer(x, y, buttons);
  };
  const pointer = (event) => {
    const buttons = event.buttons >>> 0;
    const [x, y] = canvasPoint(event);
    if (event.pointerType === "touch") tellFinger(buttons !== 0);
    if (!finger || event.pointerId !== finger.id) return report(x, y, buttons);
    const waits = !finger.isMenu;
    if (buttons === 0) {
      finger = null;
      // Down and up before the next frame: the game keeps a press for the step that is to see it.
      if (waits) report(x, y, 1);
      return report(x, y, 0);
    }
    if (!waits) return report(x, y, 2);
    if (Math.hypot(event.clientX - finger.clientX, event.clientY - finger.clientY) <= holdSlack) return;
    finger = null;
    report(x, y, buttons);
  };
  const waitsAt = (event) => {
    if (event.pointerType !== "touch") return false;
    tellFinger(true);
    if (finger) {
      // Two fingers hold no menu open.
      finger = null;
      return false;
    }
    const [x, y] = canvasPoint(event);
    if (!menus.some(([left, top, wide, tall]) => x >= left && y >= top && x < left + wide && y < top + tall)) return false;
    finger = { id: event.pointerId, x, y, clientX: event.clientX, clientY: event.clientY, since: now(), isMenu: false };
    report(x, y, 0);
    return true;
  };

  listen(target, "keydown", (event) => {
    if (typing?.isOn()) {
      const code = typing.codeOf(event);
      if (typing.isOurs(event, code)) event.preventDefault();
      if (code && !event.repeat && key(code, true)) sentFor.set(event.code, code);
      return;
    }
    // A browser shortcut (Ctrl+R, Cmd+W) stays the browser's; a game key never scrolls the page.
    const shortcut = (event.ctrlKey || event.metaKey) && !modifierCodes.has(event.code);
    if (event.repeat) {
      if (keys.has(event.code) && !shortcut) event.preventDefault();
      return;
    }
    if (!event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey && !event.getModifierState?.("AltGraph")) tellPrint(event.code, event.key);
    if (key(event.code, true) && !shortcut) event.preventDefault();
  });
  listen(target, "keyup", (event) => {
    const code = sentFor.get(event.code) ?? event.code;
    sentFor.delete(event.code);
    if (key(code, false)) event.preventDefault();
  });
  // Focus loss: nothing stays held that the player can no longer release.
  listen(target, "blur", releaseAll);
  if (page) {
    listen(page, "visibilitychange", () => {
      if (page.visibilityState === "hidden") releaseAll();
    });
  }
  if (canvas) {
    listen(canvas, "pointermove", pointer);
    listen(canvas, "pointerdown", (event) => {
      // (While a field is typed in the page's own element has the keyboard, and keeps it.)
      if (typing?.isOn()) event.preventDefault();
      else if (typeof canvas.focus === "function") canvas.focus();
      if (!waitsAt(event)) pointer(event);
    });
    listen(canvas, "pointerup", pointer);
    // The browser took the finger for itself: that is no tap.
    listen(canvas, "pointercancel", () => {
      finger = null;
      report(-1, -1, 0);
    });
    listen(canvas, "pointerleave", (event) => {
      // A lifted finger is not a pointer leaving the game: a touch's pointerleave follows its
      // pointerup before the frame that would see the tap, which then pressed nothing. It stays
      // where it was lifted, as a phone browser leaves its hover (docs/WEB.md -> "Touch controls").
      if (event.pointerType === "touch") return;
      report(-1, -1, 0);
    });
    listen(canvas, "contextmenu", (event) => event.preventDefault());
    // The wheel turns the game's lists and cameras, never the page around it; with Ctrl it is the
    // browser's zoom. A notch is 100 pixels, 3 lines or a page, whichever the browser counts in.
    listen(canvas, "wheel", (event) => {
      if (event.ctrlKey) return;
      const notch = [100, 3, 1][event.deltaMode] ?? 100;
      exports.zigame_web_wheel?.(-event.deltaY / notch);
      event.preventDefault();
    }, { passive: false });
  }

  return {
    held,
    releaseAll,
    /** A key by `KeyboardEvent.code`, as if the keyboard sent it; false for a key not in the table. */
    key,
    /** Each document that is painted: where the things with a menu are. */
    follow(frame) {
      menus = frame.menus ?? [];
    },
    /** Once a frame: a finger that was held long enough. */
    afterFrame() {
      if (!finger || finger.isMenu || now() - finger.since < holdMs) return;
      finger.isMenu = true;
      report(finger.x, finger.y, 2);
    },
    /** Report every connected Standard-mapping pad (call once per frame, before the frame); answers the pads it read (none when refused). */
    pollGamepads(getGamepads) {
      let pads = [];
      // A page embedded with the Gamepad API denied (`allow="gamepad 'none'"`, a Permissions-Policy
      // header) throws here; the policy holds for the page's life, so it is asked once.
      if (getGamepads && !gamepadsRefused) {
        try {
          pads = Array.from(getGamepads() ?? []);
        } catch (error) {
          gamepadsRefused = true;
          warn(`controllers are not available to the game on this page (${error.message}); it plays with the keyboard and the pointer`);
        }
      }
      for (const pad of pads) {
        if (!pad || !pad.connected || pad.index >= 4) continue;
        if (pad.mapping !== "standard") {
          if (!warnedNonStandard) warn(`controller "${pad.id}" has no standard mapping in this browser; it is ignored`);
          warnedNonStandard = true;
          continue;
        }
        tellAbout(pad);
        exports.zigame_web_gamepad(pad.index, ...gamepadReport(pad));
        // What the last frame's steps asked of its motors.
        rumble(pad);
      }
      // What was read (nothing when refused), for whatever else this frame asks of the pads —
      // never read them a second time outside this guard (`pollBeforeFrame`).
      return pads;
    },
    detach() {
      for (const remove of listeners.splice(0)) remove();
    },
  };
}

// ---- the keyboard's whereabouts ----------------------------------------------------------------

/**
 * "Click to play" over the game while its window does not have the keyboard. Embedded (itch.io's
 * cross-site iframe), a click anywhere else on the page around the game takes the keys — they go
 * to that page (Space and the arrows scroll it) and the game hears nothing; at the top level,
 * another window does the same. Shown on the window's `blur`, gone on its `focus`, on a key the
 * game hears or on a press on the canvas; a press on the hint gives the canvas the focus and
 * reaches nothing under it. Driven by those events alone, never by `document.hasFocus()`: in a
 * cross-site iframe that Chrome focused before the game's document loaded (itch's "Run game"),
 * it answers false while the keys already arrive.
 *
 * A `blur` in the first `settleMs` after the game took the keyboard is the page around it
 * focusing the iframe AFTER the game focused its canvas — itch.io does it 100 ms after "Run game",
 * and a reload with everything cached starts the game sooner. Chrome hands that to the game as a
 * `blur` with no `focus` while the keys still come (tools/web/embed_check.mjs reproduces it), so
 * the canvas takes the keyboard again instead of the hint coming up. Uses the page's
 * `#zigame-focus` when there is one. Returns `{ element, detach }`.
 */
export function focusHint({ document: page, target, canvas, text = "Click to play", settleMs = 500, now = () => performance.now() }) {
  let element = page.getElementById("zigame-focus");
  if (!element) {
    element = page.createElement("div");
    element.id = "zigame-focus";
    element.textContent = text;
    Object.assign(element.style, {
      position: "fixed", left: "50%", top: "16px", transform: "translateX(-50%)", zIndex: "2",
      padding: "10px 20px", borderRadius: "999px", background: "rgba(24, 26, 30, 0.92)", color: "#e8eaed",
      font: "600 15px/1.4 system-ui, -apple-system, \"Segoe UI\", sans-serif", cursor: "pointer", userSelect: "none",
    });
    element.setAttribute("role", "button");
    page.body.appendChild(element);
  }
  element.hidden = true;
  const installed = now();
  const listeners = [];
  const listen = (on, type, handler) => {
    on.addEventListener(type, handler);
    listeners.push(() => on.removeEventListener(type, handler));
  };
  const focusCanvas = () => {
    if (canvas && typeof canvas.focus === "function") canvas.focus();
  };
  const hide = () => {
    element.hidden = true;
  };
  listen(target, "blur", () => {
    if (now() - installed < settleMs) focusCanvas();
    else element.hidden = false;
  });
  listen(target, "focus", hide);
  listen(target, "keydown", hide);
  if (canvas) listen(canvas, "pointerdown", hide);
  listen(element, "pointerdown", (event) => {
    event.preventDefault();
    focusCanvas();
    hide();
  });
  return {
    element,
    detach() {
      for (const remove of listeners.splice(0)) remove();
      hide();
    },
  };
}

// ---- sound -------------------------------------------------------------------------------------

/** The AudioWorklet processor web/zigame-audio.js registers (its `processorName`). */
export const audioProcessorName = "zigame-mix";

/**
 * How far ahead of the audio clock the page keeps the mix: 80 ms. Enough to ride out a frame the
 * display drops; short enough that a sound a script starts is heard with the frame that asked.
 */
export const audioLeadSeconds = 0.08;

/**
 * Before each frame: report the pads to the module and, while the sound waits for a gesture, let
 * a pad press start it (browsers differ on whether it counts as one). The pads are read ONCE, by
 * `input.pollGamepads`, whose guard survives a host that denies the Gamepad API (itch.io-style
 * embeds can); a second `getGamepads()` here would throw past it and stop the game.
 */
export function pollBeforeFrame({ input, audio, getGamepads }) {
  const pads = input.pollGamepads(getGamepads);
  if (audio && audio.state !== "running" && anyButtonDown(pads)) audio.gesture();
  return pads;
}

/** Whether any button of any connected pad is down (a gamepad press tries to start the sound). */
export function anyButtonDown(pads) {
  for (const pad of Array.from(pads ?? [])) {
    if (!pad || !pad.connected) continue;
    if (pad.buttons.some((button) => button.pressed)) return true;
  }
  return false;
}

/**
 * The game's sound (docs/WEB.md -> "Sound"): an `AudioContext` made at the rate the module mixes
 * at, an `AudioWorkletNode` running web/zigame-audio.js, and the module's mix pulled into it.
 *
 * Call it BEFORE `zigame_web_start`: the context's `sampleRate` goes to `zigame_web_audio_rate`, so
 * the engine's mixer is made at the page's rate and nothing resamples after it (a rate the module
 * will not mix at is answered with the one it will, and the context is made again at that). The
 * browsers' autoplay rule keeps a new context suspended until the player does something, so a
 * `keydown`, `pointerdown`, `pointerup` or `touchend` (and `gesture()`, which the page calls for a
 * gamepad press) resumes it. `pump()` runs once per animation frame, after the frame: while the
 * context runs and the tab is visible it pulls exactly the frames the lead is short of — from the
 * worklet's last report of where its queue ends, plus the blocks posted since — and posts them as
 * one transferred block. A hidden tab suspends the context (and pulls nothing); visible resumes it.
 *
 * Answers null — the game plays silent — for a module with no audio exports (an older build, the
 * stand-in) or a browser with no Web Audio. Otherwise `{ rate, ready, pump, gesture, close, stats,
 * report, state }`: `report` is the worklet's last one (blocks, frames, underruns, rms …).
 */
export function connectAudio({
  exports, target = null, canvas = null, document: page = null,
  AudioContext: AudioContextClass = globalThis.AudioContext, AudioWorkletNode: AudioWorkletNodeClass = globalThis.AudioWorkletNode,
  processorUrl = new URL("./zigame-audio.js", import.meta.url), lead = audioLeadSeconds, warn = (text) => console.warn(text),
}) {
  const abi = ["zigame_web_audio", "zigame_web_audio_buffer", "zigame_web_audio_rate"];
  if (!abi.every((name) => typeof exports[name] === "function")) return null;
  if (!AudioContextClass || !AudioWorkletNodeClass) {
    warn("this browser has no Web Audio (AudioContext and AudioWorklet): the game plays without sound");
    return null;
  }
  let context;
  try {
    context = new AudioContextClass();
    const rate = exports.zigame_web_audio_rate(context.sampleRate) >>> 0;
    if (rate !== context.sampleRate) {
      context.close().catch(() => {});
      context = new AudioContextClass({ sampleRate: rate });
    }
  } catch (error) {
    warn(`the game's sound could not start (${error.message}); it plays without sound`);
    return null;
  }

  const hidden = () => page?.visibilityState === "hidden";
  const stats = { pulls: 0, blocks: 0, frames: 0 };
  const listeners = [];
  let node = null;
  let closed = false;
  let lastReport = null;
  let seq = 0;
  // Where the worklet's queue is known to end (`end`, a context frame) once block `seq` is in it;
  // null before the first block. Blocks posted after `seq` are in `pending` and come on top.
  let known = null;
  let pending = [];
  let suspendedByPage = false;

  const receive = (message) => {
    if (message?.type !== "report") return;
    lastReport = message;
    const end = message.frame + message.queued;
    if (known === null || message.seq > known.seq || (message.seq === known.seq && end >= known.end)) {
      known = { end, seq: message.seq };
      pending = pending.filter((block) => block.seq > message.seq);
    }
  };

  const ready = Promise.resolve()
    .then(() => context.audioWorklet.addModule(String(processorUrl)))
    .then(() => {
      if (closed) return;
      node = new AudioWorkletNodeClass(context, audioProcessorName, {
        numberOfInputs: 0,
        numberOfOutputs: 1,
        outputChannelCount: [2],
        processorOptions: { channels: 2 },
      });
      node.port.onmessage = (event) => receive(event.data);
      node.connect(context.destination);
    })
    .catch((error) => warn(`the game's sound could not start (${error.message}); it plays without sound`));

  const gesture = () => {
    if (closed || hidden() || context.state === "running" || context.state === "closed") return;
    context.resume().catch(() => {});
  };
  const listen = (on, type, handler) => {
    if (!on) return;
    on.addEventListener(type, handler);
    listeners.push(() => on.removeEventListener(type, handler));
  };
  listen(target, "keydown", gesture);
  for (const type of ["pointerdown", "pointerup", "touchend"]) listen(canvas ?? target, type, gesture);
  listen(page, "visibilitychange", () => {
    if (closed) return;
    if (hidden()) {
      if (context.state === "running") {
        suspendedByPage = true;
        context.suspend().catch(() => {});
      }
    } else if (suspendedByPage) {
      suspendedByPage = false;
      context.resume().catch(() => {});
    }
  });

  const pump = () => {
    if (closed || node === null || context.state !== "running" || hidden()) return 0;
    const rate = context.sampleRate;
    const now = Math.round(context.currentTime * rate);
    let end = known === null ? now : known.end;
    for (const block of pending) end += block.frames;
    if (end < now) {
      // The worklet ran dry (a stall): its queue is empty now, and what comes next starts now.
      known = { end: now, seq };
      pending = [];
      end = now;
    }
    const need = Math.round(lead * rate) - (end - now);
    if (need <= 0) return 0;
    const samples = new Float32Array(need * 2);
    let filled = 0;
    while (filled < need) {
      const written = exports.zigame_web_audio(need - filled) >>> 0;
      if (written === 0) break;
      const from = exports.zigame_web_audio_buffer() >>> 0;
      samples.set(new Float32Array(exports.memory.buffer, from, written * 2), filled * 2);
      filled += written;
      stats.pulls++;
    }
    if (filled === 0) return 0;
    const block = filled === need ? samples : samples.slice(0, filled * 2);
    if (known === null) known = { end: now, seq };
    seq++;
    pending.push({ seq, frames: filled });
    node.port.postMessage({ type: "block", seq, samples: block }, [block.buffer]);
    stats.blocks++;
    stats.frames += filled;
    return filled;
  };

  const close = () => {
    if (closed) return;
    closed = true;
    for (const remove of listeners.splice(0)) remove();
    context.close().catch(() => {});
  };

  return {
    /** The rate the module mixes at and the context plays at, in Hz. */
    rate: context.sampleRate,
    /** Resolves once the worklet is loaded and connected (pulling waits for it). */
    ready,
    pump,
    gesture,
    close,
    /** What the page pulled: `{ pulls, blocks, frames }`. */
    stats,
    /** The worklet's last report (null before the first). */
    get report() {
      return lastReport;
    },
    /** The context's state: "suspended" (waiting for a gesture), "running", "closed". */
    get state() {
      return context.state;
    },
    context,
  };
}

// ---- the canvas size ---------------------------------------------------------------------------

/**
 * Whether the person's system asks for less movement, to the module now and whenever they change it
 * (docs/UI.md -> "Movement"); a module from before that plays as it did. Returns `{ detach }`.
 */
export function followLessMotion({ exports, window: view }) {
  const wish = view.matchMedia?.("(prefers-reduced-motion: reduce)");
  if (!wish || typeof exports.zigame_web_less_motion !== "function") return { detach() {} };
  const tell = () => exports.zigame_web_less_motion(wish.matches ? 1 : 0);
  tell();
  wish.addEventListener?.("change", tell);
  return { detach: () => wish.removeEventListener?.("change", tell) };
}

/**
 * Which languages the person reads, the first one first, to a module that asks (docs/UI.md -> "In
 * more than one language"): a game that speaks several begins in one of them.
 */
export function tellLanguages({ exports, navigator: machine }) {
  if (typeof exports.zigame_web_languages !== "function" || typeof exports.zigame_web_text_block !== "function") return;
  const wished = machine?.languages?.length ? [...machine.languages].join(",") : `${machine?.language ?? ""}`;
  const room = new Uint8Array(exports.memory.buffer, exports.zigame_web_text_block() >>> 0, exports.zigame_web_text_room() >>> 0);
  exports.zigame_web_languages(new TextEncoder().encodeInto(wished, room).written);
}

/**
 * What a phone's notch, its rounded corners and its home bar cover of the canvas, told to the module
 * in the canvas's own pixels (docs/UI.md -> "Every window"): at once, when it is another, and when
 * `tell()` says that the canvas is another size. Returns `{ tell, detach }`.
 *
 * A page knows it from `env(safe-area-inset-*)`, which only a style can read: an element nobody sees
 * has them as its padding. It is as big as they are, so its size says when they change; twice the
 * left and the top one in it make a phone that is turned half round another size too.
 */
export function followEdges({ exports, canvas, document: page, window: view }) {
  if (typeof exports.zigame_web_edges !== "function" || !page?.body || typeof view.getComputedStyle !== "function") return { tell() {}, detach() {} };
  const inset = (side) => `env(safe-area-inset-${side},0px)`;
  const probe = page.createElement("div");
  probe.style.cssText = `position:fixed;visibility:hidden;pointer-events:none;box-sizing:content-box;width:calc(2*${inset("left")});height:calc(2*${inset("top")});`
    + ["left", "top", "right", "bottom"].map((side) => `padding-${side}:${inset(side)}`).join(";");
  page.body.appendChild(probe);
  let told = "0,0,0,0";
  const tell = () => {
    const style = view.getComputedStyle(probe);
    const box = canvas.getBoundingClientRect();
    if (!(box.width > 0)) return;
    const covers = (covered, clear) => Math.max(0, (Number.parseFloat(covered) || 0) - clear) * (canvas.width / box.width);
    const edges = [
      covers(style.paddingLeft, box.left), covers(style.paddingTop, box.top),
      covers(style.paddingRight, view.innerWidth - box.right), covers(style.paddingBottom, view.innerHeight - box.bottom),
    ];
    if (edges.join() === told) return;
    told = edges.join();
    exports.zigame_web_edges(...edges);
  };
  tell();
  const watcher = typeof view.ResizeObserver === "function" ? new view.ResizeObserver(tell) : null;
  watcher?.observe(probe, { box: "border-box" });
  return { tell, detach: () => (watcher?.disconnect(), probe.remove()) };
}

/** The canvas's size in device pixels: its CSS box times devicePixelRatio, at least 1x1. */
export function canvasPixels(canvas, ratio = globalThis.devicePixelRatio || 1) {
  const rect = canvas.getBoundingClientRect();
  return [Math.max(1, Math.round(rect.width * ratio)), Math.max(1, Math.round(rect.height * ratio))];
}

/**
 * Whether a frame's screens and HUD are another picture than the last one painted, so that one
 * that stands still is not read and painted sixty times a second. `around` is what else the
 * picture hangs on (the canvas's size, how many pictures have loaded); null always paints, and so
 * does the frame after it.
 */
export function newsOf() {
  let last = null;
  return (text, around) => {
    const now = around === null ? null : `${around} ${text}`;
    if (now !== null && now === last) return false;
    last = now;
    return true;
  };
}

/**
 * The pictures of the 3D models on the screens (docs/WEB.md -> "3D models on the screens"). A
 * widget's `model` says which picture is its own and which drawing of it: when that is a new one,
 * the module puts it into the canvas `from()`, and it is copied from there at once, because the
 * next one goes into the same. `make(width, height)` makes a canvas to keep it in.
 */
export function modelPictures({ exports, from, make = (width, height) => new OffscreenCanvas(width, height) }) {
  const kept = new Map();
  const isPlain = typeof exports.zigame_web_model !== "function";
  let turn = 0;
  const copy = (picture, held) => {
    if (exports.zigame_web_model(picture) !== 1) return null;
    const canvas = from();
    if (!canvas) return null;
    const own = held?.canvas ?? make(canvas.width, canvas.height);
    if (own.width !== canvas.width) own.width = canvas.width;
    if (own.height !== canvas.height) own.height = canvas.height;
    const context = own.getContext("2d");
    // In the place of what was there, holes and all.
    context.globalCompositeOperation = "copy";
    context.drawImage(canvas, 0, 0);
    return own;
  };
  /** Give each of `widgets` that shows a model its `picture`, and forget those nobody shows. */
  return (widgets) => {
    if (isPlain) return;
    turn += 1;
    for (const widget of widgets) {
      if (!widget.model) continue;
      const [picture, drawing] = widget.model;
      let held = kept.get(picture);
      if (held?.drawing !== drawing) {
        const canvas = copy(picture, held);
        if (!canvas) continue;
        held = { canvas, drawing };
        kept.set(picture, held);
      }
      held.turn = turn;
      widget.picture = held.canvas;
    }
    for (const [picture, held] of kept) if (held.turn !== turn) kept.delete(picture);
  };
}

// ---- the frame loop ----------------------------------------------------------------------------

/**
 * One `zigame_web_frame` per animation frame. `dt` is the time since the previous frame, capped
 * at 250 ms (the module caps its own steps too); `afterFrame(steps)` runs after each frame the
 * module answered, with the steps it made (the page paints the screens and the HUD there).
 * Stops when the module answers -2 (the game quit) or throws; `onStop({ reason, error })` says which. Returns `{ stop, stats }`.
 *
 * With `ready` the clock waits: it is asked after each frame, and until it has answered true no
 * time passes for the game (`dt` is 0, so it makes no step) and the next frame isn't asked for.
 * `whileWaiting()` runs after those frames in `afterFrame`'s place, `onReady()` once they end.
 */
export function runLoop({ exports, beforeFrame = () => {}, afterFrame = () => {}, onStop = () => {}, requestFrame = (callback) => requestAnimationFrame(callback), ready = null, whileWaiting = () => {}, onReady = () => {} }) {
  const stats = { frames: 0, steps: 0, running: true };
  let last = null;
  let waits = ready !== null;
  const stop = (reason, error = null) => {
    if (!stats.running) return;
    stats.running = false;
    onStop({ reason, error });
  };
  const tick = (now) => {
    if (!stats.running) return;
    const dt = last === null ? 0 : Math.min(Math.max(now - last, 0), 250);
    last = waits ? null : now;
    try {
      if (!waits) beforeFrame();
      const answer = exports.zigame_web_frame(dt);
      stats.frames++;
      if (answer === -2) return stop("quit");
      if (answer < 0) return stop("error", new Error(`zigame_web_frame answered ${answer}`));
      stats.steps += answer;
      if (waits) whileWaiting();
      else afterFrame(answer);
    } catch (error) {
      return stop("error", error);
    }
    if (!waits) return requestFrame(tick);
    // One that fails is no reason to stand still: an older zigame-webgpu.js, kept by the browser, has no count to ask for.
    ready().catch(() => true).then((isReady) => {
      if (!stats.running) return;
      if (isReady) {
        waits = false;
        onReady();
      }
      requestFrame(tick);
    });
  };
  requestFrame(tick);
  return { stop: () => stop("stopped"), stats };
}

/**
 * `runLoop`'s `ready`: whether all the pipelines the frames so far have asked for are made.
 *
 * A browser makes them after the calls that ask for them have returned, one after the other, and
 * the next picture waits for all of them: a game stood still for over a second right after its
 * first picture, and made a fifth of the steps of that time. Work given to the queue after them is
 * done only when they are, so that is waited for, until a frame asks for no new one (the second
 * frame does: what is kept from the first has its own). It never waits for ever: a lost device, a
 * refused wait, `patience` milliseconds or `most` frames end it, and the game goes on without.
 */
export function pipelinesReady({ asked, done, lost = new Promise(() => {}), patience = 20000, most = 8 }) {
  let made = 0;
  let frames = 0;
  return async () => {
    if (asked() === made || ++frames > most) return true;
    made = asked();
    let timer;
    const enough = new Promise((resolve) => (timer = setTimeout(() => resolve(true), patience)));
    try {
      return await Promise.race([done().then(() => false), lost.then(() => true), enough]);
    } catch {
      return true;
    } finally {
      clearTimeout(timer);
    }
  };
}

// ---- where the game's files come from ------------------------------------------------------------

/**
 * `?project=<url>` only when it names a folder of the page's OWN site (`serve.mjs`'s `game`):
 * a link to a published game's page with `?project=https://elsewhere/p` ran a stranger's
 * project under the real game's address and its saves. Null otherwise.
 */
export function sameOriginProject(value, pageUrl) {
  if (!value) return null;
  if (!pageUrl) return /^[a-z][a-z0-9+.-]*:|^\/\//i.test(value) ? null : value;
  try {
    const page = new URL(pageUrl);
    return new URL(value, page).origin === page.origin ? value : null;
  } catch {
    return null;
  }
}

/**
 * A project served as loose files (`node tools/web/serve.mjs`): `<projectUrl>/files.json` lists
 * them, each is fetched. Returns `{ launch: null, files }` with `files` by path under `game/`.
 */
export async function fetchProject(projectUrl) {
  const listing = await fetch(`${projectUrl}/files.json`);
  if (!listing.ok) throw new Error(`no project listing at ${projectUrl}/files.json (HTTP ${listing.status})`);
  const paths = await listing.json();
  const files = new Map();
  await Promise.all(paths.map(async (relative) => {
    const response = await fetch(`${projectUrl}/${relative.split("/").map(encodeURIComponent).join("/")}`);
    if (!response.ok) throw new Error(`${relative}: HTTP ${response.status}`);
    files.set(relative, new Uint8Array(await response.arrayBuffer()));
  }));
  return { launch: null, files };
}

/** `{ "/game/<path>": bytes }` (what the screens' painter reads fonts and pictures from) -> a Map by path. */
function filesFromObject(object) {
  const files = new Map();
  for (const [key, bytes] of Object.entries(object)) files.set(key.startsWith("/game/") ? key.slice("/game/".length) : key, bytes);
  return files;
}

// ---- the page ----------------------------------------------------------------------------------

/** Show `text` over the canvas (or hide the message with null). */
export function showMessage(element, text) {
  if (!element) return;
  element.textContent = text ?? "";
  element.hidden = text === null;
}

/** A log line's console level: the engine prefixes `error:` and `warning:`. */
function logLevel(line) {
  if (/\] (error|err):/.test(line) || /panic:/.test(line)) return "error";
  if (/\] (warning|warn):/.test(line)) return "warn";
  return "log";
}

/**
 * Start the game on this page. Options (all optional):
 *
 * - `canvas` (default `#zigame`), `message` (default `#zigame-message`; null shows nothing);
 * - where the game comes from: `files` (`{ "/game/<path>": bytes }`, already in memory), else
 *   `projectUrl` or `?project=<url>` (a `files.json` listing, `tools/web/serve.mjs`), else
 *   `archive` (default `game.tar` next to the page — what `zigame build --web` writes);
 * - `wasm` (default `zigame.wasm`), `fontsUrl` (where `fonts/*.ttf` sit, default next to the page);
 * - `storage` (default localStorage; null, or `?saves=off`, keeps saves for this visit only);
 * - `audio: false` (or `?audio=off`): no sound at all — no AudioContext is made;
 * - `drive: "manual"` (or `autoplay: false`, or `?drive=manual`): no animation loop — the caller
 *   steps with `frame(ms)` / `frames(n)`; `keyboardTarget` (default the window); `log(line)`
 *   receives the module's log lines too.
 *
 * Resolves to the game's controller — also `globalThis.zigame` — or null when it could not start
 * (the message says why, and `zigame.error`).
 */
export async function startGame(options = {}) {
  const page = globalThis.document;
  const canvas = options.canvas ?? page.getElementById("zigame");
  const message = options.message === undefined ? page?.getElementById("zigame-message") ?? null : options.message;
  const params = new URLSearchParams(globalThis.location?.search ?? "");
  const wasmUrl = options.wasm ?? options.wasmUrl ?? "zigame.wasm";
  const archiveUrl = options.archive ?? "game.tar";
  const projectUrl = options.projectUrl ?? sameOriginProject(params.get("project"), globalThis.location?.href);
  const fontsUrl = options.fontsUrl ?? "";
  const drive = options.drive ?? (options.autoplay === false ? "manual" : params.get("drive"));
  const sound = options.audio ?? params.get("audio") !== "off";
  const keyboardTarget = options.keyboardTarget ?? globalThis;
  const logLines = [];
  const controller = { state: "loading", error: null, log: logLines, exports: null, abi: null, stats: null, bridge: null, wasi: null, input: null, launch: null, audio: null };
  globalThis.zigame = controller;
  const fail = (text, error = null) => {
    controller.state = "failed";
    controller.error = text;
    const tail = logLines.filter((line) => logLevel(line) === "error").slice(-1)[0];
    showMessage(message, tail ? `${text}\n\n${tail}` : text);
    if (error) console.error(error);
    return null;
  };

  if (typeof navigator === "undefined" || !navigator.gpu) {
    // Outside: https://github.com/gpuweb/gpuweb/wiki/Implementation-Status, checked 2026-12-22
    return fail("This browser cannot run the game: it has no WebGPU. Use a current Chrome, Edge or Firefox, or Safari 26 or later, then reload this page. On Linux it also depends on the graphics card.");
  }
  showMessage(message, "Loading…");

  let gpu;
  let module;
  let files;
  try {
    const fetchBytes = async (url, what) => {
      const response = await fetch(url);
      if (!response.ok) throw new Error(`could not load ${what} (${url}: HTTP ${response.status})`);
      return new Uint8Array(await response.arrayBuffer());
    };
    const source = options.files ? Promise.resolve({ launch: null, files: filesFromObject(options.files) })
      : projectUrl ? fetchProject(projectUrl)
      : fetchBytes(archiveUrl, "the game's files").then((bytes) => unpackGame(bytes));
    [gpu, module, files] = await Promise.all([
      acquireGpu(),
      fetchBytes(wasmUrl, "the game module").then((bytes) => WebAssembly.compile(bytes)),
      source,
    ]);
  } catch (error) {
    return fail(`The game could not load: ${error.message}`, error);
  }
  controller.launch = files.launch;
  if (files.launch?.title && page) page.title = files.launch.title;
  // The screens' painter reads the project's fonts and pictures by `/game/<path>`.
  const byPath = Object.fromEntries([...files.files].map(([relative, bytes]) => [`${gameMount}/${relative}`, bytes]));

  const storage = options.storage !== undefined ? options.storage : params.get("saves") === "off" ? null : browserStorage();
  const saves = new MemoryFs({ writable: true });
  const keeper = storage ? storageSaves(storage) : null;
  if (keeper) {
    try {
      keeper.load(saves);
    } catch (error) {
      console.warn(`the saved games in this browser could not be read: ${error.message}`);
    }
  }
  const persist = () => {
    if (!keeper) return;
    try {
      keeper.save(saves);
    } catch (error) {
      console.warn(`the browser would not keep the saved game (${error.message}); it lasts until this tab closes`);
    }
  };

  const wasi = createWasi({
    args: ["zigame"],
    preopens: [
      { path: gameMount, fs: MemoryFs.fromFiles(files.files) },
      { path: savesMount, fs: saves, onChange: persist },
    ],
    log: (line) => {
      logLines.push(line);
      if (logLines.length > 200) logLines.shift();
      console[logLevel(line)](`[game] ${line}`);
      if (options.log) options.log(line);
    },
  });
  controller.wasi = wasi;

  let instance;
  try {
    const bridge = createWebGpuBridge({ ...gpu, canvas });
    controller.bridge = bridge;
    const provided = new Set(["wasi_snapshot_preview1", "wgpu"]);
    const imports = WebAssembly.Module.imports(module);
    const foreign = imports.filter((entry) => !provided.has(entry.module));
    if (foreign.length > 0) throw new Error(`the module needs ${foreign.map((entry) => `${entry.module}.${entry.name}`).join(", ")}, which this page does not provide (rebuild the page and the module together)`);
    // A module that draws imports from "wgpu" and is attached to the bridge; one that does not
    // (a simulation-only build) runs without it.
    const draws = imports.some((entry) => entry.module === "wgpu");
    instance = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: wasi.imports(module), wgpu: draws ? bridge.importsFor(module) : {} });
    wasi.setMemory(instance.exports.memory);
    if (draws) bridge.attach(instance);
  } catch (error) {
    return fail(`The game module could not start: ${error.message}`, error);
  }
  const exports = instance.exports;
  controller.exports = exports;
  controller.abi = exports;

  // The faces the screens are painted with (the design system's, beside the page, and the
  // project's own) load while the module starts; a face that does not load says so once.
  const paints = typeof exports.zigame_web_ui === "function" && typeof exports.zigame_web_ui_len === "function";
  const faces = paints ? loadFaces(byPath, { baseUrl: fontsUrl, log: (line) => console.warn(line) }) : Promise.resolve();

  let audio = null;
  try {
    const version = typeof exports.zigame_web_version === "function" ? exports.zigame_web_version() : 0;
    if (version !== abiVersion) throw new Error(`this page speaks version ${abiVersion} of the game module's interface and the module speaks ${version} (rebuild them together)`);
    if (typeof exports._initialize === "function") exports._initialize();
    // Sound first: the mixer is made at the AudioContext's rate when the game starts.
    audio = sound ? connectAudio({ exports, target: keyboardTarget, canvas, document: page }) : null;
    controller.audio = audio;
    const [width, height] = canvasPixels(canvas);
    const started = exports.zigame_web_start(width, height);
    if (started !== 0) {
      audio?.close();
      return fail(`The game did not start: ${startErrors[started] ?? `it answered ${started}`}.`);
    }
  } catch (error) {
    audio?.close();
    return fail(`The game stopped while starting: ${error.message}`, error);
  }
  await faces;

  // Joining a match (web/zigame-net.js, docs/WEB.md -> "Joining a match"): `?join=ws://<host>:<port>`
  // names a host started with `zigame net host <game> --ws-port <port>`; before the first frame, so
  // the match starts from the same world the host's does.
  const join = options.join ?? params.get("join");
  // "Loading…" stays until the clock starts; a match says how far it is itself, and whoever drives the page sees every frame.
  if (join || drive === "manual") showMessage(message, null);
  let net = null;
  if (join) {
    let url;
    try {
      url = joinTarget(join, globalThis.location?.protocol);
    } catch (error) {
      audio?.close();
      return fail(`This game cannot join: ${error.message}.`);
    }
    // No &model=: the page plays the host's (its welcome names it).
    net = connectNet({ exports, url, model: options.model ?? params.get("model"), show: (text) => showMessage(message, text) });
    if (net.error) {
      audio?.close();
      return fail(net.error);
    }
  }
  /** The match this page joined, or null: `{ url, state(), times, note() }`. */
  controller.net = net;

  const keys = readKeyTable(exports);
  // What is typed into a text field of the game goes through an element of the page
  // (web/zigame-typing.js, docs/WEB.md -> "Typing").
  const typing = connectTyping({ exports, canvas, document: page, key: (code, down) => input.key(code, down) });
  controller.typing = typing;
  const input = connectInput({ exports, keys, target: keyboardTarget, canvas, document: page, typing, keyboard: globalThis.navigator?.keyboard });
  controller.input = input;
  if (typeof canvas.focus === "function") canvas.focus();
  // Embedded, the page around the game may hold the keyboard: say so over the game (focusHint).
  const hint = page?.body ? focusHint({ document: page, target: keyboardTarget, canvas }) : null;
  // A touch screen: a stick and the game's buttons over it, played as a virtual pad
  // (web/zigame-touch.js, docs/WEB.md -> "Touch controls"); never on a desktop with a mouse.
  const touch = connectTouch({ exports, layout: readTouchLayout(exports, decoder), document: page, window: keyboardTarget, gesture: () => audio?.gesture() });
  controller.touch = touch;
  // `?record=1` (or `options.record`): record what the page feeds the game from frame 0, as
  // `zigame run --record` does; `controller.recording()` is the `.replay` so far.
  if ((options.record ?? params.get("record") === "1") && typeof exports.zigame_web_record === "function") {
    const recorded = exports.zigame_web_record();
    if (recorded !== 0) console.warn(`[web] the recording did not start (${recorded})`);
  }
  controller.recording = () => {
    const pointer = typeof exports.zigame_web_recording === "function" ? exports.zigame_web_recording() >>> 0 : 0;
    return pointer === 0 ? "" : decoder.decode(new Uint8Array(exports.memory.buffer, pointer, exports.zigame_web_recording_len() >>> 0));
  };

  // Resizes: the canvas follows its CSS box at the device's pixel ratio.
  let size = canvasPixels(canvas);
  const edges = followEdges({ exports, canvas, document: page, window: globalThis });
  const resize = () => {
    const next = canvasPixels(canvas);
    if (next[0] === size[0] && next[1] === size[1]) return;
    size = next;
    exports.zigame_web_resize(size[0], size[1]);
    edges.tell();
  };
  const observer = typeof ResizeObserver !== "undefined" ? new ResizeObserver(resize) : null;
  observer?.observe(canvas);
  globalThis.addEventListener("resize", resize);
  const wish = followLessMotion({ exports, window: globalThis });
  tellLanguages({ exports, navigator: globalThis.navigator });

  // The screens and the HUD (web/zigame-ui.js): a 2D canvas laid exactly over the game's, which
  // the pointer passes through, painted from `zigame_web_ui()` after every frame.
  let paint = () => {};
  let colors = null;
  let screens = null;
  if (paints && page) {
    const uiCanvas = page.createElement("canvas");
    uiCanvas.className = "zigame-ui";
    screens = uiCanvas;
    uiCanvas.style.position = "absolute";
    uiCanvas.style.pointerEvents = "none";
    canvas.insertAdjacentElement("afterend", uiCanvas);
    const uiContext = uiCanvas.getContext("2d");
    colors = colorFilter({ page, canvas, pieces: () => [canvas, uiCanvas, touch?.element()] });
    const images = new Map();
    const requestImage = imageLoader(byPath, images);
    const takePictures = modelPictures({ exports, from: () => controller.bridge.modelCanvas() });
    const isNews = newsOf();
    paint = (layers) => {
      uiCanvas.style.left = `${canvas.offsetLeft}px`;
      uiCanvas.style.top = `${canvas.offsetTop}px`;
      uiCanvas.style.width = `${canvas.clientWidth}px`;
      uiCanvas.style.height = `${canvas.clientHeight}px`;
      if (uiCanvas.width !== canvas.width || uiCanvas.height !== canvas.height) {
        uiCanvas.width = canvas.width;
        uiCanvas.height = canvas.height;
      }
      const pointer = exports.zigame_web_ui() >>> 0;
      if (pointer === 0) return;
      const text = decoder.decode(new Uint8Array(exports.memory.buffer, pointer, exports.zigame_web_ui_len() >>> 0));
      // What is on the glass already is not painted again.
      if (!isNews(text, layers ? null : `${uiCanvas.width} ${uiCanvas.height} ${images.size}`)) return;
      const frameUi = JSON.parse(text);
      // An `Image`'s picture, and a `Panel`'s (docs/UI.md -> "Styles and glow").
      for (const widget of frameUi.widgets) if (widget.texture) requestImage(widget.texture);
      takePictures(frameUi.widgets);
      paintUi(uiContext, frameUi, images, layers);
      typing?.follow(frameUi);
      input.follow(frameUi);
      colors.show(frameUi.colors);
    };
  }

  const voice = readAloud({ exports, decoder });
  const beforeFrame = () => {
    pollBeforeFrame({ input, audio, getGamepads: () => navigator.getGamepads?.() });
    touch?.beforeFrame();
  };
  // After each frame: the screens and the HUD, then the sound's lead topped up with the mix as the
  // frame left it.
  const afterFrame = (steps) => {
    touch?.afterFrame(steps);
    input.afterFrame();
    paint();
    typing?.tick();
    voice.frame();
    audio?.pump();
    net?.pump();
  };
  /** The state digest as 16 hex digits, as `zigame run --digest` prints it. */
  controller.digest = () => BigInt.asUintN(64, exports.zigame_web_digest()).toString(16).padStart(16, "0");
  /** Simulation steps since the start (a replay's frame number). */
  controller.frameCount = () => Number(BigInt.asUintN(64, exports.zigame_web_frame_count()));
  /** A key by its `KeyboardEvent.code`, as the keyboard would report it. */
  controller.key = (code, down) => input.key(code, down);
  /** A text into the field that is typed in, as the keyboard or a paste would give it. */
  controller.type = (text) => typing?.type(text);
  /** One pad's report: `{ buttons, leftx, lefty, rightx, righty, lefttrigger, righttrigger }`. */
  controller.gamepad = (pad, report) => exports.zigame_web_gamepad(pad, report.buttons ?? 0, report.leftx ?? 0, report.lefty ?? 0, report.rightx ?? 0, report.righty ?? 0, report.lefttrigger ?? 0, report.righttrigger ?? 0);
  /** Repaint the screens' layer: `{ labels, widgets }` picks what (both by default). */
  controller.paintUi = (layers) => paint(layers);
  /** The saves the game wrote, as `{ "/saves/<path>": bytes }`. */
  controller.saves = () => Object.fromEntries([...saves.walk()].filter(([, node]) => node.type === "file").map(([path, node]) => [`${savesMount}/${path}`, node.data.subarray(0, node.size)]));
  const detach = () => {
    input.detach();
    typing?.detach();
    touch?.detach();
    hint?.detach();
    voice.stop();
    colors?.remove();
    audio?.close();
    observer?.disconnect();
    wish.detach();
    edges.detach();
    globalThis.removeEventListener("resize", resize);
  };

  // Manual drive: no animation loop — whoever drives the page (a check, the gate harness) calls
  // `frame(ms)` or `frames(n)`, with real input between.
  if (drive === "manual") {
    controller.state = "ready";
    controller.stats = { frames: 0, steps: 0, running: false };
    let quit = false;
    controller.frame = (dtMs = 1000 / 60) => {
      if (quit) return -2;
      beforeFrame();
      const answer = exports.zigame_web_frame(dtMs);
      controller.stats.frames++;
      if (answer === -2) {
        quit = true;
        return answer;
      }
      if (answer < 0) throw new Error(`zigame_web_frame answered ${answer}`);
      controller.stats.steps += answer;
      afterFrame(answer);
      return answer;
    };
    controller.frames = (count, dtMs = 1000 / 60) => {
      let steps = 0;
      for (let frame = 0; frame < count; frame++) {
        const answer = controller.frame(dtMs);
        if (answer < 0) break;
        steps += answer;
      }
      return steps;
    };
    controller.stop = detach;
    return controller;
  }

  const { device } = gpu;
  // Until the clock starts the page looks as it did while it loaded: else "Loading…" would lie over the title and its
  // buttons, and the world would show before the title covers it. Seen through: a hidden canvas loses the keyboard.
  const unseen = net ? [] : [canvas, screens].filter(Boolean).map((piece) => [piece, piece.style.opacity]);
  for (const [piece] of unseen) piece.style.opacity = "0";
  const show = () => {
    for (const [piece, was] of unseen.splice(0)) piece.style.opacity = was;
    if (!net) showMessage(message, null);
  };
  const loop = runLoop({
    exports,
    beforeFrame,
    afterFrame,
    ready: pipelinesReady({ asked: controller.bridge.pipelinesAsked, done: () => device.queue.onSubmittedWorkDone(), lost: device.lost }),
    // The screens are painted, for the pictures of models on them have pipelines too. No sound is
    // mixed: it would play on while the game stands.
    whileWaiting: () => {
      paint();
      net?.pump();
    },
    onReady: () => {
      controller.state = "running";
      show();
    },
    onStop: ({ reason, error }) => {
      detach();
      show();
      if (reason === "quit") {
        controller.state = "ended";
        showMessage(message, "The game has ended. Reload the page to play again.");
      } else if (reason === "error") {
        fail(`The game stopped: ${error instanceof WasiExit ? `it exited (${error.code})` : error.message}`, error);
      } else if (controller.state === "loading") {
        controller.state = "ended";
      }
    },
  });
  controller.stats = loop.stats;
  controller.stop = loop.stop;
  return controller;
}
