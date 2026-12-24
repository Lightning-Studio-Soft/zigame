// Does a browser page join a native host's match? One command (docs/WEB.md -> "Joining a match",
// docs/NETWORKING.md -> "The browser transport"), offline:
//
//   unshare -rn bash -c 'ip link set lo up && exec unshare --user --map-user=1000 --map-group=100 \
//     node tools/web/net_check.mjs --zigame zig-out/bin/zigame --wasm zig-out/web/zigame.wasm \
//     --chrome <chromium>'
//   node tools/web/net_check.mjs --unit          # only the page's side, no zigame, no browser
//        [--example afterimage | --template <name>] [--model lockstep|rollback] [--out .zig-cache/web-net]
//        [--firefox [path]]                     # the page in headless Firefox instead of Chromium
//   node tools/web/net_check.mjs --serve ...     # 3. instead of 2: a dedicated server, bots and a page
//   node tools/web/net_check.mjs --module [--serve] [--bots 1] [--ticks 660] [--again 200] [--project <dir>] ...
//                                                # 4. instead of 2 or 3: the page's module, without a browser
//
// 1. The page's side (web/zigame-net.js) against a fake module and a fake WebSocket: the join
//    address (`?join=`; a bare host:port takes the page's security; an https page refuses
//    ws://), the bytes moved only while the socket is open, a message longer than a datagram
//    dropped, a socket that never opened (unreachable) and one that closed (host gone).
// 2. Two processes: a native `zigame net host <game> --headless --port 0 --ws-port 0` and
//    headless Chromium opening the page with `?join=ws://127.0.0.1:<port>` (no `&model=`: the page
//    plays the host's `--model`, which the host's welcome names), the game
//    the two-player fighter `afterimage` (`--example`) unless a `--template` is named. Measured:
//    page open to joined (under 10 s is the bar) and to playing; the digest both sides log every
//    300 ticks, equal at every tick both logged with a key held on the page across tick 300, and
//    no DESYNC line on either side; the host stopped (by its PID) and the page saying the host has left;
//    a second page joining the dead port saying it could not reach the host.
// 3. With --serve, instead of 2 (Phase 28 gate's browser half, docs/NETWORKING.md -> "A dedicated
//    server"): `zigame serve <game> --bind 127.0.0.1 --port 0 --ws-port 0` (state sync), a bot
//    joined over UDP and one over ws:// (`net join --bot`, neither naming a model), then headless
//    Chromium opening the
//    page from `?join=ws://127.0.0.1:<port>` (no model: the server's). The game is made here: a floor,
//    four player bodies (one per slot, players passing through each other) and two crates, the
//    server logging where every body is each second. Measured: page open to playing (under 10 s);
//    the page's held key moving its own body on the server (by the server's log); the page's
//    corrections (its digest line every 300 ticks) under 10 cm; no DESYNC on any side; a page
//    whose link asks for lockstep (`&model=lockstep`) refused with the server's model named and
//    the link without `&model=` offered; the page joining again;
//    and, the server stopped by its PID, the page saying the host has left.
// 4. With --module, no browser: Node plays the page's module (net_module.mjs), pressing keys all the
//    while, with a native host and `--bots` bots, or on a dedicated server (`--serve`: state sync).
//    `--project` is a game of your own, played from a copy; `--again <ticks>` has it begin its level
//    again that often. Measured: the match reaching tick 660 (`--ticks`), with no frame that never
//    ends; no DESYNC on any side; in lockstep and rollback the module's digests equal to every other
//    side's, at every tick both logged.
//
// Everything is on 127.0.0.1: the host listens on every address of the machine, so the check
// refuses to run where the machine has another network unless `--any-network` (run it under
// `unshare -rn`, as above). Exit 0 passed, 1 a check failed, 2 could not run.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, execFileSync } from "node:child_process";
import { repoRoot } from "./zig.mjs";
import { userFolder } from "./user_files.mjs";
import { serveGame } from "./serve.mjs";
import { launchChrome } from "./chrome.mjs";
import { launchFirefox } from "./bidi.mjs";
import { joinTarget, netMessage, connectNet, maxDatagram, netModels } from "../../web/zigame-net.js";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : fallback;
};
const exe = process.platform === "win32" ? "zigame.exe" : "zigame";
const zigame = path.resolve(option("--zigame", path.join(repoRoot, "zig-out", "bin", exe)));
const wasm = path.resolve(option("--wasm", path.join(repoRoot, "zig-out", "web", "zigame.wasm")));
const template = option("--template", "top_down_2d");
// A two-player game whose world moves every tick, unless a template is asked for.
const example = option("--example", args.includes("--template") ? null : "afterimage");
const model = option("--model", "lockstep");
const outDir = path.resolve(option("--out", path.join(repoRoot, ".zig-cache", "web-net")));
const joinBar = 10000;
// The page's browser: headless Chromium (`--chrome <path>`, $CHROME), or headless Firefox with
// `--firefox [path]` (tools/web/bidi.mjs: $FIREFOX, the newest downloaded one, or an installed one).
const firefoxAt = args.indexOf("--firefox");
const firefoxGiven = firefoxAt >= 0 && args[firefoxAt + 1] && !args[firefoxAt + 1].startsWith("--") ? args[firefoxAt + 1] : undefined;
const launchBrowser = (view) => (firefoxAt >= 0 ? launchFirefox({ firefox: firefoxGiven, ...view }) : launchChrome({ chrome: option("--chrome"), ...view }));

