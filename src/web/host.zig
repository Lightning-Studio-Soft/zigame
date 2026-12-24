//! **The `wasm32-wasi` module a page loads** (docs/WEB.md -> "The ABI").
//! Only the exports live here; what they do is `web/game_host.zig`, in the
//! core tier, and `canvas_view.zig` (the drawing). The module is a WASI
//! *reactor*: the page instantiates it with a WASI implementation that
//! preopens the project at `/game` and the WebGPU bridge's `wgpu` imports,
//! calls `_initialize` once, then these.
//!
//! Every export is safe to call in any order: before `zigame_web_start` (or
//! after a start that failed) they do nothing and answer the "not started"
//! value their comment names.
const std = @import("std");
const zigame = @import("zigame");
const canvas_view = @import("canvas_view.zig");

const web = zigame.web;

/// Logs go to WASI's stderr (fd 2), one line each: the page's WASI shim shows
/// them (the console), and Node's prints them. `info` and up: a game logs
/// little per frame, and a web build with no log is undebuggable.
pub const std_options: std.Options = .{
    .log_level = .info,
    .logFn = webLog,
};

fn webLog(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buffer: [2048]u8 = undefined;
    const prefix = comptime "[" ++ @tagName(scope) ++ "] " ++ level.asText() ++ ": ";
    const line = std.fmt.bufPrint(&buffer, prefix ++ format ++ "\n", args) catch blk: {
        // Too long for the buffer: say so rather than drop the line.
        const cut = prefix ++ "(log line longer than 2 KB)\n";
        break :blk cut;
    };
    _ = std.c.write(2, line.ptr, line.len);
}

/// A panic says what it was on stderr, then traps — the page sees a
/// `RuntimeError: unreachable` with the reason already in its console. (The
/// default handler takes std's stderr lock, whose wasm futex needs `atomics`.)
pub const panic = std.debug.FullPanic(webPanic);

fn webPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = first_trace_address;
    const prefix = "[web] panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, message.ptr, message.len);
    _ = std.c.write(2, "\n", 1);
    @trap();
}

/// The one game this module plays.
var host: ?web.Host = null;
/// Where it is drawn; null when the page has no WebGPU (the game still plays).
var view: ?*canvas_view.CanvasView = null;

/// The ABI version (`web.abi_version`): the first thing a page reads.
export fn zigame_web_version() u32 {
    return web.abi_version;
}

/// Open the project at the WASI preopen `/game` and start it for a
/// `width` x `height` canvas (physical pixels). 0 on success; -1 no project
/// there (or a broken `project.json`), -2 a 3D-physics project and a module
/// built without Jolt (`-Dweb-jolt=false`), -3 anything else, -4 already
/// started. The log says which.
export fn zigame_web_start(width: u32, height: u32) i32 {
    if (host != null) return -4;
    // A shipped game never writes into its own folder; on the web the
    // folder is the page's.
    zigame.project.project_mod.setSideFilesDefault(false);
    host = web.Host.start(std.heap.c_allocator, .{
        .project_dir = "/game",
        .width = width,
        .height = height,
        .audio_rate = audio_rate,
    }) catch |err| {
        std.log.err("the game did not start: {s}", .{@errorName(err)});
        return web.game_host.startCode(err);
    };
    view = canvas_view.CanvasView.create(std.heap.c_allocator, width, height, "/game") catch |err| blk: {
        switch (err) {
            error.NoInstance => std.log.info("no WebGPU behind the wgpu imports: playing without drawing", .{}),
            else => std.log.err("the canvas cannot be drawn ({s}); playing without drawing", .{@errorName(err)}),
        }
        break :blk null;
    };
    if (view) |canvas| host.?.pictures = canvas.models.pictures();
    return 0;
}

/// One animation frame: `dt_ms` of real time since the last one, then the
/// world drawn into the canvas. Answers the simulation steps it ran (0 is
/// normal on a fast display), -1 before a start, -2 once the game has quit (a
/// `quit_game` row).
export fn zigame_web_frame(dt_ms: f64) i32 {
    const live = &(host orelse return -1);
    const steps = live.frame(dt_ms) orelse return -2;
    if (view) |canvas| _ = canvas.draw(live.session);
    return @intCast(@min(steps, std.math.maxInt(i32)));
}

