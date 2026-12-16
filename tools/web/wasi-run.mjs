// Run a wasm32-wasi command module under Node's WASI and hand back what it printed.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { WASI } from "node:wasi";

/**
 * Run `wasmPath` (a module with `_start`) with `args`; returns `{ exitCode, stdout, stderr }`.
 * `preopens` maps guest paths to host directories, as `node:wasi` takes them.
 */
export async function runWasi(wasmPath, { args = [], preopens = {} } = {}) {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-wasi-"));
  const outPath = path.join(scratch, "stdout");
  const errPath = path.join(scratch, "stderr");
  const outFd = fs.openSync(outPath, "w");
  const errFd = fs.openSync(errPath, "w");
  try {
    const wasi = new WASI({ version: "preview1", args: [path.basename(wasmPath), ...args], env: {}, preopens, stdout: outFd, stderr: errFd, returnOnExit: true });
    const module = await WebAssembly.compile(fs.readFileSync(wasmPath));
    const instance = await WebAssembly.instantiate(module, wasi.getImportObject());
    const exitCode = wasi.start(instance);
    return { exitCode, stdout: fs.readFileSync(outPath, "utf8"), stderr: fs.readFileSync(errPath, "utf8") };
  } finally {
    fs.closeSync(outFd);
    fs.closeSync(errFd);
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}
