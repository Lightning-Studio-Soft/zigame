// The page's runtime (web/zigame.js) under Node, no browser (docs/WEB.md -> "The page"):
//
//   node tools/web/page-tests.mjs
//
// - the archive: game.tar read back (long paths, damage, a "zip slip"), unpacked into the
//   layout the page mounts;
// - the WASI shim, call by call against a real WebAssembly.Memory: preopens, path rules
//   (absolute, relative, escapes), the read-only /game, writes under /saves, readdir cookies,
//   rename, and the saves kept in a Storage;
// - the stand-in module (src/web/stub_game.zig, built here) run over the shim: its std.Io file
//   calls through wasi-libc read /game, list a folder and write a save atomically; the digest
//   is reproducible and follows scripted input; a second visit reads the first one's save;
// - input with fake DOM objects: keys by KeyboardEvent.code through the module's own table,
//   focus loss, pointer coordinates in device pixels, the Gamepad API's Standard mapping;
// - the frame loop: dt capped, a quit and a trap stop it;
// - what an embed (itch.io's cross-site iframe, tools/web/embed_check.mjs) can refuse: storage
//   (site data blocked), the Gamepad API (denied by the host's permissions policy), the keyboard
//   (the page around the game has the focus: the "Click to play" hint).
// - sound with a fake AudioContext / AudioWorkletNode: the context made at the module's rate
//   before the start, nothing pulled before a gesture, then exactly the lead's shortfall each
//   frame, posted as transferred blocks; a hidden tab suspends and stops pulling; and the
//   worklet processor (web/zigame-audio.js) itself, playing blocks, silence on an underrun.
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { repoRoot } from "./zig.mjs";
import { buildStub } from "./stub.mjs";
import {
  readTar, unpackGame, safeArchivePath, MemoryFs, storageSaves, createWasi, wasiErrno as E,
  readKeyTable, connectInput, gamepadReport, runLoop, WasiExit, fetchProject,
  connectAudio, audioProcessorName, audioLeadSeconds, anyButtonDown, followLessMotion, tellLanguages,
} from "../../web/zigame.js";
import { createWebGpuBridge, layoutHash, modelCanvasName } from "../../web/zigame-webgpu.js";
import { loadFaces, builtinFaces, labelCorner, markLines, paintUi } from "../../web/zigame-ui.js";
import { connectTyping } from "../../web/zigame-typing.js";
import { structs as layoutStructs, constants as layoutConstants } from "../../web/wgpu-layout.js";
// Looked up by name, so a runtime that lacks one fails its own test, not every test's import.
import * as pageRuntime from "../../web/zigame.js";

const outDir = path.join(repoRoot, ".zig-cache", "web-page-tests");
const results = [];

async function test(name, body) {
  try {
    await body();
    results.push({ name, ok: true });
    console.log(`ok   ${name}`);
  } catch (error) {
    results.push({ name, ok: false });
    console.log(`FAIL ${name}\n     ${(error.stack || String(error)).split("\n").slice(0, 6).join("\n     ")}`);
  }
}

// ---- fixtures -----------------------------------------------------------------------------------
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const bytesOf = (text) => encoder.encode(text);

/** A ustar archive of `[path, bytes]` (the layout src/package/archive.zig writes). */
function writeTar(entries, { corrupt = null } = {}) {
  const blocks = [];
  for (const [entryPath, data] of entries) {
    const header = new Uint8Array(512);
    let name = entryPath;
    let prefix = "";
    if (entryPath.length > 100) {
      const cut = entryPath.lastIndexOf("/", 155);
      prefix = entryPath.slice(0, cut);
      name = entryPath.slice(cut + 1);
    }
    const put = (offset, text) => header.set(encoder.encode(text), offset);
    const octal = (offset, length, value) => put(offset, `${value.toString(8).padStart(length - 1, "0")}\0`);
    put(0, name);
    octal(100, 8, 0o644);
    octal(108, 8, 0);
    octal(116, 8, 0);
    octal(124, 12, data.length);
    octal(136, 12, 0);
    header[156] = "0".charCodeAt(0);
    put(257, "ustar\0");
    put(263, "00");
    put(345, prefix);
    header.fill(32, 148, 156);
    let sum = 0;
    for (const byte of header) sum += byte;
    put(148, `${sum.toString(8).padStart(6, "0")}\0 `);
    if (corrupt === entryPath) header[0] ^= 1;
    blocks.push(header);
    const body = new Uint8Array(Math.ceil(data.length / 512) * 512);
    body.set(data);
    blocks.push(body);
  }
  blocks.push(new Uint8Array(1024));
  const total = blocks.reduce((sum, block) => sum + block.length, 0);
  const out = new Uint8Array(total);
  let at = 0;
  for (const block of blocks) {
    out.set(block, at);
    at += block.length;
  }
  return out;
}

const projectJson = bytesOf(JSON.stringify({ name: "Page Test", engine: "0.1.0", default_scene: "scenes/main.json" }));
const longPath = `game/assets/${"deep/".repeat(22)}file.txt`;

function gameArchive() {
  return writeTar([
    ["zigame-launch.json", bytesOf(JSON.stringify({ project: "game", title: "Page Test", width: 800, height: 600 }))],
    ["game/project.json", projectJson],
    ["game/scenes/level2.json", bytesOf("{}")],
    ["game/scenes/main.json", bytesOf("{\"entities\":[]}")],
    ["game/scripts/player.lua", bytesOf("-- player")],
    [longPath, bytesOf("far down")],
  ]);
}

/** A Storage (localStorage's five members) over a Map. */
function memoryStorage() {
  const map = new Map();
  return {
    map,
    get length() {
      return map.size;
    },
    key: (index) => [...map.keys()][index] ?? null,
    getItem: (key) => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => map.set(key, String(value)),
    removeItem: (key) => map.delete(key),
  };
}

// ---- a WASI harness over a bare memory (calls the shim as a module would) --------------------------
function shimOver(files, { storage = null, onSaves = () => {} } = {}) {
  const saves = new MemoryFs({ writable: true });
  const keeper = storage ? storageSaves(storage) : null;
  if (keeper) keeper.load(saves);
  const logged = [];
  const wasi = createWasi({
    preopens: [
      { path: "/game", fs: MemoryFs.fromFiles(files) },
      { path: "/saves", fs: saves, onChange: () => { keeper?.save(saves); onSaves(); } },
    ],
    log: (line, fd) => logged.push({ line, fd }),
  });
  const memory = new WebAssembly.Memory({ initial: 2 });
  wasi.setMemory(memory);
  const view = () => new DataView(memory.buffer);
  const heap = new Uint8Array(memory.buffer);
  let top = 1024;
  const alloc = (size) => {
    const address = top;
    top += (size + 15) & ~15;
    return address;
  };
  const text = (value) => {
    const encoded = encoder.encode(value);
    const address = alloc(encoded.length);
    heap.set(encoded, address);
    return [address, encoded.length];
  };
  const f = wasi.functions;
  const out = alloc(8);
  return {
    wasi, f, memory, saves, logged, view, heap, alloc, text,
    open(dirFd, pathText, { oflags = 0, fdflags = 0 } = {}) {
      const [address, length] = text(pathText);
      const errno = f.path_open(dirFd, 0, address, length, oflags, 0n, 0n, fdflags, out);
      return { errno, fd: view().getUint32(out, true) };
    },
    read(fd, length = 4096) {
      const buffer = alloc(length);
      const iov = alloc(8);
      view().setUint32(iov, buffer, true);
      view().setUint32(iov + 4, length, true);
      const errno = f.fd_read(fd, iov, 1, out);
      return { errno, text: decoder.decode(heap.subarray(buffer, buffer + view().getUint32(out, true))) };
    },
    write(fd, value) {
      const [address, length] = text(value);
      const iov = alloc(8);
      view().setUint32(iov, address, true);
      view().setUint32(iov + 4, length, true);
      const errno = f.fd_write(fd, iov, 1, out);
      return { errno, written: view().getUint32(out, true) };
    },
    at(fd, name, ...rest) {
      const [address, length] = text(name);
      return f[`path_${rest.shift()}`](fd, address, length, ...rest);
    },
    stat(fd, name) {
      const [address, length] = text(name);
      const buffer = alloc(64);
      const errno = f.path_filestat_get(fd, 0, address, length, buffer);
      return { errno, type: view().getUint8(buffer + 16), size: Number(view().getBigUint64(buffer + 32, true)) };
    },
    readdir(fd, length = 4096, cookie = 0n) {
      const buffer = alloc(length);
      const errno = f.fd_readdir(fd, buffer, length, cookie, out);
      const used = view().getUint32(out, true);
      const entries = [];
      let at = 0;
      while (at + 24 <= used) {
        const next = view().getBigUint64(buffer + at, true);
        const nameLength = view().getUint32(buffer + at + 16, true);
        const type = view().getUint8(buffer + at + 20);
        if (at + 24 + nameLength > used) break;
        entries.push({ next, type, name: decoder.decode(heap.subarray(buffer + at + 24, buffer + at + 24 + nameLength)) });
        at += 24 + nameLength;
      }
      return { errno, used, entries };
    },
  };
}

function filesOf(archive) {
  return unpackGame(archive).files;
}

const O = { CREAT: 1, DIRECTORY: 2, EXCL: 4, TRUNC: 8 };

// ---- the stand-in module over the shim --------------------------------------------------------------
let stubModule = null;

async function stub() {
  if (!stubModule) {
    const file = buildStub(path.join(outDir, "stub.wasm"));
    stubModule = await WebAssembly.compile(fs.readFileSync(file));
  }
  return stubModule;
}

/** Instantiate the stub over the shim with `files` at /game and `storage` behind /saves. */
async function runStub(files, storage = memoryStorage()) {
  const module = await stub();
  const saves = new MemoryFs({ writable: true });
  const keeper = storageSaves(storage);
  keeper.load(saves);
  const logged = [];
  const wasi = createWasi({
    preopens: [
      { path: "/game", fs: MemoryFs.fromFiles(files) },
      { path: "/saves", fs: saves, onChange: () => keeper.save(saves) },
    ],
    log: (line) => logged.push(line),
  });
  const wgpu = {};
  for (const entry of WebAssembly.Module.imports(module)) if (entry.module === "wgpu") wgpu[entry.name] = () => 0;
  const instance = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: wasi.imports(module), wgpu });
  wasi.setMemory(instance.exports.memory);
  instance.exports._initialize();
  return { exports: instance.exports, wasi, logged, storage, saves };
}

const hex = (value) => BigInt.asUintN(64, value).toString(16).padStart(16, "0");

// ---- fake DOM objects -----------------------------------------------------------------------------
function keyEvent(type, code, extra = {}) {
  const event = new Event(type, { cancelable: true });
  Object.assign(event, { code, repeat: false, ctrlKey: false, metaKey: false, ...extra });
  return event;
}

function recordingExports(keyCodes) {
  const calls = [];
  return {
    calls,
    keys: new Map(keyCodes.map((code, index) => [code, index])),
    exports: {
      zigame_web_key: (index, down) => calls.push(["key", index, down]),
      zigame_web_pointer: (x, y, buttons) => calls.push(["pointer", x, y, buttons]),
      zigame_web_wheel: (notches) => calls.push(["wheel", notches]),
      zigame_web_gamepad: (...args) => calls.push(["gamepad", ...args]),
    },
  };
}

class FakeCanvas extends EventTarget {
  constructor() {
    super();
    this.width = 400;
    this.height = 200;
    this.focused = 0;
  }
  getBoundingClientRect() {
    return { left: 10, top: 20, width: 200, height: 100 };
  }
  focus() {
    this.focused++;
  }
}

// ---- the tests ------------------------------------------------------------------------------------
await test("tar: every entry comes back, a long path through the ustar prefix field", () => {
  const entries = readTar(gameArchive());
  assert.deepEqual(entries.map((entry) => entry.path), ["zigame-launch.json", "game/project.json", "game/scenes/level2.json", "game/scenes/main.json", "game/scripts/player.lua", longPath]);
  assert.equal(decoder.decode(entries[5].data), "far down");
});

await test("tar: a damaged header, a cut-short download and a '..' path are refused with a sentence", () => {
  assert.throws(() => readTar(writeTar([["game/project.json", projectJson]], { corrupt: "game/project.json" })), /damaged/);
  const whole = gameArchive();
  assert.throws(() => readTar(whole.subarray(0, 1024 + 100)), /cut short/);
  assert.throws(() => readTar(writeTar([["game/../../evil.txt", bytesOf("x")]])), /unsafe path/);
  assert.equal(safeArchivePath("C:/x"), false);
  assert.equal(safeArchivePath("game/a\\b"), false);
  assert.equal(safeArchivePath("game/ok.json"), true);
});

await test("unpack: the launch file is read and the project is what sits under game/", () => {
  const { launch, files } = unpackGame(gameArchive());
  assert.equal(launch.title, "Page Test");
  assert.deepEqual([...files.keys()].sort(), ["assets/" + "deep/".repeat(22) + "file.txt", "project.json", "scenes/level2.json", "scenes/main.json", "scripts/player.lua"]);
  assert.throws(() => unpackGame(writeTar([["zigame-launch.json", bytesOf("{}")]])), /no game/);
});

await test("wasi: the two preopens answer /game and /saves; a third fd is not one", () => {
  const shim = shimOver(filesOf(gameArchive()));
  const pointer = shim.alloc(8);
  assert.equal(shim.f.fd_prestat_get(3, pointer), E.SUCCESS);
  assert.equal(shim.view().getUint32(pointer + 4, true), 5);
  const name = shim.alloc(16);
  assert.equal(shim.f.fd_prestat_dir_name(4, name, 6), E.SUCCESS);
  assert.equal(decoder.decode(shim.heap.subarray(name, name + 6)), "/saves");
  assert.equal(shim.f.fd_prestat_get(5, pointer), E.BADF);
});

await test("wasi: a file opens relative to its preopen, by its absolute path, and not by climbing out", () => {
  const shim = shimOver(filesOf(gameArchive()));
  const relative = shim.open(3, "project.json");
  assert.equal(relative.errno, E.SUCCESS);
  assert.equal(shim.read(relative.fd).text, decoder.decode(projectJson));
  const absolute = shim.open(3, "/game/scenes/main.json");
  assert.equal(absolute.errno, E.SUCCESS);
  assert.equal(shim.read(absolute.fd).text, "{\"entities\":[]}");
  assert.equal(shim.open(3, "../saves/x").errno, E.NOTCAPABLE);
  assert.equal(shim.open(3, "/elsewhere/x").errno, E.NOTCAPABLE);
  assert.equal(shim.open(3, "scenes/nope.json").errno, E.NOENT);
  const scenes = shim.open(3, "scenes", { oflags: O.DIRECTORY });
  assert.equal(scenes.errno, E.SUCCESS);
  assert.equal(shim.read(shim.open(scenes.fd, "level2.json").fd).text, "{}");
  assert.equal(shim.open(3, "project.json", { oflags: O.DIRECTORY }).errno, E.NOTDIR);
});

await test("wasi: /game is read-only — no create, no truncate, no write, no rename", () => {
  const shim = shimOver(filesOf(gameArchive()));
  assert.equal(shim.open(3, "new.json", { oflags: O.CREAT }).errno, E.ROFS);
  assert.equal(shim.open(3, "project.json", { oflags: O.TRUNC }).errno, E.ROFS);
  const { fd } = shim.open(3, "project.json");
  assert.equal(shim.write(fd, "x").errno, E.ROFS);
  assert.equal(shim.at(3, "scenes/main.json", "unlink_file"), E.ROFS);
  assert.equal(shim.at(3, "extra", "create_directory"), E.ROFS);
  assert.equal(shim.stat(3, "project.json").size, projectJson.length);
});

await test("wasi: readdir lists a folder sorted with types and cookies, and a short buffer asks again", () => {
  const shim = shimOver(filesOf(gameArchive()));
  const root = shim.readdir(3);
  assert.deepEqual(root.entries.map((entry) => `${entry.name}:${entry.type}`), ["assets:3", "project.json:4", "scenes:3", "scripts:3"]);
  assert.deepEqual(root.entries.map((entry) => entry.next), [1n, 2n, 3n, 4n]);
  const short = shim.readdir(3, 40);
  assert.equal(short.used, 40);
  assert.equal(short.entries.length, 1);
  const rest = shim.readdir(3, 4096, 1n);
  assert.deepEqual(rest.entries.map((entry) => entry.name), ["project.json", "scenes", "scripts"]);
});