const checks = [];
function check(name, ok, detail = "") {
  checks.push({ name, ok: Boolean(ok), detail: String(detail) });
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}

// ---- 1. the page's side ------------------------------------------------------------------------

/** A module with the join exports over a real WebAssembly.Memory; `calls` records them. */
function fakeModule({ joinAnswer = 0, note = "" } = {}) {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const bytes = () => new Uint8Array(memory.buffer);
  const urlAt = 1024;
  const blockAt = 4096;
  const noteAt = 8192;
  const noteBytes = new TextEncoder().encode(note);
  bytes().set(noteBytes, noteAt);
  const calls = { join: [], socket: [], received: [], outbox: [] };
  let state = 1;
  return {
    calls,
    setState(next) { state = next; },
    exports: {
      memory,
      zigame_web_join_url: () => urlAt,
      zigame_web_join(len, code) {
        calls.join.push({ url: new TextDecoder().decode(bytes().slice(urlAt, urlAt + len)), code });
        return joinAnswer;
      },
      zigame_web_net_block: () => blockAt,
      zigame_web_net_out() {
        const next = calls.outbox.shift();
        if (!next) return -1;
        bytes().set(next, blockAt);
        return next.length;
      },
      zigame_web_net_in(len) { calls.received.push(bytes().slice(blockAt, blockAt + len)); },
      zigame_web_net_socket(value) {
        calls.socket.push(value);
        state = value === 1 ? 2 : value === 2 ? 5 : value === 3 ? 4 : state;
      },
      zigame_web_net_state: () => state,
      zigame_web_net_note: () => (noteBytes.length ? noteAt : 0),
      zigame_web_net_note_len: () => noteBytes.length,
    },
  };
}

/** A WebSocket the check opens, sends through and closes by hand. */
function fakeSocketClass() {
  const made = [];
  class FakeSocket {
    constructor(url) {
      this.url = url;
      this.readyState = 0;
      this.sent = [];
      made.push(this);
    }
    send(data) { this.sent.push(new Uint8Array(data)); }
    close() { this.closeNow(); }
    openNow() { this.readyState = 1; this.onopen?.(); }
    messageNow(data) { this.onmessage?.({ data }); }
    closeNow() { this.readyState = 3; this.onclose?.({ code: 1006 }); }
  }
  return { FakeSocket, made };
}

