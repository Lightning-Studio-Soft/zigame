// Classic W3C WebDriver for the web tools, no npm (docs/WEB.md -> "Safari"): a client over Node's
// own `fetch`, the driver process started and stopped (`safaridriver`, or `chromedriver` to develop
// on a machine without Safari), and a page driver with the members tools/web/chrome.mjs's
// `launchChrome` gives (`navigate`, `until`, `evaluate`, `screenshot`, `key`, `resize`, `console`,
// `version`, `keyVia`, `close`), so tools/web/gate.mjs runs unchanged over it
// (tools/web/safari_check.mjs).
//
// Classic WebDriver is HTTP requests and answers, with no event stream, so four things the other
// drivers do are made another way here:
// - the console: there is no console protocol. A hook installed in the page right after each load
//   records `console.*`, uncaught errors and unhandled rejections, and takes the module's own lines
//   the page kept from its start (`zigame.log`); every answer from the page carries what it
//   recorded since the last. A line the page's own scripts log BEFORE the load event is not seen.
// - WebGPU and WGSL errors: the page's own capture (`uncapturederror`, `getCompilationInfo`, into
//   `zigame.bridge.errors`), which the gate's checks already read — no protocol needed.
// - the device pixel ratio cannot be set: it is the display's (Safari) or a launch switch
//   (`--force-device-scale-factor`, chromedriver). `resize` says when the page's differs.
// - the viewport is set through the window's outer size (`POST /window/rect`), corrected by the
//   inner size the page measures; Safari has no headless mode, so its window is a real one.
// And one more the spec allows but Safari 26.6 gets wrong: a key sent the plain way can lose its
// keyup or release the wrong key, so each key is sent on its own input source after a pause tick
// (`keyActions` lists what was measured).
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { spawn, execFileSync } from "node:child_process";
import { repoRoot } from "./zig.mjs";
import { webDriverKey } from "./bidi.mjs";
import { gpuSwitches } from "./chrome.mjs";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** `name` found on $PATH (an absolute path), or null: a tool is never started by a bare name. */
export function onPath(name) {
  for (const dir of (process.env.PATH ?? "").split(path.delimiter)) {
    const candidate = path.join(dir, name);
    if (dir && fs.existsSync(candidate)) return candidate;
  }
  return null;
}

/** A free TCP port on 127.0.0.1 (asked of the OS, then released for the driver to take). */
export function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

/**
 * A classic WebDriver client for the driver at `base` (`http://127.0.0.1:<port>`): `call(method,
 * route, body)` answers the response's `value`, or throws with the driver's error and message.
 * ZIGAME_WEBDRIVER_DEBUG=1 traces every request and answer (their first 300 characters).
 */
export function webDriverClient(base) {
  const trace = process.env.ZIGAME_WEBDRIVER_DEBUG ? (text) => fs.writeSync(2, `webdriver ${text.slice(0, 300)}\n`) : null;
  return async function call(method, route, body = undefined) {
    const sent = body === undefined ? undefined : JSON.stringify(body);
    if (trace) trace(`-> ${method} ${route} ${sent ?? ""}`);
    const response = await fetch(`${base}${route}`, { method, headers: sent ? { "content-type": "application/json; charset=utf-8" } : {}, body: sent });
    const text = await response.text();
    if (trace) trace(`<- ${response.status} ${text}`);
    let answer;
    try {
      answer = JSON.parse(text);
    } catch {
      throw new Error(`${method} ${route}: HTTP ${response.status}: ${text.slice(0, 300)}`);
    }
    const value = answer?.value;
    if (!response.ok || (value && typeof value === "object" && typeof value.error === "string")) {
      throw new Error(`${method} ${route}: ${value?.error ?? `HTTP ${response.status}`}: ${value?.message ?? text.slice(0, 300)}`);
    }
    return value;
  };
}

/**
 * Start the WebDriver server `driver` (a path) on a free port and wait until it answers
 * `GET /status`. On macOS `safaridriver` is started inside the logged-in person's graphical
 * session (tools/mac/in_session.sh, a one-shot LaunchAgent): a driver started from SSH cannot
 * open Safari. Resolves with `{ url, stop }`.
 */
