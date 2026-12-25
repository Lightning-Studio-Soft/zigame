// Play a project in a browser tab, locally (docs/WEB.md -> "The page"):
//
//   node tools/web/serve.mjs <project> [--wasm zig-out/web/zigame.wasm] [--port 8080]
//
// Serves web/ (index.html, zigame.js — the page runtime `zigame build --web` ships —
// the screens' painter and the WebGPU bridge) at /, the design system's faces at
// /fonts/, the game module at /zigame.wasm and the project at /game/ — with
// /game/files.json listing every file the page fetches into memory
// (`?project=game`; a built web folder serves game.tar instead). Open the URL it
// prints in a browser with WebGPU. `serveGame` is the same server for a script
// (tools/web/play_check.mjs); no npm.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
export const repoRoot = path.resolve(here, "..", "..");

const contentTypes = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".json": "application/json", ".wasm": "application/wasm",
  ".lua": "text/plain; charset=utf-8", ".png": "image/png", ".glb": "model/gltf-binary", ".gltf": "model/gltf+json",
  ".wav": "audio/wav", ".ogg": "audio/ogg", ".ttf": "font/ttf", ".otf": "font/otf",
};

/**
 * The engine's moving pictures (smoke, fire, a blast), which its browser build leaves to the
 * game: `zigame build --web` packs the ones a game needs, and here each is served where it
 * would be (`src/effects/sheets.zig`), by its path in the project.
 */
export function enginePictures() {
  const folder = path.join(repoRoot, "src", "effects", "sheets");
  return Object.fromEntries(fs.readdirSync(folder).filter((name) => name.endsWith(".six.jpg")).map((name) => [`assets/.zigame/${name}`, path.join(folder, name)]));
}

/** Every file of `project` a game may read, relative with `/` (no .git, no .zigame). */
export function listProject(project) {
  const out = [];
  const walk = (dir, prefix) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === ".git" || entry.name === ".zigame") continue;
      const relative = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (entry.isDirectory()) walk(path.join(dir, entry.name), relative);
      else out.push(relative);
    }
  };
  walk(project, "");
  return out.sort();
}

/**
 * Serve the page, `wasm` and `project` on `port` (0: any free one). `routes` adds
 * handlers (`{ "/result": (request, response) => … }`) and `extraRoots` more
 * static directories (`{ "/check/": dir }`). Resolves with `{ server, port, url }`.
 */
/**
 * The design system's font folder (Geist), in the dvui_ds package build.zig.zon
 * pins: what the native HUD draws with, served at /fonts/ for the page.
 */
export function fontsDir() {
  const match = fs.readFileSync(path.join(repoRoot, "build.zig.zon"), "utf8").match(/\.dvui_ds\s*=\s*\.\{[^}]*?\.hash\s*=\s*"([^"]+)"/s);
  if (!match) return null;
  const dir = path.join(repoRoot, "zig-pkg", match[1], "src", "fonts");
  return fs.existsSync(dir) ? dir : null;
}

export function serveGame({ project, wasm = path.join(repoRoot, "zig-out", "web", "zigame.wasm"), port = 0, routes = {}, extraRoots = {} }) {
  const webRoot = path.join(repoRoot, "web");
  const projectRoot = path.resolve(project);
  const fonts = fontsDir();
  const pictures = enginePictures();
  const roots = { ...extraRoots, "/game/": projectRoot, ...(fonts ? { "/fonts/": fonts } : {}), "/": webRoot };
  const server = http.createServer((request, response) => {
    // A dev server on 127.0.0.1 is still reachable from every page the person has open:
    // only this machine's own names may ask, a malformed URL is a 400
    // (not an exception that stops the server), and a path stays under its root.
    if (!localHost(request.headers.host)) return refuse(response, 403);
    let url;
    try {
      url = decodeURIComponent(request.url.split("?")[0]);
    } catch {
      return refuse(response, 400);
    }
    if (routes[url]) return routes[url](request, response);
    if (url === "/zigame.wasm") return send(response, wasm);
    if (url === "/game/files.json") {
      response.setHeader("content-type", "application/json");
      response.setHeader("cache-control", "no-store");
      return response.end(JSON.stringify([...listProject(projectRoot), ...Object.keys(pictures)].sort()));
    }
    if (url.startsWith("/game/") && Object.hasOwn(pictures, url.slice("/game/".length))) return send(response, pictures[url.slice("/game/".length)]);
    const prefix = Object.keys(roots).find((candidate) => url.startsWith(candidate));
    if (!prefix) return missing(response);
    const relative = url.slice(prefix.length) || "index.html";
    const file = path.join(roots[prefix], relative);
    const inside = path.relative(roots[prefix], file);
    if (inside.startsWith("..") || path.isAbsolute(inside)) return missing(response);
    // What `files.json` leaves out is not served either.
    if (inside.split(path.sep).some((part) => part === ".git" || part === ".zigame")) return missing(response);
    return send(response, file);
  });
  return new Promise((resolve) => server.listen(port, "127.0.0.1", () => {
    const actual = server.address().port;
    resolve({ server, port: actual, url: `http://127.0.0.1:${actual}/` });
  }));
}

function send(response, file) {
  if (!fs.existsSync(file) || fs.statSync(file).isDirectory()) return missing(response);
  response.setHeader("content-type", contentTypes[path.extname(file).toLowerCase()] ?? "application/octet-stream");
  response.setHeader("cache-control", "no-store");
  response.end(fs.readFileSync(file));
}

function missing(response) {
  response.statusCode = 404;
  response.end();
}

function refuse(response, status) {
  response.statusCode = status;
  response.end();
}

/** `127.0.0.1[:port]` or `localhost[:port]` — what a DNS-rebinding page cannot send. */
export function localHost(host) {
  if (!host) return false;
  const name = host.replace(/:\d+$/, "").toLowerCase();
  return name === "127.0.0.1" || name === "localhost" || name === "[::1]";
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const option = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
  const project = args.find((arg, index) => !arg.startsWith("--") && !args[index - 1]?.startsWith("--"));
  if (!project || !fs.existsSync(path.join(project, "project.json"))) {
    console.error("usage: node tools/web/serve.mjs <project> [--wasm zig-out/web/zigame.wasm] [--port 8080]");
    process.exit(2);
  }
  const wasm = path.resolve(option("--wasm", path.join(repoRoot, "zig-out", "web", "zigame.wasm")));
  if (!fs.existsSync(wasm)) {
    console.error(`no game module at ${wasm}: build it with \`tools/zig build web\``);
    process.exit(2);
  }
  const { url } = await serveGame({ project, wasm, port: Number(option("--port", 8080)) });
  // web/index.html fetches game.tar by default; `?project=game` points it at the loose files.
  console.log(`playing ${path.resolve(project)} at ${url}?project=game (Ctrl+C to stop)`);
}