function unitChecks() {
  const refused = (text, protocol) => {
    try {
      joinTarget(text, protocol);
      return false;
    } catch (error) {
      return error.message;
    }
  };
  check("page: ?join=ws://host:port is kept; a bare host:port takes ws:// on an http page and wss:// on an https one",
    joinTarget("ws://127.0.0.1:4243", "http:") === "ws://127.0.0.1:4243"
      && joinTarget("192.168.1.20:4243", "http:") === "ws://192.168.1.20:4243"
      && joinTarget("play.example.com", "https:") === "wss://play.example.com"
      && joinTarget("wss://play.example.com:8443/x", "https:") === "wss://play.example.com:8443/x");
  const https = refused("ws://192.168.1.20:4243", "https:");
  check("page: an https page refuses a plain ws:// host, and says why (a TLS proxy, or http)", https && /https/.test(https) && /TLS proxy/.test(https), https);
  check("page: an empty or non-WebSocket join= is refused with a message", refused("", "http:") && refused("http://127.0.0.1:4243", "http:") && refused("ws://", "http:"));

  // The bytes, both ways.
  const module = fakeModule();
  const { FakeSocket, made } = fakeSocketClass();
  const shown = [];
  const net = connectNet({ exports: module.exports, url: "ws://127.0.0.1:4243", model: "rollback", show: (text) => shown.push(text), WebSocketClass: FakeSocket, now: () => 0 });
  check("page: the join hands the module its URL and model, then opens a WebSocket for binary messages to that URL",
    !net.error && module.calls.join.length === 1 && module.calls.join[0].url === "ws://127.0.0.1:4243" && module.calls.join[0].code === netModels.rollback
      && made.length === 1 && made[0].url === "ws://127.0.0.1:4243" && made[0].binaryType === "arraybuffer",
    JSON.stringify(module.calls.join));
  check("page: while the socket opens, the page says it is joining", shown.at(-1) === netMessage("connecting", net.url), shown.at(-1));
  module.calls.outbox.push(Uint8Array.of(1, 2, 3));
  net.pump();
  check("page: nothing is sent before the socket opens (the module keeps it)", made[0].sent.length === 0 && module.calls.outbox.length === 1);
  made[0].openNow();
  module.calls.outbox.push(Uint8Array.of(4, 5));
  net.pump();
  check("page: once open, every datagram the module hands out goes as one binary message, in order",
    made[0].sent.length === 2 && made[0].sent[0].join() === "1,2,3" && made[0].sent[1].join() === "4,5" && module.calls.socket.join() === "1",
    made[0].sent.map((sent) => sent.join()).join(" | "));
  check("page: joined, it says it waits for the host to start the match", shown.at(-1) === netMessage("waiting", net.url), shown.at(-1));
  made[0].messageNow(Uint8Array.of(9, 8, 7).buffer);
  made[0].messageNow(new ArrayBuffer(maxDatagram + 1));
  made[0].messageNow("text");
  check("page: a binary message goes into the module; longer than a datagram, or text, is dropped",
    module.calls.received.length === 1 && module.calls.received[0].join() === "9,8,7", module.calls.received.map((got) => got.length).join(","));
  module.setState(3);
  net.pump();
  check("page: playing, the message is hidden", shown.at(-1) === null && net.times.playing !== null);
  made[0].closeNow();
  check("page: the socket closing after it opened tells the module (closed) and the page says the host has left",
    module.calls.socket.join() === "1,2" && shown.at(-1) === netMessage("host-gone", net.url), shown.at(-1));

  // A socket that never opens.
  const lonely = fakeModule();
  const second = fakeSocketClass();
  const said = [];
  connectNet({ exports: lonely.exports, url: "ws://127.0.0.1:9", show: (text) => said.push(text), WebSocketClass: second.FakeSocket, now: () => 0 });
  // A link without &model= names none: the module is asked for the host's.
  check("page: a link without model= asks the module for the host's model (the host's welcome names it)",
    lonely.calls.join.length === 1 && lonely.calls.join[0].code === 3, JSON.stringify(lonely.calls.join));
  second.made[0].closeNow();
  check("page: a socket that closes before it opens is an unreachable host, and the page asks whether the host runs with --ws-port",
    lonely.calls.socket.join() === "3" && /Could not reach the host/.test(said.at(-1)) && /--ws-port/.test(said.at(-1)), said.at(-1));

  const refusedJoin = connectNet({ exports: fakeModule({ joinAnswer: -3 }).exports, url: "ws://127.0.0.1:9", WebSocketClass: fakeSocketClass().FakeSocket });
  check("page: a join the module refuses opens no socket and says why", /already live/.test(refusedJoin.error ?? ""), refusedJoin.error);
  const unknownModel = connectNet({ exports: fakeModule().exports, url: "ws://127.0.0.1:9", model: "turns", WebSocketClass: fakeSocketClass().FakeSocket });
  check("page: an unknown model= is refused before anything opens", /model=turns/.test(unknownModel.error ?? ""), unknownModel.error);

  // The host turns the page away: the module's note says why; for another model, the link that joins.
  const turned = fakeModule({ note: "the host plays state_sync, and this joined as lockstep" });
  const told = [];
  const turnedNet = connectNet({ exports: turned.exports, url: "ws://127.0.0.1:4243", show: (text) => told.push(text), WebSocketClass: fakeSocketClass().FakeSocket, now: () => 0 });
  turned.setState(7);
  turnedNet.pump();
  check("page: a host that refuses the join (another sync model) is said as such, and the link without &model= joins",
    turnedNet.state() === "refused" && told.at(-1) === "The host at ws://127.0.0.1:4243 refused the join: the host plays state_sync, and this joined as lockstep. Open the link without &model= to join it: the page then plays the host's.", told.at(-1));
  check("page: a refusal for another reason says the reason only",
    netMessage("refused", "ws://h:1", "the match is full") === "The host at ws://h:1 refused the join: the match is full.", netMessage("refused", "ws://h:1", "the match is full"));
}

// ---- 2. two processes --------------------------------------------------------------------------

/** Only the loopback interface: the host's listener reaches nothing else. */
function offline() {
  const interfaces = os.networkInterfaces();
  return Object.entries(interfaces).every(([, addresses]) => addresses.every((address) => address.internal));
}

/** The per-user folders of every zigame this check starts, in a scratch folder (never the person's). */
function scratchEnv(root) {
  const home = path.join(root, "home");
  for (const dir of ["", ".config", ".local/share", ".local/state", ".cache"]) fs.mkdirSync(path.join(home, dir), { recursive: true });
  return {
    ...process.env,
    HOME: home,
    XDG_CONFIG_HOME: path.join(home, ".config"),
    XDG_DATA_HOME: path.join(home, ".local/share"),
    XDG_STATE_HOME: path.join(home, ".local/state"),
    XDG_CACHE_HOME: path.join(home, ".cache"),
    ZIGAME_TRUSTED_PROJECTS: path.join(userFolder, "trusted.json"),
    ZIGAME_PERMISSIONS: path.join(userFolder, "permissions.json"),
    ZIGAME_EDITOR_SETTINGS: path.join(userFolder, "editor.json"),
    ZIGAME_RECENT_PROJECTS: path.join(userFolder, "recent.json"),
  };
}