await test("wasi: under /saves a folder and a file are made, written, read back, renamed over and removed", () => {
  let changes = 0;
  const shim = shimOver(filesOf(gameArchive()), { onSaves: () => changes++ });
  assert.equal(shim.open(4, "slots/one.json", { oflags: O.CREAT }).errno, E.NOENT);
  assert.equal(shim.at(4, "slots", "create_directory"), E.SUCCESS);
  assert.equal(shim.at(4, "slots", "create_directory"), E.EXIST);
  const created = shim.open(3, "/saves/slots/one.json.tmp", { oflags: O.CREAT | O.TRUNC });
  assert.equal(created.errno, E.SUCCESS);
  assert.equal(shim.write(created.fd, "{\"level\":2}").written, 11);
  assert.equal(shim.f.fd_close(created.fd), E.SUCCESS);
  const [from, fromLength] = shim.text("slots/one.json.tmp");
  const [to, toLength] = shim.text("slots/one.json");
  assert.equal(shim.f.path_rename(4, from, fromLength, 4, to, toLength), E.SUCCESS);
  assert.equal(shim.read(shim.open(4, "slots/one.json").fd).text, "{\"level\":2}");
  assert.equal(shim.stat(4, "slots/one.json.tmp").errno, E.NOENT);
  assert.equal(shim.at(4, "slots", "remove_directory"), E.NOTEMPTY);
  assert.equal(shim.at(4, "slots/one.json", "unlink_file"), E.SUCCESS);
  assert.equal(shim.at(4, "slots", "remove_directory"), E.SUCCESS);
  assert.ok(changes >= 5, `the saves mount reported ${changes} changes`);
  const [gameFile, gameLength] = shim.text("/game/project.json");
  assert.equal(shim.f.path_rename(4, gameFile, gameLength, 4, to, toLength), E.XDEV);
});

await test("wasi: stdout and stderr reach the log a line at a time; stdin is always at its end", () => {
  const shim = shimOver(filesOf(gameArchive()));
  shim.write(2, "[game] info: one\n[game] warning: tw");
  shim.write(2, "o\n");
  shim.write(1, "out\n");
  assert.deepEqual(shim.logged, [{ line: "[game] info: one", fd: 2 }, { line: "[game] warning: two", fd: 2 }, { line: "out", fd: 1 }]);
  assert.equal(shim.read(0).text, "");
  assert.equal(shim.write(0, "x").errno, E.BADF);
});

await test("saves: storageSaves keeps a file and an empty folder, and forgets a deleted file", () => {
  const storage = memoryStorage();
  const keeper = storageSaves(storage);
  const fs1 = new MemoryFs({ writable: true });
  fs1.writeFile(["my-game", "slot1.json"], bytesOf("{\"coins\":3}"));
  fs1.makeDirectories(["my-game", "empty"]);
  keeper.save(fs1);
  assert.deepEqual([...storage.map.keys()].sort(), ["zigame-saves:my-game/empty/", "zigame-saves:my-game/slot1.json"]);
  const fs2 = keeper.load(new MemoryFs({ writable: true }));
  assert.equal(decoder.decode(fs2.readFile("my-game/slot1.json")), "{\"coins\":3}");
  assert.equal(fs2.lookup(["my-game", "empty"]).type, "dir");
  fs2.lookup(["my-game"]).children.delete("slot1.json");
  keeper.save(fs2);
  assert.deepEqual([...storage.map.keys()], ["zigame-saves:my-game/empty/"]);
});

// ---- the 2026-09-26 review ---------------------------------------------------

await test("saves: a save never deletes or rewrites keys this page did not read, and an unreadable key is left alone", () => {
  // Every game on an origin (and a second tab of the same one) shares localStorage: `save`
  // deleted every key its own fs did not hold — another game's saves — and one bad key made
  // the whole load throw, after which the first save deleted every key never loaded.
  const storage = memoryStorage();
  const keeperA = storageSaves(storage);
  const fsA = keeperA.load(new MemoryFs({ writable: true }));
  storage.setItem("zigame-saves:other-game/slot.json", btoa("theirs"));
  fsA.writeFile(["my-game", "slot1.json"], bytesOf("mine"));
  keeperA.save(fsA);
  assert.equal(storage.getItem("zigame-saves:other-game/slot.json"), btoa("theirs"));
  assert.equal(storage.getItem("zigame-saves:my-game/slot1.json"), btoa("mine"));

  storage.setItem("zigame-saves:my-game/bad.json", "%%% not base64 %%%");
  const keeperB = storageSaves(storage);
  const fsB = keeperB.load(new MemoryFs({ writable: true }));
  assert.equal(decoder.decode(fsB.readFile("my-game/slot1.json")), "mine");
  keeperB.save(fsB);
  assert.equal(storage.getItem("zigame-saves:my-game/bad.json"), "%%% not base64 %%%");
  assert.equal(storage.getItem("zigame-saves:other-game/slot.json"), btoa("theirs"));
  // What this page did load is still its own to delete.
  fsB.lookup(["my-game"]).children.delete("slot1.json");
  keeperB.save(fsB);
  assert.equal(storage.getItem("zigame-saves:my-game/slot1.json"), null);
});

await test("tar: a pax header's data is skipped, not read as the next header", () => {
  // macOS bsdtar and GNU tar add 'x' / 'L' entries that carry data of their own.
  const plain = writeTar([["game/project.json", projectJson]]);
  const pax = writeTar([["PaxHeaders/project.json", bytesOf("30 mtime=1234567890.123456789\n")]]);
  pax[156] = "x".charCodeAt(0);
  // Re-sum the header after changing its type byte.
  pax.fill(32, 148, 156);
  let sum = 0;
  for (let index = 0; index < 512; index++) sum += pax[index];
  pax.set(bytesOf(`${sum.toString(8).padStart(6, "0")}\0 `), 148);
  const joined = new Uint8Array(1024 + plain.length);
  joined.set(pax.subarray(0, 1024), 0);
  joined.set(plain, 1024);
  const entries = readTar(joined);
  assert.deepEqual(entries.filter((entry) => entry.kind === "file").map((entry) => entry.path), ["game/project.json"]);
});

await test("wasi: a path pointer past 2 GiB (negative as an i32) is a fault, never the end of memory", () => {
  const shim = shimOver(filesOf(gameArchive()));
  // "project.json" written into the last 12 bytes of memory: -12 as an i32 would read it.
  const name = bytesOf("project.json");
  shim.heap.set(name, shim.heap.length - name.length);
  const out = shim.alloc(8);
  assert.equal(shim.f.path_open(3, 0, -name.length, name.length, 0, 0n, 0n, 0, out), E.FAULT);
});

await test("page: ?project= names a folder of the page's own site, never another origin", () => {
  assert.equal(typeof pageRuntime.sameOriginProject, "function");
  const page = "https://mygame.example/play/index.html?project=x";
  assert.equal(pageRuntime.sameOriginProject("game", page), "game");
  assert.equal(pageRuntime.sameOriginProject("/game", page), "/game");
  assert.equal(pageRuntime.sameOriginProject("https://evil.example/p", page), null);
  assert.equal(pageRuntime.sameOriginProject("//evil.example/p", page), null);
  assert.equal(pageRuntime.sameOriginProject(null, page), null);
});

await test("serve.mjs: a path stays under its root, .git is not served, a bad URL is a 400, a foreign Host a 403", async () => {
  const { serveGame } = await import("./serve.mjs");
  fs.mkdirSync(outDir, { recursive: true });
  const base = fs.mkdtempSync(path.join(outDir, "serve-"));
  const project = path.join(base, "mygame");
  const sibling = path.join(base, "mygame-private");
  fs.mkdirSync(path.join(project, ".git"), { recursive: true });
  fs.mkdirSync(sibling, { recursive: true });
  fs.writeFileSync(path.join(project, "project.json"), "{}");
  fs.writeFileSync(path.join(project, ".git", "config"), "[core]");
  fs.writeFileSync(path.join(sibling, "secret.txt"), "private");
  const { server, port } = await serveGame({ project, wasm: path.join(base, "none.wasm") });
  const get = (target, host = `127.0.0.1:${port}`) => new Promise((resolve) => {
    const request = http.request({ host: "127.0.0.1", port, path: target, headers: { host } }, (response) => {
      response.resume();
      response.on("end", () => resolve(response.statusCode));
    });
    request.on("error", () => resolve(-1));
    request.end();
  });
  try {
    assert.equal(await get("/game/project.json"), 200);
    assert.equal(await get("/game/..%2fmygame-private%2fsecret.txt"), 404);
    assert.equal(await get("/game/.git/config"), 404);
    // The engine's moving pictures, which its browser build leaves to the game; nothing else from there.
    assert.equal(await get("/game/assets/.zigame/smoke.six.jpg"), 200);
    assert.equal(await get("/game/assets/.zigame/agent.json"), 404);
    assert.equal(await get("/%"), 400);
    assert.equal(await get("/game/project.json"), 200); // still up after the bad URL
    assert.equal(await get("/game/project.json", "evil.example:80"), 403);
  } finally {
    server.close();
  }
});

await test("stub: its std.Io calls read /game, list scenes/ and write a save through the shim", async () => {
  const run = await runStub(filesOf(gameArchive()));
  assert.equal(run.exports.zigame_web_version(), 1);
  assert.equal(run.exports.zigame_web_start(640, 360), 0, run.logged.join("\n"));
  assert.match(run.logged.join("\n"), /stub playing "Page Test": project\.json \d+ bytes, 2 scene file\(s\), visit 1, no GPU/);
  assert.deepEqual(run.wasi.missing, []);
  assert.equal(atob(run.storage.getItem("zigame-saves:stub-game/visits.txt")), "1\n");
  assert.equal(run.exports.zigame_web_start(640, 360), -4);
});

await test("stub: a second visit reads the first one's save from the same storage", async () => {
  const storage = memoryStorage();
  await (await runStub(filesOf(gameArchive()), storage)).exports.zigame_web_start(640, 360);
  const second = await runStub(filesOf(gameArchive()), storage);
  assert.equal(second.exports.zigame_web_start(640, 360), 0);
  assert.match(second.logged.join("\n"), /visit 2/);
  assert.equal(atob(storage.getItem("zigame-saves:stub-game/visits.txt")), "2\n");
});

await test("stub: no game/project.json -> zigame_web_start answers -1 and the log says why", async () => {
  const run = await runStub(new Map([["readme.txt", bytesOf("no project")]]));
  assert.equal(run.exports.zigame_web_start(640, 360), -1);
  assert.match(run.logged.join("\n"), /no game at \/game/);
});

await test("stub: frames run fixed 1/60 s steps; the digest repeats and follows scripted input", async () => {
  const play = async (script) => {
    const run = await runStub(filesOf(gameArchive()));
    run.exports.zigame_web_start(640, 360);
    const keys = readKeyTable(run.exports);
    const steps = [];
    for (let frame = 0; frame < 30; frame++) {
      script(frame, (code, down) => run.exports.zigame_web_key(keys.get(code), down ? 1 : 0));
      steps.push(run.exports.zigame_web_frame(1000 / 60));
    }
    return { digest: hex(run.exports.zigame_web_digest()), frames: Number(run.exports.zigame_web_frame_count()), steps };
  };
  const quiet = await play(() => {});
  const again = await play(() => {});
  const pressed = await play((frame, key) => {
    if (frame === 10) key("KeyD", true);
    if (frame === 20) key("KeyD", false);
  });
  assert.equal(quiet.frames, 30);
  assert.equal(quiet.digest, again.digest);
  assert.notEqual(quiet.digest, pressed.digest);
  assert.equal(pressed.frames, 30);
});

await test("keys: the page's map comes from the module's own table", async () => {
  const run = await runStub(filesOf(gameArchive()));
  const keys = readKeyTable(run.exports);
  assert.equal(keys.get("KeyA"), 0);
  assert.ok(keys.has("ArrowLeft") && keys.has("Space") && keys.has("Enter") && keys.has("ShiftLeft"));
  assert.equal(keys.size, run.exports.zigame_web_key_count());
});

await test("input: a key goes down and up by KeyboardEvent.code; an unknown key and repeats are left alone", () => {
  const target = new EventTarget();
  const fake = recordingExports(["KeyA", "KeyD", "Space"]);
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target, canvas: null });
  const down = keyEvent("keydown", "KeyD");
  target.dispatchEvent(down);
  target.dispatchEvent(keyEvent("keydown", "KeyD", { repeat: true }));
  target.dispatchEvent(keyEvent("keyup", "KeyD"));
  const unknown = keyEvent("keydown", "F13");
  target.dispatchEvent(unknown);
  assert.deepEqual(fake.calls, [["key", 1, 1], ["key", 1, 0]]);
  assert.equal(down.defaultPrevented, true);
  assert.equal(unknown.defaultPrevented, false);
  input.detach();
});

await test("input: a prompt is told what is printed on this person's keys, by the browser's list and by each press", async () => {
  const target = new EventTarget();
  const fake = recordingExports(["KeyW", "KeyQ", "KeyM", "KeyE", "Enter", "BracketLeft"]);
  fake.exports.zigame_web_key_print = (index, character) => fake.calls.push(["print", index, String.fromCodePoint(character)]);
  const told = () => fake.calls.splice(0).filter((call) => call[0] === "print").map((call) => call.slice(1));
  // A French keyboard; a key the game has no name for is passed over.
  const french = new Map([["KeyW", "z"], ["KeyQ", "a"], ["IntlBackslash", "<"]]);
  connectInput({ exports: fake.exports, keys: fake.keys, target, canvas: null, keyboard: { getLayoutMap: async () => french } });
  await new Promise((done) => setTimeout(done));
  assert.deepEqual(told(), [[0, "Z"], [1, "A"]]);
  // What the list left out is told once, by its first press.
  target.dispatchEvent(keyEvent("keydown", "KeyM", { key: "," }));
  target.dispatchEvent(keyEvent("keyup", "KeyM", { key: "," }));
  target.dispatchEvent(keyEvent("keydown", "KeyM", { key: "," }));
  target.dispatchEvent(keyEvent("keydown", "KeyW", { key: "z" }));
  assert.deepEqual(told(), [[2, ","]]);
  // With Shift, Ctrl or AltGr it types something else; a name and a dead key say nothing.
  target.dispatchEvent(keyEvent("keydown", "KeyE", { key: "€", getModifierState: (name) => name === "AltGraph" }));
  target.dispatchEvent(keyEvent("keydown", "KeyM", { key: "?", shiftKey: true }));
  target.dispatchEvent(keyEvent("keydown", "KeyQ", { key: "q", ctrlKey: true }));
  target.dispatchEvent(keyEvent("keydown", "Enter", { key: "Enter" }));
  target.dispatchEvent(keyEvent("keydown", "BracketLeft", { key: "Dead" }));
  assert.deepEqual(told(), []);
  // Its capital is two letters: the small one is what the key has.
  target.dispatchEvent(keyEvent("keydown", "BracketLeft", { key: "ß" }));
  assert.deepEqual(told(), [[5, "ß"]]);
});

await test("input: a browser with no list of its keys, one that refuses it and an older game all play", async () => {
  for (const keyboard of [null, {}, { getLayoutMap: () => Promise.reject(new Error("not in this frame")) }, { getLayoutMap: () => { throw new Error("no"); } }]) {
    const target = new EventTarget();
    const fake = recordingExports(["KeyW"]);
    connectInput({ exports: fake.exports, keys: fake.keys, target, canvas: null, keyboard });
    await new Promise((done) => setTimeout(done));
    target.dispatchEvent(keyEvent("keydown", "KeyW", { key: "z" }));
    assert.deepEqual(fake.calls, [["key", 0, 1]]);
  }
});

await test("input: a browser shortcut still reaches the game but keeps its default", () => {
  const target = new EventTarget();
  const fake = recordingExports(["KeyR"]);
  connectInput({ exports: fake.exports, keys: fake.keys, target, canvas: null });
  const reload = keyEvent("keydown", "KeyR", { ctrlKey: true });
  target.dispatchEvent(reload);
  assert.equal(reload.defaultPrevented, false);
  assert.deepEqual(fake.calls, [["key", 0, 1]]);
});

await test("input: losing focus, or the tab going hidden, releases every held key", () => {
  const target = new EventTarget();
  const page = new EventTarget();
  page.visibilityState = "visible";
  const fake = recordingExports(["KeyA", "KeyD", "Space"]);
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target, canvas: null, document: page });
  target.dispatchEvent(keyEvent("keydown", "KeyA"));
  target.dispatchEvent(keyEvent("keydown", "Space"));
  target.dispatchEvent(new Event("blur"));
  assert.deepEqual(fake.calls.slice(2).sort(), [["key", 0, 0], ["key", 2, 0]]);
  assert.equal(input.held.size, 0);
  target.dispatchEvent(keyEvent("keydown", "KeyD"));
  page.visibilityState = "hidden";
  page.dispatchEvent(new Event("visibilitychange"));
  assert.deepEqual(fake.calls.at(-1), ["key", 1, 0]);
});

await test("input: the pointer is reported in the canvas's device pixels, with its buttons", () => {
  const target = new EventTarget();
  const canvas = new FakeCanvas();
  const fake = recordingExports([]);
  connectInput({ exports: fake.exports, keys: fake.keys, target, canvas });
  const move = new Event("pointerdown");
  Object.assign(move, { clientX: 110, clientY: 70, buttons: 1 });
  canvas.dispatchEvent(move);
  canvas.dispatchEvent(new Event("pointerleave"));
  assert.deepEqual(fake.calls, [["pointer", 200, 100, 1], ["pointer", -1, -1, 0]]);
  assert.equal(canvas.focused, 1);
});

