//! `play_look` (docs/TESTING.md → "Play and look in one call"): a list of moments played one
//! after another in a single call, each some input, the frames to step and what to bring back.
//!
//! It is the calls it stands for, not a second way to run the game: Play, Pause, `inject_input`,
//! `step` and `screenshot` are the ops themselves, so the same moments leave the world with the
//! same state digest as those calls one by one (`play_look_ops_tests.zig`). What it adds:
//!
//! - **Frame-exact.** The whole drive runs inside one call on the owner thread. Between a `play`
//!   and the `pause` after it a live editor runs a few frames, a different number every time;
//!   here nothing runs that was not asked for.
//! - **`until`**: a moment ends on the frame something happens, so nobody has to guess the
//!   number of the frame a jump lands on.
//! - **A film that is skipped is over**: what is left of it is played between two of the
//!   frames, as between two of a host's own (docs/STORY.md → "Skipping"), and no picture is of
//!   the dark meanwhile. `step` counts every step of it.
//! - **What happened, folded**: each different event once with its count, warnings and errors
//!   once with theirs. The log (`logs`) still holds every line, and so does the trace (`events`)
//!   when the game is left paused or playing: Stop empties it.
//!
//! A moment that fails ends the drive: the answer holds the moments so far, which one failed
//! and why, and the game is left the way the caller asked. A request that cannot run at all (an
//! unknown camera, too many pictures) is refused before the game is touched.
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const ops_mod = @import("ops.zig");
const events_mod = @import("../harness/events.zig");
const variables_mod = @import("../components/variables.zig");
const event_bus = @import("../components/event_bus.zig");
const component_meta = @import("../ecs/component_meta.zig");
const editor_settings = @import("../project/editor_settings.zig");
const serialization = @import("../scene/serialization.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const capture_ops = @import("capture_ops.zig");
const entity_batch_ops = @import("entity_batch_ops.zig");
const harness_ops = @import("harness_ops.zig");
const log_buffer = @import("log_buffer.zig");
const play_ops = @import("play_ops.zig");
const story_ops = @import("story_ops.zig");
const procgen_ops = @import("procgen_ops.zig");

const Allocator = std.mem.Allocator;
const ComponentMeta = component_meta.ComponentMeta;
const Session = ops_mod.Session;
const Variables = variables_mod.Variables;
const log = @import("../util/log.zig").scoped(.ops);

/// The most different things one moment's row names; past it they are only in the trace.
pub const max_events: usize = 48;

/// The most different log lines one moment's row holds.
const max_logs: usize = 12;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The `playLook` op: `Session.ops()` calls it through the vtable.
pub fn opPlayLook(ctx: *anyopaque, allocator: Allocator, request: api.PlayLookRequest) api.Error!api.PlayLookResult {
    const self = from(ctx);
    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    var result = api.PlayLookResult{ .arena = arena_state, .asked = request.moments.len, .play_state = self.play_state };

    if (try refusal(self, arena, request)) |why| {
        log.err("play_look: {s}", .{why});
        result.problem = why;
        return result;
    }

    const found = self.play_state;
    if (request.from == .start) try play_ops.opSetPlayState(ctx, .stopped);
    if (self.play_state == .stopped) try play_ops.opSetPlayState(ctx, .playing);
    try play_ops.opSetPlayState(ctx, .paused);
    result.first_frame = self.frame;

    var drive = Drive{ .self = self, .arena = arena, .request = request };
    defer drive.deinit();
    const rows = try arena.alloc(api.PlayLookRow, request.moments.len);
    for (request.moments, rows, 0..) |moment, *row, index| {
        const why = try drive.play(moment, index, row);
        result.rows = rows[0 .. index + 1];
        if (why.len == 0) continue;
        result.failed = index;
        result.problem = why;
        log.err("play_look: moment {d} of {d}: {s}", .{ index + 1, request.moments.len, why });
        break;
    }
    result.lacks_light = drive.lacks_light;
    if (drive.tiles.items.len > 0) drive.writeSheet(&result) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => if (result.problem.len == 0) {
            result.problem = try std.fmt.allocPrint(arena, "the sheet was not written ({s})", .{@errorName(err)});
        },
    };

    // However it went, the game is left as asked.
    const end = request.end orelse if (request.from == .start) api.PlayState.stopped else found;
    try play_ops.opSetPlayState(ctx, end);
    result.play_state = self.play_state;
    log.info("play_look: {d} of {d} moments, frames {d} to {d}", .{ result.rows.len, request.moments.len, result.first_frame, result.rows[result.rows.len - 1].frame });
    return result;
}