/// Key `code` (an index into the module's key table) went down (`down` != 0)
/// or up.
export fn zigame_web_key(code: u32, down: u32) void {
    const live = &(host orelse return);
    live.key(code, down != 0);
}

/// This person's keyboard has `character` (a Unicode code point) printed on
/// key `code`: what a prompt shows for it. The page tells the ones it knows,
/// and learns the others as they are pressed.
export fn zigame_web_key_print(code: u32, character: u32) void {
    const live = &(host orelse return);
    live.keyPrint(code, character);
}

/// How many keys the table holds.
export fn zigame_web_key_count() u32 {
    return web.keys.count;
}

/// The `KeyboardEvent.code` of key `index` (NUL-terminated, in the module's
/// memory), or 0 past the end. The page builds its `code -> index` map from it.
export fn zigame_web_key_code(index: u32) ?[*:0]const u8 {
    const key = web.keys.at(index) orelse return null;
    return key.code.ptr;
}

/// The engine's name for key `index` (`"Left Shift"`), or 0 past the end: what
/// a replay row or the input map calls it.
export fn zigame_web_key_name(index: u32) ?[*:0]const u8 {
    const key = web.keys.at(index) orelse return null;
    return key.name.ptr;
}

/// The pointer is at (`x`, `y`) canvas pixels with `buttons` held
/// (`MouseEvent.buttons`: 1 left, 2 right, 4 middle). Negative: it left.
export fn zigame_web_pointer(x: f32, y: f32, buttons: u32) void {
    const live = &(host orelse return);
    live.pointerAt(x, y, buttons);
}

/// The wheel turned `notches` over the canvas since the last call: more than 0
/// is away from the person. A turn between two frames still reaches one step.
export fn zigame_web_wheel(notches: f32) void {
    const live = &(host orelse return);
    live.wheelTurned(notches);
}

/// Where the page puts a text before `zigame_web_text` and `zigame_web_compose`:
/// `zigame_web_text_room` bytes of UTF-8.
export fn zigame_web_text_block() [*]u8 {
    return &text_block;
}

export fn zigame_web_text_room() u32 {
    return text_block.len;
}

/// The first `len` bytes of the block were typed or pasted: they go into the field
/// that is typed in (`typing` in the document of `zigame_web_ui`).
export fn zigame_web_text(len: u32) void {
    const live = &(host orelse return);
    live.typeText(text_block[0..@min(len, text_block.len)]);
}

/// …are what the browser's input method has so far, of which `length` characters
/// from `start` are being chosen. 0 bytes when it is done.
export fn zigame_web_compose(len: u32, start: u32, length: u32) void {
    const live = &(host orelse return);
    live.composeText(text_block[0..@min(len, text_block.len)], start, length);
}

/// What is chosen in the field, for the page to copy: a pointer into the module's
/// memory, valid until the next call; 0 when it is nothing, or a password's.
/// `zigame_web_chosen_len` is its length.
export fn zigame_web_chosen() ?[*]const u8 {
    const live = &(host orelse return null);
    const text = live.chosenText();
    chosen_len = @intCast(text.len);
    return if (text.len == 0) null else text.ptr;
}

export fn zigame_web_chosen_len() u32 {
    return chosen_len;
}

var text_block: [16 * 1024]u8 = undefined;
var chosen_len: u32 = 0;

/// Pad `pad` (0-3) this frame: `buttons` bit `i` is Standard Gamepad button
/// `i`; sticks `-1 … 1` (down positive), triggers `0 … 1`. Report every
/// connected pad once per animation frame, before `zigame_web_frame`; a pad
/// not reported is released.
export fn zigame_web_gamepad(
    pad: u32,
    buttons: u32,
    left_x: f32,
    left_y: f32,
    right_x: f32,
    right_y: f32,
    left_trigger: f32,
    right_trigger: f32,
) void {
    const live = &(host orelse return);
    live.gamepad(pad, .{
        .buttons = buttons,
        .left_x = left_x,
        .left_y = left_y,
        .right_x = right_x,
        .right_y = right_y,
        .left_trigger = left_trigger,
        .right_trigger = right_trigger,
    });
}

