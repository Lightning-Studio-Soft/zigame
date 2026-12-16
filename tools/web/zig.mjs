// The pinned Zig for the web tools: $ZIG when set, else what `tools/zig --where` resolves
// (the compiler .zigversion names). The web tools call the compiler directly — never the
// build runner — so they also work where `zig build` cannot run.
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";
import "./user_files.mjs";

/** The repository root (two levels above this file). */
export const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");

/** Absolute path of the pinned zig executable. */
export function zigPath() {
  if (process.env.ZIG) return process.env.ZIG;
  const where = execFileSync("bash", [path.join(repoRoot, "tools", "zig"), "--where"], { encoding: "utf8" }).trim();
  if (!where) throw new Error("tools/zig --where printed nothing; set ZIG=/path/to/zig");
  // Git Bash answers with its own path form (`/d/Tools/...`), which Node on Windows
  // cannot spawn: turn a leading `/<drive>/` into `<drive>:/`.
  const msys = process.platform === "win32" ? /^\/([a-zA-Z])\/(.*)$/.exec(where) : null;
  return msys ? `${msys[1].toUpperCase()}:/${msys[2]}` : where;
}

/** Run zig with `args` from the repo root; throws with its stderr on failure. */
export function zig(args, options = {}) {
  return execFileSync(zigPath(), args, { cwd: repoRoot, encoding: "utf8", maxBuffer: 64 << 20, stdio: ["ignore", "pipe", "pipe"], ...options });
}
