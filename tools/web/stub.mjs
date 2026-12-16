// The stand-in web game module (src/web/stub_game.zig): built the way the real module is linked
// — wasm32-wasi, a WASI reactor over wasi-libc, ReleaseSmall, rdynamic, with the function table
// exported and src/web/wgpu.zig as its `wgpu` module — straight through the compiler (never the
// build runner). The page tests and the gate harness use it until the engine's module exists.
import fs from "node:fs";
import path from "node:path";
import { repoRoot, zig } from "./zig.mjs";

/** Build the stub into `outFile` (its folder is created); returns `outFile`. */
export function buildStub(outFile) {
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  zig([
    "build-exe", "-target", "wasm32-wasi", "-OReleaseSmall", "-fno-entry", "-rdynamic", "--export-table",
    "-mexec-model=reactor", "-lc", "--dep", "wgpu", "-Mroot=src/web/stub_game.zig", "-Mwgpu=src/web/wgpu.zig",
    "--cache-dir", path.join(repoRoot, ".zig-cache"), `-femit-bin=${outFile}`,
  ]);
  return outFile;
}
