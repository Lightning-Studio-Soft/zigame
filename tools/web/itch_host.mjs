// The shape of an itch.io HTML5 page, locally (docs/WEB.md -> "On itch.io"; tools/web/embed_check.mjs):
//
// - `readZip(bytes)`: the upload as itch.io takes it — a zip, read in memory (stored or deflated
//   entries, every CRC-32 checked), never unpacked to disk;
// - `serveCdn(files)`: those files served the way itch.io's HTML CDN (html-classic.itch.zone)
//   serves an unpacked upload — under `/html/<id>/`, GET only, content types by extension, gzip
//   for the types itch's docs list, and 403 (not 404) for a file that is not there;
// - `serveHost(...)`: a game page on ANOTHER site embedding it the way itch.io's game page does —
//   an iframe of the developer's size with itch's attributes, behind a "Run game" button.
//
// Where the embed comes from (fetched 2026-09-25, read-only): the iframe's attributes are those of
// https://ncase.itch.io/wbwwb and https://ncase.itch.io/coming-out-simulator-2014 as served;
// what the Run button and the fullscreen button do is static.itch.io/game.min.js (`load_frame`
// replaces `.iframe_placeholder` with its `data-iframe` markup, marks `.game_frame` loaded, and
// focuses the iframe 100 ms later; `enter_fullscreen` requests fullscreen ON THE IFRAME from the
// game page); the iframe's sizing is static.itch.io/game.css (`.game_frame iframe`); the CDN rules
// (relative paths, 403, gzip by extension, "Click to Play" by default) are
// https://itch.io/docs/creators/html5. No npm, nothing uploaded.
import http from "node:http";
import zlib from "node:zlib";

/** The `allow=` list itch.io's game page puts on the game's iframe (as served, 2026-09-25). */
export const itchAllow = "autoplay; fullscreen *; geolocation; microphone; camera; midi; monetization; xr-spatial-tracking; gamepad; gyroscope; accelerometer; xr; cross-origin-isolated; web-share";

/** The iframe's other attributes, in itch.io's order. */
const itchAttributes = 'frameborder="0" allowfullscreen="true" scrolling="no" allowtransparency="true" webkitallowfullscreen="true" mozallowfullscreen="true" msallowfullscreen="true"';

/**
 * Every file of a zip, in memory: `Map(name -> bytes)` in central-directory order. Reads the
 * classic subset (`src/package/publish_zip.zig` writes it): stored (0) or deflated (8) entries,
 * no zip64, no encryption. Throws a sentence for anything else, and for a CRC that does not match.
 */
export function readZip(bytes) {
  const buffer = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let end = -1;
  for (let at = buffer.length - 22; at >= Math.max(0, buffer.length - 22 - 0xffff); at--) {
    if (buffer.readUInt32LE(at) === 0x06054b50) {
      end = at;
      break;
    }
  }
  if (end < 0) throw new Error("not a zip (no end-of-central-directory record)");
  const count = buffer.readUInt16LE(end + 10);
  let at = buffer.readUInt32LE(end + 16);
  const files = new Map();
  for (let index = 0; index < count; index++) {
    if (buffer.readUInt32LE(at) !== 0x02014b50) throw new Error(`the zip's central directory is damaged at entry ${index}`);
    const flags = buffer.readUInt16LE(at + 8);
    const method = buffer.readUInt16LE(at + 10);
    const crc = buffer.readUInt32LE(at + 16);
    const compressed = buffer.readUInt32LE(at + 20);
    const size = buffer.readUInt32LE(at + 24);
    const nameLength = buffer.readUInt16LE(at + 28);
    const extraLength = buffer.readUInt16LE(at + 30);
    const commentLength = buffer.readUInt16LE(at + 32);
    const local = buffer.readUInt32LE(at + 42);
    const name = buffer.toString("utf8", at + 46, at + 46 + nameLength);
    at += 46 + nameLength + extraLength + commentLength;
    if (flags & 1) throw new Error(`${name}: an encrypted zip entry`);
    if (buffer.readUInt32LE(local) !== 0x04034b50) throw new Error(`${name}: no local header where the directory says`);
    const dataAt = local + 30 + buffer.readUInt16LE(local + 26) + buffer.readUInt16LE(local + 28);
    const raw = buffer.subarray(dataAt, dataAt + compressed);
    if (name.endsWith("/")) continue;
    let data;
    if (method === 0) data = Buffer.from(raw);
    else if (method === 8) data = zlib.inflateRawSync(raw);
    else throw new Error(`${name}: compression method ${method} (only stored and deflated are read)`);
    if (data.length !== size) throw new Error(`${name}: ${data.length} bytes unpacked, the directory says ${size}`);
    if (zlib.crc32(data) >>> 0 !== crc) throw new Error(`${name}: its CRC-32 does not match`);
    files.set(name, data);
  }
  return files;
}

