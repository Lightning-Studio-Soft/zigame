// What WebKit says about WebGPU, measured (docs/WEB.md -> "Browsers"):
//
//   node tools/web/webkit_probe.mjs [--webkit <Playwright.exe or MiniBrowser>] [--site <built web folder>]
//                                   [--headed] [--timeout 60]
//
// Playwright's WebKit build (the Windows port of WebKit — NOT Safari: another port, another
// graphics stack) opened headless on a probe page served here; the page reports back by POST what
// it found: its user agent, whether `navigator.gpu` exists, whether `requestAdapter()` answers an
// adapter (its info, the preferred canvas format), whether a device is made and a canvas clears.
// With --site (a `zigame build --web` folder) it also opens that page in a frame and reports its
// state and the sentence it shows.
// No protocol client and no npm: the page itself is the probe. The browser is --webkit, $WEBKIT,
// or the newest `webkit-*/Playwright.exe` under $PLAYWRIGHT_BROWSERS_PATH (where `npx --yes
// playwright install webkit` puts it — a download, nothing installed); its profile is a fresh
// folder in $ZIGAME_PROFILES (else the OS temp folder), removed afterwards.
//
// Exits 0 when the page answered (whatever the answer), 1 when it could not be measured.
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : fallback;
};

/** The WebKit to open: `given`, $WEBKIT, or the newest Playwright WebKit build on disk. */
export function webkitPath(given = process.env.WEBKIT) {
  if (given) return given;
  const root = process.env.PLAYWRIGHT_BROWSERS_PATH ?? (process.platform === "win32" ? path.join(process.env.LOCALAPPDATA ?? "", "ms-playwright") : path.join(os.homedir(), ".cache", "ms-playwright"));
  const exe = process.platform === "win32" ? "Playwright.exe" : "pw_run.sh";
  const builds = fs.existsSync(root) ? fs.readdirSync(root).filter((name) => name.startsWith("webkit-")).sort((left, right) => Number(right.slice(7)) - Number(left.slice(7))) : [];
  const found = builds.map((build) => path.join(root, build, exe)).find((candidate) => fs.existsSync(candidate));
  if (!found) throw new Error(`no WebKit found: pass --webkit <path>, set WEBKIT, or run \`npx --yes playwright install webkit\` with PLAYWRIGHT_BROWSERS_PATH set (looked in ${root})`);
  return found;
}

/** The probe page: everything it finds goes back to POST /report as JSON. */
export const probePage = `<!doctype html>
<meta charset="utf-8"><title>WebGPU probe</title><canvas id="probe" width="64" height="64"></canvas>
<script>
(async () => {
  const report = { userAgent: navigator.userAgent, secureContext: isSecureContext, gpu: typeof navigator.gpu !== "undefined" && navigator.gpu !== null };
  const steps = [];
  try {
    if (report.gpu) {
      report.preferredFormat = navigator.gpu.getPreferredCanvasFormat();
      const adapter = await navigator.gpu.requestAdapter();
      report.adapter = Boolean(adapter);
      if (adapter) {
        const info = adapter.info || {};
        report.adapterInfo = { vendor: info.vendor, architecture: info.architecture, device: info.device, description: info.description, fallback: Boolean(info.isFallbackAdapter) };
        report.features = Array.from(adapter.features || []);
        const device = await adapter.requestDevice();
        report.device = Boolean(device);
        const context = document.getElementById("probe").getContext("webgpu");
        report.context = Boolean(context);
        context.configure({ device, format: report.preferredFormat, alphaMode: "opaque" });
        const encoder = device.createCommandEncoder();
        encoder.beginRenderPass({ colorAttachments: [{ view: context.getCurrentTexture().createView(), loadOp: "clear", storeOp: "store", clearValue: [0.9, 0.2, 0.1, 1] }] }).end();
        device.queue.submit([encoder.finish()]);
        await device.queue.onSubmittedWorkDone();
        report.cleared = true;
      }
    }
  } catch (error) {
    report.error = String(error && error.message || error);
  }
  report.webgl2 = Boolean(document.createElement("canvas").getContext("webgl2"));
  // With --site: the packaged game's own page, in a frame of this origin — what it says here.
  if (new URLSearchParams(location.search).has("site")) {
    const frame = document.createElement("iframe");
    frame.src = "/site/index.html";
    frame.width = 640;
    frame.height = 400;
    document.body.appendChild(frame);
    const deadline = Date.now() + 30000;
    for (;;) {
      const game = frame.contentWindow && frame.contentWindow.zigame;
      if ((game && game.state !== "loading") || Date.now() > deadline) break;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    // window.zigame is the canvas itself (named access) until startGame() sets its controller.
    const game = frame.contentWindow.zigame;
    const started = Boolean(game) && typeof game.state === "string";
    const message = frame.contentDocument && frame.contentDocument.getElementById("zigame-message");
    report.page = { state: started ? game.state : "startGame() never ran", error: started ? game.error : null, message: message && !message.hidden ? message.textContent : null };
    if (!started) {
      // Why: each of the page's modules imported here, where a failure can be caught.
      report.page.modules = {};
      for (const name of ["zigame-webgpu.js", "zigame-ui.js", "zigame-typing.js", "zigame.js"]) {
        try {
          await import("/site/" + name);
          report.page.modules[name] = "ok";
        } catch (error) {
          report.page.modules[name] = String(error && error.message || error);
        }
      }
    }
  }
  await fetch("/report", { method: "POST", body: JSON.stringify(report) });
})();
</script>`;