/// Why this request cannot run at all, before anything is touched; null when it can.
fn refusal(self: *Session, arena: Allocator, request: api.PlayLookRequest) error{OutOfMemory}!?[]const u8 {
    if (request.moments.len == 0) return "no moments: give at least one";
    if (request.moments.len > api.max_look_moments) return try std.fmt.allocPrint(arena, "{d} moments; at most {d} a call", .{ request.moments.len, api.max_look_moments });
    var pictures: usize = 0;
    var frames: u64 = 0;
    const saved = editor_settings.bookmarksOf(self.project.manifest().editor);
    for (request.moments, 1..) |moment, number| {
        pictures += moment.look.len;
        frames += moment.frameLimit();
        for (moment.look) |camera| {
            if (std.meta.stringToEnum(api.CameraChoice, camera) != null) continue;
            if (saved.find(camera) == null) return try std.fmt.allocPrint(arena, "moment {d}: no camera called \"{s}\" (game, editor, or a saved view from list_camera_bookmarks)", .{ number, camera });
        }
        for (moment.read) |what| {
            _ = Wanted.parse(self, what) orelse return try std.fmt.allocPrint(arena, "moment {d}: \"{s}\" is not Entity.Component.field, Entity.Component or vars.name", .{ number, what });
        }
    }
    if (pictures > api.max_look_pictures) return try std.fmt.allocPrint(arena, "{d} pictures; at most {d} a call (look: [] takes none)", .{ pictures, api.max_look_pictures });
    if (frames > api.max_step_frames) return try std.fmt.allocPrint(arena, "{d} frames in all; at most {d} (ten minutes of game time) a call", .{ frames, api.max_step_frames });
    if (pictures > 0 and self.renderer == null) return "no pictures here: this session has no renderer (look: [] plays without them)";
    if (request.width == 0 or request.height == 0 or request.width > api.max_render_side or request.height > api.max_render_side) {
        return try std.fmt.allocPrint(arena, "a picture is 1 to {d} pixels on a side", .{api.max_render_side});
    }
    const sheet_bytes = if (request.sheet) @as(u64, pictures) * request.width * request.height * 4 else 0;
    if (sheet_bytes > api.max_look_sheet_bytes) {
        // What fits is named in the same shape.
        const scale = @sqrt(@as(f64, @floatFromInt(api.max_look_sheet_bytes)) / @as(f64, @floatFromInt(sheet_bytes)));
        const fits: [2]u32 = .{ @intFromFloat(@as(f64, @floatFromInt(request.width)) * scale), @intFromFloat(@as(f64, @floatFromInt(request.height)) * scale) };
        return try std.fmt.allocPrint(arena, "{d} pictures of {d}x{d} for one sheet take {d} MB of memory, and the most is {d}: ask for {d}x{d} or smaller, for fewer pictures, or for no sheet (each is a file of its own then)", .{
            pictures, request.width, request.height, sheet_bytes >> 20, api.max_look_sheet_bytes >> 20, fits[0], fits[1],
        });
    }
    if (request.out.len == 0) return "no name for the pictures";
    if (!(request.allow_outside_project and std.fs.path.isAbsolute(request.out)) and asset_path.escapesProject(request.out)) {
        return try std.fmt.allocPrint(arena, "{s} escapes the project", .{request.out});
    }
    return null;
}