/// What the page knows of pad `pad` (0-3): who made it (0 it cannot tell, 1
/// Xbox, 2 PlayStation, 3 Nintendo, 4 Steam Deck), which picks the pictures in a
/// prompt, and the motors the browser can reach (1 in the hands, 2 in the
/// triggers). Told before the pad's first report, and again when it changes.
export fn zigame_web_gamepad_about(pad: u32, maker: u32, motors: u32) void {
    const live = &(host orelse return);
    live.gamepadAbout(pad, maker, motors);
}

var rumble: web.pads.Rumble = .{};

/// The rumble the game has asked of pad `pad` since the last call: five `f32`
/// (low, high, left trigger, right trigger, each 0 … 1, and the seconds; all 0
/// stops it) in the module's memory until the next call, or 0 for none.
export fn zigame_web_rumble(pad: u32) ?*const web.pads.Rumble {
    const live = &(host orelse return null);
    rumble = live.takeRumble(pad) orelse return null;
    return &rumble;
}

var spoken: web.spoken.Spoken.Line = .{};

/// The next thing to say aloud to a player who has the menus read to them, or 0
/// for nothing: UTF-8 in the module's memory until the next call, `!` before
/// what cuts the last line short (alone: be quiet) and `+` before what waits
/// for it. `zigame_web_spoken_len` is its length. Asked until it answers 0.
export fn zigame_web_spoken() ?[*]const u8 {
    const live = &(host orelse return null);
    spoken = live.takeSpoken() orelse return null;
    return &spoken.bytes;
}

export fn zigame_web_spoken_len() u32 {
    return @intCast(spoken.len);
}

/// Where this frame's screens and HUD are, as JSON (`web/ui_frame.zig`): a
/// pointer into the module's memory, valid until the next call; 0 before a
/// start. `zigame_web_ui_len` is its length. The page paints it over the canvas.
export fn zigame_web_ui() ?[*]const u8 {
    const live = &(host orelse return null);
    const json = live.uiFrame();
    ui_len = @intCast(json.len);
    return json.ptr;
}

/// The length of the document `zigame_web_ui` last answered.
export fn zigame_web_ui_len() u32 {
    return ui_len;
}

var ui_len: u32 = 0;

/// Put one picture of a 3D model on the screens, by its number in that document (the first of
/// a widget's `model`), into the canvas `#zigame-models`, where the page copies it from before
/// its task ends (docs/WEB.md -> "3D models on the screens"). 0 when there is none.
export fn zigame_web_model(picture: u32) u32 {
    const canvas = view orelse return 0;
    return @intFromBool(canvas.models.show(picture));
}

/// A finger is (`down` != 0) or is no longer on the game's picture (`place`
/// 0) or on its touch controls (1): a prompt then shows what is on the glass.
/// The first call says this screen can be touched, which the player's own
/// settings have a page for.
export fn zigame_web_finger(place: u32, down: u32) void {
    const live = &(host orelse return);
    live.finger(place, down != 0);
}

/// Moves when `zigame_web_touch` may answer something else: the player changed
/// a control, or how large and how clear the buttons on the glass are.
export fn zigame_web_touch_revision() u32 {
    const live = &(host orelse return 0);
    return live.touchRevision();
}

/// The touch controls the page draws, as JSON (`web/touch.zig`: the stick,
/// the buttons and the Standard Gamepad button or key each sends, the game's
/// colours): a pointer into the module's memory, valid until the next call; 0
/// before a start. `zigame_web_touch_len` is its length (docs/WEB.md ->
/// "Touch controls").
export fn zigame_web_touch() ?[*]const u8 {
    const live = &(host orelse return null);
    const json = live.touchJson();
    touch_len = @intCast(json.len);
    return json.ptr;
}

/// The length of the document `zigame_web_touch` last answered.
export fn zigame_web_touch_len() u32 {
    return touch_len;
}

var touch_len: u32 = 0;

/// What the touch controls' Skip button presses now (`touch.codeOf`): 0 while no
/// film is on that its player may skip (docs/WEB.md -> "Touch controls").
export fn zigame_web_touch_skip() u32 {
    const live = &(host orelse return 0);
    return live.touchSkip();
}

