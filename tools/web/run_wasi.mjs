// Run a wasm32-wasi command module under Node's WASI (Node 22+, no npm).
//
//   node tools/web/run_wasi.mjs <module.wasm> [--dir <guest>=<host>]... [-- <args>...]
//
// The zig test binaries of the web tier (`zig test -target wasm32-wasi
// --test-no-exec`) are command modules: `_start` runs every test and exits
// with the runner's code, which this script passes on. `--dir /game=<path>`
// preopens a real folder under a guest path, the way the web host sees its
// project. docs/WEB.md -> "Running the web tier headless".

import { readFile } from 'node:fs/promises';
import process from 'node:process';

// `node:wasi` announces itself as experimental on every run; that line is
// noise in a test log, so it alone is dropped (before the module loads).
const emitWarning = process.emitWarning.bind(process);
process.emitWarning = (warning, ...rest) => {
  if (String(warning).includes('WASI is an experimental feature')) return;
  emitWarning(warning, ...rest);
};
const { WASI } = await import('node:wasi');

function usage(message) {
  if (message) console.error(`run_wasi: ${message}`);
  console.error('usage: node tools/web/run_wasi.mjs <module.wasm> [--dir <guest>=<host>]... [-- <args>...]');
  process.exit(2);
}

const argv = process.argv.slice(2);
if (argv.length === 0) usage('no module named');
const modulePath = argv[0];
const preopens = {};
let passThrough = [];
for (let index = 1; index < argv.length; index += 1) {
  const argument = argv[index];
  if (argument === '--') {
    passThrough = argv.slice(index + 1);
    break;
  }
  if (argument === '--dir') {
    const mapping = argv[index + 1];
    if (!mapping || !mapping.includes('=')) usage('--dir wants <guest>=<host>');
    const split = mapping.indexOf('=');
    preopens[mapping.slice(0, split)] = mapping.slice(split + 1);
    index += 1;
    continue;
  }
  usage(`unknown argument ${argument}`);
}

const wasi = new WASI({
  version: 'preview1',
  args: [modulePath, ...passThrough],
  env: {},
  preopens,
  returnOnExit: true,
});

const bytes = await readFile(modulePath);
let module;
try {
  module = await WebAssembly.compile(bytes);
} catch (error) {
  console.error(`run_wasi: ${modulePath} does not compile: ${error.message}`);
  process.exit(3);
}
const instance = await WebAssembly.instantiate(module, wasi.getImportObject());
let code;
try {
  code = wasi.start(instance);
} catch (error) {
  // A trap (unreachable, an uncaught wasm exception, a stack overflow) lands
  // here: say so and fail, rather than letting Node print a JS stack.
  console.error(`run_wasi: ${modulePath} trapped: ${error.message}`);
  process.exit(4);
}
process.exit(code ?? 0);