const contentTypes = {
  ".html": "text/html", ".js": "application/javascript", ".mjs": "application/javascript", ".css": "text/css",
  ".json": "application/json", ".wasm": "application/wasm", ".png": "image/png", ".ttf": "font/ttf", ".otf": "font/otf",
  ".svg": "image/svg+xml", ".wav": "audio/wav", ".glb": "model/gltf-binary", ".tar": "application/x-tar",
};
/** The extensions itch.io's CDN gzips when they arrive uncompressed (its HTML5 docs, "Compressed file types"). */
const gzipped = new Set([".html", ".js", ".css", ".svg", ".wasm", ".wav", ".glb", ".pck"]);
const extension = (name) => (/\.[^./]+$/.exec(name)?.[0] ?? "").toLowerCase();

/** Listen on 127.0.0.1 at a free port. */
function listen(handler) {
  const server = http.createServer(handler);
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve({ port: server.address().port, close: () => new Promise((done) => server.close(done)) })));
}

/**
 * The unpacked upload on its own origin, `http://127.0.0.1:<port>/html/<id>/`, the way
 * html-classic.itch.zone serves it. Returns `{ origin, base, requests, close }`: `base` is the
 * folder's URL, `requests` every `{ path, status }` asked for (a check reads it: relative URLs stay
 * under the folder, nothing is missing).
 */
export async function serveCdn(files, { id = 1234567 } = {}) {
  const prefix = `/html/${id}/`;
  const compressedCache = new Map();
  const requests = [];
  const server = await listen((request, response) => {
    const urlPath = decodeURIComponent(request.url.split("?")[0]);
    const name = urlPath.startsWith(prefix) ? urlPath.slice(prefix.length) : null;
    const data = name !== null && request.method === "GET" ? files.get(name) : undefined;
    if (!data) {
      // itch.io answers a file that is not there with 403, not 404 (its HTML5 docs).
      requests.push({ path: urlPath, status: 403 });
      response.statusCode = 403;
      response.end();
      return;
    }
    requests.push({ path: urlPath, status: 200 });
    const type = extension(name);
    response.setHeader("content-type", contentTypes[type] ?? "application/octet-stream");
    if (gzipped.has(type) && /\bgzip\b/.test(request.headers["accept-encoding"] ?? "")) {
      if (!compressedCache.has(name)) compressedCache.set(name, zlib.gzipSync(data));
      response.setHeader("content-encoding", "gzip");
      response.end(compressedCache.get(name));
      return;
    }
    response.end(data);
  });
  const origin = `http://127.0.0.1:${server.port}`;
  return { origin, base: `${origin}${prefix}`, requests, close: server.close };
}

const escapeAttribute = (text) => text.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

/**
 * A game page shaped like itch.io's, embedding `gameUrl` (the upload's `index.html`). Options:
 * `width` x `height` (the developer's embed size, CSS pixels), `allow` (the iframe's `allow=`),
 * `autostart` (itch's "Click to Play" turned off: the iframe is in the page from the start and
 * nothing focuses it), `fullscreenButton` (itch's generated one), `focusDelay` (ms from "Run game"
 * to itch's `iframe.focus()`: 100 as itch does it; null never focuses — a check does it itself).
 */