await test("input: a finger held still on a thing with a menu is the right button, and a tap or a drag there is what it always was", () => {
  const canvas = new FakeCanvas();
  const fake = recordingExports([]);
  let time = 0;
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas, now: () => time });
  const send = (type, clientX, clientY, buttons, extra = {}) => canvas.dispatchEvent(Object.assign(new Event(type), { pointerType: "touch", pointerId: 7, clientX, clientY, buttons, ...extra }));
  const told = () => fake.calls.splice(0).map(([, x, y, buttons]) => `${x} ${y} ${buttons}`);
  // Until a screen has one, a finger presses where and when it comes down.
  send("pointerdown", 110, 70, 1);
  time = 900;
  input.afterFrame();
  send("pointerup", 110, 70, 0);
  assert.deepEqual(told(), ["200 100 1", "200 100 0"]);

  input.follow({ menus: [[150, 80, 100, 60]] });
  send("pointerdown", 110, 70, 1);
  time += 499;
  input.afterFrame();
  send("pointermove", 113, 72, 1);
  assert.deepEqual(told(), ["200 100 0"]);
  time += 1;
  input.afterFrame();
  input.afterFrame();
  send("pointermove", 112, 71, 1);
  send("pointerup", 112, 71, 0);
  assert.deepEqual(told(), ["200 100 2", "204 102 2", "204 102 0"]);
  // Lifted before that it is a tap, both halves for the step that comes next.
  send("pointerdown", 110, 70, 1);
  send("pointerup", 110, 70, 0);
  time += 1000;
  input.afterFrame();
  assert.deepEqual(told(), ["200 100 0", "200 100 1", "200 100 0"]);
  // Moved away it scrolls or drags, however long it takes.
  send("pointerdown", 110, 70, 1);
  send("pointermove", 110, 90, 1);
  time += 1000;
  input.afterFrame();
  assert.deepEqual(told(), ["200 100 0", "200 140 1"]);
  send("pointercancel", 110, 90, 0);
  assert.deepEqual(told(), ["-1 -1 0"]);
  // Two fingers hold nothing open.
  send("pointerdown", 110, 70, 1);
  send("pointerdown", 120, 70, 1, { pointerId: 8 });
  time += 1000;
  input.afterFrame();
  send("pointerup", 120, 70, 0, { pointerId: 8 });
  assert.deepEqual(told(), ["200 100 0", "220 100 1", "220 100 0"]);
  // Beside it, and with a mouse, nothing waits.
  send("pointerdown", 20, 30, 1);
  send("pointerup", 20, 30, 0);
  send("pointerdown", 110, 70, 1, { pointerType: "mouse" });
  assert.deepEqual(told(), ["20 20 1", "20 20 0", "200 100 1"]);
  // The menus go with their screen.
  input.follow({});
  send("pointerdown", 110, 70, 1);
  assert.deepEqual(told(), ["200 100 1"]);
});

await test("input: the wheel is reported in notches, away from the person up, and the page stays where it is", () => {
  const canvas = new FakeCanvas();
  const fake = recordingExports([]);
  connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas });
  const turn = (deltaY, deltaMode, extra = {}) => {
    const event = new Event("wheel", { cancelable: true });
    Object.assign(event, { deltaY, deltaMode, ctrlKey: false, ...extra });
    canvas.dispatchEvent(event);
    return event.defaultPrevented;
  };
  // Pixels, lines and pages, as browsers count them; Ctrl with the wheel is the browser's zoom.
  assert.equal(turn(-200, 0), true);
  assert.equal(turn(3, 1), true);
  assert.equal(turn(1, 2), true);
  assert.equal(turn(100, 0, { ctrlKey: true }), false);
  assert.deepEqual(fake.calls, [["wheel", 2], ["wheel", -1], ["wheel", -1]]);
});

await test("input: a Standard-mapping pad is reported as bits, sticks and triggers; another is ignored once", () => {
  const fake = recordingExports([]);
  const warnings = [];
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null, warn: (text) => warnings.push(text) });
  const button = (pressed, value = pressed ? 1 : 0) => ({ pressed, value });
  const buttons = Array.from({ length: 17 }, () => button(false));
  buttons[0] = button(true);
  buttons[15] = button(true);
  buttons[7] = button(false, 0.25);
  const standard = { index: 1, connected: true, mapping: "standard", id: "pad", buttons, axes: [0.5, -0.25, 0, 1] };
  const odd = { index: 2, connected: true, mapping: "", id: "odd pad", buttons, axes: [] };
  assert.deepEqual(gamepadReport(standard), [(1 << 0) | (1 << 15), 0.5, -0.25, 0, 1, 0, 0.25]);
  input.pollGamepads(() => [null, standard, odd]);
  input.pollGamepads(() => [null, standard, odd]);
  assert.deepEqual(fake.calls[0], ["gamepad", 1, (1 << 0) | (1 << 15), 0.5, -0.25, 0, 1, 0, 0.25]);
  assert.equal(fake.calls.length, 2);
  assert.equal(warnings.length, 1);
});

await test("input: a controller is told by its maker, from any browser's way of naming it", () => {
  const { gamepadMaker } = pageRuntime;
  const maker = (id) => gamepadMaker({ id });
  // Chromium, Firefox and Safari, in this order.
  assert.equal(maker("Xbox 360 Controller (XInput STANDARD GAMEPAD)"), 1);
  assert.equal(maker("Xbox Wireless Controller (STANDARD GAMEPAD Vendor: 045e Product: 0b13)"), 1);
  assert.equal(maker("DualSense Wireless Controller (STANDARD GAMEPAD Vendor: 054c Product: 0ce6)"), 2);
  assert.equal(maker("Wireless Controller (STANDARD GAMEPAD Vendor: 054c Product: 09cc)"), 2);
  assert.equal(maker("Pro Controller (STANDARD GAMEPAD Vendor: 057e Product: 2009)"), 3);
  assert.equal(maker("Steam Deck Controller (STANDARD GAMEPAD Vendor: 28de Product: 1205)"), 4);
  assert.equal(maker("054c-0ce6-DualSense Wireless Controller"), 2);
  assert.equal(maker("45e-28e-Xbox 360 Wired Controller"), 1);
  assert.equal(maker("57e-2009-Pro Controller"), 3);
  assert.equal(maker("DUALSHOCK 4 Wireless Controller Extended Gamepad"), 2);
  assert.equal(maker("Joy-Con (L/R) Extended Gamepad"), 3);
  // Somebody else's, whose number happens to be written in the name of nothing we know.
  assert.equal(maker("USB Gamepad (Vendor: 0810 Product: 0001)"), 0);
  assert.equal(maker(""), 0);
  assert.equal(gamepadMaker({}), 0);
});

await test("input: the game hears what each controller is once, and again when another takes its place", () => {
  const fake = recordingExports([]);
  fake.exports.zigame_web_gamepad_about = (...args) => fake.calls.push(["about", ...args]);
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null });
  const buttons = Array.from({ length: 18 }, (_, index) => ({ pressed: index === 17, value: 0 }));
  const pad = (id, vibrationActuator) => ({ index: 1, connected: true, mapping: "standard", id, buttons, axes: [0, 0, 0, 0], vibrationActuator });
  const shaking = { playEffect: async () => "complete", effects: ["dual-rumble", "trigger-rumble"] };
  const told = () => fake.calls.splice(0).map((call) => call.slice(0, 4));
  input.pollGamepads(() => [pad("DualSense (Vendor: 054c Product: 0ce6)", { playEffect: async () => "complete" })]);
  // Before its first report; the button after the standard ones goes as the next bit.
  assert.deepEqual(told(), [["about", 1, 2, 1], ["gamepad", 1, 1 << 17, 0]]);
  input.pollGamepads(() => [pad("DualSense (Vendor: 054c Product: 0ce6)", { playEffect: async () => "complete" })]);
  assert.deepEqual(told(), [["gamepad", 1, 1 << 17, 0]]);
  input.pollGamepads(() => [pad("Xbox Wireless Controller (Vendor: 045e Product: 0b13)", shaking)]);
  assert.deepEqual(told(), [["about", 1, 1, 3], ["gamepad", 1, 1 << 17, 0]]);
  // A browser without the effect, and one with no motors to reach.
  input.pollGamepads(() => [pad("Xbox Wireless Controller (Vendor: 045e Product: 0b13)", undefined)]);
  assert.deepEqual(told(), [["about", 1, 1, 0], ["gamepad", 1, 1 << 17, 0]]);
});

await test("input: a rumble of the game's shakes the controller it is for, once, and a refusal is nobody's error", async () => {
  const fake = recordingExports([]);
  const memory = new WebAssembly.Memory({ initial: 1 });
  let waiting = null;
  fake.exports.memory = memory;
  fake.exports.zigame_web_gamepad_about = () => {};
  fake.exports.zigame_web_rumble = (pad) => {
    if (pad !== 0 || !waiting) return 0;
    new Float32Array(memory.buffer, 64, 5).set(waiting);
    waiting = null;
    return 64;
  };
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null });
  const played = [];
  const actuator = (effects, answer = async () => "complete") => ({ effects, playEffect: (kind, how) => (played.push([kind, how]), answer()), reset: async () => played.push(["reset"]) });
  const pad = (index, vibrationActuator) => ({ index, connected: true, mapping: "standard", id: "pad", buttons: [], axes: [0, 0, 0, 0], vibrationActuator });
  const poll = (first) => {
    input.pollGamepads(() => [pad(0, first), pad(1, actuator(["dual-rumble"]))]);
    return played.splice(0);
  };
  waiting = [1, 0.5, 0.25, 0, 0.5];
  assert.deepEqual(poll(actuator(["dual-rumble"])), [["dual-rumble", { startDelay: 0, duration: 500, strongMagnitude: 1, weakMagnitude: 0.5 }]]);
  assert.deepEqual(poll(actuator(["dual-rumble"])), []);
  // Where the triggers have motors of their own, they go along.
  waiting = [1, 0.5, 0.25, 0, 0.5];
  assert.deepEqual(poll(actuator(["dual-rumble", "trigger-rumble"])), [["trigger-rumble", { startDelay: 0, duration: 500, strongMagnitude: 1, weakMagnitude: 0.5, leftTrigger: 0.25, rightTrigger: 0 }]]);
  // A page may ask for five seconds at a time.
  waiting = [1, 1, 0, 0, 9];
  assert.equal(poll(actuator(["dual-rumble"]))[0][1].duration, 5000);
  // All at nothing stops it.
  waiting = [0, 0, 0, 0, 0];
  assert.deepEqual(poll(actuator(["dual-rumble"])), [["reset"]]);
  // One that has gone, a hidden page: a promise that is refused, or a throw.
  waiting = [1, 1, 0, 0, 1];
  assert.equal(poll(actuator(["dual-rumble"], async () => { throw new Error("hidden"); })).length, 1);
  waiting = [1, 1, 0, 0, 1];
  assert.equal(poll(actuator(["dual-rumble"], () => { throw new Error("gone"); })).length, 1);
  await new Promise((done) => setTimeout(done));
});

await test("read aloud: the page says the game's lines in order, cuts one short for the next, and is quiet when told", () => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const waiting = [];
  let length = 0;
  const exports = {
    memory,
    zigame_web_spoken: () => {
      if (waiting.length === 0) return 0;
      const bytes = new TextEncoder().encode(waiting.shift());
      new Uint8Array(memory.buffer, 128, bytes.length).set(bytes);
      length = bytes.length;
      return 128;
    },
    zigame_web_spoken_len: () => length,
  };
  const { readAloud } = pageRuntime;
  const heard = [];
  const own = { name: "Anna", lang: "de-DE", localService: true, default: false };
  const far = { name: "A voice behind a server", lang: "de-DE", localService: false, default: true };
  let voices = [{ name: "Alex", lang: "en-US", localService: true, default: false }, own, far];
  const speech = {
    speaking: false,
    getVoices: () => voices,
    speak: (line) => {
      heard.push([line.text, line.voice.name]);
      speech.speaking = true;
    },
    cancel: () => heard.push("quiet"),
  };
  class Utterance { constructor(text) { this.text = text; } }
  const voice = readAloud({ exports, speech, Utterance, language: "de-AT" });
  voice.frame();
  // Nothing was said, so nothing is cut short: another page's words may be up.
  voice.stop();
  assert.deepEqual(heard, []);
  // Never the one that sends the words away, though the browser would take it.
  waiting.push("!Pause. Weiter", "+Spieler 2 ist da");
  voice.frame();
  voice.frame();
  assert.deepEqual(heard.splice(0), [["Pause. Weiter", "Anna"]]);
  // The browser would keep every line it is given: what comes after waits here, and the oldest give way.
  for (const number of [1, 2, 3, 4, 5, 6]) {
    waiting.push(`+${number}`);
    voice.frame();
  }
  assert.deepEqual(heard, []);
  for (let frame = 0; frame < 8; frame += 1) {
    speech.speaking = false;
    voice.frame();
  }
  assert.deepEqual(heard.splice(0), [["3", "Anna"], ["4", "Anna"], ["5", "Anna"], ["6", "Anna"]]);
  speech.speaking = true;
  waiting.push("+später");
  voice.frame();
  // What cuts them all short waits for nobody, though a browser may still be ending the last one.
  waiting.push("!Größe");
  voice.frame();
  assert.deepEqual(heard.splice(0), ["quiet", ["Größe", "Anna"]]);
  waiting.push("+danach");
  voice.frame();
  waiting.push("!");
  voice.frame();
  speech.speaking = false;
  voice.frame();
  assert.deepEqual(heard.splice(0), ["quiet"]);
  // The one the person chose, where it is of this machine.
  voices = [{ ...own, name: "Petra", default: true }, own, far];
  waiting.push("!Ende");
  voice.frame();
  voice.stop();
  assert.deepEqual(heard.splice(0), [["Ende", "Petra"], "quiet"]);

  // A title screen is up before anybody pressed a key, and before the browser knows its voices.
  const activation = { hasBeenActive: false };
  voices = [];
  const early = readAloud({ exports, speech, Utterance, activation, language: "" });
  waiting.push("!Sky Climb. Play", "+a", "+b", "+c", "+d");
  early.frame();
  activation.hasBeenActive = true;
  early.frame();
  assert.deepEqual(heard, []);
  voices = [far];
  early.frame();
  assert.deepEqual(heard, [], "only a server's voice is no voice");
  voices = [far, own];
  for (let frame = 0; frame < 5; frame += 1) {
    speech.speaking = false;
    early.frame();
  }
  assert.deepEqual(heard.splice(0), [["a", "Anna"], ["b", "Anna"], ["c", "Anna"], ["d", "Anna"]]);

  // A browser without a voice, and a game built before there was one.
  waiting.push("!Hello", "+there", "!");
  const silent = readAloud({ exports, speech: undefined, Utterance: undefined });
  silent.frame();
  silent.stop();
  assert.equal(waiting.length, 0);
  readAloud({ exports: {}, speech, Utterance }).frame();
  assert.deepEqual(heard, []);
});

await test("colours: a player's change is one filter over all the game shows, made when it is wanted and gone when it is not", () => {
  const made = [];
  const element = (tag) => {
    const node = { tag, attributes: {}, children: [], style: {}, removed: false };
    node.setAttribute = (name, value) => { node.attributes[name] = String(value); };
    node.appendChild = (child) => { node.children.push(child); return child; };
    node.remove = () => { node.removed = true; };
    made.push(node);
    return node;
  };
  const beside = [];
  const game = { style: {}, insertAdjacentElement: (where, node) => beside.push([where, node.tag]) };
  const screens = { style: {} };
  const { colorFilter } = pageRuntime;
  // The controls on the glass: none at first, and made anew when the player changes them.
  let glass = null;
  const colors = colorFilter({ page: { createElementNS: (space, tag) => (assert.equal(space, "http://www.w3.org/2000/svg"), element(tag)) }, canvas: game, pieces: () => [game, screens, glass] });
  colors.show(undefined);
  assert.equal(made.length, 0, "nobody asked for it");
  colors.show([1, 0, 0, 0, 0.5, 0.25, 0.25, 0.1, 0, 0, 1, 0]);
  assert.deepEqual(beside, [["afterend", "svg"]]);
  const [svg, filter, matrix] = made;
  assert.equal(filter.attributes["color-interpolation-filters"], "linearRGB");
  assert.equal(matrix.attributes.values, "1 0 0 0 0 0.5 0.25 0.25 0 0.1 0 0 1 0 0 0 0 0 1 0");
  const wanted = `url("#${filter.attributes.id}")`;
  assert.deepEqual([game.style.filter, screens.style.filter], [wanted, wanted]);
  assert.notEqual(svg.style.display, "none");
  // Another strength is the same filter with other numbers; what is no matrix is none.
  colors.show([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0.5, 0]);
  assert.equal(made.length, 3);
  assert.match(matrix.attributes.values, / 0\.5 0 0 0 0 0 1 0$/);
  // Buttons that come up later have it from the next frame.
  const buttons = { style: {} };
  glass = buttons;
  colors.show([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0.5, 0]);
  assert.equal(buttons.style.filter, wanted);
  colors.show([1, 2, 3]);
  assert.deepEqual([game.style.filter, screens.style.filter, buttons.style.filter], ["", "", ""]);
  colors.show([0.5, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]);
  colors.remove();
  assert.deepEqual([game.style.filter, screens.style.filter, svg.removed], ["", "", true]);
});

