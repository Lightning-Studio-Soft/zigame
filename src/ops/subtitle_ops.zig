//! **Subtitles in a running game** (docs/AUDIO.md → "Subtitles"): the words
//! `subtitles.json` gives the project's sounds, the lines a script says, those of
//! a film and of whoever talks in passing (`talk_ops.saidOver`), and the widgets
//! they are drawn as.
//!
//! Every door a sound starts by tells `heard`, and an `AudioSource` is watched
//! for its switch as the mixer watches it: with or without a sound device, so
//! a play test sees the lines a player reads. Each is a `subtitle` row in the
//! trace, whether the player has subtitles on or not.
//!
//! Only for the eye: nothing here is world state, and no script can ask what
//! is up. With no file and no script that says anything it costs one look a
//! step.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const film_ops = @import("film_ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const player_ops = @import("player_ops.zig");
const talk_ops = @import("talk_ops.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const file = @import("../project/subtitles.zig");
const math = @import("../math/vec.zig");
const scripting = @import("../scripting/scripting.zig");
const subtitles = @import("../runtime/subtitles.zig");
const button_names = @import("../runtime/button_names.zig");
const ui = @import("../ui/mod.zig");
const button_run = @import("../ui/button_run.zig");
const subtitle_box = @import("../ui/subtitle_box.zig");
const world_label = @import("../ui/world_label.zig");
const letters = @import("../util/letters.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Session = ops_mod.Session;

/// How far away something is as near as the player's own voice, in metres.
const own_reach: f32 = 1.5;
/// The most letters of a line in its trace row, which has 176 bytes.
const most_told = 80;

/// What an `AudioSource` was doing after the last step.
const Source = struct {
    on: bool,
    /// A number for its clip: another one is another sound.
    clip: u64,
};

pub const State = struct {
    /// Null in a project without the file.
    book: ?file.Book = null,
    now: subtitles.Subtitles = .{},
    sources: std.AutoArrayHashMapUnmanaged(Entity, Source) = .empty,
    /// Whether the game has said anything since it was opened: with the file,
    /// how a page knows there is something to turn on or off.
    used: bool = false,
    /// The project has films or conversations, whose words are read as well.
    tells: bool = false,
    /// The lines as they were drawn last; the widgets borrow them.
    drawn: [subtitles.max_rows]subtitle_box.Drawn = undefined,
    reloads: u32 = 0,
    failures: u32 = 0,

    /// Whether this game has subtitles at all.
    pub fn isUsed(self: *const State) bool {
        return self.used or self.tells or self.book != null;
    }
};

/// Free what a session has of them.
pub fn deinit(self: *Session) void {
    const state = &self.subtitles;
    if (state.book) |*book| book.deinit();
    state.book = null;
    state.sources.deinit(self.allocator);
}

/// Read the project's file. One that does not load is no file, and says so.
pub fn load(self: *Session) void {
    self.subtitles.tells = self.project.exists("timelines") or self.project.exists("talks");
    const read = readBook(self) catch |err| {
        return log.warn("{s}: not read ({s}); its sounds have no words", .{ file.file_name, @errorName(err) });
    };
    replace(self, read);
}

fn readBook(self: *Session) !?file.Book {
    const bytes = self.project.readFile(self.allocator, file.file_name, file.max_bytes) catch |err| return switch (err) {
        error.FileNotFound => null,
        else => err,
    };
    defer self.allocator.free(bytes);
    return try file.read(self.allocator, bytes, null);
}

/// Another file's words: what is up stays, what was to come had the old
/// file's numbers.
fn replace(self: *Session, book: ?file.Book) void {
    const state = &self.subtitles;
    if (state.book) |*old| old.deinit();
    state.book = book;
    state.now.waiting_count = 0;
}

/// The file changed on disk while the project is open.
pub fn reload(self: *Session) void {
    const state = &self.subtitles;
    const read = readBook(self) catch |err| {
        state.failures += 1;
        return log.warn("{s}: not reloaded ({s}); the loaded words stay", .{ file.file_name, @errorName(err) });
    };
    replace(self, read);
    state.reloads += 1;
    log.info("{s} reloaded from disk: {d} sound(s) with words", .{ file.file_name, if (state.book) |book| book.sounds.len else 0 });
}

/// Every sound was cut: what they were saying goes too.
pub fn clear(self: *Session) void {
    self.subtitles.now.clear();
    self.subtitles.sources.clearRetainingCapacity();
}

fn stepsASecond() f32 {
    return @round(1 / Session.fixed_dt);
}

// ─── What says them ────────────────────────────────────────────────────────

/// **A sound started.** Its words come up, if the file has some.
pub fn heard(self: *Session, clip: []const u8, from: subtitles.From, source: ?Entity) void {
    const state = &self.subtitles;
    if (self.play_state == .stopped) return;
    const book = if (state.book) |*held| held else return;
    const sound = book.find(clip) orelse return;
    const number = (@intFromPtr(sound) - @intFromPtr(book.sounds.ptr)) / @sizeOf(file.Sound);
    const run = state.now.newRun();
    for (sound.lines, 0..) |*line, index| {
        if (line.at > 0) {
            state.now.later(.{ .sound = @intCast(number), .line = @intCast(index), .from = from, .source = source, .run = run, .steps = subtitles.stepsOf(line.at, stepsASecond()) });
        } else say(self, .{ .text = line.text, .speaker = line.speaker, .seconds = line.seconds, .from = from, .source = source, .run = run });
    }
}

/// **Somebody says a line**: it comes up, and is a row in the trace.
pub fn say(self: *Session, line: subtitles.Said) void {
    if (self.play_state == .stopped or line.text.len == 0) return;
    self.subtitles.now.say(line, stepsASecond());
    note(self, line);
}

/// The trace's row for a line that comes up: one that is said, or a story's
/// (`talk_ops.saidOver`), which is up for as long as the story is there.
pub fn note(self: *Session, line: subtitles.Said) void {
    self.subtitles.used = true;
    var words: [ui.bindings.max_line + 1]u8 = undefined;
    const shown = letters.whole(asRead(self, line.text, &words), most_told);
    const entity: ?Entity = if (line.source) |source| source else switch (line.from) {
        .entity => |from| from,
        else => null,
    };
    const name = if (entity) |from| self.world.getName(from) orelse "" else "";
    if (line.speaker.len > 0) {
        self.event_log.recordFmt(.subtitle, entity, name, "{{\"text\":{f},\"speaker\":{f}}}", .{ std.json.fmt(shown, .{}), std.json.fmt(line.speaker, .{}) });
    } else self.event_log.recordFmt(.subtitle, entity, name, "{{\"text\":{f}}}", .{std.json.fmt(shown, .{})});
}

/// A line in words alone, a drawn button by its name. In `buffer`, or `line`
/// itself.
pub fn asRead(self: *Session, line: []const u8, buffer: *[ui.bindings.max_line + 1]u8) []const u8 {
    const words = resolved(self, line, buffer);
    if (!button_run.has(words)) return words;
    var drawn: [ui.bindings.max_line + 1]u8 = undefined;
    const kept = letters.whole(words, drawn.len);
    @memcpy(drawn[0..kept.len], kept);
    return button_run.plain(drawn[0..kept.len], .{}, buffer);
}

/// A line as the player reads it: `@key`, `{coins}`, `{action:jump}`.
fn resolved(self: *Session, line: []const u8, buffer: []u8) []const u8 {
    return ui.bindings.resolveLine(line, .{
        .game = &self.world,
        .registry = &self.registry,
        .strings = &self.strings,
        .extra = gameflow_ops.bindingSource(self),
    }, buffer) orelse line;
}

/// One step of the world: lines get older, those of a playing sound come, and
/// a source that was switched on says its own.
pub fn tick(self: *Session) void {
    const state = &self.subtitles;
    state.now.step();
    while (state.now.due()) |waiting| {
        const book = if (state.book) |*held| held else break;
        if (waiting.sound >= book.sounds.len or waiting.line >= book.sounds[waiting.sound].lines.len) continue;
        const line = &book.sounds[waiting.sound].lines[waiting.line];
        say(self, .{ .text = line.text, .speaker = line.speaker, .seconds = line.seconds, .from = waiting.from, .source = waiting.source, .run = waiting.run });
    }
    if (state.book) |*book| {
        if (!book.isEmpty()) watchSources(self);
    }
}

/// `AudioSource.play_on_start` is the switch of a source's sound
/// (docs/AUDIO.md): on is played from its start, off is cut.
fn watchSources(self: *Session) void {
    const state = &self.subtitles;
    for (self.world.entitiesWith(components.AudioSource)) |entity| {
        const source = self.world.getComponent(entity, components.AudioSource) orelse continue;
        const now: Source = .{ .on = source.play_on_start, .clip = std.hash.Wyhash.hash(0, source.getClip()) };
        const found = state.sources.getOrPut(self.allocator, entity) catch return;
        const was: Source = if (found.found_existing) found.value_ptr.* else .{ .on = false, .clip = now.clip };
        found.value_ptr.* = now;
        if (was.on and (!now.on or now.clip != was.clip)) state.now.silence(entity);
        if (!now.on or (was.on and now.clip == was.clip)) continue;
        if (source.spatial and !isNear(self, entity, source.max_distance)) continue;
        heard(self, source.getClip(), if (source.spatial) .{ .entity = entity } else .nowhere, entity);
    }
    // A source that is gone took its sound with it.
    var index: usize = 0;
    while (index < state.sources.count()) {
        const entity = state.sources.keys()[index];
        if (self.world.getComponent(entity, components.AudioSource) != null) {
            index += 1;
            continue;
        }
        if (state.sources.values()[index].on) state.now.silence(entity);
        state.sources.orderedRemoveAt(index);
    }
}

/// Whether what `entity` plays is heard where the listener is.
fn isNear(self: *Session, entity: Entity, reach: f32) bool {
    const at = listenerAt(self) orelse return true;
    const away = world_matrices.transformOf(&self.world, entity).position - at;
    return math.dot3(away, away)[0] <= reach * reach;
}

/// Where the ears are: the scene's listener, or else its camera.
fn listenerAt(self: *Session) ?math.Vec {
    for (self.world.entitiesWith(components.AudioListener)) |entity| {
        const listener = self.world.getComponent(entity, components.AudioListener) orelse continue;
        if (listener.active) return world_matrices.transformOf(&self.world, entity).position;
    }
    const camera = world_label.activeCamera(&self.world) orelse return null;
    return camera.position;
}

/// What `zigame.subtitles` reaches.
pub fn scriptHook(self: *Session) scripting.ScriptRuntime.SubtitleHook {
    return .{ .ctx = self, .heard = scriptHeard, .say = scriptSay, .clear = scriptClear };
}

fn scriptHeard(ctx: *anyopaque, clip: []const u8, at: ?[3]f32) void {
    heard(@ptrCast(@alignCast(ctx)), clip, if (at) |point| .{ .at = point } else .nowhere, null);
}

fn scriptSay(ctx: *anyopaque, line: subtitles.Said) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    var said = line;
    // A run of its own, so an action the host refuses takes it back.
    said.run = self.subtitles.now.newRun();
    say(self, said);
}

fn scriptClear(ctx: *anyopaque) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.subtitles.now.clear();
}

