//! **Sample saves** (docs/PROJECT_FORMAT.md -> "Sample saves"): what
//! `keep_save`, `check_saves` and `zigame saves` all call. A project keeps
//! players' saved games in `tests/saves/`; a check loads each one the way a
//! player's game does and says what is lost (`save/sample.zig`), and an
//! upgrade does it with the new engine before it is taken
//! (`upgrade_ops_play.zig`).
//!
//! **A check starts the game**: a second session of the project at its start
//! scene, playing, that loads the sample as "Continue" would, tells the
//! scripts that asked (`zigame.save.on_load`) and goes on for a moment. The
//! project's own saves are never touched: what the game saves meanwhile goes
//! to a folder of the check's, deleted after it, and its progress nowhere.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const save_ops = @import("save_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const formats = @import("../project/formats.zig");
const files_mod = @import("../project/upgrade_files.zig");
const save_mod = @import("../save/save.zig");
const sample = @import("../save/sample.zig");
const progress_mod = @import("../save/progress.zig");
const answer_budget = @import("../mcp/answer_budget.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Session = ops_mod.Session;
const Value = std.json.Value;
const log = @import("../util/log.zig").scoped(.ops);

/// Samples one call checks at most: each starts the game once.
pub const max_samples = 64;
/// Frames the game goes on after a load, for what its scripts make of it.
pub const frames_after = 10;
/// Script errors told of one sample.
const max_errors = 8;

/// What every door shows.
pub const Answer = struct {
    /// The project's samples, by name; one, or none, when a call names one.
    samples: []const sample.Check = &.{},
    /// How many of them do not load whole.
    not_whole: usize = 0,
    /// The file a `keep` made.
    kept: ?[]const u8 = null,
    note: []const u8,
};

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

fn refuse(mapped: api.Error, comptime format: []const u8, args: anytype) api.Error {
    log.err(format, args);
    return mapped;
}

/// The vtable's entry: `act`, as JSON. Caller frees.
pub fn opSampleSaves(ctx: *anyopaque, allocator: Allocator, request: api.SampleSavesRequest) api.Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const answer = try act(from(ctx), arena.allocator(), request);
    return answerJson(allocator, if (request.detail) answer else try lean(arena.allocator(), answer));
}

/// The answer as JSON. Caller frees.
pub fn answerJson(allocator: Allocator, answer: Answer) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(allocator, answer, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

/// **One call.** Lives in `arena`.
pub fn act(session: *Session, arena: Allocator, request: api.SampleSavesRequest) api.Error!Answer {
    return switch (request.action) {
        .keep => keep(session, arena, request),
        .check => check(session, arena, request.name),
    };
}

/// `name` as the file of a slot or of the player's progress.
fn fileName(arena: Allocator, name: []const u8) api.Error![]const u8 {
    if (!save_mod.slotIsValid(name) and !std.mem.eql(u8, name, progress_mod.reserved_slot)) {
        return refuse(error.InvalidField, "saves: \"{s}\" is no save's name (letters, digits, . - and _)", .{name});
    }
    return std.fmt.allocPrint(arena, "{s}.json", .{name});
}

// ─── Keep one ────────────────────────────────────────────────────────────

fn keep(session: *Session, arena: Allocator, request: api.SampleSavesRequest) api.Error!Answer {
    const slot = request.slot orelse return refuse(error.InvalidField, "saves: which one? `list_saves` has their names", .{});
    const source = try fileName(arena, slot);
    const target = try fileName(arena, request.name orelse slot);
    if (!session.project.side_files) return refuse(error.NotSupported, "saves: the project is read-only here", .{});
    const text = Dir.cwd().readFileAlloc(session.io, try save_ops.saveFilePath(session, arena, source), arena, .limited(save_mod.max_bytes)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => refuse(error.NotFound, "saves: there is no save called {s}", .{slot}),
        else => refuse(error.IoFailed, "saves: {s}: {s}", .{ source, @errorName(err) }),
    };
    const refused = try reasonNotToRead(arena, text);
    if (refused.len > 0) return refuse(error.InvalidJson, "saves: {s} is not kept: {s}", .{ source, refused });

    const relative = try std.fmt.allocPrint(arena, sample.folder ++ "/{s}", .{target});
    const path = session.project.resolveForWrite(arena, relative) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PathEscapesProject => refuse(error.IoFailed, "saves: {s} is, or is in, a symbolic link; refused", .{relative}),
    };
    if (Dir.cwd().access(session.io, path, .{})) |_| {
        return refuse(error.InvalidField, "saves: there is a sample called {s} already; give this one another name", .{relative});
    } else |_| {}
    Dir.cwd().createDirPath(session.io, std.fs.path.dirname(path).?) catch |err| return refuse(error.IoFailed, "saves: {s}: {s}", .{ sample.folder, @errorName(err) });
    Dir.cwd().writeFile(session.io, .{ .sub_path = path, .data = text }) catch |err| return refuse(error.IoFailed, "saves: {s}: {s}", .{ relative, @errorName(err) });
    log.info("saves: kept {s} as {s}", .{ source, relative });
    return .{ .kept = relative, .note = try std.fmt.allocPrint(arena, "{s} is a sample now: check_saves (`zigame saves <dir> check`) and every upgrade load it and say what it loses", .{relative}) };
}