/// The drive while it runs.
const Drive = struct {
    self: *Session,
    /// The answer's.
    arena: Allocator,
    request: api.PlayLookRequest,
    /// The sheet's pictures, held by the session's allocator until it is composed.
    tiles: std.ArrayList(asset_render_ops.Tile) = .empty,
    /// Whether a picture so far lacks light that the scene asks for.
    lacks_light: bool = false,

    fn deinit(drive: *Drive) void {
        for (drive.tiles.items) |tile| drive.self.allocator.free(tile.pixels);
    }

    /// Play one moment into `row`; why it failed, or "".
    fn play(drive: *Drive, moment: api.PlayMoment, index: usize, row: *api.PlayLookRow) error{OutOfMemory}![]const u8 {
        const self = drive.self;
        const lines_from = log_buffer.mark();
        const timed = Timed.now(self);
        var happened: Happened = .{ .arena = drive.arena };
        for (self.bus.waiting()) |*event| if (event.from_script) try happened.sent_before.append(drive.arena, try drive.arena.dupe(u8, event.topic()));
        row.* = .{
            .name = try drive.arena.dupe(u8, moment.name),
            .until = try drive.arena.dupe(u8, moment.until),
            .until_met = if (moment.until.len > 0) false else null,
            .frame = self.frame,
            .stepped = 0,
        };

        var why: []const u8 = "";
        for (moment.input) |input| {
            harness_ops.opInjectInput(self, input) catch |err| {
                why = try drive.reason(lines_from, input.name, err);
                break;
            };
        }

        const trips = self.error_trips;
        var seen = self.event_log.total;
        var table: ?Variables = if (variables_mod.tableConst(&self.world)) |now| now.* else null;
        const limit = if (why.len == 0) moment.frameLimit() else 0;
        var worst_ms: f64 = 0;
        while (row.stepped < limit) {
            const step_began = Timed.now(self);
            play_ops.opStep(self, 1) catch |err| {
                why = try drive.reason(lines_from, "step", err);
                break;
            };
            row.stepped += 1;
            worst_ms = @max(worst_ms, step_began.meanMs(self));
            if (self.error_trips == trips) story_ops.hurryToEnd(self);
            while (seen < self.event_log.total) : (seen += 1) {
                const record = self.event_log.bySeq(seen) orelse continue;
                if (try happened.note(record, moment.until)) row.until_met = true;
            }
            const now = variables_mod.tableConst(&self.world);
            // Stamped as the trace stamps its rows: by the frame that ran, not the one to come.
            if (try happened.noteVariables(if (table) |*before| before else null, now, self.frame -| 1, moment.until)) row.until_met = true;
            table = if (now) |live| live.* else null;
            // `pause_on_error`: the frame a playing game would have stopped on.
            if (self.error_trips != trips) {
                why = "pause on error stopped the game on this frame";
                break;
            }
            if (row.until_met orelse false) break;
        }
        row.frame = self.frame;
        row.events = try drive.arena.dupe(api.PlayLookEvent, happened.events[0..happened.len]);

        // The look, even at a moment that stopped short: it shows why.
        const pictures = try drive.arena.alloc(api.PlayLookPicture, moment.look.len);
        for (moment.look, 0..) |camera, at| {
            pictures[at] = drive.look(index, row, camera) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (why.len == 0) why = try drive.reason(lines_from, camera, err);
                break;
            };
            row.pictures = pictures[0 .. at + 1];
        }

        const reads = try drive.arena.alloc(api.PlayLookRead, moment.read.len);
        for (moment.read, reads) |what, *read| {
            read.* = .{ .what = try drive.arena.dupe(u8, what), .value = try readField(self, drive.arena, what) };
        }
        row.reads = reads;
        if (moment.perf) row.perf = drive.measure(timed, worst_ms);
        row.logs = try linesSince(drive.arena, lines_from);
        return why;
    }

    /// Picture one camera: a file of its own, or a tile of the sheet.
    fn look(drive: *Drive, index: usize, row: *const api.PlayLookRow, camera: []const u8) api.Error!api.PlayLookPicture {
        const self = drive.self;
        const choice = std.meta.stringToEnum(api.CameraChoice, camera);
        var lacks_light = false;
        defer drive.lacks_light = drive.lacks_light or lacks_light;
        var shot = api.ScreenshotRequest{
            .path = "",
            .allow_outside_project = drive.request.allow_outside_project,
            .width = drive.request.width,
            .height = drive.request.height,
            .camera = choice orelse .game,
            .bookmark = if (choice == null) camera else null,
            .lacks_light = &lacks_light,
        };
        const shown = try drive.arena.dupe(u8, camera);
        if (drive.request.sheet) {
            const pixels = try capture_ops.screenshotPixels(self, shot);
            errdefer self.allocator.free(pixels);
            const label = try std.fmt.allocPrint(drive.arena, "{d} f{d} {s}", .{ index + 1, row.frame, if (choice == .game) row.name else camera });
            try drive.tiles.append(drive.arena, .{ .pixels = pixels, .label = label });
            return .{ .camera = shown, .path = "" };
        }
        shot.path = if (choice == .game)
            try std.fmt.allocPrint(drive.arena, "{s}-{d}.png", .{ drive.request.out, index + 1 })
        else
            try std.fmt.allocPrint(drive.arena, "{s}-{d}-{s}.png", .{ drive.request.out, index + 1, try fileWord(drive.arena, camera) });
        try capture_ops.opScreenshot(self, shot);
        return .{ .camera = shown, .path = shot.path };
    }

    /// What the moment cost, and what its last frame draws: that frame is drawn once more, from
    /// the game camera, because the session's own counts are of whatever was drawn last.
    fn measure(drive: *Drive, timed: Timed, worst_ms: f64) api.PlayLookPerf {
        const self = drive.self;
        var perf: api.PlayLookPerf = .{
            .ms_per_frame = timed.meanMs(self),
            .worst_frame_ms = worst_ms,
            .entities = @intCast(@min(self.world.entityCount(), std.math.maxInt(u32))),
        };
        const renderer = self.renderer orelse return perf;
        if (renderer.vtable.renderFrame == null) return perf;
        procgen_ops.sync(self);
        const drawn = renderer.renderFrame(self, drive.request.width, drive.request.height) catch |err| {
            log.warn("play_look: the draw calls were not counted ({s})", .{@errorName(err)});
            return perf;
        };
        perf.draw_calls = drawn.draw_calls;
        perf.triangles = drawn.triangles;
        return perf;
    }

    /// Compose and write the contact sheet.
    fn writeSheet(drive: *Drive, result: *api.PlayLookResult) api.Error!void {
        const self = drive.self;
        const request = drive.request;
        var sheet = try asset_render_ops.composeSheet(self.allocator, drive.tiles.items, request.width, request.height, asset_render_ops.sheet_max_side);
        defer sheet.deinit(self.allocator);
        const path = try std.fmt.allocPrint(drive.arena, "{s}-sheet.png", .{request.out});
        const absolute = if (request.allow_outside_project and std.fs.path.isAbsolute(path))
            try self.allocator.dupe(u8, path)
        else
            try self.resolveInside(path);
        defer self.allocator.free(absolute);
        try capture_ops.writeScreenshot(self, absolute, sheet.width, sheet.height, sheet.pixels);
        result.sheet = path;
        result.sheet_columns = sheet.columns;
    }

    /// Why an op refused `what`: the line it logged, or `what` and the error's own name.
    fn reason(drive: *Drive, lines_from: log_buffer.Mark, what: []const u8, err: api.Error) error{OutOfMemory}![]const u8 {
        const snapshot = log_buffer.lock();
        defer snapshot.unlock();
        var index = snapshot.len();
        while (index > 0) {
            index -= 1;
            const entry = snapshot.get(index);
            if (entry.seq < lines_from.seq) break;
            if (entry.level == .err) return drive.arena.dupe(u8, entry.slice());
        }
        return std.fmt.allocPrint(drive.arena, "{s}: {s}", .{ what, picture_errors.words(err) });
    }
};