const digestLine = /net: tick (\d+) digest ([0-9a-f]{16})/;
const digestsOf = (lines) => new Map(lines.map((line) => line.match(digestLine)).filter(Boolean).map((match) => [Number(match[1]), match[2]]));
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Start the native host; resolves once it says its WebSocket port. */
function startHost(project, env) {
  return startZigame(["net", "host", project, "--headless", "--port", "0", "--ws-port", "0", "--model", model, "--seconds", "120"], env,
    /hosting .* and ws:\/\/127\.0\.0\.1:(\d+)/, "the host");
}

/**
 * Start a zigame process (or another `program`); `port` resolves with the first match of `ready` in
 * what it prints (its first group as a number), `lines` keeps every line, `exited` resolves when it
 * ends.
 */
function startZigame(argv, env, ready, what, program = zigame) {
  const child = spawn(program, argv, { env, stdio: ["ignore", "pipe", "pipe"] });
  const lines = [];
  let pending = "";
  const take = (part) => {
    pending += part;
    const split = pending.split("\n");
    pending = split.pop();
    lines.push(...split);
  };
  child.stdout.setEncoding("utf8").on("data", take);
  child.stderr.setEncoding("utf8").on("data", take);
  const exited = new Promise((resolve) => child.on("exit", (code, signal) => resolve({ code, signal })));
  const port = new Promise((resolve, reject) => {
    const deadline = Date.now() + 30000;
    const look = () => {
      const found = lines.map((line) => line.match(ready)).find(Boolean);
      if (found) return resolve(found.length > 1 ? Number(found[1]) : 0);
      if (child.exitCode !== null) return reject(new Error(`${what} exited (${child.exitCode}): ${lines.slice(-5).join(" / ")}`));
      if (Date.now() > deadline) return reject(new Error(`${what} did not say it was ready in 30 s: ${lines.slice(-5).join(" / ")}`));
      setTimeout(look, 50);
    };
    look();
  });
  return { child, lines, exited, port };
}

/** The game of `--example` or `--template`, made in `project`. */
function makeGame(project, env) {
  execFileSync(zigame, ["new", project, ...(example ? ["--example", example] : ["--template", template]), "--name", "Net Check"], { env, stdio: ["ignore", "pipe", "pipe"] });
}