/// Why `text` is no save this zigame reads; "" when it is one.
fn reasonNotToRead(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else "it is not JSON";
    if (value != .object) return "it is no saved game and no player's progress";
    const which: formats.Which = if (kindOf(value) == .progress) .progress else .save;
    var buffer: [256]u8 = undefined;
    _ = formats.today(arena, which, value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => "it is no saved game and no player's progress",
        error.NewerFile => arena.dupe(u8, formats.why(&buffer, which, value, error.NewerFile)),
    };
    return "";
}

fn kindOf(value: Value) sample.Kind {
    return if (value == .object and value.object.contains(formats.formatOf(.progress).member)) .progress else .save;
}

// ─── Check them ──────────────────────────────────────────────────────────

fn check(session: *Session, arena: Allocator, only: ?[]const u8) api.Error!Answer {
    var names: []const []const u8 = &.{};
    if (only) |name| {
        names = &.{try fileName(arena, name)};
    } else {
        names = try namesOf(session, arena);
    }
    if (names.len == 0) return .{ .note = "the project keeps no sample saves: keep_save (`zigame saves <dir> keep <slot>`) makes one of a saved game, or put a player's file in " ++ sample.folder ++ "/" };
    const checked = names[0..@min(names.len, max_samples)];
    const samples = try arena.alloc(sample.Check, checked.len);
    var not_whole: usize = 0;
    for (checked, samples) |name, *one| {
        one.* = try checkOne(session, arena, name);
        not_whole += @intFromBool(!one.whole());
    }
    var note: std.Io.Writer.Allocating = .init(arena);
    const count = samples.len;
    (if (not_whole == 0)
        note.writer.print("{d} sample{s}, {s} whole", .{ count, if (count == 1) "" else "s", if (count == 1) "loads" else "all load" })
    else
        note.writer.print("{d} of {d} sample{s} do{s} not load whole", .{ not_whole, count, if (count == 1) "" else "s", if (not_whole == 1) "es" else "" })) catch return error.OutOfMemory;
    if (names.len > checked.len) note.writer.print("; {d} more are there and were not checked", .{names.len - checked.len}) catch return error.OutOfMemory;
    return .{ .samples = samples, .not_whole = not_whole, .note = note.written() };
}