const contentTypes = { ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".wasm": "application/wasm", ".tar": "application/x-tar", ".ttf": "font/ttf", ".json": "application/json" };

async function main() {
  const executable = webkitPath(option("--webkit"));
  const timeout = Number(option("--timeout", "60")) * 1000;
  const site = option("--site") ? path.resolve(option("--site")) : null;
  let answer = null;
  const reported = new Promise((resolve) => {
    answer = resolve;
  });
  const server = http.createServer((request, response) => {
    if (request.method === "POST" && request.url === "/report") {
      let body = "";
      request.on("data", (part) => { body += part; });
      request.on("end", () => {
        response.end("ok");
        answer(JSON.parse(body));
      });
      return;
    }
    const urlPath = decodeURIComponent(request.url.split("?")[0]);
    if (site && urlPath.startsWith("/site/")) {
      const file = path.resolve(site, `.${urlPath.slice("/site".length)}`);
      if (!file.startsWith(site + path.sep) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
        response.statusCode = 404;
        response.end();
        return;
      }
      response.setHeader("content-type", contentTypes[path.extname(file).toLowerCase()] ?? "application/octet-stream");
      response.end(fs.readFileSync(file));
      return;
    }
    response.setHeader("content-type", "text/html; charset=utf-8");
    response.end(urlPath === "/probe.html" ? probePage : "");
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const url = `http://127.0.0.1:${server.address().port}/probe.html${site ? "?site" : ""}`;
  const profile = fs.mkdtempSync(path.join(process.env.ZIGAME_PROFILES ?? os.tmpdir(), "zigame-web-webkit-"));
  const argv = [`--user-data-dir=${profile}`, url];
  if (!args.includes("--headed")) argv.unshift("--headless");
  const child = spawn(executable, argv, { stdio: ["ignore", "pipe", "pipe"] });
  let output = "";
  child.stdout.on("data", (part) => { output += part; });
  child.stderr.on("data", (part) => { output += part; });
  const exited = new Promise((resolve) => child.on("exit", resolve));
  const report = await Promise.race([reported, exited.then(() => null), new Promise((resolve) => setTimeout(() => resolve(null), timeout))]);
  if (child.exitCode === null) {
    if (process.platform === "win32") spawn("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore" });
    else child.kill();
    await exited;
  }
  server.close();
  try {
    fs.rmSync(profile, { recursive: true, force: true, maxRetries: 20, retryDelay: 250 });
  } catch (error) {
    console.warn(`webkit probe: the profile ${profile} is still in use (${error.code}); left behind`);
  }
  console.log(`     webkit: ${executable}`);
  if (!report) {
    console.log(`webkit probe: the page never answered in ${timeout / 1000} s — not measured${output ? `\n${output.trim().slice(-1200)}` : ""}`);
    process.exit(1);
  }
  console.log(JSON.stringify(report, null, 2));
  const verdict = !report.gpu ? "no WebGPU: navigator.gpu is missing"
    : !report.adapter ? `navigator.gpu is there, requestAdapter() answers null${report.error ? ` (${report.error})` : ""}`
    : report.cleared ? "WebGPU works: an adapter, a device and a canvas cleared" : `an adapter, then: ${report.error ?? "no device"}`;
  const page = report.page ? `; the packaged page: ${report.page.state}${report.page.message ? ` — "${report.page.message}"` : ""}` : "";
  console.log(`\nwebkit probe (${(report.userAgent.match(/AppleWebKit\/\S+/) ?? ["WebKit"])[0]}, not Safari): ${verdict}${page}`);
}

main().catch((error) => {
  console.error(`webkit probe: ${error.stack || error.message}`);
  process.exit(1);
});
