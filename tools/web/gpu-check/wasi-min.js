// The least WASI the bridge's test programs need in a page: stdout/stderr to the console,
// clocks, random bytes. Everything else answers ENOSYS — the programs open no files. (The
// game's own page, with the project's files behind WASI, is the web host's.)
const ENOSYS = 52;
const EBADF = 8;

/** A `wasi_snapshot_preview1` import object for `module`; `memory()` returns its memory once instantiated. */
export function wasiImports(module, memory, log = console) {
  const decoder = new TextDecoder();
  const lines = { 1: "", 2: "" };
  const view = () => new DataView(memory().buffer);
  const implemented = {
    fd_write(fd, iovs, iovsLength, written) {
      if (fd !== 1 && fd !== 2) return EBADF;
      const data = view();
      let total = 0;
      for (let index = 0; index < iovsLength; index++) {
        const base = data.getUint32(iovs + index * 8, true);
        const length = data.getUint32(iovs + index * 8 + 4, true);
        lines[fd] += decoder.decode(new Uint8Array(memory().buffer, base, length));
        total += length;
      }
      let newline;
      while ((newline = lines[fd].indexOf("\n")) >= 0) {
        (fd === 1 ? log.log : log.warn)(`[wasm ${fd === 1 ? "stdout" : "stderr"}] ${lines[fd].slice(0, newline)}`);
        lines[fd] = lines[fd].slice(newline + 1);
      }
      view().setUint32(written, total, true);
      return 0;
    },
    fd_fdstat_get(fd, stat) {
      if (fd > 2) return EBADF;
      new Uint8Array(memory().buffer, stat, 24).fill(0);
      view().setUint8(stat, 2); // character device
      return 0;
    },
    random_get(buffer, length) {
      for (let at = 0; at < length; at += 65536) crypto.getRandomValues(new Uint8Array(memory().buffer, buffer + at, Math.min(65536, length - at)));
      return 0;
    },
    clock_time_get(id, precision, time) {
      const nanoseconds = id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6));
      view().setBigUint64(time, nanoseconds, true);
      return 0;
    },
    clock_res_get(id, resolution) {
      view().setBigUint64(resolution, 1000n, true);
      return 0;
    },
    environ_sizes_get(count, size) {
      view().setUint32(count, 0, true);
      view().setUint32(size, 0, true);
      return 0;
    },
    environ_get() {
      return 0;
    },
    args_sizes_get(count, size) {
      view().setUint32(count, 0, true);
      view().setUint32(size, 0, true);
      return 0;
    },
    args_get() {
      return 0;
    },
    proc_exit(code) {
      throw new Error(`the wasm program exited (${code})`);
    },
  };
  const imports = {};
  for (const entry of WebAssembly.Module.imports(module)) {
    if (entry.module !== "wasi_snapshot_preview1") continue;
    imports[entry.name] = implemented[entry.name] ?? (() => ENOSYS);
  }
  return imports;
}