await test("loop: one frame per animation frame with dt capped at 250 ms; a quit and a trap stop it", () => {
  const queue = [];
  const requestFrame = (callback) => queue.push(callback);
  const dts = [];
  const stops = [];
  let answer = 1;
  const exports = { zigame_web_frame: (dt) => (dts.push(dt), typeof answer === "function" ? answer() : answer) };
  const loop = runLoop({ exports, requestFrame, onStop: (reason) => stops.push(reason) });
  for (const now of [1000, 1016, 1033, 5000]) queue.shift()(now);
  assert.deepEqual(dts, [0, 16, 17, 250]);
  assert.equal(loop.stats.frames, 4);
  assert.equal(loop.stats.steps, 4);
  answer = -2;
  queue.shift()(5016);
  assert.equal(stops[0].reason, "quit");
  assert.equal(queue.length, 0);
  const trapped = runLoop({ exports: { zigame_web_frame: () => { throw new WasiExit(3); } }, requestFrame, onStop: (reason) => stops.push(reason) });
  queue.shift()(0);
  assert.equal(stops[1].reason, "error");
  assert.equal(stops[1].error.code, 3);
  assert.equal(trapped.stats.running, false);
});

await test("loop: the clock waits for the pipelines: no time passes, and no step is made, until they are ready", async () => {
  const queue = [];
  const requestFrame = (callback) => queue.push(callback);
  const turn = () => new Promise((resolve) => setImmediate(resolve));
  const seen = [];
  const answers = [];
  const exports = { zigame_web_frame: (dt) => (seen.push(dt), dt > 0 ? 1 : 0) };
  const loop = runLoop({
    exports,
    requestFrame,
    beforeFrame: () => seen.push("before"),
    afterFrame: () => seen.push("after"),
    ready: () => new Promise((resolve) => answers.push(resolve)),
    whileWaiting: () => seen.push("waiting"),
    onReady: () => seen.push("ready"),
  });
  queue.shift()(1000);
  await turn();
  // The next frame isn't asked for before the answer, so nothing waits behind the browser's work.
  assert.deepEqual([seen, queue.length], [[0, "waiting"], 0]);
  answers.shift()(false);
  await turn();
  queue.shift()(2400);
  answers.shift()(true);
  await turn();
  assert.deepEqual(seen, [0, "waiting", 0, "waiting", "ready"]);
  assert.equal(loop.stats.steps, 0);
  // The clock starts here: the second and a half before it is no time of the game.
  queue.shift()(2500);
  queue.shift()(2516);
  assert.deepEqual(seen.slice(5), ["before", 0, "after", "before", 16, "after"]);
  assert.equal(loop.stats.steps, 1);

  // Stopped while it waits, it starts no more.
  queue.length = 0;
  const stopped = [];
  const other = runLoop({ exports, requestFrame, ready: () => new Promise((resolve) => answers.push(resolve)), onReady: () => stopped.push("ready") });
  queue.shift()(0);
  other.stop();
  answers.shift()(true);
  await turn();
  assert.deepEqual([stopped, queue.length], [[], 0]);

  // An answer that fails is no reason to stand still: the game goes on, as it did before it waited.
  const went = [];
  runLoop({ exports, requestFrame, ready: async () => { throw new TypeError("asked is not a function"); }, onReady: () => went.push("ready") });
  queue.shift()(0);
  await turn();
  assert.deepEqual([went, queue.length], [["ready"], 1]);
});

await test("loop: the pipelines are ready once a frame asks for no new one, and nothing makes the page wait for ever", async () => {
  const { pipelinesReady } = pageRuntime;
  let asked = 33;
  const waits = [];
  const ready = pipelinesReady({ asked: () => asked, done: () => new Promise((resolve) => waits.push(resolve)) });
  let answer = null;
  const ask = async () => {
    answer = null;
    ready().then((value) => (answer = value));
    await new Promise((resolve) => setImmediate(resolve));
    return answer;
  };
  assert.equal(await ask(), null); // the first picture's are being made
  waits.shift()();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(answer, false);
  asked = 44; // the second picture has some of its own
  assert.equal(await ask(), null);
  waits.shift()();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(answer, false);
  assert.equal(await ask(), true);

  const never = () => new Promise(() => {});
  assert.equal(await pipelinesReady({ asked: () => 0, done: never })(), true); // a module that draws nothing
  assert.equal(await pipelinesReady({ asked: () => 1, done: never, lost: Promise.resolve({ reason: "unknown" }) })(), true);
  assert.equal(await pipelinesReady({ asked: () => 1, done: () => Promise.reject(new Error("refused")) })(), true);
  assert.equal(await pipelinesReady({ asked: () => 1, done: () => { throw new TypeError("no such function"); } })(), true);
  assert.equal(await pipelinesReady({ asked: () => 1, done: never, patience: 5 })(), true);
  let more = 0;
  const greedy = pipelinesReady({ asked: () => ++more, done: async () => {}, most: 3 }); // a new one in every frame
  assert.deepEqual([await greedy(), await greedy(), await greedy(), await greedy()], [false, false, false, true]);
});

await test("start: the page says \"Loading…\" and makes no step until the card has made what the first pictures draw with", async () => {
  const stubFile = path.join(outDir, "stub.wasm");
  await stub();
  const turn = () => new Promise((resolve) => setImmediate(resolve));
  const queue = [];
  const done = [];
  // The stand-in clears the canvas: a surface and an encoder that answer whatever is asked.
  const any = () => new Proxy(() => {}, { get: (_, name) => (name === "then" || typeof name === "symbol" ? undefined : any()), apply: any });
  const device = Object.assign(new EventTarget(), { lost: new Promise(() => {}), createCommandEncoder: any, queue: { submit() {}, onSubmittedWorkDone: () => new Promise((resolve) => done.push(resolve)) } });
  const canvas = Object.assign(new EventTarget(), { width: 0, height: 0, style: { opacity: "0.9" }, getContext: any, getBoundingClientRect: () => ({ left: 0, top: 0, width: 64, height: 48 }) });
  const fakes = {
    navigator: { gpu: { getPreferredCanvasFormat: () => "bgra8unorm", requestAdapter: async () => ({ requestDevice: async () => device }) } },
    fetch: async () => new Response(fs.readFileSync(stubFile)),
    requestAnimationFrame: (callback) => queue.push(callback),
    addEventListener() {},
    removeEventListener() {},
  };
  const real = Object.fromEntries(Object.keys(fakes).map((name) => [name, Object.getOwnPropertyDescriptor(globalThis, name)]));
  for (const [name, value] of Object.entries(fakes)) Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
  const start = async () => {
    const message = { textContent: "", hidden: true };
    const game = await pageRuntime.startGame({ canvas, message, storage: null, audio: false, keyboardTarget: new EventTarget(), files: { "/game/project.json": bytesOf("{\"name\":\"Start\"}"), "/game/scenes/main.json": bytesOf("{}") } });
    assert.ok(game, message.textContent);
    // The stand-in draws nothing: this is the pipeline its first picture would ask for.
    assert.throws(() => game.bridge.imports.wgpuDeviceCreateRenderPipeline(0, 0));
    return { game, message };
  };
  try {
    const { game, message } = await start();
    queue.shift()(1000);
    await turn();
    assert.deepEqual([game.state, message.hidden, message.textContent, game.frameCount(), queue.length, done.length], ["loading", false, "Loading…", 0, 0, 1]);
    assert.equal(canvas.style.opacity, "0"); // no picture of the game under the message
    done.shift()();
    await turn();
    queue.shift()(2600); // a second picture, which asks for no new one
    await turn();
    assert.deepEqual([game.state, message.hidden, game.frameCount(), queue.length, canvas.style.opacity], ["running", true, 0, 1, "0.9"]);
    queue.shift()(2700);
    queue.shift()(2720);
    assert.ok(game.frameCount() > 0);
    game.stop();
    queue.length = 0;

    // Stopped while it waits, it doesn't go on loading.
    const other = await start();
    queue.shift()(0);
    other.game.stop();
    done.shift()();
    await turn();
    assert.deepEqual([other.game.state, other.message.hidden, queue.length, canvas.style.opacity], ["ended", true, 0, "0.9"]);
  } finally {
    for (const [name, was] of Object.entries(real)) if (was) Object.defineProperty(globalThis, name, was); else delete globalThis[name];
  }
});

await test("loop: the screens are painted after every frame the module answered, never after a quit", () => {
  const queue = [];
  const painted = [];
  let answer = 2;
  runLoop({
    exports: { zigame_web_frame: () => answer },
    requestFrame: (callback) => queue.push(callback),
    afterFrame: () => painted.push(answer),
  });
  queue.shift()(0);
  queue.shift()(16);
  answer = -2;
  queue.shift()(33);
  assert.deepEqual(painted, [2, 2]);
});

await test("input: a key sent by code (a check, a replay) takes the keyboard's path", () => {
  const fake = recordingExports(["KeyA", "Enter"]);
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null });
  assert.equal(input.key("Enter", true), true);
  assert.equal(input.key("F13", true), false);
  input.releaseAll();
  assert.deepEqual(fake.calls, [["key", 1, 1], ["key", 1, 0]]);
});

await test("files: a project served loose is fetched through its files.json listing", async () => {
  const served = new Map([
    ["proj/files.json", JSON.stringify(["project.json", "scenes/main.json", "assets/a b.png"])],
    ["proj/project.json", "{\"name\":\"Loose\"}"],
    ["proj/scenes/main.json", "{}"],
    ["proj/assets/a%20b.png", "png"],
  ]);
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (url) => (served.has(url) ? new Response(served.get(url)) : new Response("", { status: 404 }));
  try {
    const { files } = await fetchProject("proj");
    assert.deepEqual([...files.keys()].sort(), ["assets/a b.png", "project.json", "scenes/main.json"]);
    assert.equal(decoder.decode(files.get("project.json")), "{\"name\":\"Loose\"}");
    await assert.rejects(fetchProject("nowhere"), /no project listing at nowhere\/files\.json/);
  } finally {
    globalThis.fetch = realFetch;
  }
});

// ---- where a HUD label's line goes -------------------------------------------------------------------
await test("labels: a line that keeps itself inside slides in from every edge, its outline too, as the native overlay's does", () => {
  // The cases of src/gpu/hud_tests.zig (an outline of 3 reaches 5 pixels past the words).
  const place = (x, y, keep, width = 200) => labelCorner({ x, y, align_x: 0.5, align_y: 1, outline: 3, shadow: 0, keep_inside: keep }, width, 40, { width: 1280, height: 720 });
  for (const [x, y, off, on] of [
    [640, 360, [540, 320], [540, 320]],
    [0, 360, [-100, 320], [5, 320]],
    [1280, 360, [1180, 320], [1075, 320]],
    [640, 0, [540, -40], [540, 5]],
    [640, 720, [540, 680], [540, 675]],
  ]) {
    assert.deepEqual(place(x, y, false), off);
    assert.deepEqual(place(x, y, true), on);
  }
  assert.deepEqual(place(640, 720, true, 2000), [5, 675]);
});

// ---- the faces the screens are painted with ----------------------------------------------------------
/** A 2D context that writes down what is painted, and with what cut away around it. */
function recordingContext() {
  const calls = [];
  const clips = [];
  let path = null;
  const context = {
    canvas: { width: 800, height: 600 },
    save: () => clips.push([...(clips.at(-1) ?? [])]),
    restore: () => clips.pop(),
    beginPath: () => (path = null),
    rect: (...box) => (path = box),
    roundRect: (...box) => (path = box.slice(0, 4)),
    clip: () => clips.at(-1).push(path.join()),
    fill: () => calls.push(["box", path?.join(), clips.at(-1)?.join(" ") ?? ""]),
    fillRect: (...box) => calls.push(["box", box.join(), clips.at(-1)?.join(" ") ?? ""]),
    fillText: (text, x, y) => calls.push(["text", text, x, clips.at(-1)?.join(" ") ?? ""]),
    measureText: (text) => ({ width: text.length * 10, fontBoundingBoxAscent: 15, fontBoundingBoxDescent: 5 }),
    clearRect() {}, stroke() {}, strokeRect() {}, strokeText() {}, moveTo() {}, lineTo() {}, closePath() {}, arcTo() {}, drawImage() {}, setTransform() {}, translate() {}, scale() {},
  };
  return { context, calls, depth: () => clips.length };
}

