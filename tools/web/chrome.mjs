// Headless Chrome (or Edge) with WebGPU for the web tools, no npm: the browser launched with the
// same flags as tools/web/check.mjs, a DevTools-protocol client over Node's own WebSocket, the
// KeyboardEvent fields Chrome needs to type a key, and a static file server for a built web
// folder (docs/WEB.md; tools/web/play_check.mjs and tools/web/gate.mjs).
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";

/** The browser to drive: `given`, $CHROME, or the first installed Chrome/Edge. */
export function chromePath(given = process.env.CHROME) {
  if (given) return given;
  const candidates = process.platform === "win32"
    ? ["C:/Program Files/Google/Chrome/Application/chrome.exe", "C:/Program Files (x86)/Google/Chrome/Application/chrome.exe", "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe", "C:/Program Files/Microsoft/Edge/Application/msedge.exe"]
    : ["/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"];
  const found = candidates.find((candidate) => fs.existsSync(candidate));
  if (!found) throw new Error("no Chrome or Edge found: pass --chrome <path> or set CHROME");
  return found;
}

/**
 * Switches that put WebGPU on the real GPU. Chrome on Linux leaves its Vulkan path off, and
 * without it the page gets SwiftShader, the software fallback (measured 2026-11-12, Chromium
 * 154 on NixOS with a Radeon 8060S: adapter "swiftshader" without these, "amd rdna-3" with
 * them; on SwiftShader the WorldRenderer test's readback failed). On macOS, Chrome's headless
 * shell (chrome-headless-shell, which grants fullscreen where headless Chrome does not) also
 * runs on SwiftShader unless told `--enable-gpu` (measured 2026-11-12, shell 157 on an Apple
 * M5: "swiftshader" without it, "apple metal-3" with it; Chrome 155 gets Metal either way).
 */
export const gpuSwitches = process.platform === "linux"
  ? ["--enable-features=Vulkan", "--use-angle=vulkan", "--ignore-gpu-blocklist"]
  : process.platform === "darwin" ? ["--enable-gpu"] : [];

const contentTypes = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".mjs": "text/javascript; charset=utf-8",
  ".json": "application/json", ".wasm": "application/wasm", ".tar": "application/x-tar", ".png": "image/png",
  ".ttf": "font/ttf", ".otf": "font/otf",
};

/**
 * Serve `root` (a folder) on 127.0.0.1 at a free port, the way a static host (itch.io, a CDN)
 * would: GET only, the right content types, 404 for anything outside the folder. Returns
 * `{ url, port, requests, close }`; `requests` lists every path asked for.
 */
export function serveFolder(root) {
  const base = path.resolve(root);
  const requests = [];
  const server = http.createServer((request, response) => {
    const urlPath = decodeURIComponent(request.url.split("?")[0]);
    requests.push(urlPath);
    const file = path.resolve(base, `.${urlPath.endsWith("/") ? `${urlPath}index.html` : urlPath}`);
    if (request.method !== "GET" || (file !== base && !file.startsWith(base + path.sep)) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
      response.statusCode = 404;
      response.end();
      return;
    }
    response.setHeader("content-type", contentTypes[path.extname(file).toLowerCase()] ?? "application/octet-stream");
    response.setHeader("cache-control", "no-store");
    response.end(fs.readFileSync(file));
  });
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => {
    const port = server.address().port;
    resolve({ url: `http://127.0.0.1:${port}/`, port, requests, close: () => new Promise((done) => server.close(done)) });
  }));
}

/**
 * A minimal DevTools-protocol client: `send(method, params, sessionId)` and `on(listener)`.
 * `sessionId` addresses a target attached in flat mode (`Target.setAutoAttach` with
 * `flatten: true` — a cross-site iframe, tools/web/embed_check.mjs); a listener sees every
 * message, its `sessionId` included.
 */