export function hostPageHtml({ gameUrl, width = 960, height = 600, allow = itchAllow, autostart = false, fullscreenButton = true, focusDelay = 100 }) {
  const iframe = `<iframe id="game_drop" allow="${escapeAttribute(allow)}" ${itchAttributes} src="${escapeAttribute(gameUrl)}"></iframe>`;
  const frame = autostart
    ? iframe
    : `<div class="iframe_placeholder" data-iframe="${escapeAttribute(iframe)}"><button class="button load_iframe_btn" type="button">Run game</button></div>`;
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Top Down by someone</title>
<style>
  body { margin: 0; background: #2b2b2b; color: #ddd; font: 14px/1.5 sans-serif; }
  .header { height: 64px; padding: 16px 24px; box-sizing: border-box; font-size: 24px; }
  .game_frame { margin: 0 auto; position: relative; background: #111; }
  .game_frame iframe { height: 0; width: 0; border: 0; box-sizing: border-box; max-height: 100%; max-width: 100%; min-height: 100%; min-width: 100%; }
  .iframe_placeholder { width: 100%; height: 100%; display: flex; align-items: center; justify-content: center; }
  .load_iframe_btn { font-size: 120%; padding: 0.4em 0.8em; }
  .fullscreen_btn { position: absolute; right: 8px; bottom: 8px; }
  .game_pending .fullscreen_btn { display: none; }
  #description { width: ${width}px; margin: 16px auto; min-height: 120px; }
</style></head>
<body>
  <div class="header">Top Down</div>
  <div class="html_embed_widget"><div class="game_frame ${autostart ? "game_loaded" : "game_pending"}" style="width: ${width}px; height: ${height}px">${frame}${fullscreenButton ? '<button class="fullscreen_btn" type="button">Fullscreen</button>' : ""}</div></div>
  <div id="description">A description, comments and other things on the game page a visitor may click or type into.</div>
  <script>
    // itch.io's game.min.js, reduced to what it does to the embed.
    window.hostKeys = [];
    addEventListener("keydown", (event) => hostKeys.push(event.code));
    const frame = document.querySelector(".game_frame");
    document.querySelector(".load_iframe_btn")?.addEventListener("click", () => {
      const placeholder = document.querySelector(".iframe_placeholder");
      const holder = document.createElement("div");
      holder.innerHTML = placeholder.dataset.iframe;
      placeholder.replaceWith(holder.firstChild);
      frame.classList.add("game_loaded");
      frame.classList.remove("game_pending");
      ${focusDelay === null ? "" : `setTimeout(() => document.getElementById("game_drop")?.focus(), ${Number(focusDelay)});`}
    });
    document.querySelector(".fullscreen_btn")?.addEventListener("click", () => document.getElementById("game_drop").requestFullscreen());
  </script>
</body></html>`;
}

/**
 * Serve the itch-shaped game page on `http://localhost:<port>/` — a different SITE from the CDN's
 * 127.0.0.1, so the game is a cross-site iframe (its own process, its own storage partition).
 * `GET /?autostart=1&allow=<list>&query=<extra query for the game>&w=<width>&h=<height>&focus=<ms|none>`
 * picks the variant. Returns `{ url, close }`.
 */
export async function serveHost({ gameBase }) {
  const server = await listen((request, response) => {
    const url = new URL(request.url, "http://localhost");
    if (url.pathname !== "/") {
      response.statusCode = 404;
      response.end();
      return;
    }
    const extra = url.searchParams.get("query");
    const gameUrl = `${gameBase}index.html?v=1782253839${extra ? `&${extra}` : ""}`;
    response.setHeader("content-type", "text/html; charset=utf-8");
    response.setHeader("cache-control", "no-store");
    response.end(hostPageHtml({
      gameUrl,
      allow: url.searchParams.get("allow") ?? itchAllow,
      autostart: url.searchParams.get("autostart") === "1",
      width: Number(url.searchParams.get("w") ?? 960),
      height: Number(url.searchParams.get("h") ?? 600),
      focusDelay: url.searchParams.get("focus") === "none" ? null : Number(url.searchParams.get("focus") ?? 100),
    }));
  });
  return { url: `http://localhost:${server.port}/`, close: server.close };
}