await test("screens: a list's rows are painted inside its edges, their words where the layout put them", () => {
  const white = [1, 1, 1, 1];
  const plain = { color: white, border_color: white, border: 0, radius: 0, text: "", text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const clip = [100, 100, 300, 90];
  const { context, calls, depth } = recordingContext();
  paintUi(context, { labels: [], widgets: [
    { ...plain, kind: "list", rect: clip },
    { ...plain, kind: "part", part: "row", rect: [100, 100, 300, 60], clip },
    { ...plain, kind: "text", rect: [110, 100, 280, 60], clip, text: "Iron sword", runs: [{ text: "Iron…", x: 7, y: 20, w: 50 }] },
    { ...plain, kind: "part", part: "row", rect: [100, 160, 300, 60], clip },
    { ...plain, kind: "part", part: "scroll_thumb", rect: [390, 100, 10, 30] },
    { ...plain, kind: "text", rect: [0, 0, 50, 20], text: "After" },
  ] });
  const cut = clip.join();
  assert.deepEqual(calls.filter(([what]) => what === "box").map(([, box, within]) => [box, within]), [
    [cut, ""], ["100,100,300,60", cut], ["100,160,300,60", cut], ["390,100,10,30", ""],
  ]);
  // The engine's own line and place, not the page's: and cut at the row's box and at the list's.
  assert.deepEqual(calls.filter(([what]) => what === "text"), [
    ["text", "Iron…", 117, `${cut} 110,100,280,60`], ["text", "After", 0, "0,0,50,20"],
  ]);
  assert.equal(depth(), 0);
});

// ---- typing into a field (web/zigame-typing.js) -----------------------------------------------------
/** An element of the page that is typed in, and the page around it. */
class FakeArea extends EventTarget {
  constructor(page) {
    super();
    this.page = page;
    this.style = {};
    this.attributes = {};
    this.value = "";
    this.range = [0, 0];
  }
  setAttribute(name, value) {
    this.attributes[name] = value;
  }
  setSelectionRange(from, to) {
    this.range = [from, to];
  }
  focus() {
    this.page.activeElement = this;
  }
  remove() {
    this.gone = true;
  }
}

/** A page with a game on a 400 x 200 canvas shown half as large, and a module that knows fields. */
function typingPage(codes = ["KeyA", "KeyC", "KeyQ", "KeyW", "KeyX", "KeyV", "Backspace", "Delete", "Enter", "ArrowLeft", "ControlLeft", "Tab"]) {
  const recorded = recordingExports(codes);
  const page = new EventTarget();
  page.body = {};
  const canvas = new FakeCanvas();
  Object.assign(canvas, { clientWidth: 200, clientHeight: 100, offsetLeft: 5, offsetTop: 7 });
  canvas.focus = () => {
    canvas.focused++;
    page.activeElement = canvas;
  };
  let area = null;
  page.createElement = () => (area = new FakeArea(page));
  page.activeElement = canvas;
  const memory = { buffer: new ArrayBuffer(8192) };
  const at = (length) => decoder.decode(new Uint8Array(memory.buffer, 1024, length));
  let chosen = "";
  Object.assign(recorded.exports, {
    memory,
    zigame_web_text_block: () => 1024,
    zigame_web_text_room: () => 64,
    zigame_web_text: (length) => recorded.calls.push(["text", at(length)]),
    zigame_web_compose: (length, start, count) => recorded.calls.push(["compose", at(length), start, count]),
    zigame_web_chosen: () => (chosen ? (new Uint8Array(memory.buffer).set(encoder.encode(chosen), 4096), 4096) : 0),
    zigame_web_chosen_len: () => encoder.encode(chosen).length,
  });
  const target = new EventTarget();
  let input = null;
  const typing = connectTyping({ exports: recorded.exports, canvas, document: page, key: (code, down) => input.key(code, down) });
  input = connectInput({ exports: recorded.exports, keys: recorded.keys, target, canvas, document: page, typing });
  const names = new Map([...recorded.keys].map(([code, index]) => [index, code]));
  return {
    page, canvas, typing, area, target,
    choose: (text) => (chosen = text),
    /** What the module was told since the last look, keys by their codes. */
    told: () => recorded.calls.splice(0).map((call) => (call[0] === "key" ? `${names.get(call[1])} ${call[2] ? "down" : "up"}` : call)),
    say: (kind, extra = {}) => {
      const event = Object.assign(new Event(kind, { cancelable: true }), extra);
      area.dispatchEvent(event);
      return event;
    },
    key: (type, code, extra = {}) => {
      const event = keyEvent(type, code, extra);
      target.dispatchEvent(event);
      return event;
    },
  };
}
const fieldFrame = { widgets: [{ kind: "panel", rect: [0, 0, 400, 200] }, { kind: "field", rect: [100, 100, 200, 40] }], typing: { caret: [120, 110, 2, 20], secret: false, multiline: false, pad: false } };
const quietFrame = { widgets: fieldFrame.widgets };

await test("typing: the browser makes text of the keys only while a field of the game is typed in", () => {
  const desk = typingPage();
  assert.equal(desk.key("keydown", "KeyA", { key: "a" }).defaultPrevented, true);
  desk.key("keyup", "KeyA", { key: "a" });
  desk.typing.follow(quietFrame);
  desk.typing.tick();
  assert.equal(desk.page.activeElement, desk.canvas);
  desk.told();

  desk.typing.follow(fieldFrame);
  desk.typing.tick();
  assert.equal(desk.page.activeElement, desk.area);
  // At the caret, in the page's own pixels.
  assert.deepEqual([desk.area.style.left, desk.area.style.top, desk.area.style.height], ["65px", "62px", "10px"]);
  // A letter is the browser's to make text of; the module hears the key as well.
  assert.equal(desk.key("keydown", "KeyA", { key: "a" }).defaultPrevented, false);
  assert.equal(desk.say("beforeinput", { inputType: "insertText", data: "a" }).defaultPrevented, true);
  desk.key("keyup", "KeyA", { key: "a" });
  assert.deepEqual(desk.told(), ["KeyA down", ["text", "a"], "KeyA up"]);
  // What edits is the engine's alone, repeats and all.
  assert.equal(desk.key("keydown", "Backspace").defaultPrevented, true);
  assert.equal(desk.key("keydown", "Backspace", { repeat: true }).defaultPrevented, true);
  desk.key("keyup", "Backspace");
  assert.equal(desk.key("keydown", "Tab").defaultPrevented, true);
  assert.deepEqual(desk.told(), ["Backspace down", "Backspace up", "Tab down"]);
  // A press on the game leaves the keyboard where it is.
  const press = Object.assign(new Event("pointerdown", { cancelable: true }), { clientX: 60, clientY: 70, buttons: 1 });
  desk.canvas.dispatchEvent(press);
  assert.equal(press.defaultPrevented, true);
  assert.equal(desk.page.activeElement, desk.area);

  desk.typing.follow(quietFrame);
  desk.typing.tick();
  assert.equal(desk.page.activeElement, desk.canvas);
  assert.equal(desk.key("keydown", "KeyA", { key: "a" }).defaultPrevented, true);
});

await test("typing: Ctrl and a letter is the letter on the key, AltGr types one, and the clipboard is the browser's", () => {
  const desk = typingPage();
  desk.typing.follow(fieldFrame);
  desk.typing.tick();
  // Where an English keyboard has Q a French one has A.
  assert.equal(desk.key("keydown", "KeyQ", { key: "a", ctrlKey: true }).defaultPrevented, true);
  desk.key("keyup", "KeyQ", { key: "a", ctrlKey: true });
  assert.deepEqual(desk.told(), ["KeyA down", "KeyA up"]);
  assert.equal(desk.key("keydown", "KeyA", { key: "ą", ctrlKey: true, altKey: true }).defaultPrevented, false);
  assert.deepEqual(desk.told(), ["KeyA down"]);

  const board = { text: null, setData: (kind, text) => (board.text = text), getData: () => "pasted €" };
  desk.choose("héllo");
  assert.equal(desk.key("keydown", "KeyC", { key: "c", ctrlKey: true }).defaultPrevented, false);
  assert.deepEqual(desk.area.range, [0, 1]);
  assert.equal(desk.say("copy", { clipboardData: board }).defaultPrevented, true);
  assert.equal(board.text, "héllo");
  // Nothing chosen (or a password): what is on the clipboard stays there.
  desk.choose("");
  assert.equal(desk.say("copy", { clipboardData: board }).defaultPrevented, false);
  desk.told();
  assert.equal(desk.say("paste", { clipboardData: board }).defaultPrevented, true);
  assert.deepEqual(desk.told(), [["text", "pasted €"]]);
  // No more than the module has room for, and never half a letter.
  desk.say("paste", { clipboardData: { getData: () => "x".repeat(62) + "€uro" } });
  assert.deepEqual(desk.told(), [["text", "x".repeat(62)]]);
});

await test("typing: an input method's letters are shown as it makes them, and typed once", () => {
  const desk = typingPage();
  desk.typing.follow(fieldFrame);
  desk.typing.tick();
  desk.say("compositionstart");
  desk.key("keydown", "KeyA", { key: "Process", keyCode: 229 });
  assert.equal(desk.say("beforeinput", { inputType: "insertCompositionText", data: "か" }).defaultPrevented, false);
  desk.say("compositionupdate", { data: "か" });
  desk.area.value = "\u200Bか";
  desk.say("input");
  // Enter chooses a word in it: that is no Enter in the game.
  desk.key("keydown", "Enter", { key: "Enter", isComposing: true });
  desk.say("compositionend", { data: "蚊" });
  assert.deepEqual(desk.told(), [["compose", "か", 1, 0], ["compose", "", 0, 0], ["text", "蚊"]]);
  assert.equal(desk.area.value, "\u200B");
});

await test("typing: a phone's keyboard comes up in the tap on a field, sends no keys and is understood", () => {
  const desk = typingPage();
  desk.typing.follow(quietFrame);
  const tap = (clientX, clientY) => desk.canvas.dispatchEvent(Object.assign(new Event("pointerup"), { pointerType: "touch", clientX, clientY, buttons: 0 }));
  // Beside every field.
  tap(20, 30);
  assert.equal(desk.page.activeElement, desk.canvas);
  tap(100, 80);
  assert.equal(desk.page.activeElement, desk.area);
  assert.equal(desk.area.style.fontSize, "16px");
  for (let frame = 0; frame < 3; frame++) desk.typing.tick();
  assert.equal(desk.page.activeElement, desk.area);
  desk.typing.follow(fieldFrame);
  desk.typing.tick();
  desk.told();
  desk.key("keydown", "", { keyCode: 229 });
  desk.say("beforeinput", { inputType: "insertText", data: "hi" });
  desk.say("beforeinput", { inputType: "deleteContentBackward" });
  desk.say("beforeinput", { inputType: "insertLineBreak" });
  assert.deepEqual(desk.told(), [["text", "hi"], "Backspace down", "Backspace up", "Enter down", "Enter up"]);
  // One that says nothing beforehand: what it did to the element is read from it.
  desk.area.value = "\u200Bo";
  desk.say("input");
  desk.area.value = "";
  desk.say("input");
  assert.deepEqual(desk.told(), [["text", "o"], "Backspace down", "Backspace up"]);

  // A tap on a field that is off: the keyboard goes again.
  desk.typing.follow(quietFrame);
  desk.typing.tick();
  tap(100, 80);
  for (let frame = 0; frame < 30; frame++) desk.typing.tick();
  assert.equal(desk.page.activeElement, desk.canvas);
  // Whoever writes a comment beside the game keeps the keyboard.
  desk.typing.follow(fieldFrame);
  const comment = {};
  desk.page.activeElement = comment;
  desk.typing.tick();
  assert.equal(desk.page.activeElement, comment);
  // A pad types with the keyboard the game draws: the phone's own stays down.
  desk.typing.follow({ ...fieldFrame, typing: { ...fieldFrame.typing, pad: true } });
  assert.equal(desk.area.inputMode, "none");
  desk.typing.follow(quietFrame);
  assert.equal(desk.area.inputMode, "text");
  desk.typing.detach();
  assert.equal(desk.area.gone, true);
});

await test("typing: a module from before fields plays as it did", () => {
  const { exports } = recordingExports(["KeyA"]);
  assert.equal(connectTyping({ exports, canvas: new FakeCanvas(), document: { createElement: () => assert.fail("no element is needed") }, key: () => {} }), null);
});

await test("screens: a tick box, a switch, tabs and an open list are painted from their pieces", () => {
  const white = [1, 1, 1, 1];
  const plain = { color: white, border_color: white, border: 0, radius: 0, text: "", text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const { context, calls } = recordingContext();
  const lines = [];
  context.moveTo = (x, y) => lines.push([[x, y]]);
  context.lineTo = (x, y) => lines.at(-1).push([x, y]);
  context.stroke = () => calls.push(["tick", context.lineWidth, lines.pop()]);
  const label = (text) => ({ text, runs: [{ text, x: 4, y: 0, w: 10 }] });
  paintUi(context, { labels: [], widgets: [
    { ...plain, kind: "toggle", rect: [0, 0, 300, 50], ...label("Shadows") },
    { ...plain, kind: "part", part: "box", rect: [8, 10, 30, 30], mark: "tick", mark_rect: [13, 15, 20, 20] },
    { ...plain, kind: "slider", rect: [0, 60, 300, 50], color: [0, 0, 0, 0] },
    { ...plain, kind: "part", part: "knob", rect: [100, 70, 24, 24] },
    { ...plain, kind: "tabs", rect: [0, 120, 300, 50], color: [0, 0, 0, 0] },
    { ...plain, kind: "part", part: "tab", rect: [0, 120, 100, 50], ...label("Bag") },
    { ...plain, kind: "dropdown", rect: [0, 180, 300, 50], ...label("Mage"), mark: "down", mark_rect: [270, 200, 10, 6] },
    { ...plain, kind: "part", part: "popup", rect: [0, 234, 300, 100] },
    { ...plain, kind: "part", part: "option", rect: [6, 240, 288, 40], ...label("Archer"), mark: "tick", mark_rect: [260, 250, 20, 20] },
  ] });
  assert.deepEqual(calls.filter(([what]) => what === "text").map(([, text, x]) => [text, x]), [["Shadows", 4], ["Bag", 4], ["Mage", 4], ["Archer", 10]]);
  assert.deepEqual(calls.filter(([what]) => what === "box").map(([, box]) => box), [
    "0,0,300,50", "8,10,30,30", "100,70,24,24", "0,120,100,50", "0,180,300,50", undefined, "0,234,300,100", "6,240,288,40",
  ]);
  // A tick goes down a little and then up to the right, as thick as `paint.zig` makes it.
  const ticks = calls.filter(([what]) => what === "tick");
  assert.equal(ticks.length, 2);
  assert.equal(ticks[0][1], 3.2);
  const [from, low, high] = ticks[0][2];
  assert.ok(from[0] < low[0] && low[0] < high[0] && low[1] > from[1] && high[1] < from[1]);
});

await test("screens: a window's cross, lock and corner are the lines the game's own painter draws", () => {
  const source = fs.readFileSync(path.join(repoRoot, "src/ui/marks.zig"), "utf8");
  const numbers = (text) => [...text.matchAll(/\d*\.\d+/g)].map(([number]) => Number(number));
  const lineOf = (text) => {
    const [points, thick] = text.split(".thick").map(numbers);
    return [thick[0], Array.from({ length: points.length / 2 }, (_, index) => points.slice(index * 2, index * 2 + 2))];
  };
  const body = lineOf(source.match(/const body = Line\{([^;]*)\};/)[1]);
  for (const name of ["cross", "lock", "unlock", "grip"]) {
    const block = source.match(new RegExp(`const ${name} = \\[_\\]Line\\{\\n([\\s\\S]*?)\\n\\};`))[1];
    assert.deepEqual(markLines[name], block.split("\n").map((line) => (line.trim() === "body," ? body : lineOf(line))), name);
  }

  const white = [1, 1, 1, 1];
  const plain = { kind: "part", color: white, border_color: white, border: 0, radius: 0, text: "", text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const { context, calls } = recordingContext();
  const lines = [];
  context.moveTo = (x, y) => lines.push([[x, y]]);
  context.lineTo = (x, y) => lines.at(-1).push([x, y]);
  context.stroke = () => calls.push(["line", context.lineWidth, lines.pop()]);
  paintUi(context, { labels: [], widgets: [
    { ...plain, part: "title_bar", rect: [0, 0, 300, 40], text: "The bag", runs: [{ text: "The bag", x: 14, y: 0, w: 60 }] },
    { ...plain, part: "window_button", rect: [260, 4, 32, 32], mark: "cross", mark_rect: [270, 10, 10, 20] },
    { ...plain, part: "window_grip", rect: [280, 180, 18, 18], mark: "grip", mark_rect: [280, 180, 20, 20] },
  ] });
  assert.deepEqual(calls.filter(([what]) => what === "text").map(([, text, x]) => [text, x]), [["The bag", 14]]);
  const drawn = calls.filter(([what]) => what === "line");
  assert.equal(drawn.length, 5);
  assert.deepEqual(drawn[0].slice(1), [1.3, [[271, 12], [279, 28]]]);
  assert.equal(drawn[2][1], 1.6);
});

await test("screens: a ring, a pie and a cooldown's shade are cut out of their box from the top, the way a clock goes", () => {
  const plain = { kind: "part", part: "filled", rect: [0, 0, 200, 100], color: [1, 0, 0, 1], border_color: [1, 1, 1, 1], border: 0, radius: 6, text: "", texture: "", fill_rect: [0, 0, 0, 0], glow: 0 };
  const { context, depth } = recordingContext();
  const drawn = [];
  let arc = null;
  let start = null;
  context.beginPath = () => (arc = start = null);
  context.moveTo = (x, y) => (start = [x, y]);
  context.arc = (...values) => (arc = values.map(near));
  context.stroke = () => drawn.push(["line", context.lineWidth, context.lineCap, ...arc]);
  context.fill = () => drawn.push(["slice", ...start, ...arc]);
  context.clip = () => drawn.push(["cut"]);
  const near = (value) => Math.round(value * 1000) / 1000;
  const quarter = near(Math.PI / 2);
  const round = (shape, more) => ({ shape, box: [50, 0, 100, 100], from: 0, to: 0.25, thickness: 0, rounded: false, ...more });
  paintUi(context, { labels: [], widgets: [
    { ...plain, round: round("ring", { thickness: 10, rounded: true }) },
    { ...plain, round: round("ring", { thickness: 10, rounded: true, to: 1 }) },
    { ...plain, round: round("pie") },
    { ...plain, round: round("sweep", { box: [0, 0, 200, 100], from: 0.75, to: 1 }) },
    { ...plain, round: round("pie", { to: 0 }) },
    { ...plain, color: [0, 0, 0, 0], round: round("pie") },
  ] });
  assert.deepEqual(drawn, [
    // A ring is a line along the middle of its width; one that is closed has no ends.
    ["line", 10, "round", 100, 50, 45, -quarter, 0],
    ["line", 10, "butt", 100, 50, 45, -quarter, near(Math.PI * 1.5)],
    ["slice", 100, 50, 100, 50, 50, -quarter, 0],
    // A shade reaches past the corners of its box and is cut there.
    ["cut"],
    ["slice", 100, 50, 100, 50, near(Math.hypot(200, 100)), near(Math.PI), near(Math.PI * 1.5)],
  ]);
  assert.equal(depth(), 0);
});

await test("screens: a rich text is its pieces: the box of a style, its words, a picture, a link and the line under it", () => {
  const white = [1, 1, 1, 1];
  const plain = { kind: "part", rect: [0, 0, 60, 20], color: white, border_color: white, border: 0, radius: 0, text: "", text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const { context, calls } = recordingContext();
  context.drawImage = (...values) => calls.push(["picture", ...values.slice(-4)]);
  const images = new Map([["art/coin.png", { width: 32, height: 32 }]]);
  paintUi(context, { labels: [], widgets: [
    { ...plain, kind: "text", text: "" },
    { ...plain, part: "box", color: [0, 0, 1, 1] },
    { ...plain, part: "words", text: "E", runs: [{ text: "E", x: 6, y: 0 }] },
    { ...plain, part: "picture", texture: "art/coin.png", rect: [60, 0, 20, 20] },
    { ...plain, part: "underline", rect: [80, 18, 40, 1] },
    { ...plain, part: "link", text: "mill", rect: [80, 0, 40, 20], runs: [{ text: "mill", x: 0, y: 0 }] },
  ] }, images);
  assert.deepEqual(calls.map((call) => (call[0] === "text" ? call.slice(0, 3) : call).join(" ").trim()), ["box 0,0,60,20", "text E 6", "picture 60 0 20 20", "box 80,18,40,1", "text mill 80"]);
});

await test("screens: a picture is cut at the round corners of its box, and one that is contain at its own", () => {
  const { context } = recordingContext();
  const cuts = [];
  let path = [];
  Object.assign(context, { rect: (...box) => (path = box), roundRect: (...box) => (path = box), clip: () => cuts.push(path) });
  const images = new Map([["art/face.png", { width: 100, height: 50 }]]);
  const plain = { kind: "image", texture: "art/face.png", rect: [10, 20, 80, 80], color: [1, 1, 1, 1], border: 0, glow: 0 };
  paintUi(context, { labels: [], widgets: ["stretch", "cover", "contain"].flatMap((fit) => [{ ...plain, fit, radius: 40 }, { ...plain, fit, radius: 0 }]) }, images);
  assert.deepEqual(cuts, [[10, 20, 80, 80, 40], [10, 20, 80, 80], [10, 20, 80, 80, 40], [10, 20, 80, 80], [10, 40, 80, 40, 20], [10, 40, 80, 40]]);
  // In a game made with 1.0 each is cut at its box alone, as it was.
  cuts.length = 0;
  paintUi(context, { labels: [], widgets: ["stretch", "cover", "contain"].map((fit) => ({ ...plain, fit, radius: 40, cut: false })) }, images);
  assert.deepEqual(cuts, [[10, 20, 80, 80], [10, 20, 80, 80], [10, 20, 80, 80]]);
});

await test("screens: a widget on its way is drawn bigger, elsewhere and fainter, its glow too, and the next one as it stands", () => {
  const white = [1, 1, 1, 1];
  const plain = { color: white, border_color: white, border: 0, radius: 6, text: "", text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const { context, depth } = recordingContext();
  // What a canvas keeps between `save` and `restore`.
  const kept = [];
  const { save, restore } = context;
  let matrix = [1, 0, 0];
  Object.assign(context, {
    globalAlpha: 1,
    shadowBlur: 0,
    save: () => (kept.push([context.globalAlpha, context.shadowBlur, matrix]), save()),
    restore: () => ([context.globalAlpha, context.shadowBlur, matrix] = kept.pop(), restore()),
    transform: (zoom, _b, _c, _same, x, y) => (matrix = [matrix[0] * zoom, matrix[1] + matrix[0] * x, matrix[2] + matrix[0] * y]),
  });
  const painted = [];
  context.fill = () => painted.push(["box", ...matrix, context.globalAlpha, context.shadowBlur]);
  context.fillText = (text) => painted.push([text, ...matrix, context.globalAlpha, context.shadowBlur]);
  paintUi(context, { labels: [], widgets: [
    { ...plain, kind: "button", rect: [0, 0, 100, 40], text: "Take", drawn: [2, 30, -10, 0.5] },
    { ...plain, kind: "panel", rect: [0, 50, 100, 40], glow: 8, glow_strength: 1.5, drawn: [2, 0, 0, 0.5] },
    { ...plain, kind: "button", rect: [0, 100, 100, 40], text: "Leave" },
  ] });
  assert.deepEqual(painted, [
    ["box", 2, 30, -10, 0.5, 0], ["Take", 2, 30, -10, 0.5, 0],
    // The light under the panel, one time and a half: as faint as the panel, and as big.
    ["box", 2, 0, 0, 0.5, 16], ["box", 2, 0, 0, 0.25, 16], ["box", 2, 0, 0, 0.5, 0],
    ["box", 1, 0, 0, 1, 0], ["Leave", 1, 0, 0, 1, 0],
  ]);
  assert.equal(depth(), 0);
});

await test("screens: every piece the engine lays out is painted: a tooltip's card, a menu and its lines, what is in the hand", () => {
  const source = fs.readFileSync(path.join(repoRoot, "src/ui/layout.zig"), "utf8");
  const names = [...source.match(/pub const Part = enum \{\n([\s\S]*?)\n\};/)[1].matchAll(/^ {4}(\w+),$/gm)].map(([, name]) => name).filter((name) => name !== "none");
  assert.ok(names.includes("tip") && names.includes("popup") && names.includes("option") && names.includes("held"));
  const white = [1, 1, 1, 1];
  const plain = { kind: "part", color: white, border_color: white, border: 2, radius: 0, text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const spoken = ["cell", "header_cell", "empty", "words", "link", "tab", "option", "title_bar"];
  for (const part of names) {
    const { context, calls } = recordingContext();
    let edges = 0;
    context.stroke = () => (edges += 1);
    paintUi(context, { labels: [], widgets: [{ ...plain, part, rect: [10, 20, 200, 40], text: spoken.includes(part) ? "Words" : "" }] });
    if (spoken.includes(part)) assert.deepEqual(calls.filter(([what]) => what === "text").map(([, text]) => text), ["Words"], part);
    // Words alone have no box; everything else has one, or the edge of one.
    if (part !== "words" && part !== "link") assert.ok(edges + calls.filter(([what]) => what === "box").length > 0, part);
  }
});

await test("screens: a 3D model is painted from its picture over its whole box, with the ring of the focus round it", () => {
  const white = [1, 1, 1, 1];
  const plain = { kind: "model", rect: [10, 20, 300, 400], color: white, border_color: white, border: 0, radius: 0, text: "" };
  const { context, calls } = recordingContext();
  context.drawImage = (...values) => calls.push(["picture", ...values]);
  context.stroke = () => calls.push(["ring"]);
  const hero = { width: 600, height: 800 };
  // The second one's file is still on its way: it has its ring and nothing else.
  paintUi(context, { labels: [], widgets: [{ ...plain, picture: hero }, { ...plain, border: 3 }] });
  assert.deepEqual(calls, [["picture", hero, 10, 20, 300, 400], ["ring"]]);
});

await test("screens: a 3D model's picture is taken over when it was drawn again, and let go once no widget shows it", () => {
  const from = { width: 600, height: 800 };
  const asked = [];
  const made = [];
  const take = pageRuntime.modelPictures({
    exports: { zigame_web_model: (picture) => (asked.push(picture), picture === 9 ? 0 : 1) },
    from: () => from,
    make: (width, height) => {
      const canvas = { width, height, how: "", drawn: [] };
      canvas.getContext = () => ({ set globalCompositeOperation(how) { canvas.how = how; }, drawImage: (...values) => canvas.drawn.push(values) });
      made.push(canvas);
      return canvas;
    },
  });
  const picturesOf = (...models) => {
    const widgets = models.map((model) => (model ? { model } : {}));
    take(widgets);
    return widgets.map((widget) => widget.picture);
  };
  // Two widgets with one picture, one that is no model, and one the module has nothing for.
  const [first, none, same, empty] = picturesOf([3, 10], null, [3, 10], [9, 4]);
  assert.deepEqual(asked, [3, 9]);
  assert.ok(first === made[0] && same === made[0] && none === undefined && empty === undefined);
  assert.deepEqual([made[0].drawn, made[0].how], [[[from, 0, 0]], "copy"]);
  // It stands still: nobody asks for it.
  assert.equal(picturesOf([3, 10])[0], made[0]);
  assert.deepEqual(asked, [3, 9]);
  // Drawn again and narrower: it goes where it was, and another one beside it.
  from.width = 300;
  assert.equal(picturesOf([3, 11], [4, 11])[0], made[0]);
  assert.deepEqual([made[0].width, made[0].drawn.length, made.length], [300, 2, 2]);
  // Nobody shows the first one any more: when it comes back it is taken over anew.
  picturesOf([4, 11]);
  assert.equal(picturesOf([3, 11])[0], made[2]);
  assert.deepEqual(asked, [3, 9, 3, 4, 3]);
  // A module from before this has no such call, and plays as it did.
  const old = [{ model: [1, 1] }];
  pageRuntime.modelPictures({ exports: {}, from: () => from })(old);
  assert.equal(old[0].picture, undefined);
});

await test("page: what a phone's notch covers of the canvas is told in its own pixels, and again when the phone is turned", () => {
  const told = [];
  let style = { paddingLeft: "47px", paddingTop: "0px", paddingRight: "47px", paddingBottom: "21px" };
  let box = { left: 0, top: 0, right: 844, bottom: 390, width: 844, height: 390 };
  const probes = [];
  const page = {
    body: { appendChild: (element) => probes.push(element) },
    createElement: () => ({ style: {}, remove() { probes.splice(probes.indexOf(this), 1); } }),
  };
  const canvas = { width: 1688, height: 780, getBoundingClientRect: () => box };
  let again;
  class ResizeObserver {
    constructor(changed) { again = changed; }
    observe(element) { assert.equal(element, probes[0]); }
    disconnect() { again = undefined; }
  }
  const view = { innerWidth: 844, innerHeight: 390, getComputedStyle: () => style, ResizeObserver };
  const exports = { zigame_web_edges: (...edges) => told.push(edges) };
  const edges = pageRuntime.followEdges({ exports, canvas, document: page, window: view });
  for (const side of ["left", "top", "right", "bottom"]) assert.match(probes[0].style.cssText, new RegExp(`padding-${side}:env\\(safe-area-inset-${side},0px\\)`));
  assert.deepEqual(told, [[94, 0, 94, 42]]);
  // The same again is not told twice.
  edges.tell();
  assert.equal(told.length, 1);
  // A canvas that the page keeps away from the edges itself has less of it covered.
  box = { left: 40, top: 40, right: 804, bottom: 350, width: 764, height: 310 };
  canvas.width = 764;
  edges.tell();
  assert.deepEqual(told[1], [7, 0, 7, 0]);
  style = { paddingLeft: "0px", paddingTop: "47px", paddingRight: "0px", paddingBottom: "34px" };
  again();
  assert.deepEqual(told[2], [0, 7, 0, 0]);
  edges.detach();
  assert.equal(probes.length, 0);
  assert.equal(again, undefined);
  // A canvas nobody has told anything is whole, and so is one of a module from before this.
  const whole = pageRuntime.followEdges({ exports, canvas, document: page, window: { ...view, getComputedStyle: () => ({}) } });
  assert.equal(told.length, 3);
  whole.detach();
  pageRuntime.followEdges({ exports: {}, canvas, document: page, window: view }).tell();
  pageRuntime.followEdges({ exports, canvas, document: undefined, window: view }).detach();
  assert.equal(told.length, 3);
});

await test("page: a system that asks for less movement is told to the game, and again when it changes its mind", () => {
  const told = [];
  const wish = new EventTarget();
  wish.matches = true;
  const asked = [];
  const view = { matchMedia: (query) => (asked.push(query), wish) };
  const exports = { zigame_web_less_motion: (isLess) => told.push(isLess) };
  const following = followLessMotion({ exports, window: view });
  assert.deepEqual(asked, ["(prefers-reduced-motion: reduce)"]);
  assert.deepEqual(told, [1]);
  wish.matches = false;
  wish.dispatchEvent(new Event("change"));
  assert.deepEqual(told, [1, 0]);
  following.detach();
  wish.dispatchEvent(new Event("change"));
  assert.deepEqual(told, [1, 0]);
  // A module from before it, and a page that cannot be asked, play as they did.
  followLessMotion({ exports: {}, window: view }).detach();
  followLessMotion({ exports, window: {} }).detach();
  assert.deepEqual(told, [1, 0]);
});

await test("page: the languages the person reads are told to the game, the first one first", () => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const told = [];
  const exports = {
    memory, zigame_web_text_block: () => 64, zigame_web_text_room: () => 40,
    zigame_web_languages: (length) => told.push(new TextDecoder().decode(new Uint8Array(memory.buffer, 64, length))),
  };
  tellLanguages({ exports, navigator: { languages: ["de-AT", "en"], language: "de-AT" } });
  tellLanguages({ exports, navigator: { language: "pt-BR" } });
  assert.deepEqual(told, ["de-AT,en", "pt-BR"]);
  // More than there is room for is cut, a browser that says nothing is asked for nothing, and a module
  // from before it plays as it did.
  tellLanguages({ exports, navigator: { languages: Array(20).fill("zh-Hant") } });
  assert.equal(told[2].length, 40);
  tellLanguages({ exports, navigator: undefined });
  assert.equal(told[3], "");
  tellLanguages({ exports: { memory }, navigator: { languages: ["de"] } });
  assert.equal(told.length, 4);
});

await test("screens: a line the engine has turned is drawn as it stands, not turned back by the canvas", () => {
  const white = [1, 1, 1, 1];
  const plain = { kind: "text", rect: [0, 0, 200, 20], color: white, border_color: white, border: 0, radius: 0, text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const { context, calls } = recordingContext();
  paintUi(context, { labels: [], widgets: [
    { ...plain, text: "שלום 12", runs: [{ text: "12 םולש", x: 0, y: 0 }] },
    { ...plain, text: "Sword", runs: [{ text: "Sword", x: 0, y: 0 }] },
  ] });
  assert.deepEqual(calls.filter(([what]) => what === "text").map(([, text]) => text), ["\u202D12 םולש\u202C", "Sword"]);
  assert.equal(context.direction, "ltr");
});

await test("screens: a label that begins at the right is painted from there, as natively, and what comes after it is not", () => {
  const white = [1, 1, 1, 1];
  const label = { x: 400, y: 10, align_x: 0.5, align_y: 0, size: 20, color: white, font: "", bold: false, outline: 0, outline_color: white, shadow: 0, shadow_color: white };
  const plain = { kind: "text", rect: [0, 0, 200, 20], color: white, border_color: white, border: 0, radius: 0, text_size: 20, text_color: white, align_x: 0, outline: 0, outline_color: white, shadow: 0, font: "", bold: false, wrap: false, glow: 0, glow_color: white, glow_strength: 1, texture: "", fill_rect: [0, 0, 0, 0] };
  const { context } = recordingContext();
  const told = [];
  context.fillText = (text, x) => told.push([text, x, context.direction, context.textAlign]);
  const hebrew = { ...label, text: "שלום 12!", leftward: true };
  paintUi(context, { labels: [{ ...label, text: "Coins 12" }, hebrew], widgets: [{ ...plain, text: "After" }] });
  assert.deepEqual(told, [["Coins 12", 360, "ltr", "left"], ["שלום 12!", 360, "rtl", "left"], ["After", 0, "ltr", "left"]]);
});

await test("screens: what stands still is painted once, until a size, a picture or a check asks again", () => {
  const isNews = pageRuntime.newsOf();
  assert.equal(isNews("{}", "800 600 0"), true);
  assert.equal(isNews("{}", "800 600 0"), false);
  assert.equal(isNews("{}", "800 600 1"), true);
  assert.equal(isNews("{ }", "800 600 1"), true);
  assert.equal(isNews("{ }", null), true);
  assert.equal(isNews("{ }", "800 600 1"), true);
  assert.equal(isNews("{ }", "800 600 1"), false);
});

await test("faces: every face is made from its bytes (the design system's fetched), and a missing one settles with a warning", async () => {
  // A url() face's load() never settled on a second visit in Firefox 156 — no request was made —
  // and startGame waited on it forever (state "loading", the module already playing).
  const saved = { FontFace: globalThis.FontFace, document: globalThis.document, fetch: globalThis.fetch };
  const made = [];
  const added = [];
  const asked = [];
  globalThis.FontFace = class {
    constructor(family, source, descriptors = {}) {
      this.family = family;
      this.source = source;
      this.weight = descriptors.weight ?? "400";
      made.push(this);
    }
    load() {
      return typeof this.source === "string" ? new Promise(() => {}) : Promise.resolve(this);
    }
  };
  globalThis.document = { fonts: { add: (face) => added.push(`${face.family}:${face.weight}`) } };
  globalThis.fetch = async (url) => {
    asked.push(url);
    return url.endsWith("GeistMono-Regular.ttf") ? new Response("", { status: 404 }) : new Response(new Uint8Array([0, 1, 0, 0]));
  };
  const warnings = [];
  try {
    const projectFont = bytesOf("font bytes");
    const files = { "/game/project.json": bytesOf(JSON.stringify({ fonts: { Pixel: "assets/pixel.ttf" } })), "/game/assets/pixel.ttf": projectFont };
    const settled = await Promise.race([loadFaces(files, { baseUrl: "base/", log: (line) => warnings.push(line) }).then(() => true), new Promise((resolve) => setTimeout(() => resolve(false), 2000))]);
    assert.equal(settled, true, "loadFaces did not settle");
    assert.deepEqual(asked.sort(), builtinFaces.map((face) => `base/${face.url}`).sort());
    assert.ok(made.every((face) => typeof face.source !== "string"), `a face made from a url(): ${made.filter((face) => typeof face.source === "string").map((face) => face.source).join(", ")}`);
    assert.deepEqual(added.sort(), ["Pixel:400", "zigame-sans:400", "zigame-sans:700"]);
    assert.deepEqual(warnings, ["[ui] fonts/GeistMono-Regular.ttf did not load; text falls back to sans-serif"]);
  } finally {
    Object.assign(globalThis, saved);
  }
});

// ---- the screens' painter (web/zigame-ui.js) with a canvas that writes down what it is asked ----

/** Every letter is half as wide as it is tall; a font is `<weight> <size>px <family>`. */
function writtenCanvas() {
  const calls = [];
  const saved = [];
  const state = { font: "400 10px x", fillStyle: "", strokeStyle: "", lineWidth: 1, lineJoin: "miter", textBaseline: "" };
  const sizeOf = () => Number(/(\d+)px/.exec(context.font)[1]);
  const context = {
    ...state,
    canvas: { width: 800, height: 600 },
    calls,
    measureText: (text) => ({ width: ([...text].length * sizeOf()) / 2, fontBoundingBoxAscent: sizeOf(), fontBoundingBoxDescent: sizeOf() / 4 }),
    save: () => saved.push(Object.fromEntries(Object.keys(state).map((key) => [key, context[key]]))),
    restore: () => Object.assign(context, saved.pop()),
  };
  for (const name of ["clearRect", "beginPath", "closePath", "moveTo", "lineTo", "rect", "roundRect", "clip", "drawImage"]) context[name] = (...at) => calls.push([name, ...at]);
  for (const name of ["fill", "stroke", "fillText", "strokeText"]) context[name] = (...at) => calls.push([name, ...at, name.startsWith("fill") ? context.fillStyle : context.strokeStyle]);
  return context;
}

const spaceKey = "\uE0A0Space\uE0BF";
/** A key as ui_frame.zig writes one: a body, what is inside it, its letters. */
const keyPicture = {
  width: 1.2, letters: 0.6, room: 0.4, height: 1.2, margin: 0.1, legend: "Space",
  ops: [["box", "ink", 0, 0, 1.2, 1.2, 0.2, 0.2], ["box", "paper", 0.1, 0.1, 1.1, 1, 0.15, 0.15], ["letters", "ink", 0.6, 0.55]],
};
const hudLabel = (text, extra = {}) => ({
  text, x: 100, y: 50, align_x: 0, align_y: 0, size: 20, bold: false, font: "sans", color: [1, 1, 1, 1],
  outline: 0, outline_color: [0, 0, 0, 1], shadow: 0, shadow_color: [0, 0, 0, 0], ...extra,
});
const textWidget = (text, rect) => ({
  kind: "text", text, rect, text_size: 20, font: "sans", bold: false, wrap: true, align_x: 0, text_color: [1, 1, 1, 1],
  outline: 0, outline_color: [0, 0, 0, 0], shadow: 0, glow: 0, glow_color: [0, 0, 0, 0], glow_strength: 0,
});
const textCalls = (context) => context.calls.filter(([name]) => name === "fillText").map(([, text, x]) => [text, x]);

await test("ui: a line with no button in it is painted in one piece, whether others have one or not", () => {
  const calls = [undefined, { [spaceKey]: keyPicture }].map((pictures) => {
    const context = writtenCanvas();
    paintUi(context, { labels: [hudLabel("Coins: 3", { shadow: 2, shadow_color: [0, 0, 0, 1], outline: 3 })], widgets: [textWidget("one two three", [0, 0, 60, 200])], pictures });
    return context.calls;
  });
  assert.deepEqual(calls[0], calls[1]);
  assert.deepEqual(calls[0].filter(([name]) => name === "fillText").map(([, text, x]) => [text, x]), [["Coins: 3", 102], ["Coins: 3", 100], ["one", 0], ["two", 0], ["three", 0]]);
});

await test("ui: a button is drawn between the words, as wide as what is on it, and the words go on behind it", () => {
  const context = writtenCanvas();
  paintUi(context, { labels: [hudLabel(`Press ${spaceKey} to jump`)], widgets: [], pictures: { [spaceKey]: keyPicture } });
  // Its letters are 50 px at the line's size, 30 px at theirs: 1.5 units, and 0.4 of room; 0.7 wider than the smallest key.
  const wide = (1.2 + 0.7) * 20;
  const left = 100 + 60 + 2;
  const boxes = context.calls.filter(([name]) => name === "roundRect");
  assert.equal(boxes.length, 2);
  assert.ok(Math.abs(boxes[0][1] - left) < 1e-6 && Math.abs(boxes[0][3] - wide) < 1e-6, `the body is at ${boxes[0]}`);
  const [before, onKey, after] = textCalls(context);
  assert.deepEqual(before, ["Press ", 100]);
  assert.equal(onKey[0], "Space");
  assert.ok(Math.abs(onKey[1] + 15 - (left + wide / 2)) < 1, `the letters are in the middle: ${onKey[1]}`);
  assert.equal(after[0], " to jump");
  assert.ok(Math.abs(after[1] - (160 + wide + 4)) < 1e-6, `the words go on at ${after[1]}`);
  // The body has the words' colour, what is inside it the opposite.
  const fills = context.calls.filter(([name]) => name === "fill").map(([, color]) => color);
  assert.deepEqual(fills, ["rgba(255,255,255,1)", "rgba(18,18,22,1)"]);
});

await test("ui: in a line that begins at the right, what is read before a button stands to the right of it", () => {
  const context = writtenCanvas();
  paintUi(context, { labels: [hudLabel(`לחץ ${spaceKey} לקפוץ`, { leftward: true })], widgets: [], pictures: { [spaceKey]: keyPicture } });
  const [after, onKey, before] = textCalls(context);
  assert.deepEqual([after, onKey[0], before[0]], [[" לקפוץ", 100], "Space", "לחץ "]);
  assert.ok(after[1] < onKey[1] && onKey[1] < before[1], `the words are at ${after[1]} and ${before[1]}, the key's at ${onKey[1]}`);
});

await test("ui: a shadow and an outline go round the button, never round what is printed on it", () => {
  const context = writtenCanvas();
  paintUi(context, {
    labels: [hudLabel(`${spaceKey} go`, { shadow: 4, shadow_color: [0, 0, 1, 1], outline: 3, outline_color: [1, 0, 0, 1] })],
    widgets: [], pictures: { [spaceKey]: keyPicture },
  });
  const painted = context.calls.filter(([name]) => ["fill", "stroke", "fillText", "strokeText"].includes(name)).map((call) => [call[0], call.length > 2 ? call[1] : "", call.at(-1)]);
  assert.deepEqual(painted, [
    ["fill", "", "rgba(0,0,255,1)"], ["fillText", " go", "rgba(0,0,255,1)"],
    ["fill", "", "rgba(255,0,0,1)"], ["stroke", "", "rgba(255,0,0,1)"], ["strokeText", " go", "rgba(255,0,0,1)"], ["fillText", " go", "rgba(255,255,255,1)"],
    ["fill", "", "rgba(255,255,255,1)"], ["fill", "", "rgba(18,18,22,1)"], ["fillText", "Space", "rgba(255,255,255,1)"], ["fillText", " go", "rgba(255,255,255,1)"],
  ]);
});

await test("ui: a wrapped text never breaks inside a button, and characters it has no picture for stay letters", () => {
  const shift = "\uE0A0Left Shift\uE0BF";
  const pictures = { [shift]: { ...keyPicture, legend: "Left Shift" } };
  const context = writtenCanvas();
  paintUi(context, { labels: [], widgets: [textWidget(`Hold ${shift} to run`, [0, 0, 90, 300])], pictures });
  assert.deepEqual(textCalls(context).map(([text]) => text), ["Hold", "Left Shift", "to run"]);
  const unknown = writtenCanvas();
  paintUi(unknown, { labels: [hudLabel("a \uE0A3B\uE0BF b")], widgets: [], pictures });
  assert.deepEqual(textCalls(unknown), [["a \uE0A3B\uE0BF b", 100]]);
});

// ---- the WebGPU bridge's canvas surface ------------------------------------------------------------
/** A bridge attached to a bare memory (a bump heap, the layout hash it expects), as a module would be. */
function bareBridge(options = {}) {
  const memory = new WebAssembly.Memory({ initial: 1 });
  let top = 1024;
  const bridge = createWebGpuBridge({ adapter: {}, device: { addEventListener() {} }, ...options });
  bridge.attach({
    exports: {
      memory,
      __indirect_function_table: new WebAssembly.Table({ initial: 1, element: "anyfunc" }),
      zigame_wgpu_alloc: (size) => {
        const address = top;
        top += (size + 7) & ~7;
        return address;
      },
      zigame_wgpu_free: () => {},
      zigame_wgpu_layout_hash: () => layoutHash,
    },
  });
  return { bridge, memory };
}

/** The formats `wgpuSurfaceGetCapabilities` offers when the browser prefers `preferred`. */
function offeredCanvasFormats(preferred) {
  const had = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  Object.defineProperty(globalThis, "navigator", { value: { gpu: { getPreferredCanvasFormat: () => preferred } }, configurable: true, writable: true });
  try {
    const { bridge, memory } = bareBridge();
    const L = layoutStructs.WGPUSurfaceCapabilities;
    const capabilities = 64;
    assert.equal(bridge.imports.wgpuSurfaceGetCapabilities(0, 0, capabilities), layoutConstants.WGPUStatus_Success);
    const view = new DataView(memory.buffer);
    const count = view.getUint32(capabilities + L.formatCount, true);
    const list = view.getUint32(capabilities + L.formats, true);
    const names = { [layoutConstants.WGPUTextureFormat_BGRA8Unorm]: "bgra8unorm", [layoutConstants.WGPUTextureFormat_RGBA8Unorm]: "rgba8unorm" };
    return Array.from({ length: count }, (_, index) => names[view.getUint32(list + index * 4, true)] ?? view.getUint32(list + index * 4, true));
  } finally {
    if (had) Object.defineProperty(globalThis, "navigator", had);
    else delete globalThis.navigator;
  }
}

await test("bridge: the engine is told when the browser draws in software", () => {
  const typeOf = (adapter) => {
    const { bridge, memory } = bareBridge({ adapter });
    // No callback: the adapter is the first thing the bridge gives a handle.
    bridge.imports.wgpuInstanceRequestAdapter(0, 0, 512);
    const info = 64;
    assert.equal(bridge.imports.wgpuAdapterGetInfo(1, info), layoutConstants.WGPUStatus_Success);
    const read = (field) => new DataView(memory.buffer).getUint32(info + layoutStructs.WGPUAdapterInfo[field], true);
    assert.equal(read("backendType"), layoutConstants.WGPUBackendType_WebGPU);
    return read("adapterType");
  };
  // Newer browsers say it in the adapter's info, older ones on the adapter.
  assert.equal(typeOf({ info: { isFallbackAdapter: true } }), layoutConstants.WGPUAdapterType_CPU);
  assert.equal(typeOf({ info: {}, isFallbackAdapter: true }), layoutConstants.WGPUAdapterType_CPU);
  assert.equal(typeOf({ info: { isFallbackAdapter: false } }), layoutConstants.WGPUAdapterType_Unknown);
  assert.equal(typeOf({}), layoutConstants.WGPUAdapterType_Unknown);
});

await test("bridge: the canvas surface offers only the browser's preferred format (an rgba8unorm canvas aborts Firefox's software compositor)", () => {
  // Offered both, the engine took RGBA8 straight in (surface_format.choose) on a browser that
  // prefers BGRA — and headless Firefox 156 (software WebRender) died on the canvas with
  // "MOZ_RELEASE_ASSERT(false) (Unhandled external image format)". With one format the engine
  // draws BGRA through its present pass, which check.mjs holds equal to the offscreen frame.
  assert.deepEqual(offeredCanvasFormats("bgra8unorm"), ["bgra8unorm"]);
  assert.deepEqual(offeredCanvasFormats("rgba8unorm"), ["rgba8unorm"]);
});

// ---- what an embed can refuse (tools/web/embed_check.mjs found each in a cross-site iframe) ---------
await test("bridge: the pictures of 3D models have a canvas of their own, made when the module asks for it; any other name is the page's", () => {
  const source = fs.readFileSync(path.join(repoRoot, "src/web/model_canvas.zig"), "utf8");
  assert.equal(modelCanvasName, source.match(/canvas_name = "([^"]+)"/)[1]);
  const had = globalThis.OffscreenCanvas;
  const made = [];
  globalThis.OffscreenCanvas = class {
    constructor(width, height) {
      Object.assign(this, { width, height });
      made.push(this);
    }
    getContext(kind) {
      return { kind };
    }
  };
  try {
    const ofPage = { getContext: (kind) => ({ kind }) };
    const { bridge, memory } = bareBridge({ canvas: ofPage });
    const canvasOf = (name) => {
      const [descriptor, chained, letters] = [64, 96, 160];
      const view = new DataView(memory.buffer);
      const put = (address, value) => view.setUint32(address, value, true);
      new Uint8Array(memory.buffer).set(bytesOf(name), letters);
      const { selector } = layoutStructs.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector;
      put(descriptor + layoutStructs.WGPUSurfaceDescriptor.nextInChain, chained);
      put(chained + layoutStructs.WGPUChainedStruct.next, 0);
      put(chained + layoutStructs.WGPUChainedStruct.sType, layoutConstants.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector);
      put(chained + selector, letters);
      put(chained + selector + 4, bytesOf(name).length);
      return bridge.lookup(bridge.imports.wgpuInstanceCreateSurface(0, descriptor)).canvas;
    };
    assert.equal(canvasOf("#zigame"), ofPage);
    assert.equal(bridge.modelCanvas(), null);
    assert.equal(canvasOf(modelCanvasName), made[0]);
    assert.equal(canvasOf(modelCanvasName), made[0]);
    assert.ok(bridge.modelCanvas() === made[0] && made.length === 1);
  } finally {
    if (had) globalThis.OffscreenCanvas = had;
    else delete globalThis.OffscreenCanvas;
  }
});

await test("embed: a browser that refuses localStorage (site data blocked) gives no storage and one warning, never a throw", () => {
  assert.equal(typeof pageRuntime.browserStorage, "function", "web/zigame.js exports browserStorage");
  const warnings = [];
  const warn = (text) => warnings.push(text);
  // What Chrome does when the person blocks site data: READING the property throws.
  const blocked = {
    get localStorage() {
      throw new DOMException("Failed to read the 'localStorage' property from 'Window': Access is denied for this document.", "SecurityError");
    },
  };
  assert.equal(pageRuntime.browserStorage(blocked, warn), null);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /Access is denied/);
  assert.match(warnings[0], /until this tab closes/);
  const storage = memoryStorage();
  assert.equal(pageRuntime.browserStorage({ localStorage: storage }, warn), storage);
  assert.equal(pageRuntime.browserStorage({}, warn), null);
  assert.equal(warnings.length, 1);
});

await test("embed: a host that denies the Gamepad API (getGamepads throws) costs one warning, and the frame goes on", () => {
  const fake = recordingExports([]);
  const warnings = [];
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null, warn: (text) => warnings.push(text) });
  let asked = 0;
  const refuse = () => {
    asked++;
    throw new DOMException("Failed to execute 'getGamepads' on 'Navigator': Access to the feature \"gamepad\" is disallowed by permissions policy.", "SecurityError");
  };
  assert.doesNotThrow(() => input.pollGamepads(refuse));
  assert.doesNotThrow(() => input.pollGamepads(refuse));
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /permissions policy/);
  assert.equal(asked, 1, "a permissions policy does not change while the page lives: it is not asked again every frame");
  assert.deepEqual(fake.calls, []);
});

await test("embed + sound: the frame reads the pads once, through the guard, for the module and the sound's gesture alike", () => {
  // The embed check found it (2026-09-25): the sound's "a pad press is a gesture" read
  // navigator.getGamepads() a second time, outside pollGamepads' guard, and a host that denies the
  // Gamepad API stopped the game on its first frame again.
  assert.equal(typeof pageRuntime.pollBeforeFrame, "function", "web/zigame.js exports pollBeforeFrame");
  const fake = recordingExports([]);
  const input = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null, warn: () => {} });
  let gestures = 0;
  const audio = { state: "suspended", gesture: () => gestures++ };
  let asked = 0;
  const refuse = () => {
    asked++;
    throw new DOMException("Access to the feature \"gamepad\" is disallowed by permissions policy.", "SecurityError");
  };
  assert.doesNotThrow(() => pageRuntime.pollBeforeFrame({ input, audio, getGamepads: refuse }));
  assert.doesNotThrow(() => pageRuntime.pollBeforeFrame({ input, audio, getGamepads: refuse }));
  assert.equal(asked, 1, "the pads are read once a frame, and a refusal is not asked again");
  assert.equal(gestures, 0);

  // Where pads are allowed, the same single read reports the pad AND lets its press start the sound.
  const allowed = connectInput({ exports: fake.exports, keys: fake.keys, target: new EventTarget(), canvas: null, warn: () => {} });
  const buttons = Array.from({ length: 17 }, () => ({ pressed: false, value: 0 }));
  buttons[0] = { pressed: true, value: 1 };
  const pad = { index: 0, connected: true, mapping: "standard", id: "pad", buttons, axes: [0, 0, 0, 0] };
  let reads = 0;
  pageRuntime.pollBeforeFrame({ input: allowed, audio, getGamepads: () => { reads++; return [pad]; } });
  assert.equal(reads, 1);
  assert.equal(gestures, 1);
  assert.equal(fake.calls.filter((call) => call[0] === "gamepad").length, 1);
  audio.state = "running";
  pageRuntime.pollBeforeFrame({ input: allowed, audio, getGamepads: () => [pad] });
  assert.equal(gestures, 1, "a running sound needs no gesture");
});