export function devtools(url) {
  const socket = new WebSocket(url);
  let nextId = 1;
  const pending = new Map();
  const listeners = [];
  socket.addEventListener("message", (event) => {
    const message = JSON.parse(event.data);
    if (message.id && pending.has(message.id)) {
      const { resolve, reject } = pending.get(message.id);
      pending.delete(message.id);
      if (message.error) reject(new Error(message.error.message));
      else resolve(message.result);
    } else if (message.method) {
      for (const listener of listeners) listener(message);
    }
  });
  return new Promise((resolve, reject) => {
    socket.addEventListener("error", () => reject(new Error(`cannot connect to ${url}`)));
    socket.addEventListener("open", () => resolve({
      send(method, params = {}, sessionId = undefined) {
        const id = nextId++;
        socket.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
        return new Promise((done, failed) => pending.set(id, { resolve: done, reject: failed }));
      },
      on(listener) {
        listeners.push(listener);
      },
      close() {
        socket.close();
      },
    }));
  });
}

/** The KeyboardEvent fields Chrome needs to type `code` (its `key` and Windows key code). */
export function keyEventFor(code) {
  if (/^Key[A-Z]$/.test(code)) return { code, key: code.slice(3).toLowerCase(), windowsVirtualKeyCode: code.charCodeAt(3) };
  if (/^Digit[0-9]$/.test(code)) return { code, key: code.slice(5), windowsVirtualKeyCode: code.charCodeAt(5) };
  const named = {
    Enter: ["Enter", 13], Space: [" ", 32], Escape: ["Escape", 27], Backspace: ["Backspace", 8], Tab: ["Tab", 9],
    ArrowLeft: ["ArrowLeft", 37], ArrowUp: ["ArrowUp", 38], ArrowRight: ["ArrowRight", 39], ArrowDown: ["ArrowDown", 40],
    ShiftLeft: ["Shift", 16], ShiftRight: ["Shift", 16], ControlLeft: ["Control", 17], ControlRight: ["Control", 17],
    AltLeft: ["Alt", 18], AltRight: ["Alt", 18],
  }[code];
  if (!named) return { code, key: code, windowsVirtualKeyCode: 0 };
  return { code, key: named[0], windowsVirtualKeyCode: named[1] };
}

/**
 * Launch headless Chrome with WebGPU at `width` x `height` CSS pixels (`scale` device pixels per
 * CSS pixel) and open a DevTools session on its page. Resolves with `{ page, evaluate, close }`
 * plus `console` (every console line and uncaught exception, also handed to `log`), `navigate`,
 * `until`, `screenshot`, `key` (a real key press or release by `KeyboardEvent.code`), `resize`,
 * `version` and `keyVia` — the members tools/web/gate.mjs drives a browser by (tools/web/bidi.mjs
 * gives Firefox the same ones). `args` adds command-line switches; `preferences` is written to
 * the fresh profile's `Default/Preferences` before the browser starts (a person's settings —
 * blocked cookies).
 */
