// Firefox over WebDriver BiDi for the web tools, no npm (docs/WEB.md -> "Browsers"): the browser
// launched headless on a throwaway profile, a BiDi client over Node's own WebSocket, the
// WebDriver key value for a KeyboardEvent.code, and a page driver with the same members as
// tools/web/chrome.mjs's `launchChrome` (`console`, `evaluate`, `navigate`, `until`,
// `screenshot`, `key`, `resize`, `close`), so tools/web/gate.mjs runs unchanged against it
// (tools/web/firefox_check.mjs).
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { repoRoot } from "./zig.mjs";

/** Where downloaded browsers are looked for when $ZIGAME_BROWSERS is unset (git-ignored). */
export const defaultBrowsersDir = path.join(repoRoot, ".zig-cache", "web-browsers");

/**
 * The Firefox to drive: `given`, $FIREFOX, the newest one `npx @puppeteer/browsers install
 * firefox@stable --path <dir>` left in $ZIGAME_BROWSERS (default `.zig-cache/web-browsers/`),
 * or an installed one.
 */
export function firefoxPath(given = process.env.FIREFOX) {
  if (given) return given;
  const exe = process.platform === "win32" ? "firefox.exe" : "firefox";
  const downloaded = [];
  const browsers = process.env.ZIGAME_BROWSERS ?? defaultBrowsersDir;
  if (fs.existsSync(path.join(browsers, "firefox"))) {
    for (const build of fs.readdirSync(path.join(browsers, "firefox")).sort().reverse()) {
      downloaded.push(path.join(browsers, "firefox", build, "core", exe), path.join(browsers, "firefox", build, "firefox", exe));
    }
  }
  const installed = process.platform === "win32"
    ? ["C:/Program Files/Mozilla Firefox/firefox.exe", "C:/Program Files (x86)/Mozilla Firefox/firefox.exe"]
    : ["/usr/bin/firefox", "/usr/lib/firefox/firefox", "/Applications/Firefox.app/Contents/MacOS/firefox"];
  const found = [...downloaded, ...installed].find((candidate) => fs.existsSync(candidate));
  if (!found) throw new Error("no Firefox found: pass --firefox <path>, set FIREFOX, or set ZIGAME_BROWSERS to where `npx @puppeteer/browsers install firefox@stable --path <dir>` put it");
  return found;
}