export async function startDriver(driver, { log = null } = {}) {
  const port = await freePort();
  const url = `http://127.0.0.1:${port}`;
  const safari = path.basename(driver) === "safaridriver";
  let stop;
  let exited = null;
  if (safari && process.platform === "darwin") {
    const name = `safaridriver-${port}`;
    const logFile = path.join(os.tmpdir(), `zigame-${name}.log`);
    const inSession = path.join(repoRoot, "tools", "mac", "in_session.sh");
    execFileSync("/bin/bash", [inSession, "start", name, logFile, driver, "--port", String(port)], { stdio: ["ignore", "pipe", "pipe"] });
    stop = async () => {
      execFileSync("/bin/bash", [inSession, "stop", name], { stdio: "ignore" });
      if (log && fs.existsSync(logFile)) log(`safaridriver: ${fs.readFileSync(logFile, "utf8").trim().slice(-400)}`);
      fs.rmSync(logFile, { force: true });
    };
  } else {
    const argv = safari ? ["--port", String(port)] : [`--port=${port}`];
    const child = spawn(driver, argv, { stdio: ["ignore", "pipe", "pipe"] });
    let output = "";
    const keep = (part) => {
      output = (output + part).slice(-2000);
      if (process.env.ZIGAME_WEBDRIVER_DEBUG) fs.writeSync(2, `driver: ${part}`);
    };
    child.stdout.on("data", keep);
    child.stderr.on("data", keep);
    exited = new Promise((resolve) => child.on("exit", (code) => resolve(`${path.basename(driver)} exited (${code}): ${output.slice(-400)}`)));
    child.on("error", (error) => keep(String(error.message)));
    stop = async () => {
      if (child.exitCode === null) child.kill();
      await exited;
    };
  }
  const deadline = Date.now() + 30000;
  for (;;) {
    const ready = await fetch(`${url}/status`).then((response) => response.json()).then((answer) => answer?.value?.ready !== false, () => false);
    if (ready) return { url, stop };
    const gone = exited ? await Promise.race([exited, sleep(200).then(() => null)]) : (await sleep(200), null);
    if (gone || Date.now() > deadline) {
      await stop();
      throw new Error(gone ?? `${driver} did not answer on ${url} in 30 s`);
    }
  }
}

/**
 * What the page runs once after each load: a record of its console, uncaught errors and unhandled
 * rejections in `window.__zigameDriver.lines`, starting with the module's own lines the page kept
 * since it started (`zigame.log`) — so a line is seen whether it came before the hook or after.
 */
const consoleHook = `(() => {
  if (window.__zigameDriver) return;
  const box = window.__zigameDriver = { lines: [] };
  const push = (type, text) => { box.lines.push({ type, text }); if (box.lines.length > 1000) box.lines.shift(); };
  const show = (value) => {
    if (typeof value === "string") return value;
    if (value instanceof Error) return value.name + ": " + value.message;
    try { return JSON.stringify(value); } catch { return String(value); }
  };
  for (const line of (globalThis.zigame && globalThis.zigame.log) || []) push("log", "[game] " + line);
  for (const type of ["log", "info", "warn", "error", "debug"]) {
    const original = console[type].bind(console);
    console[type] = (...args) => { push(type, args.map(show).join(" ")); return original(...args); };
  }
  addEventListener("error", (event) => push("exception", event.error ? show(event.error) : String(event.message)));
  addEventListener("unhandledrejection", (event) => push("exception", "unhandled rejection: " + show(event.reason)));
})()`;

/**
 * `expression` (as CDP's Runtime.evaluate takes it: an expression, awaited when it is a promise)
 * wrapped as an asynchronous WebDriver script. The answer is JSON made in the page — BigInt as a
 * number (a string when it would not be exact) — with the console lines recorded since the last.
 */
