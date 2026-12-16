// The browser gate in Firefox, one command (docs/WEB.md -> "Browsers"):
//
//   node tools/web/firefox_check.mjs [--firefox <path>] [--zigame zig-out/bin/zigame] [--wasm <module>]
//                                    [--site <built web folder>] [--out <dir>]
//
// tools/web/gate.mjs's five phases — build, live, digest, native, saves — over the same packaged
// folder (`zigame build --web` of the unmodified top-down template), played in headless Firefox
// driven over WebDriver BiDi (tools/web/bidi.mjs: Node's own WebSocket, no npm): real key events
// by `input.performActions`, screenshots by `browsingContext.captureScreenshot`, the console by
// `log.entryAdded`, the device pixel ratio and the resize by `browsingContext.setViewport`.
//
// Firefox is --firefox, $FIREFOX, the newest one in $ZIGAME_BROWSERS (default
// .zig-cache/web-browsers/, where `npx --yes @puppeteer/browsers install firefox@stable --path
// .zig-cache/web-browsers` puts it — a download, nothing installed), else an installed Firefox.
// Its profile is a fresh folder in $ZIGAME_PROFILES (else the OS temp folder), removed afterwards;
// the preferences WebGPU needs headless are bidi.mjs's `firefoxPrefs`. Captures land in --out
// (default .zig-cache/web-firefox/), named as the gate names them.
import path from "node:path";
import { repoRoot } from "./zig.mjs";
import { runGate } from "./gate.mjs";
import { launchFirefox } from "./bidi.mjs";

const args = process.argv.slice(2);
const option = (name) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : undefined;
};

runGate({
  name: "firefox check",
  out: path.join(repoRoot, ".zig-cache", "web-firefox"),
  launch: (view) => launchFirefox({ firefox: option("--firefox"), ...view }),
}).catch((error) => {
  console.error(`firefox check: ${error.stack || error.message}`);
  process.exit(1);
});