/** Just enough of `document` for the focus hint: elements that are event targets. */
function fakeDocument() {
  const made = [];
  const body = { children: [], appendChild(child) { this.children.push(child); return child; } };
  return {
    made,
    body,
    getElementById: (id) => made.find((element) => element.id === id) ?? null,
    createElement(tag) {
      const element = new EventTarget();
      Object.assign(element, { tagName: tag.toUpperCase(), id: "", hidden: false, textContent: "", style: {}, attributes: {} });
      element.setAttribute = (name, value) => { element.attributes[name] = String(value); };
      made.push(element);
      return element;
    },
  };
}

await test("embed: when the page around the game takes the keyboard, the game says \"Click to play\"; a click or a key takes it back", () => {
  assert.equal(typeof pageRuntime.focusHint, "function", "web/zigame.js exports focusHint");
  const page = fakeDocument();
  const target = new EventTarget();
  const canvas = new FakeCanvas();
  let clock = 0;
  const hint = pageRuntime.focusHint({ document: page, target, canvas, now: () => clock });
  clock = 1000; // well after the game took the keyboard (the next test is the first half second)
  assert.equal(page.body.children.length, 1);
  assert.equal(hint.element.id, "zigame-focus");
  assert.equal(hint.element.hidden, true, "no hint while the game has the keyboard");
  // The window loses the focus (a click elsewhere on the game page, or another window): the hint.
  target.dispatchEvent(new Event("blur"));
  assert.equal(hint.element.hidden, false);
  assert.match(hint.element.textContent, /Click to play/);
  target.dispatchEvent(new Event("focus"));
  assert.equal(hint.element.hidden, true);
  // A press on the hint gives the canvas the focus and goes no further (nothing under it is clicked).
  target.dispatchEvent(new Event("blur"));
  const press = new Event("pointerdown", { cancelable: true });
  hint.element.dispatchEvent(press);
  assert.equal(press.defaultPrevented, true);
  assert.equal(canvas.focused, 1);
  assert.equal(hint.element.hidden, true);
  // A key or a press on the canvas proves the game has the keyboard again.
  target.dispatchEvent(new Event("blur"));
  target.dispatchEvent(keyEvent("keydown", "KeyA"));
  assert.equal(hint.element.hidden, true);
  target.dispatchEvent(new Event("blur"));
  canvas.dispatchEvent(new Event("pointerdown"));
  assert.equal(hint.element.hidden, true);
  // A page that brings its own #zigame-focus keeps it; detached, nothing shows it again.
  hint.detach();
  target.dispatchEvent(new Event("blur"));
  assert.equal(hint.element.hidden, true);
  const again = pageRuntime.focusHint({ document: page, target, canvas, now: () => clock });
  assert.equal(again.element, hint.element);
  assert.equal(page.body.children.length, 1);
});

