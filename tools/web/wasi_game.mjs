// The web game module (zig-out/web/zigame.wasm) driven from Node, headless:
// the same ABI a page calls (docs/WEB.md -> "The ABI"), over Node's WASI with
// the project preopened at /game. No npm.
//
//   import { loadGame } from './wasi_game.mjs';
//   const game = await loadGame({ wasm, project, width: 1280, height: 720 });
//   game.key('D', true); game.frame(1000 / 60); game.digest();  // '0f3a…' (16 hex)
//
// Node has no WebGPU: the module's `wgpu` imports answer "no instance"
// (`headlessWgpu`), and the game simulates every frame without drawing — which
// is what the digest comparison needs. A page gives it the WebGPU bridge.

import { readFile } from 'node:fs/promises';
import { writeSync, readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { createWasi, MemoryFs } from '../../web/zigame.js';

// `node:wasi` announces itself as experimental on every run; drop that line.
const emitWarning = process.emitWarning.bind(process);
process.emitWarning = (warning, ...rest) => {
  if (String(warning).includes('WASI is an experimental feature')) return;
  emitWarning(warning, ...rest);
};
const { WASI } = await import('node:wasi');

/** What `zigame_web_start` answers, in words (host.zig). */
export const startErrors = {
  [-1]: 'no project at /game (or a broken project.json)',
  [-2]: 'a 3D-physics project, and this module was built without Jolt (-Dweb-jolt=false)',
  [-3]: 'the game did not start (the log says why)',
  [-4]: 'already started',
};

/** Standard Gamepad button index for each engine button name (pads.zig). */
export const padButtons = {
  south: 0, east: 1, west: 2, north: 3, leftshoulder: 4, rightshoulder: 5,
  back: 8, start: 9, leftstick: 10, rightstick: 11,
  dpup: 12, dpdown: 13, dpleft: 14, dpright: 15, guide: 16,
};

/** The six analogue values of a report, in `zigame_web_gamepad`'s order. */
export const padAxes = ['leftx', 'lefty', 'rightx', 'righty', 'lefttrigger', 'righttrigger'];

/**
 * The module's `wgpu` imports with no WebGPU behind them: `wgpuCreateInstance`
 * answers null, so the game plays without drawing (the host logs it once), and
 * any other wgpu call — which would mean the host ignored that answer — throws.
 */
export function headlessWgpu(module) {
  const imports = {};
  for (const entry of WebAssembly.Module.imports(module)) {
    if (entry.module !== 'wgpu') continue;
    imports[entry.name] = entry.name === 'wgpuCreateInstance'
      ? () => 0
      : () => { throw new Error(`${entry.name} called with no WebGPU (wgpuCreateInstance answered null)`); };
  }
  return imports;
}

function cString(memory, pointer) {
  if (pointer === 0) return null;
  const bytes = new Uint8Array(memory.buffer, pointer);
  let end = 0;
  while (bytes[end] !== 0) end += 1;
  return new TextDecoder().decode(bytes.subarray(0, end));
}

/**
 * Instantiate the module, preopen `project` at /game and start the game.
 * Throws with the ABI's reason when it does not start. `log` receives the
 * module's stderr lines (default: this process's stderr, synchronously, so a
 * trap never swallows the line before it).
 */
export async function loadGame({ wasm, project, width = 1280, height = 720, wasi: which = 'node' }) {
  const module = await WebAssembly.compile(await readFile(wasm));
  let instance;
  if (which === 'page') {
    // The page's own WASI (web/zigame.js): the project read into memory under
    // /game (read-only) and an empty, writable /saves, exactly what a page hands
    // the module.
    const files = new Map(Object.entries(projectFiles(project)).map(([key, bytes]) => [key.slice('/game/'.length), bytes]));
    const wasi = createWasi({
      preopens: [
        { path: '/game', fs: MemoryFs.fromFiles(files) },
        { path: '/saves', fs: new MemoryFs({ writable: true }) },
      ],
      log: (line) => note(line),
    });
    instance = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: wasi.imports(module), wgpu: headlessWgpu(module) });
    wasi.setMemory(instance.exports.memory);
    instance.exports._initialize();
  } else {
    const wasi = new WASI({
      version: 'preview1',
      args: ['zigame'],
      env: {},
      preopens: { '/game': project },
      returnOnExit: true,
    });
    instance = await WebAssembly.instantiate(module, { ...wasi.getImportObject(), wgpu: headlessWgpu(module) });
    wasi.initialize(instance);
  }
  const abi = instance.exports;
  const memory = abi.memory;

  const keyIndex = new Map();
  const keyByCode = new Map();
  const count = abi.zigame_web_key_count();
  for (let index = 0; index < count; index += 1) {
    keyIndex.set(cString(memory, abi.zigame_web_key_name(index)).toLowerCase(), index);
    keyByCode.set(cString(memory, abi.zigame_web_key_code(index)), index);
  }

  const version = abi.zigame_web_version();
  const started = abi.zigame_web_start(width, height);
  if (started !== 0) {
    throw new Error(`zigame_web_start answered ${started}: ${startErrors[started] ?? 'unknown'}`);
  }

  return {
    version,
    abi,
    /** A key by the engine's name (`"D"`, `"Return"`, `"Left Shift"`) or its `KeyboardEvent.code`. */
    key(name, down) {
      const index = keyIndex.get(name.toLowerCase()) ?? keyByCode.get(name);
      if (index === undefined) throw new Error(`no browser key is called "${name}"`);
      abi.zigame_web_key(index, down ? 1 : 0);
    },
    pointer(x, y, buttons = 0) {
      abi.zigame_web_pointer(x, y, buttons);
    },
    /** `typed` goes into the field of the game that is typed in, as the keyboard or a paste gives it. */
    text(typed) {
      const block = new Uint8Array(memory.buffer, abi.zigame_web_text_block() >>> 0, abi.zigame_web_text_room() >>> 0);
      abi.zigame_web_text(new TextEncoder().encodeInto(typed, block).written);
    },
    /** The wheel turned `notches` over the canvas: more than 0 is away from the person. */
    wheel(notches) {
      abi.zigame_web_wheel(notches);
    },
    /** `report`: { buttons: bitmask, leftx, lefty, rightx, righty, lefttrigger, righttrigger }. */
    gamepad(pad, report) {
      abi.zigame_web_gamepad(pad, report.buttons ?? 0, ...padAxes.map((axis) => report[axis] ?? 0));
    },
    resize(newWidth, newHeight) {
      abi.zigame_web_resize(newWidth, newHeight);
    },
    /** Steps run, or a negative ABI answer (-1 not started, -2 quit). */
    frame(dtMs) {
      return abi.zigame_web_frame(dtMs);
    },
    /** The state digest as 16 lower-case hex digits, as `zigame run --digest` prints it. */
    digest() {
      return BigInt.asUintN(64, abi.zigame_web_digest()).toString(16).padStart(16, '0');
    },
    frameCount() {
      return Number(BigInt.asUintN(64, abi.zigame_web_frame_count()));
    },
  };
}

/** Every file under `project`, as `/game/<relative path>` -> bytes (what a page fetches). */
export function projectFiles(project) {
  const files = {};
  const walk = (dir, prefix) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === '.git' || entry.name === '.zigame') continue;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full, `${prefix}/${entry.name}`);
      else files[`${prefix}/${entry.name}`] = readFileSync(full);
    }
  };
  walk(project, '/game');
  return files;
}

/** Write a line to stderr synchronously (survives a trap that ends the process). */
export function note(text) {
  writeSync(2, `${text}\n`);
}
