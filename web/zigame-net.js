// Joining a match from the page (docs/WEB.md -> "Joining a match"): the page's own WebSocket to a
// host started with `zigame net host <dir> --ws-port N`, and the bytes moved between it and the
// game module. zigame.js calls `connectNet` once the game has started, when the page's URL has
// `?join=ws://<host>:<port>` (no `&model=`: the page plays the host's sync model, which the host's
// welcome names, so a shared link never carries the wrong one; `&model=lockstep|rollback|state_sync`
// names one, and a host on another refuses the join), and
// `pump()` after every frame.
//
// The module imports nothing for this; it exports a datagram block and a few calls
// (src/web/host.zig): after a frame, every datagram it hands out (`zigame_web_net_out`) goes as
// one binary message — only once the socket is open, so the first ones wait in the module; every
// binary message that arrives goes in (`zigame_web_net_in`); the socket's state is reported
// (`zigame_web_net_socket`), and the module answers what to tell the person
// (`zigame_web_net_state`). One datagram is at most `maxDatagram` bytes; a longer message is not a
// zigame host's and is dropped.

/** The longest datagram, either way (`transport.max_datagram`). */
export const maxDatagram = 1200;

/** `zigame_web_join`'s sync models, by name. */
export const netModels = { lockstep: 0, rollback: 1, state_sync: 2 };

/** `zigame_web_join`'s number for a link without `&model=`: the page plays the host's model. */
export const hostModel = 3;

/** `zigame_web_net_state`'s answers. */
export const netStates = ["none", "connecting", "waiting", "playing", "unreachable", "host-gone", "stopped", "refused"];

/** The page's socket states (`zigame_web_net_socket`). */
const socketState = { connecting: 0, open: 1, closed: 2, failed: 3 };

const encoder = new TextEncoder();
const decoder = new TextDecoder();

/**
 * The URL a `?join=` value names: `ws://` or `wss://` as written, or a bare `host:port` with the
 * page's own security (`wss://` on an https page, whose browser refuses a plain `ws://`). Throws
 * an Error whose message the page shows.
 */
export function joinTarget(join, pageProtocol = "http:") {
  const text = String(join ?? "").trim();
  if (text.length === 0) throw new Error("the link's join= is empty: it should be ws://<host>:<port>");
  if (/^[a-z][a-z0-9+.-]*:\/\//i.test(text) && !/^wss?:\/\//i.test(text)) throw new Error(`the link's join=${text} is not a ws:// address`);
  const secure = pageProtocol === "https:";
  const url =/^wss?:\/\//i.test(text) ? text : `${secure ? "wss" : "ws"}://${text}`;
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error(`the link's join=${text} is not a ws://<host>:<port> address`);
  }
  if (parsed.protocol !== "ws:" && parsed.protocol !== "wss:") throw new Error(`the link's join=${text} is not a ws:// address`);
  if (!parsed.hostname) throw new Error(`the link's join=${text} names no host`);
  if (secure && parsed.protocol === "ws:") {
    throw new Error(`this page is https, and a browser joins only wss:// from it; ${text} is plain ws:// (put a TLS proxy in front of the host, or open the page over http)`);
  }
  return url;
}

/** What the page says for each state; null hides the message. */
export function netMessage(state, url, note = "") {
  switch (state) {
    case "connecting": return `Joining the game at ${url}…`;
    case "waiting": return `Joined ${url}. Waiting for the host to start the match…`;
    case "playing": return null;
    case "unreachable": return `Could not reach the host at ${url}. Is it running (zigame net host <game> --ws-port <port>), and can this device reach that address?`;
    case "host-gone": return "The host has left the game: the connection closed. Reload the page to join again.";
    case "stopped": return `The match stopped${note ? `: ${note}` : "."} Reload the page to join again.`;
    case "refused": return refusedMessage(url, note);
    default: return null;
  }
}

/**
 * A refusal's message: the host's reason (the module's note), and for another sync model the
 * link that would join: the same link without `&model=`, which plays the host's.
 */
