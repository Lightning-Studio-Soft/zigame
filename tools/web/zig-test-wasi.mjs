// Compile a Zig test root for wasm32-wasi and run it under Node's WASI: the way the web
// target's own unit tests run (the layout assertions only mean something on wasm32).
//
//   node tools/web/zig-test-wasi.mjs src/web/wgpu_layout.zig
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { repoRoot, zig } from "./zig.mjs";
import { runWasi } from "./wasi-run.mjs";

/** Build and run `root`'s tests for wasm32-wasi. Returns `{ ok, output }`. */
export async function zigTestWasi(root, { modules = [] } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-wasm-test-"));
  try {
    const wasm = path.join(dir, "test.wasm");
    const deps = modules.flatMap(({ name }) => ["--dep", name]);
    const defs = modules.map(({ name, file }) => `-M${name}=${file}`);
    try {
      zig(["test", "-target", "wasm32-wasi", "--test-no-exec", ...deps, `-Mroot=${root}`, ...defs,
        "--cache-dir", path.join(repoRoot, ".zig-cache"), `-femit-bin=${wasm}`, "--name", "test"]);
    } catch (err) {
      return { ok: false, output: `compile failed:\n${err.stderr || err.message}` };
    }
    const run = await runWasi(wasm);
    return { ok: run.exitCode === 0, output: (run.stderr + run.stdout).trim() };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const root = process.argv[2];
  if (!root) {
    console.error("usage: node tools/web/zig-test-wasi.mjs <root.zig>");
    process.exit(2);
  }
  const result = await zigTestWasi(root);
  console.log(result.output);
  process.exit(result.ok ? 0 : 1);
}