await test("embed: a blur in the first half second (the page around the game focusing the iframe late) takes the keyboard back instead of showing the hint", () => {
  const page = fakeDocument();
  const target = new EventTarget();
  const canvas = new FakeCanvas();
  let clock = 5000;
  const hint = pageRuntime.focusHint({ document: page, target, canvas, now: () => clock });
  // itch.io focuses the iframe 100 ms after "Run game"; a cached game was up and focused before.
  clock = 5080;
  target.dispatchEvent(new Event("blur"));
  assert.equal(hint.element.hidden, true, "no \"Click to play\" over a game whose keys still come");
  assert.equal(canvas.focused, 1, "the canvas takes the keyboard again");
  // Later, a blur is the person clicking elsewhere: the hint, and no focus taken from them.
  clock = 5600;
  target.dispatchEvent(new Event("blur"));
  assert.equal(hint.element.hidden, false);
  assert.equal(canvas.focused, 1);
});

// ---- sound: a fake AudioContext and AudioWorkletNode ------------------------------------------
/**
 * A Web Audio stand-in: `contexts` and `nodes` made so far; a context starts "suspended" (the
 * autoplay rule) unless `autoplay`, at `hardwareRate` unless asked for another; `resume` /
 * `suspend` / `close` are recorded in `calls` and switch its state when their promise settles, a
 * task later, as a browser's do (`settle()` waits for that).
 */