export function asyncScript(expression) {
  return `const done = arguments[arguments.length - 1];
const box = window.__zigameDriver;
const answer = (result) => {
  result.lines = box ? box.lines.splice(0) : [];
  try {
    done(JSON.stringify(result, (key, value) => typeof value === "bigint" ? (Number.isSafeInteger(Number(value)) ? Number(value) : String(value)) : value));
  } catch (error) {
    done(JSON.stringify({ error: "the answer is not data: " + error.message, lines: result.lines }));
  }
};
(async () => (${expression}))().then((value) => answer({ value }), (error) => answer({ error: error instanceof Error ? error.name + ": " + error.message + (error.stack ? "\\n" + error.stack : "") : String(error) }));`;
}

/** A WebDriver key value that is a character, not one of the spec's keys at U+E000-U+F8FF. */
export const printable = (value) => value.length === 1 && (value.charCodeAt(0) < 0xe000 || value.charCodeAt(0) > 0xf8ff);

/**
 * The `POST /actions` body that presses or releases `code` (a KeyboardEvent.code) the way Safari's
 * WebDriver types it faithfully. Measured on Safari 26.6 (macOS 26.6) against the page's own key
 * listeners, each with the plain one-action body first:
 * - a printable key's keyUp as the FIRST tick of a request fires no keyup; after a pause tick it
 *   does — so every key action follows a pause;
 * - an input source holds one printable key: a second one pressed on it replaces the first with
 *   no keyup, and a later keyUp of a non-printable key on that source releases the printable one
 *   instead (keyup KeyD for an ArrowRight release) — so each key has its own source;
 * - Space typed as " " is a printable key whose `code` is "Unidentified" (its keyup came with the
 *   next action); the spec's Space key, U+E00D, gives "Space".
 * Still out of reach: a printable key pressed while a non-printable one is down on another source
 * fires no keydown (its keyUp later fires a keyup); no gate phase types one.
 * The body is plain W3C WebDriver: chromedriver types it as it types any other.
 */
export function keyActions(type, code) {
  const value = code === "Space" ? "" : webDriverKey(code);
  return { actions: [{ type: "key", id: `zigame-key-${code}`, actions: [{ type: "pause", duration: 0 }, { type: type === "down" ? "keyDown" : "keyUp", value }] }] };
}

/**
 * Open a WebDriver session on the driver at `url` (`startDriver`, or one already running) with
 * `capabilities`, its viewport at `width` x `height` CSS pixels. Resolves with chrome.mjs's page
 * members plus `call` (the raw client), `session` and `notes` (what the run could not do as asked,
 * for the report). `stop` is called by `close` after the session ends (the driver's).
 */
