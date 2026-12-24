//! **Reading, changing and playing a time line from outside the game**
//! (docs/STORY.md → "From the command line and the agent"): `get_timeline`,
//! `set_timeline` and `play_timeline`, behind `zigame timeline`, `/` and the
//! agent's tools. `timeline_strip` is beside it (`timeline_strip_ops.zig`).
//!
//! The file is the truth: it is read from the project's folder every time, as it is
//! written, so a row is called what the file calls it. What is wrong with it comes
//! with every answer, asked of the scene that plays it as `zigame check` asks it of
//! every scene, so nobody has to run that after each change.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const story_ops = @import("story_ops.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const story_check = @import("../project/story_check.zig");
const story_players = @import("../project/story_players.zig");
const story = @import("../story/story.zig");
const asset_path = @import("../assets/asset_path.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const Session = ops_mod.Session;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Timeline = components.Timeline;
const Player = story_players.Player;
const Check = story_check.Check;
const Kind = story_check.Kind;
const control = story.timeline_control;
const edit_mod = story.timeline_edit;
const file_mod = story.timeline_file;
const tell = story.timeline_tell;
const words = story.shot_words;
const Diag = story.story_json.Diag;

/// Where an answer stops, in characters, unless all of it is asked for
/// (`mcp/answer_budget.zig` says why), and what one part of it may take: the story
/// files, the rows that changed, what is wrong.
const answer_chars: usize = 3_600;
const files_chars: usize = 3_000;
const changed_chars: usize = 1_800;
const wrong_chars: usize = 1_500;
/// Most things told that are wrong with one time line.
const max_told: usize = 12;

/// Why there is no answer. `Refused` is one: `Answer.refused` has the words.
pub const Fail = error{Refused} || tell.Error;

/// One answer while it is written.
pub const Answer = struct {
    session: *Session,
    arena: Allocator,
    out: *Writer,
    check: Check,
    refused: []const u8 = "",
    path: []const u8 = "",
    picture: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,

    pub fn refuse(self: *Answer, comptime format: []const u8, args: anytype) Fail {
        self.refused = try std.fmt.allocPrint(self.arena, format, args);
        return error.Refused;
    }

    /// How many characters the answer has left, and never fewer than `least`.
    pub fn room(self: *const Answer, least: usize) usize {
        return @max(least, answer_chars -| self.out.buffered().len);
    }
};

/// Run `work`, which writes the words of the answer or refuses.
pub fn answer(ctx: *anyopaque, allocator: Allocator, request: anytype, comptime work: fn (*Answer, *const @TypeOf(request)) Fail!void) api.Error!api.TimelineAnswer {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const held = try api.newArena(allocator);
    errdefer api.freeArena(held);
    var out: Writer.Allocating = .init(held.allocator());
    var told: Answer = .{
        .session = session,
        .arena = held.allocator(),
        .out = &out.writer,
        .check = .init(session.allocator, &session.project, &session.registry),
    };
    defer told.check.deinit();
    work(&told, &request) catch |err| switch (err) {
        error.Refused => return .{ .arena = held, .refused = told.refused },
        // Writing to memory fails when there is none left.
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return .{
        .arena = held,
        .text = std.mem.trimEnd(u8, out.written(), "\n"),
        .path = told.path,
        .picture = told.picture,
        .width = told.width,
        .height = told.height,
    };
}

pub fn opGetTimeline(ctx: *anyopaque, allocator: Allocator, request: api.GetTimelineRequest) api.Error!api.TimelineAnswer {
    return answer(ctx, allocator, request, get);
}

pub fn opSetTimeline(ctx: *anyopaque, allocator: Allocator, request: api.SetTimelineRequest) api.Error!api.TimelineAnswer {
    return answer(ctx, allocator, request, set);
}

pub fn opPlayTimeline(ctx: *anyopaque, allocator: Allocator, request: api.PlayTimelineRequest) api.Error!api.TimelineAnswer {
    return answer(ctx, allocator, request, play);
}

// ─── Which file ──────────────────────────────────────────────────────────────

/// One time line as it is in the project's folder now.
pub const Held = struct {
    path: []const u8,
    /// The file as it is written; null when it is no JSON.
    written: Value = .null,
    /// The same read and laid out, or null, and then `why`.
    file: ?*const file_mod.File = null,
    plan: ?*const story.timeline_plan.Plan = null,
    why: []const u8 = "",

    /// `intro`, as somebody writes it.
    pub fn name(self: *const Held) []const u8 {
        return control.stemOf(self.path);
    }
};

/// The path of the one called `name`: the file's own name or path, or an entity's
/// that plays one, in a scene that is open or not.
fn pathOf(self: *Answer, name: []const u8) Fail![]const u8 {
    if (name.len == 0) return self.refuse("say which time line: the name of its file (intro for {s}/intro{s})", .{ file_mod.folder, file_mod.extension });
    inline for (.{ .{ story.talk_file, "a conversation" }, .{ story.quest_file, "a quest" } }) |other| {
        if (std.mem.endsWith(u8, name, other[0].extension)) return self.refuse("{s} is {s}, not a time line: read and change its file; docs/STORY.md has the format", .{ name, other[1] });
    }
    var buffer: [story.by_name.path_capacity]u8 = undefined;
    const path = control.pathOf(&buffer, name) orelse return self.refuse("\"{s}\" is too long for a time line's name", .{name});
    const is_file = std.mem.endsWith(u8, path, file_mod.extension);
    if (!is_file or !self.session.project.exists(path)) {
        if (control.find(&self.session.world, name)) |entity| {
            const own = self.session.world.getComponent(entity, Timeline).?.getFile();
            if (std.mem.endsWith(u8, own, file_mod.extension)) return self.arena.dupe(u8, own);
        }
        if (try playedBy(self, name)) |own| return own;
    }
    if (!is_file) return self.refuse("{s} is no time line: those are called {s}/<name>{s}", .{ path, file_mod.folder, file_mod.extension });
    if (asset_path.escapesProject(path)) return self.refuse("{s} is outside the project", .{path});
    return self.arena.dupe(u8, path);
}

/// The one that somebody called `name` plays in a scene or a prefab that is not open.
fn playedBy(self: *Answer, name: []const u8) Fail!?[]const u8 {
    var found: ?*const Player = null;
    for (try playersOf(self)) |*player| {
        if (!std.mem.eql(u8, player.entity, name) or !std.mem.endsWith(u8, player.file, file_mod.extension)) continue;
        const first = found orelse {
            found = player;
            continue;
        };
        if (std.mem.eql(u8, first.file, player.file)) continue;
        return self.refuse("\"{s}\" plays {s} in {s} and {s} in {s}: say the file", .{ name, first.file, first.place, player.file, player.place });
    }
    return if (found) |player| player.file else null;
}

/// Whether a file is in the folder itself, where `ls`, the editor and `zigame check` look.
fn isInFolder(path: []const u8) bool {
    const name = std.fs.path.basenamePosix(path);
    return std.mem.eql(u8, path[0 .. path.len - name.len], file_mod.folder ++ "/") and name[0] != '.' and std.mem.findScalar(u8, name, '\\') == null;
}

/// Read the one called `name`, or say which one was meant.
pub fn read(self: *Answer, name: []const u8) Fail!Held {
    const path = try pathOf(self, name);
    const held = try open(self, path);
    if (held.why.len > 0 or held.file != null) return held;
    var nearest = Nearest.init(control.stemOf(path));
    const there = try self.check.files.list(.timeline);
    for (there) |known| nearest.consider(control.stemOf(known));
    if (nearest.best) |best| return self.refuse("there is no {s} (did you mean \"{s}\"?)", .{ path, best });
    if (there.len == 0) return self.refuse("there is no {s}: the project has no time lines yet", .{path});
    return self.refuse("there is no {s}; there {s} {d}, and no name comes near", .{ path, if (there.len == 1) "is" else "are", there.len });
}

/// The file at `path` as it is now; neither read nor a reason when it is not there.
fn open(self: *Answer, path: []const u8) Fail!Held {
    var held: Held = .{ .path = path };
    const plan = try self.check.files.plan(path);
    if (plan.missing) return held;
    held.why = plan.why;
    held.plan = plan.file;
    held.file = (try self.check.files.timeline(path)).file;
    const text = self.session.project.readFile(self.arena, path, file_mod.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `why` says it.
        else => return held,
    };
    var diag: Diag = .{};
    held.written = story.story_json.parseText(self.arena, text, file_mod.max_bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .null,
    };
    return held;
}

// ─── Who plays it ────────────────────────────────────────────────────────────

/// Everybody who plays a story file: in the open scene as it is now, saved or not,
/// then in every other scene and prefab of the project.
pub fn playersOf(self: *Answer) Fail![]const Player {
    const session = self.session;
    const world = &session.world;
    var found: std.ArrayList(Player) = .empty;
    const saved = session.scene_path orelse "";
    const place = if (saved.len > 0) saved else "the open scene";
    inline for (.{ Timeline, components.Talk }) |Component| {
        for (world.entitiesWith(Component)) |entity| {
            const holder = world.getComponent(entity, Component) orelse continue;
            if (holder.getFile().len == 0) continue;
            try found.append(self.arena, .{ .file = try self.arena.dupe(u8, holder.getFile()), .entity = try self.arena.dupe(u8, world.getName(entity) orelse ""), .place = place });
        }
    }
    if (components.quests_mod.table(world)) |quests| {
        const owner = components.quests_mod.owner(world).?;
        for (quests.all()) |*row| {
            var buffer: [story.quest_control.path_capacity]u8 = undefined;
            const file = story.quest_control.pathOf(&buffer, row.getName()) orelse continue;
            try found.append(self.arena, .{ .file = try self.arena.dupe(u8, file), .entity = try self.arena.dupe(u8, world.getName(owner) orelse ""), .place = place });
        }
    }
    for (try story_players.read(self.arena, &session.project)) |*player| {
        if (!std.mem.eql(u8, player.place, saved)) try found.append(self.arena, player.*);
    }
    return found.items;
}

/// `"Film" in scenes/main.json plays it`, for the first of them and how many more.
fn tellPlayers(self: *Answer, players: []const Player, path: []const u8, comptime does: []const u8, comptime nobody: []const u8) Fail!void {
    var count: usize = 0;
    for (players) |*player| {
        if (!std.mem.eql(u8, player.file, path)) continue;
        count += 1;
        if (count > 1) continue;
        if (player.entity.len > 0) try self.out.print("\"{s}\"", .{player.entity}) else try self.out.writeAll("an entity without a name");
        try self.out.print(" in {s} " ++ does, .{player.place});
    }
    if (count == 0) return self.out.writeAll(nobody);
    if (count > 1) try self.out.print(", and {d} more", .{count - 1});
}

/// What is wrong with the time line at `path`, asked of the scene that plays it.
pub fn tellWrong(self: *Answer, players: []const Player, path: []const u8) Fail!void {
    const session = self.session;
    const saved = session.scene_path orelse "";
    var elsewhere: ?[]const u8 = null;
    const is_here = control.find(&session.world, path) != null;
    if (!is_here) for (players) |*player| {
        if (std.mem.eql(u8, player.file, path) and std.mem.startsWith(u8, player.place, "scenes/")) {
            elsewhere = player.place;
            break;
        }
    };
    // While the game runs, whoever films has a camera of the film's: what counts is the
    // scene Play began with.
    const among: Check.Among = if (elsewhere != null) .file else if (session.play_state != .stopped and session.snapshot != null) .{ .text = session.snapshot.? } else .{ .world = &session.world };
    const wrong = try self.check.judgeTimeline(among, elsewhere orelse saved, path);
    const most = @min(wrong_chars, self.room(400));
    var spent: usize = 0;
    for (wrong, 0..) |*finding, index| {
        const is_other = !std.mem.eql(u8, finding.path, path);
        const line = try std.fmt.allocPrint(self.arena, "{s}: {s}{s}{s}\n", .{
            if (finding.severity == .err) "error" else "warning",
            if (is_other) finding.path else "",
            if (is_other) ": " else "",
            finding.message,
        });
        spent += line.len;
        if (index > 0 and (index >= max_told or spent > most)) {
            return self.out.print("and {d} more: `zigame check` says all\n", .{wrong.len - index});
        }
        try self.out.writeAll(line);
    }
}

// ─── get_timeline ────────────────────────────────────────────────────────────

fn get(self: *Answer, request: *const api.GetTimelineRequest) Fail!void {
    if (request.fields.len > 0) return getFields(self, request.fields);
    if (request.name.len == 0) return getAll(self);
    if (request.list.len > 0 and !isList(request.list)) return self.refuse("a time line has no list \"{s}\"; it has " ++ list_words, .{request.list});
    const held = try read(self, request.name);
    self.path = held.path;
    if (request.at) |seconds| {
        if (!std.math.isFinite(seconds)) return self.refuse("a moment is a number of seconds", .{});
        const plan = held.plan orelse return self.refuse("{s} does not read: {s}", .{ held.path, held.why });
        try self.out.print("{s}. ", .{held.path});
        return tell.moment(self.arena, self.out, &held.written.object, held.file.?, plan, seconds);
    }
    const players = try playersOf(self);
    try tellHead(self, &held);
    if (held.file) |file| if (file.note.len > 0) try self.out.print("{s}\n", .{file.note});
    try tellPlayers(self, players, held.path, "plays it", "no entity of a scene has it: something starts it by its name, or nothing does");
    try self.out.writeAll("\n");
    if (held.plan != null) try tellWrong(self, players, held.path);
    if (held.written != .object) return;
    const list: ?[]const u8 = if (request.list.len > 0) request.list else null;
    const written = try tell.rows(self.arena, self.out, &held.written.object, .{ .list = list, .from = request.from, .budget = if (request.detail) null else self.room(800) });
    if (written.done < written.all) {
        try self.out.print("rows {d} to {d} of {d}: from={d} for the next, list=keys for one list, detail for all\n", .{ @min(request.from, written.all), written.done, written.all, written.done });
    } else if (written.all == 0) try self.out.print("no {s}\n", .{list orelse "rows"});
}

/// `timelines/intro.timeline.json: 12 s, bars 2.39: 4 shots, 1 line`, or why it
/// does not read.
fn tellHead(self: *Answer, held: *const Held) Fail!void {
    try self.out.print("{s}: ", .{held.path});
    if (held.plan) |plan| {
        try tell.summary(self.out, held.file.?, plan.length);
    } else try self.out.print("does not read: {s}", .{held.why});
    try self.out.writeAll("\n");
}

/// The lists of a time line, for a refusal.
const list_words = blk: {
    var text: []const u8 = "";
    for (file_mod.lists, 0..) |list, index| {
        text = text ++ (if (index == 0) "" else if (index + 1 == file_mod.lists.len) " and " else ", ") ++ list;
    }
    break :blk text;
};

fn isList(name: []const u8) bool {
    inline for (file_mod.lists) |list| if (std.mem.eql(u8, name, list)) return true;
    return false;
}

/// What a row can hold, or the whole file.
fn getFields(self: *Answer, what: []const u8) Fail!void {
    inline for (file_mod.lists) |list| {
        if (std.mem.eql(u8, what, list)) {
            try self.out.print("Each row of {s} has:\n", .{list});
            return story.story_json.describe(self.out, std.meta.Child(@FieldType(file_mod.File, list)), "  ");
        }
    }
    if (!std.mem.eql(u8, what, "file")) return self.refuse("a time line has no list \"{s}\"; it has " ++ list_words ++ ", or file for what is around them", .{what});
    try self.out.print("A time line ({s}/<name>{s}) has:\n", .{ file_mod.folder, file_mod.extension });
    try story.story_json.describe(self.out, file_mod.File, "  ");
}

/// Every story file, a line each.
fn getAll(self: *Answer) Fail!void {
    const files = &self.check.files;
    const players = try playersOf(self);
    var count: usize = 0;
    var left_out: usize = 0;
    var spent: Writer.Allocating = .init(self.arena);
    for ([_]Kind{ .timeline, .talk, .quest }) |kind| {
        for (try files.list(kind)) |path| {
            count += 1;
            if (spent.written().len > files_chars) {
                left_out += 1;
                continue;
            }
            const before = self.out;
            defer self.out = before;
            self.out = &spent.writer;
            switch (kind) {
                .timeline => {
                    const held: Held = blk: {
                        const plan = try files.plan(path);
                        break :blk .{ .path = path, .file = (try files.timeline(path)).file, .plan = plan.file, .why = plan.why };
                    };
                    try tellHead(self, &held);
                    try self.out.writeAll("  ");
                    try tellPlayers(self, players, path, "plays it", "started by its name, or by nothing");
                },
                .talk => {
                    const held = try files.talk(path);
                    if (held.file) |script| {
                        var questions: usize = 0;
                        for (script.file.lines) |*line| questions += @intFromBool(line.choices.len > 0);
                        try self.out.print("{s}: {d} line{s}, {d} with choices\n  ", .{ path, script.file.lines.len, if (script.file.lines.len == 1) "" else "s", questions });
                    } else try self.out.print("{s}: does not read: {s}\n  ", .{ path, held.why });
                    try tellPlayers(self, players, path, "has it", "started by its name, or by nothing");
                },
                .quest => {
                    const held = try files.questAt(path);
                    if (held.file) |quest| {
                        try self.out.print("{s}: {d} step{s}\n  ", .{ path, quest.file.steps.len, if (quest.file.steps.len == 1) "" else "s" });
                    } else try self.out.print("{s}: does not read: {s}\n  ", .{ path, held.why });
                    try tellPlayers(self, players, path, "lists it", "in no scene's list");
                },
            }
            try self.out.writeAll("\n");
        }
    }
    if (count == 0) return self.out.writeAll("no time lines, conversations or quests yet: set_timeline makes a time line, from shots in words if you like (docs/STORY.md)\n");
    try self.out.writeAll(spent.written());
    if (left_out > 0) try self.out.print("and {d} more in timelines/, talks/ and quests/\n", .{left_out});
}

// ─── set_timeline ────────────────────────────────────────────────────────────

fn set(self: *Answer, request: *const api.SetTimelineRequest) Fail!void {
    const session = self.session;
    const path = try pathOf(self, request.name);
    if (!isInFolder(path)) return self.refuse("{s} is not in {s}/, and a time line anywhere else is one that nobody finds: name it {s} alone", .{ path, file_mod.folder, control.stemOf(path) });
    self.path = path;
    const before = try open(self, path);
    const is_new = before.file == null and before.why.len == 0;
    if (!is_new and before.written != .object) return self.refuse("{s} is no JSON the engine reads ({s}): mend it by hand, or remove the file", .{ path, before.why });
    if (request.shots.len == 0 and request.edits.len == 0) return self.refuse("say what to change: shots in words, or edits (set, add and remove)", .{});

    var file: Value = if (is_new) .{ .object = .empty } else before.written;
    var diag: Diag = .{};
    var edits: std.ArrayList(edit_mod.Edit) = .empty;
    var unknown: []const words.Told = &.{};
    if (request.shots.len > 0) unknown = try addShots(self, &before, request.shots, &edits);
    for (request.edits) |*edit| {
        const value = if (edit.typed) |typed| edit_mod.valueOf(self.arena, typed, &diag) catch |err| return refuseWith(self, err, &diag) else edit.value;
        try edits.append(self.arena, .{
            .op = switch (edit.op) {
                .set => .set,
                .add => .add,
                .remove => .remove,
            },
            .path = edit.path,
            .value = if (edit.op == .add and std.mem.eql(u8, edit.path, "keys")) try withPresent(self, value) else value,
        });
    }
    const done = edit_mod.apply(self.arena, &file, edits.items, &diag) catch |err| return refuseWith(self, err, &diag);

    var text: Writer.Allocating = .init(self.arena);
    try story.timeline_text.write(&text.writer, &file.object);
    if (text.written().len > file_mod.max_bytes) return self.refuse("{s} would be {d} bytes; {d} are the most", .{ path, text.written().len, file_mod.max_bytes });
    session.project.writeFile(path, text.written()) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadOnlyProject => self.refuse("this project is open read-only", .{}),
        error.PathEscapesProject => self.refuse("{s} is outside the project", .{path}),
        else => self.refuse("{s} could not be written ({s})", .{ path, @errorName(err) }),
    };
    // What plays it goes on with the new one, before the watcher sees the file.
    story_ops.onFileChanged(session, path, .modified);
    // The check has read the old one.
    self.check.deinit();
    self.check = .init(session.allocator, &session.project, &session.registry);
    const after = try open(self, path);
    try tellHead(self, &after);
    try tellChanged(self, done.changed);
    for (unknown) |*told| try self.out.print("shots[{d}]: nobody and nothing here is called \"{s}\", and no shot is\n", .{ told.shot, told.words });
    const players = try playersOf(self);
    if (after.plan != null) try tellWrong(self, players, path);
    const is_played = for (players) |*player| {
        if (std.mem.eql(u8, player.file, path)) break true;
    } else false;
    if (!is_played) try self.out.print("nobody plays it yet: give an entity of its own a Timeline {{\"file\": \"{s}\", \"state\": \"playing\"}} to begin with the scene, or start it with a play_timeline row or zigame.timeline.play(\"{s}\")\n", .{ path, after.name() });
    if (request.checkpoint) keep(self, path, is_new, &done);
}

fn refuseWith(self: *Answer, err: anyerror, diag: *const Diag) Fail {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return self.refuse("{s}", .{diag.message()});
}

/// The rows that are not what they were, where they are now.
fn tellChanged(self: *Answer, changed: []const edit_mod.Changed) Fail!void {
    var spent: usize = 0;
    for (changed, 0..) |*row, index| {
        var line: Writer.Allocating = .init(self.arena);
        try line.writer.print("{s}[{d}] ", .{ row.list, row.index });
        try story.timeline_text.writeInline(&line.writer, row.row);
        spent += line.written().len;
        if (index > 0 and spent > changed_chars) return self.out.print("and {d} more changed\n", .{changed.len - index});
        try self.out.print("{s}\n", .{line.written()});
    }
}

/// One checkpoint, as every door of a person's makes. Without one the file is
/// written all the same.
fn keep(self: *Answer, path: []const u8, is_new: bool, done: *const edit_mod.Done) void {
    const session = self.session;
    var buffer: [240]u8 = undefined;
    const count = done.changed.len;
    const summary = (if (is_new)
        std.fmt.bufPrint(&buffer, "Made {s}", .{path})
    else if (count > 0 and done.gone > 0)
        std.fmt.bufPrint(&buffer, "Changed {s} ({d} row{s}, {d} removed)", .{ path, count, if (count == 1) "" else "s", done.gone })
    else if (done.gone > 0)
        std.fmt.bufPrint(&buffer, "Changed {s} ({d} row{s} removed)", .{ path, done.gone, if (done.gone == 1) "" else "s" })
    else if (count > 0)
        std.fmt.bufPrint(&buffer, "Changed {s} ({d} row{s})", .{ path, count, if (count == 1) "" else "s" })
    else
        std.fmt.bufPrint(&buffer, "Changed {s}", .{path})) catch "Changed a time line";
    const kept = session.ops().checkpoint(session.allocator, .{ .summary = summary, .kind = .direct_edit }) catch |err| {
        log.warn("{s}: no checkpoint ({s}); the file is written", .{ path, @errorName(err) });
        return;
    };
    Session.freeCheckpointResult(session.allocator, kept);
}

/// The shots `text` says, as changes of the file: they take the place of the ones
/// it has, and so do lines and fades when the words have any.
fn addShots(self: *Answer, held: *const Held, text: []const u8, edits: *std.ArrayList(edit_mod.Edit)) Fail![]const words.Told {
    var diag: Diag = .{};
    const said = words.read(self.arena, text, try namesOf(self, held), &diag) catch |err| return refuseWith(self, err, &diag);
    const fps = if (held.written == .object) story.story_json.numberOf(held.written.object.get("fps") orelse .null) else null;
    inline for (.{ .{ "shots", file_mod.Shot }, .{ "lines", file_mod.Line }, .{ "fades", file_mod.Fade } }) |list| {
        const rows = @field(said, list[0]);
        if (rows.len > 0) {
            var values: std.json.Array = .init(self.arena);
            for (rows) |*row| try values.append(try edit_mod.rowOf(self.arena, list[1], row, fps));
            try edits.append(self.arena, .{ .path = list[0], .value = .{ .array = values } });
        }
    }
    if (said.bars) |bars| try edits.append(self.arena, .{ .path = "bars", .value = story.timeline_text.numberValue(bars) });
    // As long as the words are, or as whatever else is in the file.
    var length = said.length;
    if (held.file) |file| {
        var others = file.*;
        others.shots = &.{};
        if (said.lines.len > 0) others.lines = &.{};
        if (said.fades.len > 0) others.fades = &.{};
        length = @max(length, file_mod.lastMoment(&others));
    }
    try edits.append(self.arena, .{ .path = "length", .value = story.timeline_text.numberValue(length * (fps orelse 1)) });
    return said.told;
}

/// Who and what a shot in words can be about: everybody with a place and a name in
/// the open scene, but for the lights, and whom the time line brings itself.
fn namesOf(self: *Answer, held: *const Held) Fail![]const words.Name {
    const world = &self.session.world;
    var found: std.ArrayList(words.Name) = .empty;
    for (world.entitiesWith(components.Transform)) |entity| {
        const name = world.getName(entity) orelse continue;
        if (name.len == 0 or world.hasComponent(entity, components.LightComponent)) continue;
        try found.append(self.arena, .{ .name = try self.arena.dupe(u8, name), .is_camera = world.hasComponent(entity, components.CameraComponent) });
    }
    if (held.file) |file| for (file.actors) |*actor| try found.append(self.arena, .{ .name = actor.name });
    // The order of the world's own lists is nobody's business.
    std.sort.block(words.Name, found.items, {}, struct {
        fn before(_: void, first: words.Name, second: words.Name) bool {
            return std.mem.order(u8, first.name, second.name) == .lt;
        }
    }.before);
    return found.items;
}

/// Keys given without a value hold what their field has now: somebody puts the gate
/// where it has to be, and keys it.
fn withPresent(self: *Answer, value: Value) Fail!Value {
    switch (value) {
        .object => |row| {
            if (row.get("value") != null) return value;
            const present = try presentOf(self, &row) orelse return value;
            var filled = try row.clone(self.arena);
            try filled.put(self.arena, "value", present);
            return .{ .object = filled };
        },
        .array => |rows| {
            var filled: std.json.Array = .init(self.arena);
            for (rows.items) |row| try filled.append(if (row == .object) try withPresent(self, row) else row);
            return .{ .array = filled };
        },
        else => return value,
    }
}

fn presentOf(self: *Answer, row: *const std.json.ObjectMap) Fail!?Value {
    const entity = row.get("entity") orelse return null;
    const field = row.get("field") orelse return null;
    if (entity != .string or field != .string) return null;
    const world = &self.session.world;
    var names: story.timeline_plan.Names = .{};
    try names.add(self.arena, entity.string);
    var cast: story.timeline_cast.Cast = .{};
    try cast.gather(self.arena, world, world_mod.null_entity, &names);
    const who = cast.find(entity.string) orelse return null;
    const dot = std.mem.findScalar(u8, field.string, '.') orelse return null;
    const registry = &self.session.registry;
    const place = story.field_key.find(registry, field.string[0..dot], field.string[dot + 1 ..], null) orelse return null;
    const bytes = world.getComponentByMeta(who, place.meta) orelse return null;
    const slot = story.field_key.slotOf(registry, place, bytes) orelse return null;
    const held = story.field_key.read(slot, world) orelse return null;
    return try story.timeline_text.keyValue(self.arena, held);
}

// ─── play_timeline ───────────────────────────────────────────────────────────

fn play(self: *Answer, request: *const api.PlayTimelineRequest) Fail!void {
    const session = self.session;
    const world = &session.world;
    if (session.play_state == .stopped) return self.refuse("the game is not running: play it first, or look at pictures of the time line (timeline_strip)", .{});
    if (story_ops.isGuest(session)) return self.refuse("the host of the match plays its time lines", .{});
    if (request.at) |seconds| if (!std.math.isFinite(seconds) or seconds < 0) return self.refuse("at is a number of seconds from the start", .{});
    if (request.speed) |speed| if (!std.math.isFinite(speed) or @abs(speed) > components.timeline_mod.max_speed) return self.refuse("speed goes from {d} to {d}", .{ -components.timeline_mod.max_speed, components.timeline_mod.max_speed });
    // Nothing is changed by a call that is refused.
    const goal: f64 = if (request.action == .seek) request.at orelse return self.refuse("say where to: at, in seconds", .{}) else 0;
    const held = try read(self, request.name);
    self.path = held.path;
    const plan = held.plan orelse return self.refuse("{s} does not read: {s}", .{ held.path, held.why });
    const entity = control.find(world, request.name) orelse control.find(world, held.path) orelse blk: {
        if (request.action != .play) return self.refuse("nobody plays {s} now", .{held.path});
        break :blk control.findOrMake(world, held.path) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NameTooLong => self.refuse("\"{s}\" is too long for a time line's name", .{held.path}),
        };
    };
    if (request.speed) |speed| world.getComponentMut(entity, Timeline).?.speed = @floatCast(speed);
    switch (request.action) {
        .play => control.play(world, entity, .{ .from = request.at }),
        .pause => control.pause(world, entity),
        .@"resume" => control.goOn(world, entity),
        .skip => control.skip(world, entity),
        .stop => control.stop(world, entity),
        .seek => control.seek(world, entity, goal),
    }
    const line = world.getComponent(entity, Timeline).?;
    try self.out.print("{s} on \"{s}\": {s} at {d:.2} s of {d:.2}", .{ held.path, world.getName(entity) orelse "", if (line.skipping and line.state == .playing) "skipping" else @tagName(line.state), @min(line.time, plan.length), plan.length });
    if (line.speed != 1) try self.out.print(", speed {d}", .{line.speed});
}

test {
    _ = @import("timeline_ops_tests.zig");
}