/// The files in `tests/saves/`, by name.
pub fn namesOf(session: *Session, arena: Allocator) api.Error![]const []const u8 {
    const path = session.project.resolve(arena, sample.folder) catch return &.{};
    var dir = Dir.cwd().openDir(session.io, path, .{ .iterate = true }) catch return &.{};
    defer dir.close(session.io);
    var found: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (entries.next(session.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        try found.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn before(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.before);
    return found.items;
}

fn checkOne(session: *Session, arena: Allocator, name: []const u8) api.Error!sample.Check {
    var made: sample.Check = .{ .file = try std.fmt.allocPrint(arena, sample.folder ++ "/{s}", .{name}) };
    const path = session.project.resolve(arena, made.file) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(error.IoFailed, "saves: {s} leaves the project", .{made.file});
    const text = Dir.cwd().readFileAlloc(session.io, path, arena, .limited(save_mod.max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return refuse(error.NotFound, "saves: there is no sample {s}", .{made.file}),
        else => {
            made.refused = if (err == error.StreamTooLong) "it is larger than a save may be" else @errorName(err);
            return made;
        },
    };
    made.refused = try reasonNotToRead(arena, text);
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return made;
    made.kind = kindOf(value);
    var losses: sample.Losses = .{ .arena = arena };
    switch (made.kind) {
        .save => {
            made.engine = textOf(value, "engine");
            made.version = textOf(value, "version");
            made.scene = textOf(value, "scene");
            made.holds = lengthOf(value, "entities");
            if (made.refused.len == 0) try playIt(session, arena, text, &made, &losses);
        },
        .progress => {
            made.holds = lengthOf(value, "levels");
            if (made.refused.len == 0) try readProgress(session, arena, text, &made, &losses);
        },
    }
    made.lost = losses.list.items;
    made.more_lost = losses.more;
    made.removed = losses.removed.items;
    return made;
}

fn readProgress(session: *Session, arena: Allocator, text: []const u8, made: *sample.Check, losses: *sample.Losses) api.Error!void {
    const kept = progress_mod.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            made.refused = "it is no player's progress";
            return;
        },
    };
    const said = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return;
    const today = formats.today(arena, .progress, said) catch return;
    const has = std.json.parseFromSliceLeaky(Value, arena, try progress_mod.write(arena, &kept), .{}) catch return;
    try sample.compareProgress(losses, today, has, Scenes{ .session = session, .arena = arena });
}

/// Which scenes the game has.
const Scenes = struct {
    session: *Session,
    arena: Allocator,

    pub fn has(self: Scenes, scene: []const u8) bool {
        const path = self.session.project.resolve(self.arena, scene) catch return false;
        Dir.cwd().access(self.session.io, path, .{}) catch return false;
        return true;
    }
};

/// The game started, the save loaded into it, and what is left of it.
fn playIt(session: *Session, arena: Allocator, text: []const u8, made: *sample.Check, losses: *sample.Losses) api.Error!void {
    const runner = Session.openWith(session.host_allocator, session.io, session.project.root, .{
        // This session's library and trust, never a fresh build: the rule
        // `replay` keeps.
        .native = .off,
        .native_library = if (session.native) |native| native.library_path else null,
        .trusted = session.trusted,
        .fonts = .add,
        .watch = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => refuse(error.IoFailed, "saves: a second session: {s}", .{@errorName(err)}),
    };
    defer runner.deinit();
    const folder = save_ops.scratchFolder(session, arena) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PathEscapesProject => refuse(error.IoFailed, "saves: the project's .zigame is a symbolic link; refused", .{}),
    };
    defer files_mod.removeTree(session.io, folder);
    runner.save_folder = folder;
    _ = gameflow_ops.beginScratch(runner);

    const scenes: Scenes = .{ .session = session, .arena = arena };
    const has_scene = made.scene.len > 0 and scenes.has(made.scene);
    if (made.scene.len > 0 and !has_scene) {
        try losses.add("", try std.fmt.allocPrint(arena, "the scene {s}", .{made.scene}), "the game has no such scene, so a load puts the save into the one that is open");
    }
    // As a player's game starts; when that scene does not load, the save's own.
    runner.loadDefaultScene() catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (has_scene) runner.ops().loadScene(made.scene) catch |failed| {
            made.refused = try std.fmt.allocPrint(arena, "the game does not start: {s} and {s} do not load ({s})", .{ session.project.defaultScenePath(), made.scene, @errorName(failed) });
            return;
        };
    };
    try runner.ops().setPlayState(.playing);
    _ = runner.advance(frame);

    var restored: save_mod.RestoredExtras = .{ .allocator = runner.allocator };
    defer restored.deinit();
    save_ops.openSceneOf(runner, text) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        made.refused = try std.fmt.allocPrint(arena, "its scene {s} does not load ({s})", .{ made.scene, @errorName(err) });
        return;
    };
    _ = save_ops.putBack(runner, made.file, text, &restored, losses) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        made.refused = "it is not a save this zigame can put back";
        return;
    };
    // Before a script runs: what the game makes of it next is the game's.
    const after = try save_ops.saveText(runner);
    defer runner.allocator.free(after);
    const said = save_mod.parse(arena, text) catch return;
    const has = save_mod.parse(arena, after) catch return;
    try sample.compare(losses, &runner.registry, &restored.by_saved, said, has);

    try save_ops.tellScripts(runner, text, &restored);
    for (0..frames_after) |_| _ = runner.advance(frame);
    made.errors = try errorsOf(runner, arena);
}

