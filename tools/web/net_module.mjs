// The browser's game module in a match, played by Node and drawing nothing: what a page does with
// `?join=`, with no browser (wasi_game.mjs loads the module, web/zigame-net.js moves its bytes).
//
//   node tools/web/net_module.mjs --wasm zig-out/web/zigame.wasm --project <dir> \
//     --join ws://127.0.0.1:<port> [--ticks 660]
//
// It presses keys as somebody who knows none of them, the same ones in every run. Exit 0 when the
// match reached that tick; 1 when it ended before, or when the module stopped (Node prints where).
// Its last line says how much memory the module took. `net_check.mjs --module` plays whole matches
// with it.
import process from "node:process";
import { loadGame, note } from "./wasi_game.mjs";
import { connectNet } from "../../web/zigame-net.js";

const args = process.argv.slice(2);
const option = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
const ticks = Number(option("--ticks", "660"));
const keys = ["A", "D", "W", "S", "Space", "J", "K", "L", "Left", "Right", "Up"];
const over = ["host-gone", "stopped", "refused", "unreachable"];

const game = await loadGame({ wasm: option("--wasm"), project: option("--project"), width: 640, height: 400 });
const net = connectNet({ exports: game.abi, url: option("--join"), show: (text) => text && note(`page: ${text}`) });
if (net.error) throw new Error(net.error);

// `played` is the match's own ticks: `game.frameCount()` starts again with each level.
let [frame, last, seed, held, played] = [0, performance.now(), 7, null, 0];

/** Another key, or none. */
function press() {
  if (held) game.key(held, false);
  seed = (seed * 48271) % 2147483647;
  held = seed % 5 === 0 ? null : keys[seed % keys.length];
  if (held) game.key(held, true);
}

function end(code, text) {
  note(`module: ${text}; it took ${Math.round(game.abi.memory.buffer.byteLength / 2 ** 20)} MB`);
  process.exit(code);
}

function step() {
  const began = performance.now();
  if (net.state() === "playing" && frame % 17 === 0) press();
  const steps = game.frame(began - last);
  net.pump();
  last = began;
  frame += 1;
  if (steps < 0) end(1, `the game ended by itself at tick ${played}`);
  if (net.state() === "playing") played += steps;
  if (over.includes(net.state())) end(1, `the match ended at tick ${played}: ${net.state()} ${net.note()}`);
  if (played >= ticks) end(0, `tick ${played} reached`);
  setTimeout(step, Math.max(0, 1000 / 60 - (performance.now() - began)));
}
step();
