//! **One project playing in a browser tab** (docs/WEB.md -> "The web
//! game"): what `zigame run` does for a window (`runtime/standalone.zig`),
//! minus SDL. The page owns the canvas, the keyboard, the pointer and the
//! gamepads; it reports them as they happen and calls `frame` once per
//! animation frame. It owns the speakers too: the mixer is the `no_device`
//! engine, made at the page's rate, and the page pulls the mix (`pullAudio`)
//! into its AudioWorklet (docs/WEB.md -> "Sound"). Everything here is plain
//! engine code over a `Session`, so the native `zig build test` covers it, and
//! the `wasm32-wasi` module root (`src/web/host.zig`) is only the exports over
//! it.
//!
//! Frame shape — the standalone window's, step for step:
//!
//!   1. the input the page reported becomes this frame's `HostInput`: keys held
//!      (and any key tapped since the last stepped frame, so a tap shorter
//!      than a frame still counts once), the pointer, the pads reported this
//!      frame, and the pointer's movement as `mousedx`/`mousedy`;
//!   2. the `KeyFeed` hands that to the scripts' snapshot, where the project's
//!      input map turns it into actions;
//!   3. `Session.advance(dt)` runs the fixed 1/60 s steps the elapsed time
//!      makes (a stall is clamped to a quarter second, as natively);
//!   4. a scene load that stopped play plays again (`resumeGameAfterLoad`), and
//!      a `quit_game` row ends the game.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const story_ops = @import("../ops/story_ops.zig");
const api = @import("../ops/api.zig");
const blocking_io = @import("../util/blocking_io.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const physics = @import("../physics/physics.zig");
const audio = @import("../audio/audio.zig");
const components = @import("../components/mod.zig");
const keys = @import("keys.zig");
const pads = @import("pads.zig");
const spoken = @import("spoken.zig");
const ui_frame = @import("ui_frame.zig");
const touch = @import("touch.zig");
const touch_layout = @import("../project/touch_layout.zig");
const input_ops = @import("../ops/input_ops.zig");
const player_ops = @import("../ops/player_ops.zig");
const last_device = @import("../runtime/last_device.zig");
const harness = @import("../harness/harness.zig");
const window_ops = @import("../ops/window_ops.zig");
const language_ops = @import("../ops/language_ops.zig");
const engine_version = @import("../version.zig").engine;

const Session = ops_mod.Session;
const log = @import("../util/log.zig").scoped(.web);

/// Joining a match from the page (docs/WEB.md -> "Joining a match").
pub const net = @import("net.zig");

/// Longest real time one frame may fold into the simulation: a tab that was
/// in the background must not fast-forward the game (the standalone window's
/// `max_frame_seconds`).
pub const max_frame_seconds: f64 = 0.25;

/// Most notches of the wheel one frame takes, however long the page slept.
const max_notches: f32 = 40;

/// The page's mix is interleaved **stereo**: two floats per frame, left then
/// right — what the Session's mixer makes (`AudioEngine.Options.channels`) and
/// what the page's AudioWorklet plays.
pub const audio_channels: u32 = 2;

/// The most frames one `pullAudio` hands over: ~170 ms at 48 kHz, twice the
/// lead the page keeps, so one call per animation frame is the normal case.
/// A bigger ask is clamped and the page asks again for the rest.
pub const max_audio_frames: u32 = 8192;

/// The mix rate when the page names none: the Session's own (and every
/// native host's), 48 kHz.
pub const default_audio_rate: u32 = 48_000;

/// The mix rates a page may ask for — Web Audio's usual range, all of which
/// miniaudio mixes (`MA_MIN_SAMPLE_RATE` .. `MA_MAX_SAMPLE_RATE` is wider).
pub const min_audio_rate: u32 = 8_000;
pub const max_audio_rate: u32 = 192_000;

/// The rate a page asking for `requested` Hz is mixed at: exactly that when it
/// is in `min_audio_rate` .. `max_audio_rate`, else `default_audio_rate` (0,
/// "no preference", included). The page then makes its `AudioContext` at the
/// answer, so the only resampling is miniaudio's, per clip.
pub fn audioRateFor(requested: u32) u32 {
    if (requested < min_audio_rate or requested > max_audio_rate) return default_audio_rate;
    return requested;
}

/// Why a game could not start. The ABI answers each with its own code
/// (`startCode`), and the log line before it says the rest.
pub const StartError = error{
    /// Physics bodies in a 3D project, and no Jolt in this build.
    NeedsJolt,
} || Session.OpenError || api.Error;

/// What the page needs to know about the start: open, load, play.
pub const Options = struct {
    /// Where the project is — for the page, the WASI preopen `/game`.
    project_dir: []const u8,
    /// The canvas in physical pixels (what the screens are laid out for).
    width: u32,
    height: u32,
    /// The mix rate, in Hz: the page's `AudioContext.sampleRate`, so what the
    /// mixer makes plays with no resampling after it (`audioRateFor` decides
    /// what is accepted).
    audio_rate: u32 = default_audio_rate,
};

fn leaveToPage(_: *anyopaque, _: []const u8) void {}

/// One open project, playing.
pub const Host = struct {
    session: *Session,
    /// Remembers what the scripts were told last frame, to release it.
    feed: input_map.KeyFeed = .{},
    /// Keys held right now, by `keys.table` index (latched by key events).
    held_keys: KeySet = .empty,
    /// Keys that went down since the last STEPPED frame, so a press and a
    /// release between two frames still reach the game for one step.
    tapped_keys: KeySet = .empty,
    /// Where the pointer is, in canvas pixels; null while it is off the canvas.
    pointer: ?[2]f32 = null,
    /// Where it was on the last frame, for `mousedx`/`mousedy`.
    last_pointer: ?[2]f32 = null,
    /// The mouse's motion no step has had.
    look: input_map.Look = .{},
    /// The pointer's buttons held (bit 0 left, 1 right, 2 middle).
    buttons: u32 = 0,
    /// Buttons that went down since the last stepped frame.
    tapped_buttons: u32 = 0,
    /// Notches the wheel turned since then.
    wheel: f32 = 0,
    /// Whether a finger is on the game's picture and on its touch controls,
    /// and whether one was since the last stepped frame.
    fingers: [finger_places]bool = @splat(false),
    tapped_finger: bool = false,
    /// Each pad as the page reported it THIS frame; a pad not reported again
    /// is released, exactly as an unplugged SDL controller is.
    pads: pads.Desk = .{},
    /// What waits for the page's voice.
    spoken: spoken.Spoken = .{},
    /// What everyone but player 1 at this machine holds, and their feeds.
    others: local_players.OtherPlayers = .{},
    /// A `quit_game` row ran: the page closes the game (or shows its own end).
    quit: bool = false,
    /// Host frames so far (animation frames, not simulation steps).
    frames: u64 = 0,
    /// The last `uiFrame` document, kept until the next one (the page reads it
    /// out of the module's memory).
    ui_json: ?std.Io.Writer.Allocating = null,
    /// Who draws the 3D models on the screens; null where nothing is drawn.
    pictures: ?ui_frame.Pictures = null,
    /// The last `touchJson` document, kept until the next call.
    touch_json: ?std.Io.Writer.Allocating = null,
    /// The recording `startRecording` began, or null: what the page fed the
    /// game, as `zigame run --record` writes it.
    recording: ?*harness.Replay = null,
    /// What the recording already holds, so a held input costs one row.
    recorded: local_players.Recorded = .{},
    /// The last `recordingText`, kept until the next call.
    recording_text: ?std.Io.Writer.Allocating = null,
    /// The page's connection to the host it joined (`join`), if any.
    browser: ?*net.Browser = null,

    pub const KeySet = std.StaticBitSet(keys.count);

    /// Open the project, load its default scene and start the game the way
    /// `zigame run` does: playing, with the scene's start screens up.
    ///
    /// A 3D project whose start scene has physics bodies is **refused** with
    /// `error.NeedsJolt` and one sentence in the log (`physics.jolt_unavailable`):
    /// without Jolt its bodies would never move, and a game that silently
    /// does not work is worse than one that says why it will not start.
    pub fn start(allocator: std.mem.Allocator, options: Options) StartError!Host {
        const session = try Session.open(allocator, blocking_io.io(), options.project_dir);
        errdefer session.deinit();
        session.ui_width = options.width;
        session.ui_height = options.height;
        // A browser tab is a window host: its frames are drawn between the
        // last two fixed steps (docs/RENDERING.md -> "Smooth motion").
        session.present_smoothly = true;
        // The mixer at the page's rate before anything plays through it.
        retuneAudio(session, audioRateFor(options.audio_rate));
        try session.loadDefaultScene();
        if (session.physics == null and hasPhysicsBodies(&session.world)) {
            log.err("{s} cannot start: {s}", .{ session.project.manifest().name, physics.world.jolt_unavailable });
            return error.NeedsJolt;
        }
        // A person holds the page's controls: a local match begins on the join screen.
        session.local_people = true;
        // The page copies and pastes itself: the engine keeps nothing of its own.
        session.useClipboard(.{ .ctx = session, .write = leaveToPage });
        try session.startGame();
        log.info("{s}: playing at {d}x{d} ({d} entities)", .{
            session.project.manifest().name,
            options.width,
            options.height,
            session.world.entityCount(),
        });
        return .{ .session = session };
    }

    /// Close the project.
    pub fn deinit(self: *Host) void {
        if (self.ui_json) |*json| json.deinit();
        if (self.touch_json) |*json| json.deinit();
        if (self.recording_text) |*text| text.deinit();
        if (self.recording) |recording| {
            self.session.recorder = null;
            recording.deinit();
            self.session.host_allocator.destroy(recording);
        }
        const allocator = self.session.allocator;
        self.session.deinit();
        // After the Session: its live driver sends its leaving through the page's connection.
        if (self.browser) |browser| browser.destroy(allocator);
        self.* = undefined;
    }

    /// **What the page paints over the canvas this frame**: the HUD labels
    /// and the screens' widgets as JSON (`ui_frame.zig`), laid out for the
    /// canvas. Valid until the next call; empty on out-of-memory (logged).
    pub fn uiFrame(self: *Host) []const u8 {
        const json = if (self.ui_json) |*existing| existing else blk: {
            self.ui_json = .init(self.session.host_allocator);
            break :blk &self.ui_json.?;
        };
        // A frame with no step (a fast display, the first frame) must not show
        // "{coins}": the bindings are resolved first, as `screenshot` does.
        // Display only — the resolved text is not part of the digest.
        self.session.resolveBindings();
        ui_frame.writeWith(self.session.host_allocator, self.session, self.session.ui_width, self.session.ui_height, self.pictures, json) catch {
            log.err("the screens and the HUD were not written: out of memory", .{});
            json.clearRetainingCapacity();
        };
        return json.written();
    }

    /// A key went down (`down`) or up. `code` is a `keys.table` index; one past
    /// the table is ignored (a page newer than this module).
    pub fn key(self: *Host, code: u32, down: bool) void {
        if (code >= keys.count) return;
        self.held_keys.setValue(code, down);
        if (!down) return;
        self.tapped_keys.set(code);
        if (keys.at(code)) |found| self.session.keyTyped(found.name);
    }

    /// What this person's keyboard has printed on a key, one character: what a
    /// prompt shows for it (docs/CONTROLS.md → "Button prompts"). The key
    /// keeps its name in the input map.
    pub fn keyPrint(self: *Host, code: u32, character: u32) void {
        const pressed = keys.at(code) orelse return;
        self.session.players.prints.set(pressed.name, std.math.cast(u21, character) orelse return);
    }

    /// The pointer is at (`x`, `y`) canvas pixels with `buttons` held (bit 0
    /// left, 1 right, 2 middle — `MouseEvent.buttons`). A negative or
    /// non-finite coordinate means it left the canvas.
    pub fn pointerAt(self: *Host, x: f32, y: f32, buttons: u32) void {
        const inside = std.math.isFinite(x) and std.math.isFinite(y) and x >= 0 and y >= 0;
        self.pointer = if (inside) .{ x, y } else null;
        const pressed = buttons & ~self.buttons;
        self.buttons = buttons & 0b111;
        self.tapped_buttons |= pressed & 0b111;
    }

    /// The wheel turned: more than 0 is away from the person.
    pub fn wheelTurned(self: *Host, notches: f32) void {
        if (!std.math.isFinite(notches)) return;
        self.wheel = std.math.clamp(self.wheel + notches, -max_notches, max_notches);
    }

    /// Typed or pasted on the page, into the field that is typed in.
    pub fn typeText(self: *Host, text: []const u8) void {
        self.session.typeText(text);
    }

    /// What the browser's input method has so far (`Session.composeText`).
    pub fn composeText(self: *Host, text: []const u8, chosen_at: u32, length: u32) void {
        self.session.composeText(text, chosen_at, length);
    }

    /// What is chosen in that field, which the page puts on the clipboard: it may do
    /// so only while the browser handles the key that asked.
    pub fn chosenText(self: *Host) []const u8 {
        return self.session.chosenText();
    }

    /// Where a finger can be: on the game's picture, on its touch controls.
    pub const finger_places = 2;

    /// **A finger is on the glass** (`down`) at `place`, or not any more: what
    /// the next press is, a touch and no mouse and no controller, for whoever
    /// is told what a player holds (`runtime/last_device.zig`). The first word
    /// of it, up or down, says this screen can be touched at all.
    pub fn finger(self: *Host, place: u32, down: bool) void {
        self.session.settings_page.touch = true;
        if (place >= finger_places) return;
        self.fingers[place] = down;
        self.tapped_finger = self.tapped_finger or down;
    }

    fn touched(self: *const Host) bool {
        return self.tapped_finger or self.pads.reports[pads.touch_pad] != null or std.mem.indexOfScalar(bool, &self.fingers, true) != null;
    }

    /// Pad `pad`'s state for this frame; `pads.touch_pad` is the touch controls,
    /// and anything past it is ignored.
    pub fn gamepad(self: *Host, pad: u32, report: pads.Report) void {
        self.pads.report(pad, report);
    }

    /// What the page knows of pad `pad`: who made it (`pads.Maker`) and which
    /// motors the browser can reach (1 in the hands, 2 in the triggers). Told
    /// before its first report, and again when it changes.
    pub fn gamepadAbout(self: *Host, pad: u32, maker: u32, motors: u32) void {
        if (pad < pads.max_pads) self.pads.about[pad] = .of(maker, motors);
    }

    /// The rumble the game asked of pad `pad` since the page last looked, or
    /// null. Asked once per animation frame, for each controller it reports.
    pub fn takeRumble(self: *Host, pad: u32) ?pads.Rumble {
        return self.pads.takeRumble(pad);
    }

    /// The next thing to say aloud, or null (`spoken.Spoken.take`).
    pub fn takeSpoken(self: *Host) ?spoken.Spoken.Line {
        return self.spoken.take();
    }

    /// The canvas changed size (physical pixels): the screens lay out for it.
    pub fn resize(self: *Host, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        self.session.ui_width = width;
        self.session.ui_height = height;
    }

    /// The person's system asks for less movement, or no longer does.
    pub fn lessMotion(self: *Host, is_less: bool) void {
        self.session.screen_state.motion.host_is_still = is_less;
    }

    /// Which languages the person reads, the first one first ("de-AT,en").
    pub fn languages(self: *Host, wished: []const u8) void {
        language_ops.setWished(self.session, wished);
    }

    /// **Join the match at `url`** (`ws://host:port`, a host started with
    /// `zigame net host --ws-port`) as the page asked; the page opens its
    /// socket to the same URL and moves the bytes (`net.zig`).
    pub fn join(self: *Host, url: []const u8, model: ?net.Model) net.JoinError!void {
        self.browser = try net.Browser.join(self.session.allocator, self.session, url, model);
    }

    /// **One animation frame**: this frame's input to the scripts, then the
    /// fixed steps `dt_ms` of real time makes. Answers how many steps ran, or
    /// null once the game has quit.
    pub fn frame(self: *Host, dt_ms: f64) ?u32 {
        if (self.quit) return null;
        self.frames += 1;
        // Here and not in `start`, which answers this Host before it has the
        // address it keeps.
        const motors = pads.device(&self.pads);
        if (self.session.haptics == null or self.session.haptics.?.ctx != motors.ctx) self.session.setHaptics(motors);
        const voice = self.spoken.voice();
        if (self.session.voice == null or self.session.voice.?.ctx != voice.ctx) self.session.setVoice(voice);
        self.pads.begin();
        var held = input_map.HostInput{};
        const seconds = if (std.math.isFinite(dt_ms)) std.math.clamp(dt_ms / 1000.0, 0, max_frame_seconds) else 0;
        self.collect(&held, self.session.stepsDue(seconds));
        if (self.session.scriptInput()) |snapshot| self.feed.apply(snapshot, &held);
        self.others.apply(self.session);
        // …and into the recording, when the page asked for one.
        if (self.recording) |recording| {
            recording.recordViewport(self.session.frame, .{ self.session.ui_width, self.session.ui_height }) catch log.err("the recording missed a resize: out of memory", .{});
            recording.recordEdges(self.session.frame, self.session.screen_state.edges) catch log.err("the recording missed a turn of the phone: out of memory", .{});
            self.recorded.note(recording, self.session.frame, &held, &self.others, &self.session.controllers) catch log.err("the recording missed a frame's input: out of memory", .{});
        }

        const steps = self.session.advance(seconds);
        self.look.stepped(steps);
        if (steps > 0) {
            self.tapped_keys = .empty;
            self.tapped_buttons = 0;
            self.wheel = 0;
            self.tapped_finger = false;
        }
        self.pads.end();
        self.last_pointer = self.pointer;

        _ = self.session.pump();
        if (self.session.play_state != .playing) self.session.resumeGameAfterLoad();
        if (self.session.quit_requested) {
            self.quit = true;
            if (self.session.scriptInput()) |snapshot| self.feed.release(snapshot);
            log.info("the game quit after {d} steps", .{self.session.frame});
        }
        return steps;
    }

    /// This frame's `HostInput`, from everything the page reported: player 1's
    /// into `held`, the other players' at this machine into `others`. The frame
    /// runs `steps`.
    fn collect(self: *Host, held: *input_map.HostInput, steps: u32) void {
        var down = self.held_keys;
        down.setUnion(self.tapped_keys);
        var iterator = down.iterator(.{});
        while (iterator.next()) |index| held.add(keys.table[index].name);
        if (self.pointer) |at| {
            const buttons = self.buttons | self.tapped_buttons;
            held.pointer(at[0], at[1], .{ buttons & 1 != 0, buttons & 2 != 0, buttons & 4 != 0 });
            if (self.last_pointer) |before| self.look.into(held, .{ at[0] - before[0], at[1] - before[1] }, steps, self.session.even_look);
        }
        if (self.wheel != 0) held.setAxis(input_map.mouse_wheel_axis, self.wheel);
        self.others.clear();
        const players = local_players.Frame{
            .controllers = &self.session.controllers,
            .first = held,
            .others = &self.others,
            .match = self.session.matchPlayer() != null,
        };
        players.controllers.sync(pads.device(&self.pads));
        for (self.pads.reports[0..pads.max_pads], 0..) |report, index| {
            var one = input_map.HostInput{};
            if (report) |pad| pad.collect(&one) else continue;
            players.deliver(pads.handleOf(index), &one);
        }
        if (self.pads.reports[pads.touch_pad]) |controls| controls.collect(held);
        if (self.touched()) held.add(last_device.touch_key);
        // The keys and the touch controls to the keyboard's seat (the join
        // screen, D50: a touch takes seat 1); the pointer stays player 1's.
        players.finish();
    }

    /// Moves when the touch controls may have to be drawn again: the player
    /// changed their own controls or options.
    pub fn touchRevision(self: *const Host) u32 {
        return self.session.players.revision;
    }

    /// **The touch controls the page draws** (docs/WEB.md -> "Touch
    /// controls"): `project.json` -> `web.touch` over the map player 1 plays
    /// with, in the page's numbers (`touch.zig`), as large and as clear as they
    /// want them and coloured by the game's theme.
    /// Valid until the next call; empty on out-of-memory (logged).
    pub fn touchJson(self: *Host) []const u8 {
        const allocator = self.session.host_allocator;
        const json = if (self.touch_json) |*existing| existing else blk: {
            self.touch_json = .init(allocator);
            break :blk &self.touch_json.?;
        };
        json.clearRetainingCapacity();
        // A change since the last step is not in the player's map yet.
        if (!self.session.input_rows.known) input_ops.lendRows(self.session);
        var layout = touch_layout.fromManifestJson(allocator, self.session.project.manifest_text, player_ops.mapOf(self.session, 1), null) catch {
            log.err("the touch controls were not written: out of memory", .{});
            return "";
        };
        if (self.session.strings.lookup("touch.skip")) |own| layout.skip = .init(own, touch_layout.max_label_len);
        // What a prompt calls a button is what is written on it.
        self.session.players.glass = layout;
        const look: touch.Look = .{
            .size = player_ops.optionOf(self.session, 1, .touch_size),
            .opacity = player_ops.optionOf(self.session, 1, .touch_opacity),
            .mirrored = player_ops.optionOf(self.session, 1, .touch_mirrored) != 0,
        };
        touch.write(&layout, look, &self.session.theme, &json.writer) catch {
            log.err("the touch controls were not written: out of memory", .{});
            json.clearRetainingCapacity();
        };
        return json.written();
    }

    /// **What the touch controls' Skip button presses now** (`touch.codeOf`), 0 while
    /// there is no film its player may skip: the film says which action it is.
    pub fn touchSkip(self: *Host) u32 {
        const name = story_ops.skipAction(self.session) orelse return 0;
        const action = player_ops.mapOf(self.session, 1).find(name) orelse return 0;
        const send = touch_layout.sendFor(action) orelse return 0;
        return touch.codeOf(&send);
    }

    pub const RecordError = error{
        /// The game has stepped: a replay starts from the scene as loaded,
        /// so a recording begun later could never be replayed.
        AlreadyStepped,
        OutOfMemory,
    };

    /// **Record what the page feeds the game**, from here on, as `zigame run
    /// --record` does (docs/TESTING.md -> "Replays"): the header (project,
    /// scene, seed, the screens up and the canvas size), then a row per
    /// change of every key, button and axis — a touch control's virtual pad
    /// included — through `Replay.recordHostInput`, the function both native
    /// hosts share. Only before the first step. Starting twice is one recording.
    pub fn startRecording(self: *Host) RecordError!void {
        if (self.recording != null) return;
        if (self.session.frame != 0) return error.AlreadyStepped;
        const allocator = self.session.host_allocator;
        const project = &self.session.project;
        const recording = try allocator.create(harness.Replay);
        errdefer allocator.destroy(recording);
        recording.* = try harness.Replay.init(allocator, .{
            .project = project.manifest().name,
            .project_hash = harness.replay.hashProject(blocking_io.io(), project.root, project.defaultScenePath()),
            .scene = project.defaultScenePath(),
            .seed = self.session.seed,
            .step = Session.fixed_dt,
            .engine = engine_version,
            .actions = true,
        });
        errdefer recording.deinit();
        var names: [harness.replay.max_initial_screens][]const u8 = @splat("");
        self.session.screens.namesOfGame(&names);
        try recording.setInitialScreens(names);
        recording.header.viewport = .{ self.session.ui_width, self.session.ui_height };
        window_ops.record(self.session, recording);
        self.recording = recording;
        self.recorded = .{};
        // Anything injected into the session (none on a page today) lands in it too.
        self.session.recorder = recording;
    }

    /// **The recording so far**, as a `.replay` file: what `startRecording`
    /// began, ending with a row of this frame's state digest — so `zigame run
    /// <project> --replay <file>` runs to here and checks it reached the same
    /// state. Empty when nothing is recording. Valid until the next call.
    pub fn recordingText(self: *Host) []const u8 {
        const recording = self.recording orelse return "";
        const text = if (self.recording_text) |*existing| existing else blk: {
            self.recording_text = .init(self.session.host_allocator);
            break :blk &self.recording_text.?;
        };
        text.clearRetainingCapacity();
        recording.addDigest(self.session.frame, self.session.stateDigest()) catch {
            log.err("the recording was not written: out of memory", .{});
            return "";
        };
        defer recording.entries.items.len -= 1;
        recording.writeTo(&text.writer) catch {
            log.err("the recording was not written: out of memory", .{});
            text.clearRetainingCapacity();
        };
        return text.written();
    }

    /// The state digest (docs/TESTING.md -> "The state digest"): the number a
    /// native `zigame run --replay --digest` prints for the same frame.
    pub fn digest(self: *const Host) u64 {
        return self.session.stateDigest();
    }

    /// Simulation steps since the game started (the replay's frame number).
    pub fn frameCount(self: *const Host) u64 {
        return self.session.frame;
    }

    /// The rate the mix is made at, in Hz; 0 when the game has no mixer
    /// (miniaudio did not start: the game plays silent).
    pub fn audioRate(self: *const Host) u32 {
        const engine = self.session.audio orelse return 0;
        return engine.sampleRate();
    }

    /// **The page's next block of the mix**: up to `frames` frames of
    /// interleaved stereo f32 written to the front of `out` (clamped to what
    /// `out` holds). Answers the frames written; 0 without a mixer.
    ///
    /// This is the `no_device` engine's `readFrames`: it mixes on demand and
    /// never writes the world, so pulling (or not) cannot move a digest. The
    /// page asks for exactly the lead its AudioWorklet is short of, so the mix
    /// keeps pace with the audio clock and never runs ahead of the game.
    pub fn pullAudio(self: *Host, out: []f32, frames: u32) u32 {
        const engine = self.session.audio orelse return 0;
        // The page plays two channels; a mixer made any other way is not
        // handed over (the Session and `retuneAudio` both make it stereo).
        if (engine.channels() != audio_channels) return 0;
        const room: usize = out.len / audio_channels;
        const wanted = @min(@as(usize, frames), room);
        if (wanted == 0) return 0;
        const written = engine.readFrames(out[0 .. wanted * audio_channels]);
        return @intCast(written);
    }
};

/// Make the session's mixer again at `rate`, before the scene loads: what
/// `Session.opSetAudioSettings` does for new buses (a new engine, then the
/// Session's pointer and the scripts' moved to it), keeping everything else
/// the old one had. Nothing is playing yet, so nothing is lost. A mixer that
/// cannot be made at that rate leaves the old one (48 kHz) in place: the
/// page then makes its `AudioContext` at that rate instead.
fn retuneAudio(session: *Session, rate: u32) void {
    const previous = session.audio orelse return;
    if (previous.sampleRate() == rate) return;
    const replacement = audio.AudioEngine.create(session.allocator, .{
        .mode = previous.mode,
        .buses = previous.buses,
        .sample_rate = rate,
        .channels = audio_channels,
        .project_dir = session.project.root,
    }) catch |err| {
        log.warn("the mixer stays at {d} Hz: it could not be made at {d} Hz ({s})", .{ previous.sampleRate(), rate, @errorName(err) });
        return;
    };
    session.audio = replacement;
    if (session.scripts) |scripts| scripts.audio = replacement;
    previous.destroy();
}

/// Whether anything in `world` is a physics body: what makes a 3D project
/// need Jolt, rather than merely being described as 3D.
pub fn hasPhysicsBodies(world: *const @import("../ecs/world.zig").World) bool {
    inline for (.{ components.RigidBody, components.Collider, components.CharacterBody }) |Body| {
        if (world.entitiesWith(Body).len != 0) return true;
    }
    return false;
}

/// The ABI's answer to a failed `zigame_web_start` (docs/WEB.md -> "The ABI").
pub fn startCode(err: StartError) i32 {
    return switch (err) {
        error.NeedsJolt => -2,
        error.NotAProject, error.InvalidManifest, error.FileNotFound => -1,
        else => -3,
    };
}

test {
    _ = @import("game_host_tests.zig");
    _ = @import("net.zig");
}