/// Record what the page feeds the game from now on, as `zigame run --record`
/// does: 0 recording (or already); -1 before a start; -2 the game has already
/// stepped (a replay starts from the scene as loaded, so call this before the
/// first `zigame_web_frame`); -3 out of memory.
export fn zigame_web_record() i32 {
    const live = &(host orelse return -1);
    live.startRecording() catch |err| return switch (err) {
        error.AlreadyStepped => -2,
        error.OutOfMemory => -3,
    };
    return 0;
}

/// The recording so far as a `.replay` file (UTF-8 JSON Lines, ending with
/// this frame's digest): a pointer valid until the next call, 0 when nothing
/// is recording. `zigame_web_recording_len` is its length.
export fn zigame_web_recording() ?[*]const u8 {
    const live = &(host orelse return null);
    const text = live.recordingText();
    recording_len = @intCast(text.len);
    if (text.len == 0) return null;
    return text.ptr;
}

/// The length of the file `zigame_web_recording` last answered.
export fn zigame_web_recording_len() u32 {
    return recording_len;
}

var recording_len: u32 = 0;

/// The canvas is now `width` x `height` physical pixels.
export fn zigame_web_resize(width: u32, height: u32) void {
    const live = &(host orelse return);
    live.resize(width, height);
    if (view) |canvas| canvas.resize(width, height);
}

/// What of the canvas is under a phone's notch or its home bar, from its left, top, right
/// and bottom, in physical pixels (docs/UI.md -> "Every window"). The page says it again
/// whenever the canvas is another size or the phone is turned.
export fn zigame_web_edges(left: f32, top: f32, right: f32, bottom: f32) void {
    const live = &(host orelse return);
    live.session.setEdges(.{ left, top, right, bottom });
}

/// Which languages the person reads, the first one first (`navigator.languages`), as `len`
/// bytes in `zigame_web_text_block`: what a game that speaks several begins in for a player
/// who has not chosen one (docs/UI.md -> "In more than one language").
export fn zigame_web_languages(len: u32) void {
    const live = &(host orelse return);
    live.languages(text_block[0..@min(len, text_block.len)]);
}

/// Whether the person's system asks for less movement (`prefers-reduced-motion`): what a
/// player who has chosen nothing in the game gets (docs/UI.md -> "Movement").
export fn zigame_web_less_motion(is_less: u32) void {
    const live = &(host orelse return);
    live.lessMotion(is_less != 0);
}

/// The state digest right now — equal to what a native `zigame run --replay
/// --digest` prints for the same frame of the same input. 0 before a start.
export fn zigame_web_digest() u64 {
    const live = &(host orelse return 0);
    return live.digest();
}

/// Simulation steps since the game started (a replay's frame number).
export fn zigame_web_frame_count() u64 {
    const live = &(host orelse return 0);
    return live.frameCount();
}

/// The rate `zigame_web_start` makes the mixer at (`zigame_web_audio_rate`).
var audio_rate: u32 = web.game_host.default_audio_rate;

/// Where `zigame_web_audio` writes the mix: interleaved stereo f32, room for
/// `max_audio_frames` frames. Static, so its address never moves.
var audio_block: [web.game_host.max_audio_frames * web.game_host.audio_channels]f32 = @splat(0);

/// The mix rate, in Hz. Before `zigame_web_start`, `rate` (the page's
/// `AudioContext.sampleRate`) is the rate the mixer will be made at when
/// miniaudio can mix it (8-192 kHz, else 48 kHz); `rate` 0 only asks. After
/// the start the rate is fixed and `rate` is ignored. Answers the rate the mix
/// is (or will be) made at — the page makes its context at exactly that — and
/// 0 once started when the game has no mixer.
export fn zigame_web_audio_rate(rate: u32) u32 {
    if (host) |*live| return live.audioRate();
    if (rate != 0) audio_rate = web.game_host.audioRateFor(rate);
    return audio_rate;
}

/// Mix the next `frames` frames (at most `max_audio_frames`, 8192) into the
/// buffer `zigame_web_audio_buffer` points at, interleaved stereo f32, and
/// answer how many it wrote: 0 before a start or without a mixer. The mix
/// only advances when this is called, and calling it never changes the game.
export fn zigame_web_audio(frames: u32) u32 {
    const live = &(host orelse return 0);
    return live.pullAudio(&audio_block, frames);
}