/** A minimal WebDriver BiDi client: `send(method, params)` and `on(listener)` for events. */
export function bidiSocket(url) {
  const socket = new WebSocket(url);
  let nextId = 1;
  const pending = new Map();
  const listeners = [];
  // ZIGAME_BIDI_DEBUG=1 traces every message (its first 300 characters) to stderr, synchronously
  // (a process killed mid-run keeps the lines before it).
  const trace = process.env.ZIGAME_BIDI_DEBUG ? (direction, text) => fs.writeSync(2, `bidi ${direction} ${text.slice(0, 300)}\n`) : null;
  socket.addEventListener("message", (event) => {
    if (trace) trace("<-", event.data);
    const message = JSON.parse(event.data);
    if (message.type === "event") {
      for (const listener of listeners) listener(message);
      return;
    }
    if (message.id === undefined || message.id === null || !pending.has(message.id)) return;
    const { resolve, reject, method } = pending.get(message.id);
    pending.delete(message.id);
    if (message.type === "error") reject(new Error(`${method}: ${message.error}: ${message.message}`));
    else resolve(message.result);
  });
  socket.addEventListener("close", () => {
    for (const { reject, method } of pending.values()) reject(new Error(`${method}: the browser closed the connection`));
    pending.clear();
  });
  return new Promise((resolve, reject) => {
    socket.addEventListener("error", () => reject(new Error(`cannot connect to ${url}`)));
    socket.addEventListener("open", () => resolve({
      send(method, params = {}) {
        const id = nextId++;
        const text = JSON.stringify({ id, method, params });
        if (trace) trace("->", text);
        socket.send(text);
        return new Promise((done, failed) => pending.set(id, { resolve: done, reject: failed, method }));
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

/** A BiDi `script.RemoteValue` as the plain value it describes (what CDP's returnByValue gives). */
export function remoteValue(remote) {
  if (remote === undefined || remote === null) return undefined;
  switch (remote.type) {
    case "undefined":
      return undefined;
    case "null":
      return null;
    case "string":
    case "boolean":
      return remote.value;
    case "number":
      if (typeof remote.value === "number") return remote.value;
      return { NaN: NaN, "-0": -0, Infinity: Infinity, "-Infinity": -Infinity }[remote.value];
    case "bigint":
      return BigInt(remote.value);
    case "array":
    case "set":
      return (remote.value ?? []).map(remoteValue);
    case "object":
    case "map": {
      const object = {};
      for (const [key, value] of remote.value ?? []) object[typeof key === "string" ? key : String(remoteValue(key))] = remoteValue(value);
      return object;
    }
    case "date":
    case "regexp":
      return remote.value;
    default:
      // A node, a function, a promise, a window: not data — say what it was.
      return `[${remote.type}]`;
  }
}

/**
 * The WebDriver key value (a character, or one of the spec's private-use code points) that makes
 * Firefox send a KeyboardEvent with `code`. Enter is U+E006 ("Return"): U+E007 would be
 * NumpadEnter.
 */
export function webDriverKey(code) {
  if (/^Key[A-Z]$/.test(code)) return code.slice(3).toLowerCase();
  if (/^Digit[0-9]$/.test(code)) return code.slice(5);
  if (/^F([1-9]|1[0-2])$/.test(code)) return String.fromCharCode(0xe031 + Number(code.slice(1)) - 1);
  if (/^Numpad[0-9]$/.test(code)) return String.fromCharCode(0xe01a + Number(code.slice(6)));
  const named = {
    Enter: 0xe006, NumpadEnter: 0xe007, Space: " ", Escape: 0xe00c, Backspace: 0xe003, Tab: 0xe004,
    ArrowLeft: 0xe012, ArrowUp: 0xe013, ArrowRight: 0xe014, ArrowDown: 0xe015,
    ShiftLeft: 0xe008, ShiftRight: 0xe050, ControlLeft: 0xe009, ControlRight: 0xe051,
    AltLeft: 0xe00a, AltRight: 0xe052, MetaLeft: 0xe03d, MetaRight: 0xe053,
    Home: 0xe011, End: 0xe010, PageUp: 0xe00e, PageDown: 0xe00f, Insert: 0xe016, Delete: 0xe017,
    Minus: "-", Equal: "=", BracketLeft: "[", BracketRight: "]", Backslash: "\\", Semicolon: ";",
    Quote: "'", Backquote: "`", Comma: ",", Period: ".", Slash: "/",
  }[code];
  if (named === undefined) throw new Error(`no WebDriver key value for KeyboardEvent.code ${code}`);
  return typeof named === "number" ? String.fromCharCode(named) : named;
}

/**
 * The profile preferences a driven headless Firefox needs.
 *
 * WebGPU, measured on Firefox 156 (Windows, NVIDIA): headless, `requestAdapter()` answers null
 * with the defaults. A headless Firefox has no GPU process (hardware compositing is "blocked by
 * headless mode"), so WebGPU must be let into the parent process (`dom.webgpu.allow-in-parent`;
 * without it: "WebGPU is disabled by blocklist."), and on Windows its D3D12 backend then looks
 * for the adapter the compositor uses — headless composites in software, so "Failed to find
 * D3D12 adapter with the same LUID that the compositor is using!" — which Vulkan does not ask
 * (`dom.webgpu.wgpu-backend`). With both, the hardware adapter (not the fallback) draws, and the
 * canvas is in `browsingContext.captureScreenshot`.
 *
 * The rest: no first-run pages, no update or telemetry traffic, no default-browser prompt — and
 * none of the onboarding messages, one of which (`PIN_FIREFOX_TASKBAR_WIN_OS_PROMPT`) asks
 * Windows to pin the browser to the taskbar on a new profile's first start. `extra` adds or
 * overrides.
 */
export function firefoxPrefs(extra = {}) {
  const off = (id, type, more = {}) => JSON.stringify({ id, type, enabled: false, ...more });
  return {
    "dom.webgpu.enabled": true,
    "dom.webgpu.allow-in-parent": true,
    ...(process.platform === "win32" ? { "dom.webgpu.wgpu-backend": "vulkan" } : {}),
    "browser.bypassAutoTriggerActions": true,
    "browser.newtabpage.activity-stream.asrouter.providers.onboarding": off("onboarding", "local", { localProvider: "OnboardingMessageProvider", exclude: [] }),
    "browser.newtabpage.activity-stream.asrouter.providers.cfr": "null",
    "browser.newtabpage.activity-stream.asrouter.providers.message-groups": "null",
    "browser.newtabpage.activity-stream.asrouter.providers.messaging-experiments": "null",
    "browser.newtabpage.enabled": false,
    "browser.shell.skipDefaultBrowserCheckOnFirstRun": true,
    "browser.startup.upgradeDialog.enabled": false,
    "browser.shell.checkDefaultBrowser": false,
    "browser.startup.homepage_override.mstone": "ignore",
    "browser.startup.page": 0,
    "browser.aboutwelcome.enabled": false,
    "browser.sessionstore.resume_from_crash": false,
    "browser.tabs.warnOnClose": false,
    "datareporting.policy.dataSubmissionEnabled": false,
    "datareporting.healthreport.uploadEnabled": false,
    "toolkit.telemetry.reportingpolicy.firstRun": false,
    "app.update.disabledForTesting": true,
    "app.normandy.enabled": false,
    "extensions.update.enabled": false,
    "browser.safebrowsing.malware.enabled": false,
    "browser.safebrowsing.phishing.enabled": false,
    "network.captive-portal-service.enabled": false,
    "network.connectivity-service.enabled": false,
    ...extra,
  };
}

/**
 * Launch headless Firefox on a fresh profile (in $ZIGAME_PROFILES, else the OS temp folder), open
 * a BiDi session on its first tab at `width` x `height` CSS pixels and `scale` device pixels per
 * CSS pixel. Resolves with tools/web/chrome.mjs's page members plus `version` (the browser's),
 * `bidi` (the raw client) and `context` (the tab). `ZIGAME_BIDI_DEBUG=1` traces the protocol and
 * the browser's own output. (Headed is not offered: `browsingContext.setViewport` never answers
 * in a headed Firefox 156 on Windows.)
 */
export async function launchFirefox({ firefox, width = 800, height = 600, scale = 1, log = null, prefs = {} } = {}) {
  const profile = fs.mkdtempSync(path.join(process.env.ZIGAME_PROFILES ?? os.tmpdir(), "zigame-web-firefox-"));
  const lines = Object.entries(firefoxPrefs(prefs)).map(([name, value]) => `user_pref(${JSON.stringify(name)}, ${JSON.stringify(value)});`);
  fs.writeFileSync(path.join(profile, "user.js"), `${lines.join("\n")}\n`);
  const argv = ["--headless", "--remote-debugging-port=0", "--profile", profile, "--no-remote", "--new-instance", "about:blank"];
  // Windows' launcher process relaunches the browser and exits; waiting keeps this child the
  // browser's parent, its stderr (the BiDi address) and its exit.
  if (process.platform === "win32") argv.unshift("--wait-for-browser");
  const child = spawn(firefoxPath(firefox), argv, { stdio: ["ignore", "pipe", "pipe"], env: { ...process.env, ...(process.env.MOZ_CRASHREPORTER_NO_REPORT ? {} : { MOZ_CRASHREPORTER_DISABLE: "1" }) } });
  if (process.env.ZIGAME_BIDI_DEBUG) child.stdout.on("data", (part) => fs.writeSync(2, `firefox: ${part}`));
  else child.stdout.resume();
  const exited = new Promise((resolve) => child.on("exit", resolve));
  let bidi = null;
  // The whole process tree, by this child's PID: on Windows `kill()` ends the parent only, and
  // its content processes keep the profile's files open for a while.
  const killTree = () => {
    if (child.exitCode !== null) return;
    if (process.platform === "win32") spawn("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore" });
    else child.kill();
  };
  const close = async () => {
    try {
      if (bidi) await Promise.race([bidi.send("browser.close"), new Promise((resolve) => setTimeout(resolve, 5000))]);
    } catch {
      // Closing races the socket; the process exit below is what counts.
    }
    const killed = setTimeout(killTree, 5000);
    await exited;
    clearTimeout(killed);
    try {
      fs.rmSync(profile, { recursive: true, force: true, maxRetries: 20, retryDelay: 250 });
    } catch (error) {
      console.warn(`firefox: the profile ${profile} is still in use (${error.code}); left behind`);
    }
  };
  try {
    const endpoint = await new Promise((resolve, reject) => {
      let text = "";
      child.stderr.on("data", (part) => {
        text += part;
        if (process.env.ZIGAME_BIDI_DEBUG) fs.writeSync(2, `firefox: ${part}`);
        const match = text.match(/WebDriver BiDi listening on (ws:\/\/\S+)/);
        if (match) resolve(match[1]);
      });
      child.on("exit", (code) => reject(new Error(`Firefox exited (${code}) before it listened: ${text.slice(-400)}`)));
      setTimeout(() => reject(new Error("Firefox did not start in 60 s")), 60000).unref();
    });
    bidi = await bidiSocket(`${endpoint.replace(/\/$/, "")}/session`);
    const session = await bidi.send("session.new", { capabilities: { alwaysMatch: { acceptInsecureCerts: true, unhandledPromptBehavior: { default: "ignore" } } } });
    const version = `${session.capabilities.browserName} ${session.capabilities.browserVersion}`;
    const tree = await bidi.send("browsingContext.getTree", { maxDepth: 0 });
    const context = tree.contexts[0].context;
    const consoleLines = [];
    bidi.on((message) => {
      if (message.method !== "log.entryAdded") return;
      const entry = message.params;
      const text = entry.type === "console" && entry.args ? entry.args.map((arg) => {
        const value = remoteValue(arg);
        return typeof value === "string" ? value : JSON.stringify(value);
      }).join(" ") : entry.text;
      const type = entry.type === "javascript" ? "exception" : entry.method ?? entry.level;
      consoleLines.push({ type, text });
      if (log) log(`[page ${type}] ${text}`);
    });
    await bidi.send("session.subscribe", { events: ["log.entryAdded"] });
    const resize = (viewWidth, viewHeight, ratio) => bidi.send("browsingContext.setViewport", { context, viewport: { width: viewWidth, height: viewHeight }, devicePixelRatio: ratio });
    await resize(width, height, scale);
    const evaluate = async (expression) => {
      const answer = await bidi.send("script.evaluate", { expression, target: { context }, awaitPromise: true, resultOwnership: "none" });
      if (answer.type === "exception") throw new Error(`in the page: ${answer.exceptionDetails.text}`);
      return remoteValue(answer.result);
    };
    const keyboard = (type, code) => bidi.send("input.performActions", { context, actions: [{ type: "key", id: "zigame-keyboard", actions: [{ type, value: webDriverKey(code) }] }] });
    return {
      version,
      bidi,
      context,
      /** The profile folder (removed by `close`); a crash's minidump lands in its `minidumps/` when MOZ_CRASHREPORTER_NO_REPORT=1. */
      profile,
      console: consoleLines,
      evaluate,
      /** How keys are typed, for the checks' wording. */
      keyVia: "WebDriver BiDi input.performActions",
      /** Navigate and wait for the load event. */
      async navigate(url) {
        await bidi.send("browsingContext.navigate", { context, url, wait: "complete" });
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
      /** The viewport as a PNG (the composited frame, canvas included). */
      async screenshot() {
        const shot = await bidi.send("browsingContext.captureScreenshot", { context, origin: "viewport" });
        return Buffer.from(shot.data, "base64");
      },
      /** A real key press or release, as the keyboard sends it (`code` is KeyboardEvent.code). */
      async key(type, code) {
        await keyboard(type === "down" ? "keyDown" : "keyUp", code);
      },
      /** The viewport at `viewWidth` x `viewHeight` CSS pixels and `ratio` device pixels each. */
      resize,
      close,
    };
  } catch (error) {
    killTree();
    await close();
    throw error;
  }
}