const frame: f64 = 1.0 / 60.0;

fn errorsOf(runner: *Session, arena: Allocator) error{OutOfMemory}![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    next: for (runner.script_errors.items) |failure| {
        if (found.items.len == max_errors) break;
        const words = if (std.mem.indexOf(u8, failure.message, failure.path) != null)
            try arena.dupe(u8, failure.message)
        else
            try std.fmt.allocPrint(arena, "{s}: {s}", .{ failure.path, failure.message });
        for (found.items) |said| if (std.mem.eql(u8, said, words)) continue :next;
        try found.append(arena, words);
    }
    return found.items;
}

fn textOf(value: Value, key: []const u8) []const u8 {
    const member = if (value == .object) value.object.get(key) orelse return "" else return "";
    return if (member == .string) member.string else "";
}

fn lengthOf(value: Value, key: []const u8) u32 {
    const member = if (value == .object) value.object.get(key) orelse return 0 else return 0;
    return if (member == .array) std.math.lossyCast(u32, member.array.items.len) else 0;
}

// ─── The short answer ────────────────────────────────────────────────────

const shown_losses = 6;
const shown_removed = 6;
const words_chars = 200;

/// **The answer as the agent reads it by default** (`answer_budget`): those
/// that do not load whole first, a few losses of each, while they fit.
fn lean(arena: Allocator, answer: Answer) error{OutOfMemory}!Answer {
    if (answer.samples.len == 0) return answer;
    const sorted = try arena.dupe(sample.Check, answer.samples);
    std.mem.sort(sample.Check, sorted, {}, struct {
        fn worse(_: void, left: sample.Check, right: sample.Check) bool {
            return !left.whole() and right.whole();
        }
    }.worse);
    var used: usize = 0;
    var shown: usize = 0;
    var cut = false;
    for (sorted) |*one| {
        const losses = try arena.dupe(sample.Loss, one.lost[0..@min(one.lost.len, shown_losses)]);
        for (losses) |*loss| {
            loss.of = answer_budget.cut(loss.of, words_chars / 4);
            loss.what = answer_budget.cut(loss.what, words_chars / 2);
            loss.why = answer_budget.cut(loss.why, words_chars);
        }
        const errors = try arena.dupe([]const u8, one.errors[0..@min(one.errors.len, 2)]);
        for (errors) |*words| words.* = answer_budget.cut(words.*, words_chars);
        cut = cut or losses.len < one.lost.len or errors.len < one.errors.len or one.removed.len > shown_removed;
        one.more_lost += one.lost.len - losses.len;
        one.lost = losses;
        one.errors = errors;
        one.removed = one.removed[0..@min(one.removed.len, shown_removed)];
        const size = (try std.json.Stringify.valueAlloc(arena, one.*, .{ .whitespace = .indent_2 })).len;
        if (shown > 0 and used + size > answer_budget.rows_chars) {
            cut = true;
            break;
        }
        used += size;
        shown += 1;
    }
    var compact = answer;
    compact.samples = sorted[0..shown];
    if (cut) compact.note = try std.fmt.allocPrint(arena, "{s}; `detail` true, or a `name`, has all of it", .{answer.note});
    return compact;
}

test {
    _ = @import("sample_save_ops_tests.zig");
}
