// The per-user files a zigame run writes go to a scratch folder under .zig-cache, never the
// person's own (`%APPDATA%\zigame`, `~/.config/zigame`): above all the trust store, which
// `zigame new` adds its project to (docs/PRIVACY.md -> "Trusting a project"). zig.mjs and
// replay.mjs import this for its effect, so every zigame a web tool starts inherits it; a
// variable the caller already set is kept.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

/** The scratch folder that stands in for the person's zigame folder. */
export const userFolder = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..", ".zig-cache", "web-user");

fs.mkdirSync(userFolder, { recursive: true });
for (const [variable, file] of [
  ["ZIGAME_TRUSTED_PROJECTS", "trusted.json"],
  ["ZIGAME_PERMISSIONS", "permissions.json"],
  ["ZIGAME_EDITOR_SETTINGS", "editor.json"],
]) {
  process.env[variable] ??= path.join(userFolder, file);
}