// ─── A match that goes back ────────────────────────────────────────────────

/// **The words before a tick**, as the save of a match that can go back keeps
/// them (`net/state_snapshot.zig`). A tick that runs again says its own again,
/// so what did not happen is not up, and what it had taken the place of is.
pub const Moment = struct {
    now: subtitles.Subtitles,
    sources: @FieldType(State, "sources"),

    pub fn of(allocator: Allocator, session: *const Session) error{OutOfMemory}!Moment {
        const state = &session.subtitles;
        return .{ .now = state.now, .sources = try state.sources.clone(allocator) };
    }

    pub fn deinit(self: *Moment, allocator: Allocator) void {
        self.sources.deinit(allocator);
        self.* = undefined;
    }
};

/// The words as they were then.
pub fn goBack(self: *Session, moment: *const Moment) error{OutOfMemory}!void {
    const state = &self.subtitles;
    state.now = moment.now;
    state.sources.clearRetainingCapacity();
    try state.sources.ensureTotalCapacity(self.allocator, moment.sources.count());
    for (moment.sources.keys(), moment.sources.values()) |entity, source| state.sources.putAssumeCapacity(entity, source);
}

// ─── What they look like ───────────────────────────────────────────────────

/// **The lines as widgets**, for a window of `width` x `height`: over the
/// game's own screens (docs/UI.md → "What is drawn over what"). None when the
/// player turned them off. What a film or somebody in passing says is nearest to the
/// edge, where the newest is.
pub fn appendNodes(self: *Session, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    const state = &self.subtitles;
    if (self.play_state == .stopped or width == 0 or height == 0) return;
    const options = player_ops.onlooker(self);
    if (!options.on(.subtitles)) return;
    const story = talk_ops.saidOver(self);
    var rows = state.now.slice();
    if (story != null and rows.len == subtitles.max_rows) rows = rows[1..];
    const count = rows.len + @intFromBool(story != null);
    if (count == 0) return;
    const names = options.on(.subtitles_speaker);
    var lines: [subtitles.max_rows]subtitle_box.Line = undefined;
    var buffers: [subtitles.max_rows][2][ui.bindings.max_line + 1]u8 = undefined;
    for (rows, lines[0..rows.len], buffers[0..rows.len]) |*row, *line, *buffer| {
        line.* = .{ .text = resolved(self, row.text(), &buffer[0]) };
        if (names) nameOn(self, line, row.speaker(), &buffer[1]);
        if (options.on(.subtitles_direction)) line.turn = turnTo(self, row.from, width, height);
    }
    if (story) |over| {
        const line = &lines[rows.len];
        const buffer = &buffers[rows.len];
        line.* = .{ .text = resolved(self, over.words, &buffer[0]) };
        if (names) nameOn(self, line, over.who, &buffer[1]);
        if (over.color) |own| line.color = own;
    }
    const place: file.Place = if (state.book) |*book| book.place else .bottom;
    try subtitle_box.append(self.allocator, out, &state.drawn, lines[0..count], .{
        .width = width,
        .height = height,
        .font = self.theme.getFont(),
        .larger = @max(options.get(.subtitles_size), options.get(.text_size)),
        .background = options.get(.subtitles_background),
        .place = place,
        .dark = film_ops.barBelow(self, width, height),
        .taken = try talk_ops.takenAt(self, place == .top, width, height),
    });
}