/// A camera's name as part of a file's: letters and digits, the rest `-`.
fn fileWord(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const word = try arena.dupe(u8, text);
    for (word) |*char| if (!std.ascii.isAlphanumeric(char.*)) {
        char.* = '-';
    };
    return word;
}

// ─── What happened ───────────────────────────────────────────────────

/// A moment's events, each different one once.
const Happened = struct {
    arena: Allocator,
    events: [max_events]api.PlayLookEvent = undefined,
    /// One event can have two rows in the trace: a script's `emit` when it is called and again
    /// when the reactions get it, a frame later; the engine's own when the reactions get it and
    /// again when it is sent on to a script that listens. So the rows of each kind are counted
    /// apart, and the larger number is how often it happened.
    called: [max_events]u32 = @splat(0),
    delivered: [max_events]u32 = @splat(0),
    /// The events a script sent just before this moment. The reactions get them in it, but they
    /// are the moment's before.
    sent_before: std.ArrayList([]const u8) = .empty,
    /// What tells each row from the others: a variable's name, or what the row says.
    keys: [max_events][]const u8 = undefined,
    variables: [max_events]bool = undefined,
    len: usize = 0,

    /// Fold one record in; whether it is what `until` waits for.
    fn note(self: *Happened, record: *const events_mod.Record, until: []const u8) error{OutOfMemory}!bool {
        // A detail is at most `events_mod.max_detail_len` bytes, so its tree fits here.
        var tree: [8 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&tree);
        const detail: std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), record.detail(), .{}) catch .null;
        // What the record is about, apart from its kind.
        const subject = switch (record.kind) {
            .script_event => textOf(detail, "event"),
            // A hit, a block, a throw, a ko: what a fight's rows are told apart by.
            .fight => textOf(detail, "kind"),
            else => "",
        };
        // `noteVariables` says what became of the variables: the trace hears of a script's write
        // a frame after it, which may be the next moment's.
        if (record.kind == .variable_changed) return false;
        // The reactions' row says who else had a part in it; the row of a call has the name only.
        const delivery = record.kind == .script_event and detail == .object and detail.object.contains("other");
        if (delivery) for (self.sent_before.items, 0..) |name, at| if (std.mem.eql(u8, name, subject)) {
            _ = self.sent_before.orderedRemove(at);
            return false;
        };
        // The row of a call has the whole name, the row of a delivery what the event kept of it.
        const met = until.len > 0 and (std.mem.eql(u8, until, record.kind.name()) or std.mem.eql(u8, if (delivery) event_bus.kept(until) else until, subject));

        var buffer: [256]u8 = undefined;
        // `key` tells two events apart; `what` is what the row says of the newest.
        const key = switch (record.kind) {
            // The caller's own doing, and the other half of a contact.
            .input, .play_state, .checkpoint, .undo, .test_assert, .collision_end, .variable_changed => return met,
            .script_event => event_bus.kept(subject),
            .fight => std.fmt.bufPrint(&buffer, "{s} by {s}", .{ subject, record.entityName() }) catch subject,
            .audio_play => std.fmt.bufPrint(&buffer, "sound {s}", .{std.fs.path.basenamePosix(textOf(detail, "clip"))}) catch "sound",
            .collision_begin, .trigger_enter, .trigger_exit => std.fmt.bufPrint(&buffer, "{s} {s} + {s}", .{ record.kind.name(), record.entityName(), textOf(detail, "other_name") }) catch record.kind.name(),
            else => std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ record.kind.name(), if (record.name_len > 0) " " else "", record.entityName() }) catch record.kind.name(),
        };
        const index = try self.slot(key, false, record.frame) orelse return met;
        if (record.kind == .script_event and subject.len > self.events[index].what.len) self.events[index].what = try self.arena.dupe(u8, subject);
        (if (delivery) &self.delivered else &self.called)[index] += 1;
        self.events[index].count = @max(self.called[index], self.delivered[index]);
        return met;
    }

    /// Fold in every variable a frame left different, with its newest value; whether one is what
    /// `until` waits for. The table itself is compared and not the trace's rows: those come a frame
    /// late for a variable a script writes, and one that goes on changing keeps a single row.
    fn noteVariables(self: *Happened, before: ?*const Variables, now: ?*const Variables, frame: u64, until: []const u8) error{OutOfMemory}!bool {
        const old = before orelse return false;
        const table = now orelse return false;
        var met = false;
        for (table.all()) |*variable| {
            const name = variable.getName();
            // A new scene's own variable starts, it does not change.
            const was = old.get(name) orelse continue;
            var was_buffer: [64]u8 = undefined;
            var is_buffer: [64]u8 = undefined;
            const value = valueText(variable, &is_buffer);
            if (std.mem.eql(u8, value, valueText(was, &was_buffer))) continue;
            met = met or (until.len > 0 and (std.mem.eql(u8, until, name) or std.mem.eql(u8, until, events_mod.Kind.variable_changed.name())));
            const index = try self.slot(name, true, frame) orelse continue;
            self.events[index].what = try std.fmt.allocPrint(self.arena, "{s} = {s}", .{ name, value });
            self.events[index].count += 1;
        }
        return met;
    }

    /// The row called `key`, made when there is none; null when the moment's rows are full.
    fn slot(self: *Happened, key: []const u8, variable: bool, frame: u64) error{OutOfMemory}!?usize {
        for (self.keys[0..self.len], self.variables[0..self.len], 0..) |taken, is_variable, index| {
            if (is_variable == variable and std.mem.eql(u8, taken, key)) return index;
        }
        if (self.len == max_events) return null;
        const own = try self.arena.dupe(u8, key);
        self.keys[self.len] = own;
        self.variables[self.len] = variable;
        self.events[self.len] = .{ .what = own, .count = 0, .frame = frame };
        self.len += 1;
        return self.len - 1;
    }
};

