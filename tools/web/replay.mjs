// What the web checks share (tools/web/digest_check.mjs, tools/web/play_check.mjs):
// a fresh project from a template, a `.replay` read the way the engine reads it,
// and the native digests of that recording from `zigame run --replay --digest`.
import { spawnSync } from "node:child_process";
import { readFileSync, existsSync, mkdtempSync, copyFileSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";
import "./user_files.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));

/** zig-out/bin/zigame(.exe) under the repository. */
export const defaultZigame = path.resolve(here, "..", "..", "zig-out", "bin", process.platform === "win32" ? "zigame.exe" : "zigame");

/**
 * A fresh project made from `template` in a temp directory (`zigame new`),
 * switched to `physics` when given (`zigame physics set`), with the template's
 * fixture replay copied in as `web.replay`. The directory goes when the process
 * exits. Throws with the tool's own words when a step fails.
 */
export function makeProject({ zigame = defaultZigame, template, physics = null, replay = null }) {
  const scratch = mkdtempSync(path.join(os.tmpdir(), "zigame-web-"));
  process.on("exit", () => rmSync(scratch, { recursive: true, force: true }));
  const project = path.join(scratch, template);
  const made = spawnSync(zigame, ["new", project, "--template", template], { encoding: "utf8" });
  if (made.error || made.status !== 0) throw new Error(`zigame new failed: ${made.error?.message ?? made.stdout + made.stderr}`);
  if (physics) {
    const set = spawnSync(zigame, ["physics", project, "set", JSON.stringify({ mode: physics })], { encoding: "utf8" });
    if (set.error || set.status !== 0) throw new Error(`zigame physics set failed: ${set.error?.message ?? set.stdout + set.stderr}`);
  }
  const fixture = replay ?? path.join(here, "fixtures", `${template}.replay`);
  if (!existsSync(fixture)) throw new Error(`no fixture replay at ${fixture}; pass --replay`);
  copyFileSync(fixture, path.join(project, "web.replay"));
  return { project, replay: "web.replay", scratch };
}

/** A `.replay` as the engine reads it: a header, rows, and the last frame named. */
export function parseReplay(text) {
  const lines = text.split("\n").map((line) => line.trim()).filter((line) => line.length > 0 && !line.startsWith("//"));
  if (lines.length === 0) throw new Error("the replay is empty");
  const header = JSON.parse(lines[0]);
  if (header.zigame_replay === undefined) throw new Error("the first line is not a replay header");
  const rows = lines.slice(1).map((line) => JSON.parse(line));
  const last = rows.reduce((most, row) => Math.max(most, row.frame ?? 0), 0);
  return { header, rows, last };
}

/**
 * The digest of every frame of `replayPath` natively — the replay op in a second
 * Session (`zigame run <project> --replay <file> --digest`) — or from a file a
 * previous run printed. Returns `{ digests, final }` as 16-digit hex strings.
 */
export function nativeDigests({ zigame = defaultZigame, project, replayPath, from = null }) {
  let text;
  if (from) {
    text = readFileSync(from, "utf8");
  } else {
    const run = spawnSync(zigame, ["run", project, "--replay", replayPath, "--digest"], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
    if (run.error) throw new Error(`could not run ${zigame}: ${run.error.message}`);
    text = run.stdout;
    if (run.status !== 0 && !/replayed \d+ frames/.test(text)) throw new Error(`native replay failed (exit ${run.status}):\n${run.stdout}\n${run.stderr}`);
  }
  const digests = [];
  for (const line of text.split("\n")) {
    const match = /^(\d+) ([0-9a-f]{16})\s*$/.exec(line.trim());
    if (match) digests[Number(match[1])] = match[2];
  }
  const final = /final digest ([0-9a-f]{16})/.exec(text);
  return { digests, final: final ? final[1] : null };
}

/**
 * A replay's rows as the ABI calls a page makes, frame by frame. `input` gets
 * `key(name, down)`, `gamepad(report)`, `pointer(x, y, buttons)` and `text(typed)`; call
 * `apply(frame)` before each frame is stepped and `padReport()` for the pad
 * state to report that frame (null when the recording has no pad rows).
 * `action` rows are refused: a browser has no such input.
 */
export function rowFeeder(replay, input) {
  const releases = new Map();
  const later = (frame, action) => {
    if (!releases.has(frame)) releases.set(frame, []);
    releases.get(frame).push(action);
  };
  const axes = ["leftx", "lefty", "rightx", "righty", "lefttrigger", "righttrigger"];
  const buttons = { south: 0, east: 1, west: 2, north: 3, leftshoulder: 4, rightshoulder: 5, back: 8, start: 9, leftstick: 10, rightstick: 11, dpup: 12, dpdown: 13, dpleft: 14, dpright: 15, guide: 16 };
  const pad = { buttons: 0 };
  for (const axis of axes) pad[axis] = 0;
  let padUsed = false;
  let pointer = [0, 0];
  let pointerButtons = 0;
  const mouseBit = (name) => ({ mouse1: 1, left: 1, 1: 1, mouse2: 2, right: 2, 2: 2, mouse3: 4, middle: 4, 3: 4 })[String(name || "Mouse1").toLowerCase()] ?? 1;
  for (const row of replay.rows) {
    if (row.kind === "action") throw new Error(`frame ${row.frame}: an action row ("${row.name}") has no browser input; record keys or buttons`);
  }

  async function applyRow(row, frame) {
    const phase = row.phase ?? "press";
    const down = phase !== "release";
    const until = frame + Math.max(1, row.frames ?? 1);
    switch (row.kind) {
      case "key":
        await input.key(row.name, down);
        if (phase === "press") later(until, () => input.key(row.name, false));
        break;
      case "gamepad_button": {
        const bit = buttons[String(row.name).toLowerCase()];
        if (bit === undefined) throw new Error(`frame ${frame}: no gamepad button "${row.name}"`);
        padUsed = true;
        pad.buttons = down ? (pad.buttons | (1 << bit)) : (pad.buttons & ~(1 << bit));
        if (phase === "press") later(until, () => { pad.buttons &= ~(1 << bit); });
        break;
      }
      case "gamepad_axis": {
        const axis = String(row.name).toLowerCase();
        if (!axes.includes(axis)) throw new Error(`frame ${frame}: no gamepad axis "${row.name}"`);
        padUsed = true;
        pad[axis] = down ? (row.value ?? 0) : 0;
        if (phase === "press") later(until, () => { pad[axis] = 0; });
        break;
      }
      case "text":
        if (!input.text) throw new Error(`frame ${frame}: "${row.name}" was typed, and this page takes no text`);
        await input.text(row.name);
        break;
      case "mouse_move":
        pointer = [row.x ?? 0, row.y ?? 0];
        await input.pointer(pointer[0], pointer[1], pointerButtons);
        break;
      case "mouse_button": {
        const bit = mouseBit(row.name);
        pointer = [row.x ?? pointer[0], row.y ?? pointer[1]];
        pointerButtons = down ? (pointerButtons | bit) : (pointerButtons & ~bit);
        await input.pointer(pointer[0], pointer[1], pointerButtons);
        if (phase === "press") later(until, () => { pointerButtons &= ~bit; return input.pointer(pointer[0], pointer[1], pointerButtons); });
        break;
      }
      default:
        break;
    }
  }

  return {
    /** Rows of `frame` (and the releases due on it); answers the digest rows it saw. */
    async apply(frame) {
      for (const release of releases.get(frame) ?? []) await release();
      const checkpoints = [];
      for (const row of replay.rows) {
        if ((row.frame ?? 0) !== frame) continue;
        if (row.viewport && input.resize) await input.resize(row.viewport[0], row.viewport[1]);
        if (row.kind) await applyRow(row, frame);
        if (row.digest !== undefined) checkpoints.push(String(row.digest));
      }
      return checkpoints;
    },
    padReport: () => (padUsed ? { ...pad } : null),
  };
}