function fakeWebAudio({ hardwareRate = 48000, autoplay = false } = {}) {
  const contexts = [];
  const nodes = [];
  const modules = [];
  class FakeAudioContext {
    constructor(options = {}) {
      this.options = options;
      this.sampleRate = options.sampleRate ?? hardwareRate;
      this.state = autoplay ? "running" : "suspended";
      this.currentTime = 0;
      this.destination = { kind: "destination" };
      this.calls = [];
      this.audioWorklet = { addModule: async (url) => { modules.push(String(url)); } };
      contexts.push(this);
    }
    resume() {
      this.calls.push("resume");
      return settle().then(() => {
        if (this.state !== "closed") this.state = "running";
      });
    }
    suspend() {
      this.calls.push("suspend");
      return settle().then(() => {
        if (this.state !== "closed") this.state = "suspended";
      });
    }
    close() {
      this.calls.push("close");
      this.state = "closed";
      return Promise.resolve();
    }
    /** Move the audio clock to context frame `frame`. */
    at(frame) {
      this.currentTime = frame / this.sampleRate;
    }
  }
  class FakeAudioWorkletNode {
    constructor(context, name, options) {
      Object.assign(this, { context, name, options, connected: null });
      this.port = { posted: [], onmessage: null, postMessage(message, transfer = []) { this.posted.push({ message, transfer }); } };
      nodes.push(this);
    }
    connect(destination) {
      this.connected = destination;
    }
  }
  return { contexts, nodes, modules, AudioContext: FakeAudioContext, AudioWorkletNode: FakeAudioWorkletNode };
}

/**
 * The module's three audio exports over a real memory: rates in 8-192 kHz are taken, others
 * answered with 48000; each pull writes an increasing counter into both channels of at most `room`
 * frames, and is recorded in `pulls` as the frames asked for.
 */
function audioModule({ room = 8192 } = {}) {
  const memory = new WebAssembly.Memory({ initial: 4 });
  const buffer = 4096;
  const pulls = [];
  const rates = [];
  let rate = 48000;
  let next = 0;
  return {
    pulls, rates, memory,
    zigame_web_audio_rate(asked) {
      rates.push(asked);
      if (asked !== 0) rate = asked >= 8000 && asked <= 192000 ? asked : 48000;
      return rate;
    },
    zigame_web_audio(frames) {
      pulls.push(frames);
      const written = Math.min(frames, room);
      const samples = new Float32Array(memory.buffer, buffer, written * 2);
      for (let frame = 0; frame < written; frame++) {
        next++;
        samples[frame * 2] = next;
        samples[frame * 2 + 1] = -next;
      }
      return written;
    },
    zigame_web_audio_buffer: () => buffer,
  };
}

/** `connectAudio` over the fakes, with a keyboard target, a canvas and a document to fire at. */
function audioRig({ hardwareRate, autoplay, room } = {}) {
  const web = fakeWebAudio({ hardwareRate, autoplay });
  const exports = audioModule({ room });
  const target = new EventTarget();
  const canvas = new EventTarget();
  const page = new EventTarget();
  page.visibilityState = "visible";
  const warnings = [];
  const audio = connectAudio({
    exports, target, canvas, document: page,
    AudioContext: web.AudioContext, AudioWorkletNode: web.AudioWorkletNode,
    processorUrl: "zigame-audio.js", warn: (text) => warnings.push(text),
  });
  return { web, exports, target, canvas, page, audio, warnings };
}

/** What the worklet would report: the context frame it reached, what is left queued, the last block. */
function report(rig, fields) {
  rig.web.nodes[0].port.onmessage({ data: { type: "report", ...fields } });
}

const leadFrames = (rate) => Math.round(audioLeadSeconds * rate);

/** Wait for what a context's resume/suspend promises do (they settle a task later). */
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

await test("audio: the context is made at the rate the module mixes at, before the start, and waits for a gesture", async () => {
  const rig = audioRig({ hardwareRate: 44100 });
  assert.ok(rig.audio, rig.warnings.join("\n"));
  // Asked with the context's own rate, which the module took: one context, at 44.1 kHz.
  assert.deepEqual(rig.exports.rates, [44100]);
  assert.equal(rig.web.contexts.length, 1);
  assert.equal(rig.audio.rate, 44100);
  await rig.audio.ready;
  assert.deepEqual(rig.web.modules, ["zigame-audio.js"]);
  const node = rig.web.nodes[0];
  assert.equal(node.name, audioProcessorName);
  assert.deepEqual(node.options.outputChannelCount, [2]);
  assert.equal(node.connected, rig.web.contexts[0].destination);
  // Suspended (no gesture yet): a frame pulls nothing.
  assert.equal(rig.audio.pump(), 0);
  assert.deepEqual(rig.exports.pulls, []);

  // A context at a rate the module will not mix at is made again at the module's rate.
  const odd = audioRig({ hardwareRate: 4000 });
  assert.deepEqual(odd.exports.rates, [4000]);
  assert.deepEqual(odd.web.contexts.map((context) => [context.sampleRate, context.state]), [[4000, "closed"], [48000, "suspended"]]);
  assert.equal(odd.audio.rate, 48000);
});

await test("audio: after a gesture each animation frame pulls exactly the lead's shortfall, posted as a transferred block", async () => {
  const rig = audioRig({ hardwareRate: 48000 });
  await rig.audio.ready;
  const context = rig.web.contexts[0];
  const node = rig.web.nodes[0];
  rig.target.dispatchEvent(keyEvent("keydown", "KeyA"));
  assert.deepEqual(context.calls, ["resume"]);
  // Not running until its promise settles: nothing is pulled in between.
  assert.equal(rig.audio.pump(), 0);
  await settle();
  assert.equal(context.state, "running");

  // First frame: nothing queued, so the whole lead (80 ms = 3840 frames at 48 kHz).
  assert.equal(rig.audio.pump(), leadFrames(48000));
  assert.deepEqual(rig.exports.pulls, [3840]);
  const first = node.port.posted[0];
  assert.equal(first.message.type, "block");
  assert.equal(first.message.seq, 1);
  assert.equal(first.message.samples.length, 3840 * 2);
  assert.deepEqual([...first.message.samples.subarray(0, 4)], [1, -1, 2, -2]);
  assert.deepEqual(first.transfer, [first.message.samples.buffer]);

  // One frame later (800 frames of clock): the worklet says it has played 800 and holds 3040.
  context.at(800);
  report(rig, { frame: 800, queued: 3040, seq: 1 });
  assert.equal(rig.audio.pump(), 800);
  // Another 800 with no new report: the block it has not acknowledged still counts as queued.
  context.at(1600);
  assert.equal(rig.audio.pump(), 800);
  // A frame the display drew twice as fast: half as much.
  context.at(2000);
  assert.equal(rig.audio.pump(), 400);
  // Nothing played since (the same clock): nothing short, nothing pulled — never more.
  assert.equal(rig.audio.pump(), 0);
  assert.deepEqual(rig.exports.pulls, [3840, 800, 800, 400]);
  assert.deepEqual(node.port.posted.map((post) => post.message.seq), [1, 2, 3, 4]);
  assert.equal(rig.audio.stats.frames, 3840 + 800 + 800 + 400);
});

await test("audio: a queue that ran dry is refilled to the whole lead, and a clamped pull is asked again", async () => {
  const rig = audioRig({ hardwareRate: 48000, room: 1000 });
  await rig.audio.ready;
  rig.canvas.dispatchEvent(new Event("pointerdown"));
  await settle();
  const context = rig.web.contexts[0];
  // The module hands at most 1000 frames a call: the page asks for the rest, posts one block.
  assert.equal(rig.audio.pump(), 3840);
  assert.deepEqual(rig.exports.pulls, [3840, 2840, 1840, 840]);
  assert.equal(rig.web.nodes[0].port.posted.length, 1);
  // A stall: the worklet ran out at frame 3840 and the clock is at 10000.
  context.at(10000);
  report(rig, { frame: 4096, queued: 0, seq: 1 });
  assert.equal(rig.audio.pump(), 3840);
});

await test("audio: a hidden tab suspends the context and stops pulling; visible again resumes", async () => {
  const rig = audioRig({ hardwareRate: 48000 });
  await rig.audio.ready;
  const context = rig.web.contexts[0];
  rig.target.dispatchEvent(keyEvent("keydown", "Space"));
  await settle();
  assert.equal(rig.audio.pump(), 3840);
  rig.page.visibilityState = "hidden";
  rig.page.dispatchEvent(new Event("visibilitychange"));
  assert.deepEqual(context.calls, ["resume", "suspend"]);
  // Hidden at once, though the context runs until its suspend settles: nothing is pulled.
  context.at(800);
  assert.equal(rig.audio.pump(), 0);
  await settle();
  context.at(5000);
  assert.equal(rig.audio.pump(), 0);
  // A key while hidden (it cannot be) does not resume behind the page's back.
  rig.target.dispatchEvent(keyEvent("keydown", "Space"));
  await settle();
  assert.equal(context.state, "suspended");
  rig.page.visibilityState = "visible";
  rig.page.dispatchEvent(new Event("visibilitychange"));
  assert.deepEqual(context.calls, ["resume", "suspend", "resume"]);
  await settle();
  assert.ok(rig.audio.pump() > 0);
  // A context that was never started (no gesture) is not resumed by coming back.
  const quiet = audioRig({ hardwareRate: 48000 });
  quiet.page.visibilityState = "hidden";
  quiet.page.dispatchEvent(new Event("visibilitychange"));
  quiet.page.visibilityState = "visible";
  quiet.page.dispatchEvent(new Event("visibilitychange"));
  assert.deepEqual(quiet.web.contexts[0].calls, []);
});

await test("audio: an autoplaying context plays from the first frame; close() ends it and the listeners", async () => {
  const rig = audioRig({ hardwareRate: 48000, autoplay: true });
  await rig.audio.ready;
  assert.equal(rig.audio.pump(), 3840);
  rig.audio.close();
  assert.equal(rig.web.contexts[0].state, "closed");
  rig.target.dispatchEvent(keyEvent("keydown", "KeyA"));
  assert.deepEqual(rig.web.contexts[0].calls, ["close"]);
  assert.equal(rig.audio.pump(), 0);
});

await test("audio: a module with no audio exports, or a browser with no Web Audio, plays silent", () => {
  const web = fakeWebAudio();
  const warnings = [];
  const common = { target: new EventTarget(), canvas: null, document: null, AudioContext: web.AudioContext, AudioWorkletNode: web.AudioWorkletNode, warn: (text) => warnings.push(text) };
  // An older module (or the stand-in): no sound, and nothing to say about it.
  assert.equal(connectAudio({ ...common, exports: { memory: new WebAssembly.Memory({ initial: 1 }) } }), null);
  assert.deepEqual(warnings, []);
  assert.equal(connectAudio({ ...common, exports: audioModule(), AudioContext: null }), null);
  assert.equal(connectAudio({ ...common, exports: audioModule(), AudioWorkletNode: null }), null);
  assert.equal(web.contexts.length, 0);
  assert.equal(warnings.length, 2);
});

await test("audio: a gamepad button counts as a gesture (any pressed button of any pad)", () => {
  const button = (pressed, value = pressed ? 1 : 0) => ({ pressed, value });
  assert.equal(anyButtonDown([null, { connected: true, buttons: [button(false), button(false, 0.1)] }]), false);
  assert.equal(anyButtonDown([{ connected: true, buttons: [button(false), button(true)] }]), true);
  assert.equal(anyButtonDown(null), false);
});

await test("audio: the worklet plays blocks in order, silence (counted) when it runs dry, and reports what it played", async () => {
  const registered = new Map();
  class FakeProcessorBase {
    constructor() {
      this.port = { posted: [], onmessage: null, postMessage(message) { this.posted.push(message); } };
    }
  }
  globalThis.AudioWorkletProcessor = FakeProcessorBase;
  globalThis.registerProcessor = (name, processor) => registered.set(name, processor);
  globalThis.currentFrame = 0;
  const worklet = await import("../../web/zigame-audio.js");
  assert.equal(worklet.processorName, audioProcessorName);
  const Processor = registered.get(audioProcessorName);
  assert.ok(Processor, `zigame-audio.js registers "${audioProcessorName}"`);
  const processor = new Processor({ processorOptions: { channels: 2, reportEvery: 3 } });
  const quantum = () => [[new Float32Array(128), new Float32Array(128)]];

  // Before the first block: silence, and not an underrun (nothing was due yet).
  let outputs = quantum();
  assert.equal(processor.process([], outputs), true);
  assert.ok(outputs[0][0].every((sample) => sample === 0));
  // 300 frames: left 0.5, right -0.25.
  const samples = new Float32Array(600);
  for (let frame = 0; frame < 300; frame++) {
    samples[frame * 2] = 0.5;
    samples[frame * 2 + 1] = -0.25;
  }
  processor.port.onmessage({ data: { type: "block", seq: 7, samples } });
  globalThis.currentFrame = 128;
  outputs = quantum();
  processor.process([], outputs);
  assert.ok(outputs[0][0].every((sample) => sample === 0.5) && outputs[0][1].every((sample) => sample === -0.25));
  globalThis.currentFrame = 256;
  outputs = quantum();
  processor.process([], outputs);
  // The third quantum reported: 128 + 128 frames of the block played, 44 queued.
  const firstReport = processor.port.posted.at(-1);
  assert.equal(firstReport.type, "report");
  assert.equal(firstReport.frame, 384);
  assert.equal(firstReport.queued, 44);
  assert.equal(firstReport.seq, 7);
  assert.equal(firstReport.received, 1);
  assert.equal(firstReport.underruns, 0);
  assert.ok(firstReport.rms > 0.25, `rms ${firstReport.rms}`);
  // The fourth runs dry after 44 frames: the rest is silence, never the block again.
  globalThis.currentFrame = 384;
  outputs = quantum();
  processor.process([], outputs);
  assert.equal(outputs[0][0][43], 0.5);
  assert.ok(outputs[0][0].subarray(44).every((sample) => sample === 0));
  assert.ok(outputs[0][1].subarray(44).every((sample) => sample === 0));
  for (let extra = 0; extra < 2; extra++) processor.process([], quantum());
  const secondReport = processor.port.posted.at(-1);
  assert.equal(secondReport.underruns, 3);
  assert.equal(secondReport.played, 1);
  assert.equal(secondReport.frames, 300);
  assert.equal(secondReport.queued, 0);
  delete globalThis.AudioWorkletProcessor;
  delete globalThis.registerProcessor;
  delete globalThis.currentFrame;
});

const failed = results.filter((result) => !result.ok);
console.log(`\npage tests: ${results.length - failed.length}/${results.length} passed`);
process.exit(failed.length === 0 ? 0 : 1);