fn textOf(detail: std.json.Value, key: []const u8) []const u8 {
    if (detail != .object) return "";
    const value = detail.object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

/// A variable's value as a `Label` shows it.
fn valueText(variable: *const variables_mod.Variable, buffer: *[64]u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    variable.format(&writer) catch {
        // A number past the buffer is cut: enough to tell two apart by, and to read.
    };
    return writer.buffered();
}

/// The warnings and errors logged since `lines_from`, each different line once.
fn linesSince(arena: Allocator, lines_from: log_buffer.Mark) error{OutOfMemory}![]const api.PlayLookLog {
    var lines: std.ArrayList(api.PlayLookLog) = .empty;
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    each: for (0..snapshot.len()) |index| {
        const entry = snapshot.get(index);
        if (entry.seq < lines_from.seq) continue;
        if (entry.level != .err and entry.level != .warn) continue;
        for (lines.items) |*line| if (std.mem.eql(u8, line.text, entry.slice())) {
            line.count += 1;
            continue :each;
        };
        if (lines.items.len == max_logs) continue;
        try lines.append(arena, .{
            .level = if (entry.level == .err) "error" else "warning",
            .text = try arena.dupe(u8, entry.slice()),
            .count = 1,
        });
    }
    return lines.items;
}

// ─── What a moment brings back ───────────────────────────────────────

/// A `read`, taken apart.
const Wanted = union(enum) {
    variable: []const u8,
    component: struct { entity: []const u8, meta: *const ComponentMeta, field: []const u8 },

    /// `vars.score`, `Hero 1.Transform.position` or `Hero 1.Transform`, read from the right
    /// since a name may hold a dot; null when it is none of these.
    fn parse(self: *Session, what: []const u8) ?Wanted {
        if (std.mem.startsWith(u8, what, "vars.") and what.len > "vars.".len) return .{ .variable = what["vars.".len..] };
        const last = std.mem.lastIndexOfScalar(u8, what, '.') orelse return null;
        if (last == 0) return null;
        if (self.registry.getMetaByName(what[last + 1 ..])) |meta| return .{ .component = .{ .entity = what[0..last], .meta = meta, .field = "" } };
        const middle = std.mem.lastIndexOfScalar(u8, what[0..last], '.') orelse return null;
        if (middle == 0) return null;
        const meta = self.registry.getMetaByName(what[middle + 1 .. last]) orelse return null;
        return .{ .component = .{ .entity = what[0..middle], .meta = meta, .field = what[last + 1 ..] } };
    }
};

/// The field's JSON now, or why there is none: a game destroys things, so an entity that is
/// gone is an answer and not a failure.
fn readField(self: *Session, arena: Allocator, what: []const u8) error{OutOfMemory}![]const u8 {
    var document: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &document.writer };
    switch (Wanted.parse(self, what) orelse return "not a field") {
        .variable => |name| {
            const row = if (variables_mod.tableConst(&self.world)) |table| table.get(name) else null;
            const variable = row orelse return "no such variable";
            (switch (variable.kind) {
                .number => json.write(variable.number),
                .text => json.write(variable.getText()),
                .flag => json.write(variable.flag),
            }) catch return error.OutOfMemory;
        },
        .component => |wanted| {
            const entity = entityCalled(self, wanted.entity) orelse return "no such entity";
            const ptr = self.world.getComponentByMeta(entity, wanted.meta) orelse
                return std.fmt.allocPrint(arena, "it has no {s}", .{wanted.meta.name});
            if (wanted.field.len == 0) {
                entity_batch_ops.writeFields(self, &json, wanted.meta, ptr, false) catch return error.OutOfMemory;
                return document.written();
            }
            const descriptor = for ([_][]const component_meta.FieldDescriptor{ wanted.meta.fields, self.registry.extraFields(wanted.meta, ptr) }) |fields| {
                const found = for (fields) |*field| {
                    if (std.mem.eql(u8, field.name, wanted.field)) break field;
                } else continue;
                break found;
            } else return std.fmt.allocPrint(arena, "{s} has no field {s}", .{ wanted.meta.name, wanted.field });
            serialization.writeField(&json, descriptor, ptr) catch return error.OutOfMemory;
        },
    }
    return document.written();
}

/// An entity by its name, or by its id when the words are a number and nothing is called that.
fn entityCalled(self: *Session, name: []const u8) ?api.Entity {
    if (harness_ops.findEntityByName(self, name)) |entity| return entity;
    const id = std.fmt.parseInt(api.Entity, name, 10) catch return null;
    return if (self.world.isAlive(id)) id else null;
}

/// The tick timings at one point of the drive.
const Timed = struct {
    frames: u64,
    total_ns: u64,

    fn now(self: *const Session) Timed {
        return .{ .frames = self.timings.frames, .total_ns = self.timings.frame_total_ns };
    }

    /// The mean tick since then, in milliseconds; 0 when nothing ran.
    fn meanMs(earlier: Timed, self: *const Session) f64 {
        const later = now(self);
        // A scene load starts the timings again: then all of them are since.
        const from_then: Timed = if (later.frames < earlier.frames) .{ .frames = 0, .total_ns = 0 } else earlier;
        const frames = later.frames - from_then.frames;
        if (frames == 0) return 0;
        return @as(f64, @floatFromInt(later.total_ns -| from_then.total_ns)) / std.time.ns_per_ms / @as(f64, @floatFromInt(frames));
    }
};

test {
    _ = @import("play_look_ops_tests.zig");
}