export async function launchChrome({ chrome, width = 800, height = 600, scale = 1, log = null, args = [], preferences = null } = {}) {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-web-chrome-"));
  if (preferences) {
    fs.mkdirSync(path.join(profile, "Default"), { recursive: true });
    fs.writeFileSync(path.join(profile, "Default", "Preferences"), JSON.stringify(preferences));
  }
  const child = spawn(chromePath(chrome), [
    "--headless=new", "--enable-unsafe-webgpu", "--remote-debugging-port=0", `--user-data-dir=${profile}`,
    "--no-first-run", "--no-default-browser-check", "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows",
    // A cross-site iframe in its own process, as desktop Chrome always does: Chrome's headless
    // shell does not by default, and the embed check reaches the game through that target.
    "--site-per-process",
    `--window-size=${width},${height}`, ...gpuSwitches, ...args, "about:blank",
  ], { stdio: ["ignore", "ignore", "pipe"] });
  const close = async () => {
    child.kill();
    await new Promise((resolve) => (child.exitCode !== null || child.signalCode !== null ? resolve() : child.on("exit", resolve)));
    // Chrome's helpers write into the profile for a moment longer. `rmSync` tries again only for the
    // outermost folder, and one that stays in the temporary folder fails no check.
    for (let tries = 20; tries; tries--) {
      try {
        return fs.rmSync(profile, { recursive: true, force: true });
      } catch {
        await new Promise((resolve) => setTimeout(resolve, 250));
      }
    }
  };
  try {
    const endpoint = await new Promise((resolve, reject) => {
      let text = "";
      child.stderr.on("data", (part) => {
        text += part;
        const match = text.match(/DevTools listening on (ws:\/\/\S+)/);
        if (match) resolve(match[1]);
      });
      child.on("exit", (code) => reject(new Error(`Chrome exited (${code}) before it listened`)));
      setTimeout(() => reject(new Error("Chrome did not start in 30 s")), 30000);
    });
    const targets = await (await fetch(`http://127.0.0.1:${new URL(endpoint).port}/json/list`)).json();
    const page = await devtools(targets.find((target) => target.type === "page").webSocketDebuggerUrl);
    const consoleLines = [];
    page.on((message) => {
      let line = null;
      if (message.method === "Runtime.consoleAPICalled") {
        const text = message.params.args.map((arg) => arg.value ?? arg.description).join(" ");
        consoleLines.push({ type: message.params.type, text });
        line = `[page ${message.params.type}] ${text}`;
      } else if (message.method === "Runtime.exceptionThrown") {
        const details = message.params.exceptionDetails;
        const text = details.exception?.description ?? details.text;
        consoleLines.push({ type: "exception", text });
        line = `[page exception] ${text}`;
      }
      if (line && log) log(line);
    });
    await page.send("Runtime.enable");
    await page.send("Page.enable");
    await page.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: scale, mobile: false });
    // A headless page never has the OS focus: without this, focus and key events can go astray.
    await page.send("Emulation.setFocusEmulationEnabled", { enabled: true });
    const evaluate = async (expression) => {
      const answer = await page.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
      if (answer.exceptionDetails) throw new Error(`in the page: ${answer.exceptionDetails.exception?.description ?? answer.exceptionDetails.text}`);
      return answer.result.value;
    };
    const version = await page.send("Browser.getVersion").then((answer) => answer.product, () => "Chrome");
    return {
      page,
      /** The browser's name and version (`HeadlessChrome/154.…`). */
      version,
      /** How keys are typed, for the checks' wording. */
      keyVia: "DevTools Input.dispatchKeyEvent",
      console: consoleLines,
      evaluate,
      /** The viewport at `viewWidth` x `viewHeight` CSS pixels and `ratio` device pixels each. */
      resize(viewWidth, viewHeight, ratio) {
        return page.send("Emulation.setDeviceMetricsOverride", { width: viewWidth, height: viewHeight, deviceScaleFactor: ratio, mobile: false });
      },
      /** Navigate and wait for the load event. */
      async navigate(url) {
        const loaded = new Promise((resolve) => page.on((message) => message.method === "Page.loadEventFired" && resolve()));
        await page.send("Page.navigate", { url });
        await loaded;
      },
      /** Wait until `expression` is truthy in the page (polled), or throw after `timeout` ms. */
      async until(expression, what, timeout = 30000) {
        const deadline = Date.now() + timeout;
        for (;;) {
          const value = await evaluate(expression);
          if (value) return value;
          if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
          await new Promise((resolve) => setTimeout(resolve, 50));
        }
      },
      /** The page as a PNG (the composited frame, canvas included). */
      async screenshot() {
        const shot = await page.send("Page.captureScreenshot", { format: "png" });
        return Buffer.from(shot.data, "base64");
      },
      /** A real key press or release, as the keyboard sends it (`code` is KeyboardEvent.code). */
      async key(type, code) {
        await page.send("Input.dispatchKeyEvent", { type: type === "down" ? "keyDown" : "keyUp", ...keyEventFor(code) });
      },
      close,
    };
  } catch (error) {
    await close();
    throw error;
  }
}