export async function openSession({ url, capabilities, width = 800, height = 600, scale = 1, log = null, stop = async () => {} }) {
  const call = webDriverClient(url);
  let session = null;
  const close = async () => {
    try {
      if (session) await Promise.race([call("DELETE", `/session/${session}`), sleep(10000)]);
    } catch {
      // The session may already be gone; the driver's stop is what counts.
    }
    await stop();
  };
  try {
    const created = await call("POST", "/session", { capabilities: { alwaysMatch: capabilities } });
    session = created.sessionId;
    const caps = created.capabilities ?? {};
    const version = `${caps.browserName ?? "browser"} ${caps.browserVersion ?? ""}${caps.platformName ? ` (${caps.platformName})` : ""}`.trim();
    const at = (route) => `/session/${session}${route}`;
    await call("POST", at("/timeouts"), { script: 300000, pageLoad: 120000, implicit: 0 });
    const consoleLines = [];
    const notes = [];
    const safari = /safari/i.test(caps.browserName ?? "");
    // The non-printable keys held now (Enter, the arrows, Space): Safari types no printable key
    // pressed while one is down (`keyActions`).
    const otherKeysDown = new Set();
    const take = (lines) => {
      for (const line of lines ?? []) {
        consoleLines.push(line);
        if (log) log(`[page ${line.type}] ${line.text}`);
      }
    };
    const evaluate = async (expression) => {
      const raw = await call("POST", at("/execute/async"), { script: asyncScript(expression), args: [] });
      const answer = JSON.parse(raw);
      take(answer.lines);
      if (answer.error !== undefined) throw new Error(`in the page: ${answer.error}`);
      return answer.value;
    };
    const resize = async (viewWidth, viewHeight, ratio) => {
      // The window's outer size is what WebDriver sets: grow or shrink it by what the page's
      // inner size misses, until the two agree (a toolbar's height, a frame's width).
      let inner = await evaluate("[innerWidth, innerHeight, devicePixelRatio]");
      for (let attempt = 0; attempt < 4 && (inner[0] !== viewWidth || inner[1] !== viewHeight); attempt++) {
        const rect = await call("GET", at("/window/rect"));
        await call("POST", at("/window/rect"), { width: rect.width + viewWidth - inner[0], height: rect.height + viewHeight - inner[1] });
        await sleep(150);
        inner = await evaluate("[innerWidth, innerHeight, devicePixelRatio]");
      }
      if (inner[0] !== viewWidth || inner[1] !== viewHeight) notes.push(`the viewport asked for ${viewWidth}x${viewHeight} is ${inner[0]}x${inner[1]}`);
      if (ratio !== undefined && inner[2] !== ratio) notes.push(`the device pixel ratio is the display's ${inner[2]}, not ${ratio} (classic WebDriver cannot set it)`);
      return inner;
    };
    const driver = {
      version,
      call,
      session,
      notes,
      /** How keys are typed, for the checks' wording. */
      keyVia: "classic WebDriver Actions, POST /actions",
      console: consoleLines,
      evaluate,
      /** Navigate, wait for the load event (the session's page-load strategy), hook the console. */
      async navigate(target) {
        // What the page being left recorded since the last answer.
        await evaluate("null").catch(() => {});
        await call("POST", at("/url"), { url: target });
        await call("POST", at("/execute/sync"), { script: `${consoleHook}; return null;`, args: [] });
      },
      /** Wait until `expression` is truthy in the page (polled), or throw after `timeout` ms. */
      async until(expression, what, timeout = 30000) {
        const deadline = Date.now() + timeout;
        for (;;) {
          const value = await evaluate(expression);
          if (value) return value;
          if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
          await sleep(50);
        }
      },
      /** The viewport as a PNG (the composited frame, canvas included). */
      async screenshot() {
        return Buffer.from(await call("GET", at("/screenshot")), "base64");
      },
      /** A real key press or release, as the keyboard sends it (`code` is KeyboardEvent.code); the key stays down between calls. */
      async key(type, code) {
        const body = keyActions(type, code);
        const { value } = body.actions[0].actions[1];
        if (safari && type === "down" && printable(value) && otherKeysDown.size > 0) {
          notes.push(`${code} was pressed while ${[...otherKeysDown].join(", ")} was down: Safari's WebDriver types no keydown then (measured on Safari 26.6)`);
        }
        if (!printable(value)) {
          if (type === "down") otherKeysDown.add(code);
          else otherKeysDown.delete(code);
        }
        await call("POST", at("/actions"), body);
      },
      /** The viewport at `viewWidth` x `viewHeight` CSS pixels; `ratio` is checked, not set. */
      resize,
      close,
    };
    await resize(width, height, scale);
    return driver;
  } catch (error) {
    await close();
    throw error;
  }
}

/** The capabilities for Safari: a plain session (Safari's automation window is a fresh, isolated one). */
export const safariCapabilities = () => ({ browserName: "safari" });

/**
 * The capabilities for Chrome under chromedriver (classic WebDriver on a machine without Safari):
 * headless, WebGPU on the real GPU (chrome.mjs's switches), the device pixel ratio by the launch
 * switch, `binary` when given. As root — an offline run in a user namespace (`unshare -rn`) —
 * Chrome refuses to start without `--no-sandbox` ("Running as root without --no-sandbox is not
 * supported"), so it is passed then and only then.
 */
export const chromeCapabilities = ({ binary = null, width = 800, height = 600, scale = 1 } = {}) => ({
  browserName: "chrome",
  "goog:chromeOptions": {
    ...(binary ? { binary } : {}),
    args: ["--headless=new", "--enable-unsafe-webgpu", "--no-first-run", "--no-default-browser-check", "--disable-background-timer-throttling",
      "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows", `--force-device-scale-factor=${scale}`,
      `--window-size=${width},${height}`, ...gpuSwitches, ...(process.getuid?.() === 0 ? ["--no-sandbox"] : [])],
  },
});
