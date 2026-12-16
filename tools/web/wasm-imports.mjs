// A wasm binary's imports and exports, with each imported function's wasm type — what
// `WebAssembly.Module.imports()` does not tell you. The bridge check holds the JS to these.
import fs from "node:fs";

const valueTypes = { 0x7f: "i32", 0x7e: "i64", 0x7d: "f32", 0x7c: "f64", 0x7b: "v128", 0x70: "funcref", 0x6f: "externref" };

/** `{ imports: [{ module, name, kind, params, results }], exports: [{ name, kind }] }` of a wasm file or buffer. */
export function readWasm(source) {
  const bytes = typeof source === "string" ? fs.readFileSync(source) : source;
  if (bytes.readUInt32LE(0) !== 0x6d736100) throw new Error("not a wasm module");
  let at = 8;
  const leb = () => {
    let result = 0;
    let shift = 0;
    let byte;
    do {
      byte = bytes[at++];
      result |= (byte & 0x7f) << shift;
      shift += 7;
    } while (byte & 0x80);
    return result >>> 0;
  };
  const name = () => {
    const length = leb();
    const text = bytes.subarray(at, at + length).toString("utf8");
    at += length;
    return text;
  };
  const types = [];
  const imports = [];
  const exports = [];
  while (at < bytes.length) {
    const id = bytes[at++];
    const size = leb();
    const end = at + size;
    if (id === 1) {
      for (let count = leb(); count > 0; count--) {
        at++; // 0x60: func
        const params = [];
        for (let n = leb(); n > 0; n--) params.push(valueTypes[bytes[at++]]);
        const results = [];
        for (let n = leb(); n > 0; n--) results.push(valueTypes[bytes[at++]]);
        types.push({ params, results });
      }
    } else if (id === 2) {
      for (let count = leb(); count > 0; count--) {
        const module = name();
        const field = name();
        const kind = bytes[at++];
        if (kind === 0) {
          imports.push({ module, name: field, kind: "function", ...types[leb()] });
        } else {
          imports.push({ module, name: field, kind: ["function", "table", "memory", "global", "tag"][kind] });
          at = end; // the rest of a non-function import's encoding is not needed here
          break;
        }
      }
    } else if (id === 7) {
      for (let count = leb(); count > 0; count--) {
        const field = name();
        const kind = bytes[at++];
        leb();
        exports.push({ name: field, kind: ["function", "table", "memory", "global", "tag"][kind] });
      }
    }
    at = end;
  }
  return { imports, exports };
}