/// Who says it, as the project's file has them, on a line.
fn nameOn(self: *Session, line: *subtitle_box.Line, speaker: []const u8, buffer: []u8) void {
    if (speaker.len == 0) return;
    const book = if (self.subtitles.book) |*held| held else null;
    const listed = if (book) |held| held.speaker(speaker) else null;
    line.speaker = resolved(self, if (listed) |who| who.name else speaker, buffer);
    line.color = file.colorIn(book, speaker);
}

/// Which way to turn to see what is heard; none for what is in the picture
/// already, or is as near as one's own voice.
fn turnTo(self: *Session, from: subtitles.From, width: u32, height: u32) subtitle_box.Turn {
    const point: math.Vec = switch (from) {
        .nowhere => return .none,
        .at => |at| .{ at[0], at[1], at[2], 1 },
        .entity => |entity| at: {
            if (!self.world.isAlive(entity)) return .none;
            break :at world_matrices.transformOf(&self.world, entity).position;
        },
    };
    const camera = world_label.activeCamera(&self.world) orelse return .none;
    const away = point - camera.position;
    if (camera.mode == .perspective and math.dot3(away, away)[0] < own_reach * own_reach) return .none;
    if (world_label.project(camera, point, width, height)) |placed| if (placed.on_screen) return .none;
    const forward = math.normalize3(camera.forward);
    const right = math.normalize3(math.cross3(forward, camera.up));
    const ahead = math.dot3(away, forward)[0];
    const side = math.dot3(away, right)[0];
    if (camera.mode == .perspective and ahead < 0 and @abs(side) < -ahead) return .behind;
    if (camera.mode == .orthographic) {
        // Over or under the picture is neither side of it.
        const half = camera.ortho_size * @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
        if (@abs(side) <= half) return .none;
    }
    return if (side < 0) .left else .right;
}

test {
    _ = @import("subtitle_ops_tests.zig");
}