async function twoProcesses() {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-web-net-"));
  const env = scratchEnv(scratch);
  const project = path.join(scratch, "game");
  makeGame(project, env);

  const host = startHost(project, env);
  let server = null;
  let chrome = null;
  const result = { game: example ?? template, model };
  try {
    const port = await host.port;
    result.ws_port = port;
    check("host: `zigame net host --ws-port 0` takes WebSocket joiners on an ephemeral port", port > 0, `ws://127.0.0.1:${port}`);
    server = await serveGame({ project, wasm });
    chrome = await launchBrowser({ width: 640, height: 400, scale: 1 });
    result.browser = chrome.version;

    const joinUrl = `ws://127.0.0.1:${port}`;
    const opened = Date.now();
    await chrome.navigate(`${server.url}index.html?project=game&join=${encodeURIComponent(joinUrl)}&saves=off`);
    const joinedState = await chrome.until("globalThis.zigame?.state === 'failed' ? 'failed' : (['waiting', 'playing'].includes(globalThis.zigame?.net?.state?.()) && globalThis.zigame.net.state())", "the page to join", 30000);
    result.open_to_joined_ms = Date.now() - opened;
    if (joinedState === "failed") throw new Error(`the page failed: ${await chrome.evaluate("globalThis.zigame.error")}`);
    await chrome.until("globalThis.zigame.net.state() === 'playing'", "the match to start", 30000);
    result.open_to_playing_ms = Date.now() - opened;
    result.page_times = await chrome.evaluate("globalThis.zigame.net.times");
    check(`browser: the page joins the host and the match starts, page open to joined under ${joinBar / 1000} s`, result.open_to_joined_ms < joinBar,
      `open → joined ${result.open_to_joined_ms} ms, → playing ${result.open_to_playing_ms} ms (${result.browser})`);
    check("browser: playing, the page's message is hidden", await chrome.evaluate("document.getElementById('zigame-message').hidden"));
    // The link named no model: the page plays the host's, as the welcome named it.
    const hostsModel = chrome.console.map((line) => line.text).find((line) => /net: joined as player \d+ of \d+; the host plays/.test(line));
    check(`browser: a link without &model= plays the host's model (${model})`, new RegExp(`the host plays ${model}\\b`).test(hostsModel ?? ""), hostsModel ?? "no joined line on the page");

    // Input from the page: a key held across tick 300, so the two sides agree on a match the
    // page's input is in (lockstep and rollback both wait for, or replay, every slot's input).
    await chrome.until("globalThis.zigame.frameCount() >= 240", "tick 240", 30000);
    await chrome.key("down", "KeyD");
    const held = await chrome.evaluate("[...globalThis.zigame.input.held]");
    await chrome.until("globalThis.zigame.frameCount() >= 330", "tick 330", 30000);
    await chrome.key("up", "KeyD");

    // Two digest lines on each side (ticks 300 and 600: ten seconds of match).
    const deadline = Date.now() + 40000;
    const pageLines = () => chrome.console.map((line) => line.text);
    for (;;) {
      const theirs = digestsOf(pageLines());
      const ours = digestsOf(host.lines);
      const shared = [...theirs.keys()].filter((tick) => ours.has(tick));
      if (shared.length >= 2 || Date.now() > deadline) break;
      await wait(250);
    }
    const ours = digestsOf(host.lines);
    const theirs = digestsOf(pageLines());
    const shared = [...theirs.keys()].filter((tick) => ours.has(tick)).sort((a, b) => a - b);
    const differ = shared.filter((tick) => ours.get(tick) !== theirs.get(tick));
    result.digests = shared.map((tick) => ({ tick, host: ours.get(tick), page: theirs.get(tick) }));
    check("match: the host and the page log the same digest at every tick both logged (at least two)", shared.length >= 2 && differ.length === 0,
      result.digests.map((row) => `tick ${row.tick} ${row.host}${row.host === row.page ? " =" : ` ≠ ${row.page}`}`).join(", ") || "no shared tick");
    check("match: the page held a key across tick 300 (its input is in the match both sides agree on)", held.length > 0, `held: ${held.join(", ")}`);
    const desyncs = [...host.lines, ...pageLines()].filter((line) => /DESYNC/.test(line));
    check("match: no DESYNC line on either side", desyncs.length === 0, desyncs[0] ?? "");
    const moved = host.lines.find((line) => /player 1 joined|match started/.test(line));
    check("host: the page joined as a player over ws://", Boolean(moved), moved ?? host.lines.slice(-3).join(" / "));
    result.frames = await chrome.evaluate("globalThis.zigame.frameCount()");

    // The host goes: by its PID.
    const stopped = Date.now();
    process.kill(host.child.pid, "SIGTERM");
    await host.exited;
    await chrome.until("globalThis.zigame.net.state() === 'host-gone'", "the page to see the host gone", 15000);
    result.host_gone_ms = Date.now() - stopped;
    const goneText = await chrome.evaluate("document.getElementById('zigame-message').textContent");
    check("browser: the host stopped, the page says the host has left", /host has left/.test(goneText), `${result.host_gone_ms} ms: "${goneText}"`);

    // Nobody at that port now.
    await chrome.navigate(`${server.url}index.html?project=game&join=${encodeURIComponent(joinUrl)}&saves=off`);
    await chrome.until("globalThis.zigame?.net?.state?.() === 'unreachable'", "the page to give up on a dead port", 15000);
    const deadText = await chrome.evaluate("document.getElementById('zigame-message').textContent");
    check("browser: a page joining a port nobody listens on says it could not reach the host", /Could not reach the host/.test(deadText), `"${deadText}"`);
  } finally {
    if (host.child.exitCode === null && host.child.signalCode === null) process.kill(host.child.pid, "SIGTERM");
    await chrome?.close();
    await new Promise((resolve) => (server ? server.server.close(resolve) : resolve()));
    fs.writeFileSync(path.join(outDir, "host.log"), host.lines.join("\n"));
    if (chrome) fs.writeFileSync(path.join(outDir, "page.log"), chrome.console.map((line) => `[${line.type}] ${line.text}`).join("\n"));
    fs.rmSync(scratch, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
  return result;
}

// ---- 3. a dedicated server, bots and a page ---------------------------------------------------

// Player N walks at 3 m/s on its own slot's actions. The server (`zigame.net.role()` is "host"
// there; a page or a bot is a "client") says where every body is once a second.
const servePlayerScript = `function on_start(self)
  self.state.slot = self:get("PlayerSlot").slot
  self.state.ticks = 0
end
function on_update(self, dt)
  local input = zigame.input.player(self.state.slot)
  local x, z = input.axis("Horizontal"), 0
  if input.action("right") then x = x + 1 end
  if input.action("left") then x = x - 1 end
  if input.action("fire") then z = z - 1 end
  local v = zigame.physics.get_velocity(self.id)
  if v then zigame.physics.set_velocity(self.id, { x = x * 3, y = v.y, z = z * 3 }) end
  self.state.ticks = self.state.ticks + 1
  if zigame.net.role() == "host" and self.state.ticks % 60 == 0 then
    local p = self:get("Transform").position
    print(string.format("body %d at %.2f %.2f", self.state.slot, p.x, p.z))
  end
end
`;

/** The served game: the empty template, a floor, four player bodies and two crates, all replicated. */
function makeServedGame(project, env) {
  const zg = (...argv) => execFileSync(zigame, argv, { env, stdio: ["ignore", "pipe", "pipe"] });
  zg("new", project, "--template", "empty", "--name", "Net Check");
  fs.mkdirSync(path.join(project, "scripts"), { recursive: true });
  fs.writeFileSync(path.join(project, "scripts", "player.lua"), servePlayerScript);
  // Players pass through each other: another player is drawn in the past, so a bump would be a correction.
  const manifestPath = path.join(project, "project.json");
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  manifest.collision = { layers: ["default", "players"], ignore: [["players", "players"]] };
  fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
  zg("scene", project, "spawn", "Floor", JSON.stringify({ Transform: { position: [0, 0, 0], scale: [40, 1, 40] }, MeshRenderer: { mesh: "plane", material: "ground" }, RigidBody: { motion: "static" }, Collider: { shape: "plane" } }));
  for (let slot = 1; slot <= 4; slot += 1) {
    zg("scene", project, "spawn", `Player${slot}`, JSON.stringify({
      Transform: { position: [slot * 3 - 8, 0.4, -4] },
      MeshRenderer: { mesh: "cube", material: "blue" },
      RigidBody: { motion: "dynamic", mass: 2, friction: 0.4, restitution: 0.1, lock_rotation: true },
      Collider: { shape: "box", size: [0.4, 0.4, 0.4], layer: "players" },
      PlayerSlot: { slot },
      Script: { path: "scripts/player.lua" },
      Replicated: {},
    }));
  }
  for (const [index, x] of [-3, 3].entries()) {
    zg("scene", project, "spawn", `Crate${index + 1}`, JSON.stringify({ Transform: { position: [x, 0.3, 6] }, MeshRenderer: { mesh: "cube", material: "orange" }, RigidBody: { motion: "dynamic", mass: 1, friction: 0.6, restitution: 0.1 }, Collider: { shape: "box", size: [0.3, 0.3, 0.3] }, Replicated: {} }));
  }
}

const bodyLine = /body (\d+) at (-?[\d.]+) (-?[\d.]+)/;
/** Where the server last said body `slot` was, among `lines`: { x, z } or null. */
function bodyAt(lines, slot) {
  for (let at = lines.length - 1; at >= 0; at -= 1) {
    const found = lines[at].match(bodyLine);
    if (found && Number(found[1]) === slot) return { x: Number(found[2]), z: Number(found[3]) };
  }
  return null;
}
const syncLine = /net: tick (\d+) digest [0-9a-f]{16} \(state sync: (\d+) snapshots, (\d+) late inputs, corrections (\d+) max ([\d.]+) cm mean ([\d.]+) cm/;

async function servePhase() {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-web-serve-"));
  const env = scratchEnv(scratch);
  const project = path.join(scratch, "game");
  makeServedGame(project, env);

  const server = startZigame(["serve", project, "--bind", "127.0.0.1", "--port", "0", "--ws-port", "0", "--max-players", "4", "--seconds", "180"], env,
    /serving .* on 127\.0\.0\.1:\d+ and ws:\/\/127\.0\.0\.1:(\d+)/, "the server");
  const bots = [];
  let pages = null;
  let chrome = null;
  const result = { game: "served", model: "state_sync" };
  try {
    const wsPort = await server.port;
    const udp = server.lines.map((line) => line.match(/on (127\.0\.0\.1:\d+) and ws:/)).find(Boolean)[1];
    const joinUrl = `ws://127.0.0.1:${wsPort}`;
    result.server = { udp, ws: joinUrl };
    check("server: `zigame serve --ws-port 0` takes WebSocket joiners beside UDP, and says both addresses", wsPort > 0, server.lines.find((line) => /serving/.test(line)));

    // Two bots: one over UDP, one over ws://.
    for (const [seed, address] of [[1, udp], [2, joinUrl]]) {
      bots.push(startZigame(["net", "join", project, address, "--headless", "--bot", "--seed", String(seed), "--seconds", "150"], env,
        /net: match started/, `the bot over ${address}`));
    }
    await Promise.all(bots.map((bot) => bot.port));
    const botsJoined = bots.map((bot) => bot.lines.find((line) => /joined as player/.test(line)) ?? "");
    check("bots: one bot over UDP and one over ws://, neither naming a model, play the server's state sync", botsJoined.every((line) => /the host plays state_sync/.test(line)), botsJoined.join(" / "));

    pages = await serveGame({ project, wasm });
    chrome = await launchBrowser({ width: 640, height: 400, scale: 1 });
    result.browser = chrome.version;
    // A link names no model unless asked: the server's, as its welcome names it.
    const pageUrl = (asked = null) => `${pages.url}index.html?project=game&join=${encodeURIComponent(joinUrl)}${asked ? `&model=${asked}` : ""}&saves=off`;

    const opened = Date.now();
    await chrome.navigate(pageUrl());
    const reached = await chrome.until("globalThis.zigame?.state === 'failed' ? 'failed' : (globalThis.zigame?.net?.state?.() === 'playing' && 'playing')", "the page to play", 30000);
    if (reached === "failed") throw new Error(`the page failed: ${await chrome.evaluate("globalThis.zigame.error")}`);
    result.open_to_playing_ms = Date.now() - opened;
    result.page_times = await chrome.evaluate("globalThis.zigame.net.times");
    check(`browser: the page joins the server from a ?join=ws:// link and plays, page open to playing under ${joinBar / 1000} s`, result.open_to_playing_ms < joinBar,
      `open → playing ${result.open_to_playing_ms} ms (${result.browser})`);
    const pageLines = () => chrome.console.map((line) => line.text);
    const joinedLine = pageLines().find((line) => /net: joined as player \d+/.test(line));
    const slot = Number(joinedLine?.match(/joined as player (\d+)/)?.[1] ?? 0);
    result.page_slot = slot;
    check("browser: the page has a slot of its own beside the two bots", slot >= 1 && slot <= 4, joinedLine ?? pageLines().slice(-3).join(" / "));

    // The page holds D for two seconds (the "right" action and the Horizontal axis: 6 m/s); its
    // body moves on the server.
    const settle = Date.now() + 2500;
    while (Date.now() < settle && !bodyAt(server.lines, slot)) await wait(100);
    await wait(1200);
    const before = bodyAt(server.lines, slot);
    const beforeLine = server.lines.length;
    await chrome.key("down", "KeyD");
    await wait(2000);
    await chrome.key("up", "KeyD");
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline && !server.lines.slice(beforeLine).some((line) => bodyLine.test(line) && Number(line.match(bodyLine)[1]) === slot)) await wait(100);
    await wait(1500);
    const after = bodyAt(server.lines, slot);
    result.page_body = { before, after };
    check("server: the page's held key moved its own body on the server (by more than 3 m)", before && after && after.x - before.x > 3,
      before && after ? `x ${before.x} → ${after.x} m` : `no body ${slot} line in the server's log`);

    // Ten seconds of match, so the page logs its state-sync line at least twice.
    const linesDeadline = Date.now() + 20000;
    while (Date.now() < linesDeadline && pageLines().filter((line) => syncLine.test(line)).length < 2) await wait(250);
    const sync = pageLines().map((line) => line.match(syncLine)).filter(Boolean).map((found) => ({ tick: Number(found[1]), snapshots: Number(found[2]), corrections: Number(found[4]), max_cm: Number(found[5]), mean_cm: Number(found[6]) }));
    result.page_sync = sync;
    const worst = sync.reduce((most, row) => Math.max(most, row.max_cm), 0);
    check("browser: the page reads the server's snapshots and its corrections stay small (max under 10 cm)", sync.length >= 2 && sync.at(-1).snapshots > 100 && worst < 10,
      sync.map((row) => `tick ${row.tick}: ${row.snapshots} snapshots, ${row.corrections} corrections, max ${row.max_cm} cm, mean ${row.mean_cm} cm`).join("; ") || "no state-sync line on the page");
    const desyncs = [...server.lines, ...bots.flatMap((bot) => bot.lines), ...pageLines()].filter((line) => /DESYNC/.test(line));
    check("match: no DESYNC line on the server, the bots or the page", desyncs.length === 0, desyncs[0] ?? "");
    const players = server.lines.filter((line) => /^server: /.test(line)).at(-1);
    result.server_line = players;

    // A link asking for another model: refused, the server's model named.
    await chrome.navigate(pageUrl("lockstep"));
    await chrome.until("globalThis.zigame?.net?.state?.() === 'refused'", "the server to refuse a lockstep page", 20000);
    const refusedText = await chrome.evaluate("document.getElementById('zigame-message').textContent");
    check("browser: a page whose link asks for lockstep is refused, told the server plays state_sync and which link joins",
      /refused the join: the host plays state_sync, and this joined as lockstep/.test(refusedText) && /without &model=/.test(refusedText), `"${refusedText}"`);
    const turned = server.lines.find((line) => /turned away a joiner at ws:\/\/.*: it joined as lockstep, and this match is state_sync/.test(line));
    check("server: it says it turned a lockstep joiner away, and plays on", Boolean(turned) && server.child.exitCode === null, turned ?? server.lines.slice(-3).join(" / "));

    // The page joins again, then the server stops (by its PID).
    const again = Date.now();
    await chrome.navigate(pageUrl());
    await chrome.until("globalThis.zigame?.net?.state?.() === 'playing'", "the page to play again", 30000);
    result.rejoin_to_playing_ms = Date.now() - again;
    check(`browser: the page joins the running server again (open to playing under ${joinBar / 1000} s)`, result.rejoin_to_playing_ms < joinBar, `${result.rejoin_to_playing_ms} ms`);
    const stopped = Date.now();
    process.kill(server.child.pid, "SIGTERM");
    await server.exited;
    await chrome.until("globalThis.zigame.net.state() === 'host-gone'", "the page to see the server gone", 15000);
    result.host_gone_ms = Date.now() - stopped;
    const goneText = await chrome.evaluate("document.getElementById('zigame-message').textContent");
    check("browser: the server stopped, the page says the host has left", /host has left/.test(goneText), `${result.host_gone_ms} ms: "${goneText}"`);
  } finally {
    for (const child of [server.child, ...bots.map((bot) => bot.child)]) {
      if (child.exitCode === null && child.signalCode === null) process.kill(child.pid, "SIGTERM");
    }
    await Promise.all([server.exited, ...bots.map((bot) => bot.exited)]);
    await chrome?.close();
    await new Promise((resolve) => (pages ? pages.server.close(resolve) : resolve()));
    fs.writeFileSync(path.join(outDir, "server.log"), server.lines.join("\n"));
    bots.forEach((bot, index) => fs.writeFileSync(path.join(outDir, `bot${index + 1}.log`), bot.lines.join("\n")));
    if (chrome) fs.writeFileSync(path.join(outDir, "page.log"), chrome.console.map((line) => `[${line.type}] ${line.text}`).join("\n"));
    fs.rmSync(scratch, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
  return result;
}

// ---- 4. the page's module, without a browser ---------------------------------------------------

/** Has the game begin its level again every `ticks` ticks, on every machine in the same one. */
function beginAgainEvery(ticks, project, env) {
  fs.mkdirSync(path.join(project, "scripts"), { recursive: true });
  fs.writeFileSync(path.join(project, "scripts", "begin_again.lua"), `function on_start(self) self.state.ticks = 0 end
function on_update(self, dt)
  self.state.ticks = self.state.ticks + 1
  if self.state.ticks == ${ticks} then zigame.scene.load(zigame.scene.loaded()[1]) end
end
`);
  execFileSync(zigame, ["scene", project, "spawn", "BeginAgain", JSON.stringify({ Script: { path: "scripts/begin_again.lua" } })], { env, stdio: ["ignore", "pipe", "pipe"] });
}

async function modulePhase() {
  const serving = args.includes("--serve");
  const [bots, ticks, own, again] = [Number(option("--bots", "0")), option("--ticks", "660"), option("--project"), Number(option("--again", "0"))];
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "zigame-web-module-"));
  const env = scratchEnv(scratch);
  const project = path.join(scratch, "game");
  if (own) fs.cpSync(own, project, { recursive: true });
  else makeGame(project, env);
  if (again > 0) beginAgainEvery(again, project, env);

  const result = { game: own ?? example ?? template, model: serving ? "state_sync" : model, bots, again };
  const common = ["--port", "0", "--ws-port", "0", "--seconds", "300"];
  const sides = {};
  try {
    sides.host = startZigame(serving
      ? ["serve", project, "--bind", "127.0.0.1", ...common]
      : ["net", "host", project, "--headless", "--model", model, "--players", String(2 + bots), ...common], env,
    /(?:hosting|serving) .* and ws:\/\/127\.0\.0\.1:(\d+)/, "the host");
    const joinUrl = `ws://127.0.0.1:${await sides.host.port}`;
    for (let bot = 1; bot <= bots; bot += 1) {
      const name = `bot${bot}`;
      sides[name] = startZigame(["net", "join", project, joinUrl, "--headless", "--bot", "--seed", String(bot), "--seconds", "300"], env, /net: joined as player/, name);
      await sides[name].port;
    }
    sides.module = startZigame([path.join(repoRoot, "tools", "web", "net_module.mjs"), "--wasm", wasm, "--project", project, "--join", joinUrl, "--ticks", ticks], env,
      /net: match started/, "the module", process.execPath);
    await sides.module.port;
    const ended = await Promise.race([sides.module.exited, wait(60000 + Number(ticks) * 100)]);
    result.module = ended ? sides.module.lines.at(-1) : "it does not end";
    check(`module: it plays the match to tick ${ticks}`, ended?.code === 0, result.module);

    const desyncs = Object.values(sides).flatMap((side) => side.lines).filter((line) => /DESYNC/.test(line));
    check("match: no DESYNC line on any side", desyncs.length === 0, desyncs[0] ?? "");
    // In state sync a client's world is the host's as far as it is told of it, never bit for bit.
    const digests = digestsOf(sides.module.lines);
    for (const [name, side] of Object.entries(sides)) {
      if (serving || name === "module") continue;
      const shared = [...digestsOf(side.lines)].filter(([tick]) => digests.has(tick));
      check(`match: the module and ${name} log the same digest at every tick both logged (at least two)`,
        shared.length >= 2 && shared.every(([tick, digest]) => digests.get(tick) === digest),
        shared.map(([tick, digest]) => `tick ${tick} ${digest}${digests.get(tick) === digest ? " =" : ` ≠ ${digests.get(tick)}`}`).join(", ") || "no shared tick");
    }
  } finally {
    for (const [name, side] of Object.entries(sides)) {
      if (side.child.exitCode === null && side.child.signalCode === null) process.kill(side.child.pid, "SIGTERM");
      await side.exited;
      fs.writeFileSync(path.join(outDir, `${name}.log`), side.lines.join("\n"));
    }
    fs.rmSync(scratch, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
  return result;
}

fs.mkdirSync(outDir, { recursive: true });
unitChecks();
let result = {};
if (!args.includes("--unit")) {
  if (!offline() && !args.includes("--any-network")) {
    console.log("net_check: this machine has a network besides loopback; run it under `unshare -rn` (see the header) or pass --any-network");
    process.exit(2);
  }
  try {
    for (const [what, file] of [["zigame", zigame], ["the web module", wasm]]) {
      if (!fs.existsSync(file)) throw new Error(`${what} is not built: ${file}`);
    }
    result = await (args.includes("--module") ? modulePhase() : args.includes("--serve") ? servePhase() : twoProcesses());
  } catch (error) {
    check("ran", false, error.message);
  }
}
const failed = checks.filter((entry) => !entry.ok);
fs.writeFileSync(path.join(outDir, "result.json"), JSON.stringify({ ...result, checks }, null, 2));
console.log(`${checks.length - failed.length}/${checks.length} checks passed; ${path.relative(repoRoot, outDir)}/result.json`);
process.exit(failed.length === 0 ? 0 : 1);
