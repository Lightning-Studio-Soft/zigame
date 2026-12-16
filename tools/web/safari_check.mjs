// The browser gate in Safari, one command (docs/WEB.md -> "Safari"):
//
//   node tools/web/safari_check.mjs [--driver <safaridriver | chromedriver>] [--webdriver <http://127.0.0.1:port>]
//                                   [--chrome <Chrome, with chromedriver>] [--zigame zig-out/bin/zigame]
//                                   [--wasm <module>] [--site <built web folder>] [--out <dir>]
//
// tools/web/gate.mjs's phases — build, live, digest, native, saves, sound — over the same packaged
// folder (`zigame build --web` of the unmodified top-down template), played in Safari driven over
// classic W3C WebDriver (tools/web/webdriver.mjs: HTTP and JSON over Node's own fetch, no npm):
// `POST /url` to navigate, `POST /execute/async` for the page's own drive and digest API, `POST
// /actions` for real key presses, `POST /window/rect` for the resize, `GET /screenshot` for the
// non-blank canvas, and the page's own capture of WebGPU and WGSL errors and of its console.
//
// The driver is --driver, else /usr/bin/safaridriver on macOS (started inside the person's
// graphical session through tools/mac/in_session.sh, stopped afterwards), else $CHROMEDRIVER or a
// chromedriver on $PATH — the same classic WebDriver against headless Chrome (--chrome, $CHROME, or
// the driver's own choice), which is how this script is developed and checked on a machine without
// Safari. --webdriver uses a driver already listening there instead of starting one (Safari's,
// unless --driver names a chromedriver).
//
// What classic WebDriver cannot do here, and what stands in (webdriver.mjs says how):
// - it cannot set the device pixel ratio: Safari's is the display's (2 on a Retina screen), which
//   is what the gate asks for; chromedriver gets it by `--force-device-scale-factor`;
// - it has no console stream: a hook the driver puts in the page after each load records the
//   console, and the module's lines come from the page's own record (`zigame.log`); a line the
//   page's scripts log before the load event is not seen (no check reads one);
// - Safari has no headless mode: it opens a real window — on the person's screen — for the run.
//
// Captures land in --out (default .zig-cache/web-safari/, or .zig-cache/web-webdriver/ with
// chromedriver), named as the gate names them. Safari needs Develop -> "Allow Remote Automation"
// (Safari -> Settings -> Advanced -> "Show features for web developers" first).
import fs from "node:fs";
import path from "node:path";
import { repoRoot } from "./zig.mjs";
import { runGate } from "./gate.mjs";
import { startDriver, openSession, safariCapabilities, chromeCapabilities, onPath } from "./webdriver.mjs";

const args = process.argv.slice(2);
const option = (name) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : undefined;
};

/** The WebDriver server to start: --driver, Safari's on macOS, else a chromedriver. */
function driverPath() {
  const given = option("--driver");
  if (given) return path.resolve(given);
  if (process.platform === "darwin" && fs.existsSync("/usr/bin/safaridriver")) return "/usr/bin/safaridriver";
  const chromedriver = process.env.CHROMEDRIVER ?? onPath(process.platform === "win32" ? "chromedriver.exe" : "chromedriver");
  if (!chromedriver) throw new Error("no WebDriver server: pass --driver <safaridriver or chromedriver>, set CHROMEDRIVER, or run on a Mac (safaridriver)");
  return chromedriver;
}

const attached = option("--webdriver");
const driver = attached ? null : driverPath();
const safari = attached ? !/chrome/i.test(option("--driver") ?? "") : path.basename(driver) === "safaridriver";

runGate({
  name: safari ? "safari check" : "webdriver check (chromedriver)",
  out: path.join(repoRoot, ".zig-cache", safari ? "web-safari" : "web-webdriver"),
  launch: async (view) => {
    const server = attached ? { url: attached.replace(/\/$/, ""), stop: async () => {} } : await startDriver(driver);
    const capabilities = safari ? safariCapabilities() : chromeCapabilities({ binary: option("--chrome") ?? process.env.CHROME ?? null, ...view });
    const page = await openSession({ url: server.url, capabilities, ...view, stop: server.stop });
    const close = page.close;
    // What the run could not do as asked, said before the summary line.
    page.close = async () => {
      for (const note of new Set(page.notes)) console.log(`     note: ${note}`);
      await close();
    };
    return page;
  },
}).catch((error) => {
  console.error(`safari check: ${error.stack || error.message}`);
  process.exit(1);
});
