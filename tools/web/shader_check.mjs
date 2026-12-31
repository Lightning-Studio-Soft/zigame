// The shaders a run of the GPU tests drew with, handed to a real browser (docs/WEB.md -> "Shaders"):
//
//   ZIGAME_SHADER_TEXTS=<folder> tools/zig build test:engine -Dtest-filter=<name>...     writes their texts
//   node tools/web/shader_check.mjs <folder> [--every] [--chrome <path>]
//
// Chrome reads WGSL with Tint, which refuses what wgpu-native's compiler takes: a read of a texture after a branch,
// two operators without the parentheses WGSL wants. A game then shows nothing in a browser, and every other test stays
// green. Nothing is drawn here, so Chrome's software adapter is enough. With --every a file of src/shaders that is in
// none of the texts fails as well: for the texts of the whole GPU tier.
import fs from "node:fs";
import path from "node:path";
import { launchChrome, serveFolder } from "./chrome.mjs";
import { repoRoot } from "./zig.mjs";

const folder = path.resolve(process.argv[2] ?? ".");
const chrome = process.argv.includes("--chrome") ? process.argv[process.argv.indexOf("--chrome") + 1] : undefined;
const every = process.argv.includes("--every");
const read = (root) => fs.readdirSync(root, { recursive: true }).filter((name) => name.endsWith(".wgsl")).sort().map((name) => ({ name: name.replaceAll("\\", "/"), text: fs.readFileSync(path.join(root, name), "utf8") }));
const texts = read(folder);
const files = read(path.join(repoRoot, "src", "shaders"));

/** Runs in the page: what the browser says against each text. */
async function compile(names) {
  const adapter = await navigator.gpu.requestAdapter();
  if (!adapter) throw new Error("this Chrome has no WebGPU adapter, not even its software one: are libvulkan1 and a Vulkan driver installed?");
  const device = await adapter.requestDevice({ requiredFeatures: [...adapter.features] });
  const wrong = [];
  for (const name of names) {
    const code = await (await fetch(`/${name}`)).text();
    device.pushErrorScope("validation");
    const info = await device.createShaderModule({ code }).getCompilationInfo();
    const refused = await device.popErrorScope();
    const before = wrong.length;
    for (const { type, lineNum, message } of info.messages) {
      const line = (code.split("\n")[lineNum - 1] ?? "").trim();
      if (type === "error") wrong.push({ name, line, said: message, from: [] });
      // What it says after an error: where that comes from.
      else if (type === "info" && wrong.length > before) wrong.at(-1).from.push(`${message}: ${line}`);
    }
    if (refused && wrong.length === before) wrong.push({ name, line: "", said: refused.message, from: [] });
  }
  return wrong;
}

fs.writeFileSync(path.join(folder, "index.html"), "");
const served = await serveFolder(folder);
const browser = await launchChrome({ chrome, args: ["--use-webgpu-adapter=swiftshader"] });
let wrong;
try {
  await browser.page.send("Page.navigate", { url: served.url });
  await browser.until("document.readyState === 'complete' && !!navigator.gpu", "a page with WebGPU");
  wrong = await browser.evaluate(`(${compile})(${JSON.stringify(texts.map(({ name }) => name))})`);
} finally {
  await browser.close();
  await served.close();
}

// A fault stands in many texts, and is told once, where it is written.
const told = new Set();
for (const { name, line, said, from } of wrong) {
  const file = files.find(({ text }) => line && text.includes(line));
  const place = file ? `src/shaders/${file.name}:${file.text.slice(0, file.text.indexOf(line)).split("\n").length}` : name;
  if (!told.has(place + said)) console.log([`FAIL ${place}: ${said}`, line, ...from, `in ${name}`].join("\n     "));
  told.add(place + said);
}
const missing = files.filter(({ text }) => !texts.some((one) => one.text.includes(text.trim())));
if (every) for (const { name } of missing) console.log(`FAIL src/shaders/${name}: no GPU test draws with it, so no browser has read it`);
console.log(`${texts.length} texts with ${files.length - missing.length} of ${files.length} shader files: the browser refuses ${new Set(wrong.map(({ name }) => name)).size}`);
process.exit(wrong.length || (every && missing.length) ? 1 : 0);