function refusedMessage(url, note) {
  const model = /^the host plays (lockstep|rollback|state_sync)\b/.exec(note)?.[1];
  const hint = model ? " Open the link without &model= to join it: the page then plays the host's." : "";
  return `The host at ${url} refused the join${note ? `: ${note}` : ""}.${hint}`;
}

const joinErrors = {
  [-1]: "the game has not started",
  [-2]: "the join address or the model is not one the game takes",
  [-3]: "a match is already live in this game",
  [-4]: "the game could not set up the join (its log says why)",
};

/**
 * Join the match at `url` (from `joinTarget`) with `model` (a `netModels` name; none or empty plays
 * the host's, `hostModel`). Returns
 * `{ url, pump(), state(), close(), times, error }`: `error` is set (and nothing else works) when
 * the join could not start. `show(text)` puts a message over the game (null hides it); `now()`
 * times the join (`times.requested`, `open`, `joined`, `playing`, in `now()`'s units).
 */
export function connectNet({ exports, url, model = null, show = () => {}, WebSocketClass = globalThis.WebSocket, now = () => globalThis.performance?.now() ?? Date.now() }) {
  const times = { requested: now(), open: null, joined: null, playing: null, closed: null };
  const failed = (text) => ({ url, error: text, times, pump() {}, state: () => "none", close() {} });
  if (typeof exports.zigame_web_join !== "function") return failed("this game module was built without joining (rebuild it with this page)");
  const code = !model ? hostModel : Object.hasOwn(netModels, model) ? netModels[model] : undefined;
  if (code === undefined) return failed(`the link's model=${model} is not lockstep, rollback or state_sync`);
  const urlBytes = encoder.encode(url);
  const memory = () => new Uint8Array(exports.memory.buffer);
  memory().set(urlBytes, exports.zigame_web_join_url() >>> 0);
  const joined = exports.zigame_web_join(urlBytes.length, code);
  if (joined !== 0) return failed(`The game could not join ${url}: ${joinErrors[joined] ?? `it answered ${joined}`}.`);
  if (typeof WebSocketClass !== "function") return failed("this browser has no WebSocket");

  let opened = false;
  let socket;
  try {
    socket = new WebSocketClass(url);
  } catch (error) {
    exports.zigame_web_net_socket(socketState.failed);
    return failed(`The browser would not open ${url}: ${error.message}`);
  }
  socket.binaryType = "arraybuffer";
  socket.onopen = () => {
    opened = true;
    times.open = now();
    exports.zigame_web_net_socket(socketState.open);
  };
  socket.onmessage = (event) => {
    if (!(event.data instanceof ArrayBuffer) || event.data.byteLength > maxDatagram) return;
    memory().set(new Uint8Array(event.data), exports.zigame_web_net_block() >>> 0);
    exports.zigame_web_net_in(event.data.byteLength);
  };
  socket.onclose = () => {
    times.closed = now();
    exports.zigame_web_net_socket(opened ? socketState.closed : socketState.failed);
    update();
  };

  let shown = null;
  const state = () => netStates[exports.zigame_web_net_state()] ?? "none";
  const note = () => {
    const pointer = exports.zigame_web_net_note() >>> 0;
    return pointer === 0 ? "" : decoder.decode(memory().slice(pointer, pointer + (exports.zigame_web_net_note_len() >>> 0)));
  };
  const update = () => {
    const current = state();
    if (current === "waiting" && times.joined === null) times.joined = now();
    if (current === "playing") {
      if (times.joined === null) times.joined = now();
      if (times.playing === null) times.playing = now();
    }
    if (current === shown) return;
    shown = current;
    show(netMessage(current, url, current === "stopped" || current === "refused" ? note() : ""));
  };
  const pump = () => {
    if (socket.readyState === 1) {
      const block = exports.zigame_web_net_block() >>> 0;
      for (let length = exports.zigame_web_net_out(); length >= 0; length = exports.zigame_web_net_out()) {
        socket.send(memory().slice(block, block + length));
      }
    }
    update();
  };
  update();
  return { url, error: null, times, pump, state, note, close: () => socket.close() };
}