/// The address of the mix buffer in the module's memory (valid for the
/// module's life; read the frames `zigame_web_audio` answered from it).
export fn zigame_web_audio_buffer() [*]const f32 {
    return &audio_block;
}

// ---- Joining a match (docs/WEB.md -> "Joining a match") -------------------
// The page writes the `ws://` URL into `zigame_web_join_url()`, calls
// `zigame_web_join`, opens its own WebSocket to that URL and then moves the
// bytes: after each frame it sends every datagram `zigame_web_net_out`
// hands it (one binary message each, only while the socket is open), hands
// in every binary message that arrives (`zigame_web_net_in`), and reports
// the socket's state (`zigame_web_net_socket`). The module imports nothing
// for it.

/// Where the page writes the join URL (`net.max_url` bytes).
var join_url: [web.game_host.net.max_url]u8 = undefined;
/// The one datagram passing between the page and the module, either way.
var net_block: [web.game_host.net.max_datagram]u8 = undefined;

/// Where the page writes the join URL before `zigame_web_join`.
export fn zigame_web_join_url() [*]u8 {
    return &join_url;
}

/// Join the match at the URL in `zigame_web_join_url()` (`len` bytes) with
/// sync model `model`: 0 lockstep, 1 rollback, 2 state sync, 3 the host's
/// (`net.host_model`: a link without `&model=`, which names none). 0
/// joining; -1 before a start; -2 not a `ws://` or `wss://` URL, or a model
/// unknown; -3 a match is already live; -4 anything else (the log says).
export fn zigame_web_join(len: u32, model: u32) i32 {
    const live = &(host orelse return -1);
    if (len > join_url.len) return -2;
    const chosen = web.game_host.net.modelFor(model) catch return -2;
    live.join(join_url[0..len], chosen) catch |err| return switch (err) {
        error.BadUrl => -2,
        error.AlreadyLive => -3,
        else => blk: {
            std.log.err("the join did not start: {s}", .{@errorName(err)});
            break :blk -4;
        },
    };
    return 0;
}

/// The datagram block the page reads from and writes to.
export fn zigame_web_net_block() [*]u8 {
    return &net_block;
}

/// The next datagram for the page to send, copied into the block: its
/// length, or -1 when none is waiting (or the socket is not open).
export fn zigame_web_net_out() i32 {
    const live = &(host orelse return -1);
    const browser = live.browser orelse return -1;
    const length = browser.takeOutgoing(&net_block) orelse return -1;
    return @intCast(length);
}

/// A binary message of `len` bytes arrived; the page put it in the block.
/// Longer than the block is dropped.
export fn zigame_web_net_in(len: u32) void {
    const live = &(host orelse return);
    const browser = live.browser orelse return;
    if (len > net_block.len) {
        browser.deliver(&(@as([net_block.len + 1]u8, undefined)));
        return;
    }
    browser.deliver(net_block[0..len]);
}

/// The page's socket changed: 0 connecting, 1 open, 2 closed after it had
/// opened, 3 failed (closed before it opened).
export fn zigame_web_net_socket(state: u32) void {
    const live = &(host orelse return);
    const browser = live.browser orelse return;
    browser.setSocket(@fromBackingInt(@intCast(state)));
}

/// What the page tells the person (`net.Status`): 0 no join, 1 connecting,
/// 2 waiting for the host to start, 3 playing, 4 the host could not be
/// reached, 5 the host is gone, 6 the match stopped, 7 the host refused the
/// join (`zigame_web_net_note` says why, for 6 and 7).
export fn zigame_web_net_state() u32 {
    const live = &(host orelse return 0);
    const browser = live.browser orelse return 0;
    return @backingInt(browser.status(live.session));
}

/// Why the match stopped, in a few words (`zigame_web_net_note_len` bytes).
export fn zigame_web_net_note() ?[*]const u8 {
    const live = &(host orelse return null);
    const match = live.session.net_live orelse return null;
    return match.noteText().ptr;
}

export fn zigame_web_net_note_len() u32 {
    const live = &(host orelse return 0);
    const match = live.session.net_live orelse return 0;
    return @intCast(match.noteText().len);
}
