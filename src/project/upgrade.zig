//! **An upgrade, tried before it is taken** (docs/PACKAGING.md → "Upgrading
//! a project"). What each engine recorded when it played the same copy of a
//! project, and the two put side by side: every difference named, the worst
//! first, as JSON for the agent and as words for a person.
//!
//! - **A record** is what one engine made of the copy: a picture of each
//!   scene, each screen's layout (a screen is measured, not photographed:
//!   docs/UI.md → "Measuring a screen"), the play tests, the project's
//!   `.replay` files with a digest per frame, what each of its sample saves
//!   loses (docs/PROJECT_FORMAT.md → "Sample saves"), and a short bench's frame
//!   time and memory. It is plain data, written as JSON beside the pictures, so
//!   a comparison run again later reads the old side back instead of playing it
//!   again.
//! - **The comparison** knows nothing about engines or processes: two records
//!   in, a `Report` out. Pictures are compared with the tolerance a project's
//!   own pictures already have (`t.expect_golden`'s, `golden.default_tolerance`).
//! - **One-sided.** With no old record (its engine is not on this machine, or
//!   nothing of it ran) the new side is still reported: what fails, what could
//!   not be made, and a replay that no longer plays as it was recorded.
//! - **What was not compared is named too** (`.missed`): a scene neither engine
//!   could draw, tests whose answer nobody could read. "No differences" is said
//!   of what was compared, never of the rest.
//!
//! Everything is allocated in the arena the caller hands in.
const std = @import("std");
const golden = @import("../harness/golden.zig");
const png = @import("../image/png.zig");
const sample = @import("../save/sample.zig");

const Allocator = std.mem.Allocator;

/// How bad a difference is. **The order is the report's**: worst first.
pub const Severity = enum {
    /// Something that worked on the old engine does not on the new one: a
    /// test that passed fails, a scene that drew cannot be drawn, a player's
    /// save does not load.
    broken,
    /// A replay plays differently from some frame on; a player's save loads
    /// with something missing.
    diverged,
    /// A picture or a screen's layout is not what it was.
    looks,
    /// Frame time or memory grew past the noise.
    slower,
    /// Nobody knows: one of the two could not do it, or neither.
    missed,
    /// Worth knowing, nothing lost: a test that now passes, a file the
    /// upgrade changed.
    note,
};

/// What a difference is about.
pub const Kind = enum { @"test", save, replay, picture, screen, speed, memory, file, engine };

/// One scene, as one engine drew it.
pub const Picture = struct {
    /// Project-relative: `scenes/main.json`.
    scene: []const u8,
    /// The PNG, absolute; "" when none was made.
    path: []const u8 = "",
    /// Why there is none, in the engine's words.
    problem: []const u8 = "",
};

/// One widget of a laid-out screen (`zigame screen <dir> layout --json`).
pub const Widget = struct {
    entity: u64 = 0,
    kind: []const u8 = "",
    name: []const u8 = "",
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
    text: []const u8 = "",
};

/// One screen, laid out at `screen_size`.
pub const Screen = struct {
    name: []const u8,
    widgets: []const Widget = &.{},
    problem: []const u8 = "",
};

/// The size every screen is laid out at, and every scene pictured at.
pub const screen_size = [2]u32{ 1280, 720 };
pub const picture_size = [2]u32{ 640, 360 };

pub const Outcome = enum { passed, failed, skipped };

/// One play test (`zigame test <dir> --json`).
pub const Case = struct {
    name: []const u8,
    file: []const u8 = "",
    outcome: Outcome,
    message: []const u8 = "",
};

pub const Tests = struct {
    cases: []const Case = &.{},
    /// Why the suite did not run, in the engine's words.
    problem: []const u8 = "",
};

/// One `.replay`, played again (`zigame run <dir> --replay <file> --digest`).
pub const Replay = struct {
    /// Project-relative: `replays/bug.replay`.
    name: []const u8,
    frames: u64 = 0,
    /// The state digest after each frame.
    digests: []const u64 = &.{},
    /// The first frame whose digest is not the one the recording keeps, when
    /// the engine said so.
    left_recording: ?u64 = null,
    problem: []const u8 = "",
};

/// The project's sample saves, loaded (`zigame saves <dir> check --json`).
pub const Saves = struct {
    samples: []const sample.Check = &.{},
    /// The saved games a project that keeps no sample has.
    unkept: usize = 0,
    /// Why none was loaded, in the engine's words.
    problem: []const u8 = "",
};

/// A short bench (`zigame bench <dir> --json`) and the memory it took.
pub const Bench = struct {
    frames: u64 = 0,
    ms_per_frame: f64 = 0,
    worst_frame_ms: f64 = 0,
    /// The most memory the bench's process held, in bytes; 0 when this
    /// system does not say.
    peak_bytes: u64 = 0,
    problem: []const u8 = "",
};

/// Everything one engine made of the copy.
pub const Record = struct {
    /// The version that played it.
    engine: []const u8,
    pictures: []const Picture = &.{},
    /// The scenes past the most that are pictured.
    unpictured: []const []const u8 = &.{},
    screens: []const Screen = &.{},
    /// Why no screen could be asked for, in the engine's words.
    screens_problem: []const u8 = "",
    /// Null when the project has no `tests/`.
    tests: ?Tests = null,
    replays: []const Replay = &.{},
    /// Null when there is none, or the engine has no way to load one.
    saves: ?Saves = null,
    bench: ?Bench = null,

    /// **Why nothing of it ran**: the first thing that stopped the engine, when
    /// no part of the record is anything else. Null when some of it worked. Such
    /// a record says nothing about the project.
    pub fn nothingRan(self: Record) ?[]const u8 {
        var first: []const u8 = "";
        for (self.pictures) |picture| if (picture.problem.len == 0) return null else keepFirst(&first, picture.problem);
        for (self.screens) |screen| if (screen.problem.len == 0) return null else keepFirst(&first, screen.problem);
        keepFirst(&first, self.screens_problem);
        if (self.tests) |tests| if (tests.problem.len == 0) return null else keepFirst(&first, tests.problem);
        for (self.replays) |replay| if (replay.problem.len == 0) return null else keepFirst(&first, replay.problem);
        if (self.saves) |saves| if (saves.problem.len == 0 and saves.samples.len > 0) return null else keepFirst(&first, saves.problem);
        if (self.bench) |bench| if (bench.problem.len == 0) return null else keepFirst(&first, bench.problem);
        return if (first.len > 0) first else null;
    }

    fn keepFirst(first: *[]const u8, problem: []const u8) void {
        if (first.len == 0) first.* = problem;
    }
};

/// One file a step of the upgrade changed.
pub const Change = struct {
    path: []const u8,
    how: How,

    pub const How = enum { added, modified, removed };
};

/// One version the files were brought forward through.
pub const Step = struct {
    from: []const u8,
    to: []const u8,
    /// What each migration of the step says it does, in order.
    did: []const []const u8 = &.{},
    changed: []const Change = &.{},
};

/// One difference between the two sides.
pub const Difference = struct {
    severity: Severity,
    kind: Kind,
    /// What it is about: a test, a scene, a screen, a replay, a file.
    name: []const u8,
    /// One sentence for a person.
    what: []const u8,
    /// A replay's first frame that differs.
    frame: ?u64 = null,
    /// The two pictures, for a picture: look at them.
    old_path: []const u8 = "",
    new_path: []const u8 = "",
    /// How far apart they are, when both could be compared and have one size.
    apart: ?Apart = null,
};

/// How far apart two pictures are, each from 0 to 1: the share of the pixels that differ, how much the
/// one that differs the most does, and how much all of them do on average.
pub const Apart = struct { share: f64, most: f64, average: f64 };

/// How much was put side by side.
pub const Compared = struct {
    pictures: usize = 0,
    screens: usize = 0,
    tests: usize = 0,
    replays: usize = 0,
    /// The sample saves the new side loaded, and how many of them whole.
    saves: usize = 0,
    saves_whole: usize = 0,
    bench: bool = false,
    /// What there was to compare and was not. The `.missed` rows say why; one
    /// may be about several.
    missed: usize = 0,
};

/// The two sides, side by side.
pub const Report = struct {
    from: []const u8,
    to: []const u8,
    /// There is no old side; `one_sided_reason` says why and how to get it.
    one_sided: bool = false,
    one_sided_reason: []const u8 = "",
    /// Worst first (`Severity`'s order), then by kind and name.
    differences: []const Difference = &.{},
    compared: Compared = .{},
    steps: []const Step = &.{},
    /// Files changed in the copy after it was brought forward: the fixes made
    /// there since, which taking it brings too.
    fixed: []const Change = &.{},
    /// Where `to` does something else than `from` did and the project goes on
    /// as it was: what turning each one on would change
    /// (docs/PROJECT_FORMAT.md → "Behaviour").
    kept: []const Kept = &.{},

    /// How many differences are of `severity`.
    pub fn count(self: Report, severity: Severity) usize {
        var total: usize = 0;
        for (self.differences) |difference| total += @intFromBool(difference.severity == severity);
        return total;
    }

    /// The differences that are neither notes nor what was not compared.
    pub fn real(self: Report) usize {
        return self.differences.len - self.count(.missed) - self.count(.note);
    }
};

/// What counts as slower: more than this much more, and more than the floor.
pub const slower_ratio: f64 = 0.2;
pub const slower_floor_ms: f64 = 0.25;
pub const memory_floor_bytes: u64 = 8 << 20;
/// How far a widget may move or grow, in pixels, and still be where it was.
pub const widget_slack: f64 = 1;

/// A change of `behaviour.zig` that is off in the copy.
pub const Kept = @import("behaviour.zig").Change;

pub const CompareOptions = struct {
    /// What a picture may differ by: a project's own pictures' tolerance.
    tolerance: f64 = golden.default_tolerance,
    /// Why there is no old side, when there is none.
    one_sided_reason: []const u8 = "",
    steps: []const Step = &.{},
    fixed: []const Change = &.{},
    kept: []const Kept = &.{},
};

/// **Put `new` beside `old`** and name every difference, the worst first.
/// `old` is null when its engine did not play (one-sided), and one of which
/// nothing ran is as none. `io` reads the pictures.
pub fn compare(arena: Allocator, io: std.Io, from: []const u8, given: ?Record, new: Record, options: CompareOptions) Allocator.Error!Report {
    var found: Found = .{ .arena = arena, .from = from, .to = new.engine };
    var compared: Compared = .{};
    var old = given;
    var one_sided_reason = options.one_sided_reason;
    if (given) |record| if (record.nothingRan()) |why| {
        old = null;
        one_sided_reason = try found.say("zigame {s} is on this computer, but nothing of it ran: {s}. Once that is seen to, play the try again", .{ from, why });
    };
    if (old) |before| {
        compared.pictures = try comparePictures(&found, io, before.pictures, new.pictures, options.tolerance);
        compared.screens = try compareScreens(&found, before, new);
        compared.tests = try compareTests(&found, before.tests, new.tests);
        compared.replays = try compareReplays(&found, before.replays, new.replays);
        compared.bench = try compareBench(&found, before.bench, new.bench);
    } else try alone(&found, new);
    if (new.unpictured.len > 0) try found.miss(.picture, "scenes/", new.unpictured.len, try found.say("{d} scene{s} past the first {d} {s} not pictured: {s}", .{
        new.unpictured.len,             plural(new.unpictured.len),
        new.pictures.len,               if (new.unpictured.len == 1) "was" else "were",
        try found.some(new.unpictured),
    }));
    if (new.saves) |saves| {
        compared.saves = saves.samples.len;
        for (saves.samples) |one| compared.saves_whole += @intFromBool(one.whole());
        try compareSaves(&found, if (old) |before| before.saves else null, saves);
    }
    for (options.steps) |step| try stepNotes(&found, step);
    for (options.fixed) |change| try found.add(.{ .severity = .note, .kind = .file, .name = change.path, .what = try found.say("{s} in the copy since it was brought forward", .{@tagName(change.how)}) });
    std.mem.sort(Difference, found.list.items, {}, worseFirst);
    return .{
        .from = from,
        .to = new.engine,
        .one_sided = old == null,
        .one_sided_reason = if (old == null) one_sided_reason else "",
        .differences = found.list.items,
        .compared = compared: {
            compared.missed = found.missed;
            break :compared compared;
        },
        .steps = options.steps,
        .fixed = options.fixed,
        .kept = options.kept,
    };
}

const Found = struct {
    arena: Allocator,
    from: []const u8,
    to: []const u8,
    list: std.ArrayList(Difference) = .empty,
    missed: usize = 0,

    fn add(self: *Found, difference: Difference) Allocator.Error!void {
        try self.list.append(self.arena, difference);
    }

    /// `count` things that are not compared, in one row that says why.
    fn miss(self: *Found, kind: Kind, name: []const u8, count: usize, what: []const u8) Allocator.Error!void {
        self.missed += count;
        try self.add(.{ .severity = .missed, .kind = kind, .name = name, .what = what });
    }

    /// The first five of `names`, and how many more there are.
    fn some(self: *Found, names: []const []const u8) Allocator.Error![]const u8 {
        const shown = names[0..@min(names.len, 5)];
        const words = try std.mem.join(self.arena, ", ", shown);
        return if (names.len > shown.len) self.say("{s} and {d} more", .{ words, names.len - shown.len }) else words;
    }

    fn say(self: *Found, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }
};

fn worseFirst(_: void, left: Difference, right: Difference) bool {
    if (left.severity != right.severity) return @backingInt(left.severity) < @backingInt(right.severity);
    if (left.kind != right.kind) return @backingInt(left.kind) < @backingInt(right.kind);
    return std.mem.lessThan(u8, left.name, right.name);
}

// ─── Pictures ────────────────────────────────────────────────────────────

fn comparePictures(found: *Found, io: std.Io, old: []const Picture, new: []const Picture, tolerance: f64) Allocator.Error!usize {
    var compared: usize = 0;
    for (old) |before| {
        const after = pictureOf(new, before.scene) orelse {
            if (before.problem.len == 0) try found.add(.{ .severity = .broken, .kind = .picture, .name = before.scene, .what = try found.say(
                "{s} drew it; {s} did not picture it",
                .{ found.from, found.to },
            ) });
            continue;
        };
        if (before.problem.len == 0 and after.problem.len != 0) {
            try found.add(.{ .severity = .broken, .kind = .picture, .name = before.scene, .what = try found.say(
                "{s} drew it; {s} could not: {s}",
                .{ found.from, found.to, after.problem },
            ) });
            continue;
        }
        if (before.problem.len != 0 and after.problem.len == 0) {
            found.missed += 1;
            try found.add(.{ .severity = .missed, .kind = .picture, .name = before.scene, .what = try found.say(
                "{s} could not draw it ({s}); {s} does",
                .{ found.from, before.problem, found.to },
            ), .new_path = after.path });
            continue;
        }
        if (before.problem.len != 0) {
            try found.miss(.picture, before.scene, 1, try found.say("neither could draw it: {s}", .{after.problem}));
            continue;
        }
        const measured = measurePictures(found.arena, io, before.path, after.path, tolerance) catch |err| {
            found.missed += 1;
            try found.add(.{ .severity = .missed, .kind = .picture, .name = before.scene, .what = try found.say(
                "the two pictures could not be compared: {s}",
                .{@errorName(err)},
            ), .old_path = before.path, .new_path = after.path });
            continue;
        };
        compared += 1;
        if (measured.ok) continue;
        const what = if (measured.size_mismatch)
            try found.say("the two pictures are not the same size", .{})
        else
            try found.say("{d:.1}% of the pixels differ, the most by {d:.0}% at {d},{d}", .{
                measured.differing_ratio * 100, measured.max_delta * 100, measured.worst_x, measured.worst_y,
            });
        const apart: ?Apart = if (measured.size_mismatch) null else .{ .share = measured.differing_ratio, .most = measured.max_delta, .average = measured.mean_delta };
        try found.add(.{ .severity = .looks, .kind = .picture, .name = before.scene, .what = what, .old_path = before.path, .new_path = after.path, .apart = apart });
    }
    for (new) |after| if (pictureOf(old, after.scene) == null) {
        if (after.problem.len > 0) {
            try notDrawn(found, after);
        } else try found.add(.{ .severity = .note, .kind = .picture, .name = after.scene, .what = try found.say("only {s} pictured it", .{found.to}), .new_path = after.path });
    };
    return compared;
}

fn notDrawn(found: *Found, picture: Picture) Allocator.Error!void {
    try found.add(.{ .severity = .broken, .kind = .picture, .name = picture.scene, .what = try found.say("{s} could not draw it: {s}", .{ found.to, picture.problem }) });
}

fn pictureOf(pictures: []const Picture, scene: []const u8) ?Picture {
    for (pictures) |picture| if (std.mem.eql(u8, picture.scene, scene)) return picture;
    return null;
}

/// The two PNGs at `old_path` and `new_path`, compared at `tolerance`.
pub fn measurePictures(arena: Allocator, io: std.Io, old_path: []const u8, new_path: []const u8, tolerance: f64) !golden.Difference {
    const limit: std.Io.Limit = .limited(png.max_pixel_bytes);
    const old_bytes = try std.Io.Dir.cwd().readFileAlloc(io, old_path, arena, limit);
    const new_bytes = try std.Io.Dir.cwd().readFileAlloc(io, new_path, arena, limit);
    var before = try png.decode(arena, old_bytes);
    defer before.deinit(arena);
    var after = try png.decode(arena, new_bytes);
    defer after.deinit(arena);
    if (before.width != after.width or before.height != after.height) return .{ .ok = false, .size_mismatch = true, .max_delta = 1 };
    return golden.compare(before.rgba, after.rgba, before.width, before.height, tolerance);
}

// ─── Screens ─────────────────────────────────────────────────────────────

fn compareScreens(found: *Found, old_side: Record, new_side: Record) Allocator.Error!usize {
    const old = old_side.screens;
    const new = new_side.screens;
    if (new_side.screens_problem.len > 0) {
        if (old_side.screens_problem.len > 0) {
            try found.miss(.screen, "screens", 1, try found.say("neither could say which there are: {s}", .{new_side.screens_problem}));
        } else try found.add(.{ .severity = .broken, .kind = .screen, .name = "screens", .what = try found.say("{s} said which there are; {s} could not: {s}", .{ found.from, found.to, new_side.screens_problem }) });
        return 0;
    }
    if (old_side.screens_problem.len > 0) {
        for (new) |after| if (after.problem.len > 0) try notLaidOut(found, after);
        try found.miss(.screen, "screens", @max(new.len, 1), try found.say("none is compared, as {s} could not say which there are: {s}", .{ found.from, old_side.screens_problem }));
        return 0;
    }
    var compared: usize = 0;
    for (new) |after| if (screenOf(old, after.name) == null) {
        if (after.problem.len > 0) try notLaidOut(found, after) else try found.add(.{ .severity = .note, .kind = .screen, .name = after.name, .what = try found.say("only {s} has it", .{found.to}) });
    };
    for (old) |before| {
        const after = screenOf(new, before.name) orelse {
            if (before.problem.len == 0) try found.add(.{ .severity = .broken, .kind = .screen, .name = before.name, .what = try found.say("{s} laid it out; {s} has no such screen", .{ found.from, found.to }) });
            continue;
        };
        if (before.problem.len == 0 and after.problem.len != 0) {
            try found.add(.{ .severity = .broken, .kind = .screen, .name = before.name, .what = try found.say("{s} laid it out; {s} could not: {s}", .{ found.from, found.to, after.problem }) });
            continue;
        }
        if (before.problem.len != 0) {
            try found.miss(.screen, before.name, 1, if (after.problem.len != 0)
                try found.say("neither could lay it out: {s}", .{after.problem})
            else
                try found.say("{s} could not lay it out ({s}); {s} does", .{ found.from, before.problem, found.to }));
            continue;
        }
        compared += 1;
        var moved: usize = 0;
        var worst: f64 = 0;
        var worst_name: []const u8 = "";
        var gone: usize = 0;
        var changed_text: []const u8 = "";
        for (before.widgets) |widget| {
            const now = widgetOf(after.widgets, widget) orelse {
                gone += 1;
                continue;
            };
            const shift = @max(@max(@abs(now.x - widget.x), @abs(now.y - widget.y)), @max(@abs(now.width - widget.width), @abs(now.height - widget.height)));
            if (shift > widget_slack) {
                moved += 1;
                if (shift > worst) {
                    worst = shift;
                    worst_name = widgetLabel(widget);
                }
            }
            if (changed_text.len == 0 and !std.mem.eql(u8, now.text, widget.text)) changed_text = widgetLabel(widget);
        }
        const added = after.widgets.len -| (before.widgets.len - gone);
        if (moved == 0 and gone == 0 and added == 0 and changed_text.len == 0) continue;
        var words: std.Io.Writer.Allocating = .init(found.arena);
        const writer = &words.writer;
        var parts: usize = 0;
        if (moved > 0) {
            writer.print("{d} widget{s} moved or resized, {s} the most, by {d:.0} px", .{ moved, plural(moved), worst_name, worst }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (gone > 0) {
            writer.print("{s}{d} gone", .{ if (parts > 0) "; " else "", gone }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (added > 0) {
            writer.print("{s}{d} new", .{ if (parts > 0) "; " else "", added }) catch return error.OutOfMemory;
            parts += 1;
        }
        if (changed_text.len > 0) writer.print("{s}{s} reads differently", .{ if (parts > 0) "; " else "", changed_text }) catch return error.OutOfMemory;
        try found.add(.{ .severity = .looks, .kind = .screen, .name = before.name, .what = words.written() });
    }
    return compared;
}

fn notLaidOut(found: *Found, screen: Screen) Allocator.Error!void {
    try found.add(.{ .severity = .broken, .kind = .screen, .name = screen.name, .what = try found.say("{s} could not lay it out: {s}", .{ found.to, screen.problem }) });
}

fn screenOf(screens: []const Screen, name: []const u8) ?Screen {
    for (screens) |screen| if (std.mem.eql(u8, screen.name, name)) return screen;
    return null;
}

/// The same widget on the other side: the same entity and name. An older engine can answer a name it
/// had already let go of (1.0.0 does for the value of a settings row), and bytes that are no words say
/// nothing: there the entity and what it is have to do.
fn widgetOf(widgets: []const Widget, wanted: Widget) ?Widget {
    const named = isWords(wanted.name);
    for (widgets) |widget| if (widget.entity == wanted.entity and std.mem.eql(u8, if (named) widget.name else widget.kind, if (named) wanted.name else wanted.kind)) return widget;
    return null;
}

/// Whether a name is characters a person could have typed.
fn isWords(name: []const u8) bool {
    for (name) |byte| if (std.ascii.isControl(byte)) return false;
    return std.unicode.utf8ValidateSlice(name);
}

fn widgetLabel(widget: Widget) []const u8 {
    if (widget.name.len > 0 and isWords(widget.name)) return widget.name;
    if (widget.kind.len > 0) return widget.kind;
    return "a widget";
}

// ─── Play tests ──────────────────────────────────────────────────────────

fn compareTests(found: *Found, old: ?Tests, new: ?Tests) Allocator.Error!usize {
    const before = old orelse {
        if (new) |after| try testsAlone(found, after);
        return 0;
    };
    const after = new orelse {
        try found.add(.{ .severity = .broken, .kind = .@"test", .name = tests_name, .what = try found.say("{s} ran the play tests; {s} found none", .{ found.from, found.to }) });
        return 0;
    };
    if (after.problem.len != 0) {
        if (before.problem.len != 0) {
            try found.miss(.@"test", tests_name, 1, try found.say("neither ran the play tests. {s}: {s}. {s}: {s}", .{ found.from, before.problem, found.to, after.problem }));
        } else try found.add(.{ .severity = .broken, .kind = .@"test", .name = tests_name, .what = try found.say("{s} ran the play tests; {s} could not: {s}", .{ found.from, found.to, after.problem }) });
        return 0;
    }
    if (before.problem.len != 0) {
        try testsAlone(found, after);
        try found.miss(.@"test", tests_name, @max(after.cases.len, 1), try found.say("none is compared, as {s} could not run the play tests: {s}", .{ found.from, before.problem }));
        return 0;
    }
    var compared: usize = 0;
    for (before.cases, 0..) |was, at| {
        const now = caseLike(after.cases, before.cases, at) orelse {
            try found.add(.{ .severity = if (was.outcome == .passed) .broken else .note, .kind = .@"test", .name = was.name, .what = try found.say("{s} ran it ({s}); {s} did not", .{ found.from, @tagName(was.outcome), found.to }) });
            continue;
        };
        compared += 1;
        if (was.outcome == now.outcome) continue;
        if (now.outcome == .failed) {
            try found.add(.{ .severity = .broken, .kind = .@"test", .name = was.name, .what = try found.say("{s} on {s}, fails on {s}: {s}", .{ pastOf(was.outcome), found.from, found.to, now.message }) });
        } else if (was.outcome == .failed) {
            try found.add(.{ .severity = .note, .kind = .@"test", .name = was.name, .what = try found.say("failed on {s}, {s} on {s}", .{ found.from, pastOf(now.outcome), found.to }) });
        } else {
            try found.add(.{ .severity = .note, .kind = .@"test", .name = was.name, .what = try found.say("{s} on {s}, {s} on {s}", .{ pastOf(was.outcome), found.from, pastOf(now.outcome), found.to }) });
        }
    }
    for (after.cases, 0..) |case, at| if (caseLike(before.cases, after.cases, at) == null) {
        if (case.outcome == .failed) try newFailure(found, case) else try found.add(.{ .severity = .note, .kind = .@"test", .name = case.name, .what = try found.say("only {s} ran it ({s})", .{ found.to, @tagName(case.outcome) }) });
    };
    return compared;
}

const tests_name = "tests/";

/// What the new side's tests say by themselves.
fn testsAlone(found: *Found, tests: Tests) Allocator.Error!void {
    if (tests.problem.len != 0) try found.add(.{ .severity = .broken, .kind = .@"test", .name = tests_name, .what = try found.say("{s} could not run the play tests: {s}", .{ found.to, tests.problem }) });
    for (tests.cases) |case| if (case.outcome == .failed) try newFailure(found, case);
}

fn newFailure(found: *Found, case: Case) Allocator.Error!void {
    try found.add(.{ .severity = .broken, .kind = .@"test", .name = case.name, .what = try found.say("fails on {s}: {s}", .{ found.to, case.message }) });
}

/// The case of `cases` that `list[at]` is on its own side. A file may give two
/// of its tests one name: the second of it is the second there too.
fn caseLike(cases: []const Case, list: []const Case, at: usize) ?Case {
    var before: usize = 0;
    for (list[0..at]) |case| before += @intFromBool(isCalled(case, list[at]));
    for (cases) |case| {
        if (!isCalled(case, list[at])) continue;
        if (before == 0) return case;
        before -= 1;
    }
    return null;
}

fn isCalled(case: Case, wanted: Case) bool {
    return std.mem.eql(u8, case.name, wanted.name) and std.mem.eql(u8, case.file, wanted.file);
}

fn pastOf(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .passed => "passed",
        .failed => "failed",
        .skipped => "skipped",
    };
}

// ─── Replays ─────────────────────────────────────────────────────────────

fn compareReplays(found: *Found, old: []const Replay, new: []const Replay) Allocator.Error!usize {
    var compared: usize = 0;
    for (old) |before| {
        const after = replayOf(new, before.name) orelse {
            if (before.problem.len == 0) try found.add(.{ .severity = .broken, .kind = .replay, .name = before.name, .what = try found.say("{s} played it; {s} did not", .{ found.from, found.to }) });
            continue;
        };
        if (before.problem.len == 0 and after.problem.len != 0) {
            try found.add(.{ .severity = .broken, .kind = .replay, .name = before.name, .what = try found.say("{s} played it; {s} could not: {s}", .{ found.from, found.to, after.problem }) });
            continue;
        }
        if (before.problem.len != 0) {
            // The recording itself is still there to be compared with.
            try found.miss(.replay, before.name, 1, if (after.problem.len != 0)
                try found.say("neither could play it: {s}", .{after.problem})
            else
                try found.say("{s} could not play it: {s}", .{ found.from, before.problem }));
            if (after.problem.len == 0) try replayAlone(found, after);
            continue;
        }
        compared += 1;
        if (firstDifferent(before.digests, after.digests)) |frame| {
            try found.add(.{ .severity = .diverged, .kind = .replay, .name = before.name, .frame = frame, .what = try found.say(
                "plays differently from frame {d} of {d}{s}",
                .{ frame, @max(before.frames, after.frames), if (before.left_recording == null and after.left_recording != null) "; it no longer plays as it was recorded" else "" },
            ) });
        }
    }
    for (new) |after| if (replayOf(old, after.name) == null) try replayAlone(found, after);
    return compared;
}

/// What the new side says of a recording by itself.
fn replayAlone(found: *Found, replay: Replay) Allocator.Error!void {
    if (replay.problem.len != 0) {
        try found.add(.{ .severity = .broken, .kind = .replay, .name = replay.name, .what = try found.say("{s} could not play it: {s}", .{ found.to, replay.problem }) });
    } else if (replay.left_recording) |frame| {
        try found.add(.{ .severity = .diverged, .kind = .replay, .name = replay.name, .frame = frame, .what = try found.say("no longer plays as it was recorded, from frame {d}", .{frame}) });
    }
}

// ─── Players' saves ──────────────────────────────────────────────────────

/// Losses of one save a difference names; `zigame saves <dir> check` has all.
const told_losses = 3;

/// **What the new engine loses of a player's save counts even with nothing to
/// put beside it**: a player's older version wrote it. Where the old side
/// loaded it too, what it loses as well is none of the upgrade's doing.
fn compareSaves(found: *Found, old: ?Saves, new: Saves) Allocator.Error!void {
    if (new.unkept > 0) try found.add(.{ .severity = .note, .kind = .save, .name = "saves/", .what = try found.say(
        "{d} saved game{s} and no sample: `zigame saves <dir> keep <slot>` makes one, and every upgrade then says what its player would lose",
        .{ new.unkept, plural(new.unkept) },
    ) });
    if (new.problem.len > 0) try found.add(.{ .severity = .broken, .kind = .save, .name = sample.folder, .what = try found.say("{s} could not load them: {s}", .{ found.to, new.problem }) });
    if (old) |before| if (before.problem.len > 0 and new.problem.len == 0) try found.miss(.save, sample.folder, @max(new.samples.len, 1), try found.say("only {s} loaded them, as {s} could not: {s}", .{ found.to, found.from, before.problem }));
    for (new.samples) |now| {
        const was: ?sample.Check = if (old) |before| checkOf(before.samples, now.file) else null;
        if (now.refused.len > 0) {
            const before = if (was) |check| check.refused.len > 0 else false;
            try found.add(.{ .severity = if (before) .note else .broken, .kind = .save, .name = now.file, .what = try found.say("does not load on {s}{s}: {s}", .{ found.to, if (before) ", nor before" else "", now.refused }) });
            continue;
        }
        for (now.errors) |problem| {
            const before = if (was) |check| hasText(check.errors, problem) else false;
            try found.add(.{ .severity = if (before) .note else .broken, .kind = .save, .name = now.file, .what = try found.say("a script fails with it{s}: {s}", .{ if (before) ", as before" else "", problem }) });
        }
        var words: std.Io.Writer.Allocating = .init(found.arena);
        var lost: usize = 0;
        var before_too: usize = 0;
        for (now.lost) |loss| {
            if (was) |check| if (hasLoss(check.lost, loss)) {
                before_too += 1;
                continue;
            };
            lost += 1;
            if (lost > told_losses) continue;
            if (lost > 1) words.writer.writeAll("; ") catch return error.OutOfMemory;
            sample.writeLoss(&words.writer, loss) catch return error.OutOfMemory;
        }
        const all = lost + now.more_lost;
        if (all > 0) try found.add(.{ .severity = if (was == null) .diverged else .broken, .kind = .save, .name = now.file, .what = try found.say("loads on {s} without {d} thing{s} it holds: {s}{s}", .{
            found.to,
            all,
            plural(all),
            words.written(),
            if (all > told_losses) try found.say("; and {d} more (`zigame saves <dir> check`)", .{all - told_losses}) else "",
        }) });
        if (before_too > 0) try found.add(.{ .severity = .note, .kind = .save, .name = now.file, .what = try found.say("loads without {d} thing{s} it holds, as on {s}", .{ before_too, plural(before_too), found.from }) });
    }
}

fn checkOf(checks: []const sample.Check, file: []const u8) ?sample.Check {
    for (checks) |check| if (std.mem.eql(u8, check.file, file)) return check;
    return null;
}

fn hasText(list: []const []const u8, wanted: []const u8) bool {
    for (list) |text| if (std.mem.eql(u8, text, wanted)) return true;
    return false;
}

fn hasLoss(list: []const sample.Loss, wanted: sample.Loss) bool {
    for (list) |loss| {
        if (std.mem.eql(u8, loss.of, wanted.of) and std.mem.eql(u8, loss.what, wanted.what) and std.mem.eql(u8, loss.why, wanted.why)) return true;
    }
    return false;
}

/// The first frame whose digest differs, or where one side stops.
pub fn firstDifferent(old: []const u64, new: []const u64) ?u64 {
    const shared = @min(old.len, new.len);
    for (old[0..shared], new[0..shared], 0..) |before, after, frame| if (before != after) return frame;
    if (old.len != new.len) return shared;
    return null;
}

fn replayOf(replays: []const Replay, name: []const u8) ?Replay {
    for (replays) |replay| if (std.mem.eql(u8, replay.name, name)) return replay;
    return null;
}

// ─── Speed and memory ────────────────────────────────────────────────────

fn compareBench(found: *Found, old: ?Bench, new: ?Bench) Allocator.Error!bool {
    const before = old orelse return false;
    const after = new orelse return false;
    if (before.problem.len != 0) {
        try found.miss(.speed, "bench", 1, if (after.problem.len != 0)
            try found.say("neither ran it, so speed and memory are not compared: {s}", .{after.problem})
        else
            try found.say("{s} could not run it, so speed and memory are not compared: {s}", .{ found.from, before.problem }));
        return false;
    }
    if (after.problem.len != 0) {
        try found.add(.{ .severity = .broken, .kind = .speed, .name = "bench", .what = try found.say("{s} ran the bench; {s} could not: {s}", .{ found.from, found.to, after.problem }) });
        return false;
    }
    if (grew(before.ms_per_frame, after.ms_per_frame, slower_floor_ms)) {
        try found.add(.{ .severity = .slower, .kind = .speed, .name = "frame time", .what = try found.say("{d:.2} ms a frame on {s}, {d:.2} ms on {s} ({s})", .{
            before.ms_per_frame, found.from, after.ms_per_frame, found.to, try percent(found, before.ms_per_frame, after.ms_per_frame),
        }) });
    } else if (grew(after.ms_per_frame, before.ms_per_frame, slower_floor_ms)) {
        try found.add(.{ .severity = .note, .kind = .speed, .name = "frame time", .what = try found.say("faster: {d:.2} ms a frame on {s}, {d:.2} ms on {s}", .{
            before.ms_per_frame, found.from, after.ms_per_frame, found.to,
        }) });
    }
    if (before.peak_bytes > 0 and after.peak_bytes > 0) {
        const old_bytes: f64 = @floatFromInt(before.peak_bytes);
        const new_bytes: f64 = @floatFromInt(after.peak_bytes);
        if (grew(old_bytes, new_bytes, @floatFromInt(memory_floor_bytes))) {
            try found.add(.{ .severity = .slower, .kind = .memory, .name = "memory", .what = try found.say("{d} MB at most on {s}, {d} MB on {s} ({s})", .{
                before.peak_bytes >> 20, found.from, after.peak_bytes >> 20, found.to, try percent(found, old_bytes, new_bytes),
            }) });
        }
    }
    return true;
}

/// Whether `after` is more than `slower_ratio` and `floor` past `before`.
fn grew(before: f64, after: f64, floor: f64) bool {
    return after - before > floor and after > before * (1 + slower_ratio);
}

fn percent(found: *Found, before: f64, after: f64) Allocator.Error![]const u8 {
    if (before <= 0) return "new";
    return found.say("+{d:.0}%", .{(after - before) / before * 100});
}

// ─── One side alone ──────────────────────────────────────────────────────

fn alone(found: *Found, new: Record) Allocator.Error!void {
    for (new.pictures) |picture| if (picture.problem.len != 0) try notDrawn(found, picture);
    for (new.screens) |screen| if (screen.problem.len != 0) try notLaidOut(found, screen);
    if (new.screens_problem.len > 0) try found.add(.{ .severity = .broken, .kind = .screen, .name = "screens", .what = try found.say("{s} could not say which there are: {s}", .{ found.to, new.screens_problem }) });
    if (new.tests) |tests| try testsAlone(found, tests);
    for (new.replays) |replay| try replayAlone(found, replay);
    if (new.bench) |bench| if (bench.problem.len != 0) {
        try found.add(.{ .severity = .broken, .kind = .speed, .name = "bench", .what = try found.say("{s} could not run the bench: {s}", .{ found.to, bench.problem }) });
    };
}

// ─── The files brought forward ───────────────────────────────────────────

fn stepNotes(found: *Found, step: Step) Allocator.Error!void {
    for (step.changed) |change| {
        try found.add(.{ .severity = .note, .kind = .file, .name = change.path, .what = try found.say("{s} by the step {s} → {s}", .{ @tagName(change.how), step.from, step.to }) });
    }
}

// ─── Reading and writing ─────────────────────────────────────────────────

/// A record as JSON. Caller frees.
pub fn recordJson(allocator: Allocator, record: Record) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, record, .{ .whitespace = .indent_2 });
}

/// A record written by `recordJson`, read back into `arena`; null when it
/// does not parse.
pub fn parseRecord(arena: Allocator, bytes: []const u8) ?Record {
    return std.json.parseFromSliceLeaky(Record, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

/// A report as JSON for the agent. Caller frees.
pub fn reportJson(allocator: Allocator, report: Report) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, report, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

pub fn parseReport(arena: Allocator, bytes: []const u8) ?Report {
    return std.json.parseFromSliceLeaky(Report, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

/// **The report in words**, for a person: what was tried, every difference
/// worst first (at most `limit` of them, then how many more), what was
/// compared and what the upgrade changed.
pub fn writeWords(out: *std.Io.Writer, report: Report, limit: usize) std.Io.Writer.Error!void {
    try out.print("zigame {s} → {s}, tried on a copy\n", .{ report.from, report.to });
    if (report.one_sided) {
        try out.print("One-sided: {s} did not play it, so nothing below is compared with it. {s}\n", .{ report.from, report.one_sided_reason });
    }
    const real = report.real();
    const missed = report.compared.missed;
    if (real == 0) {
        try out.writeAll(if (report.one_sided) "Nothing failed on the new side.\n" else if (missed > 0) "No differences in what was compared.\n" else "No differences.\n");
    } else {
        try out.print("{d} difference{s}, the worst first:\n", .{ real, plural(real) });
    }
    var shown: usize = 0;
    for (report.differences) |difference| {
        if (difference.severity == .missed or difference.severity == .note) continue;
        if (shown == limit) break;
        try writeDifference(out, difference);
        shown += 1;
    }
    if (real > shown) try out.print("  … and {d} more (--json has them all)\n", .{real - shown});
    if (missed > 0) {
        try out.print("{d} thing{s} could not be compared:\n", .{ missed, plural(missed) });
        try writeEvery(out, report, .missed, limit);
    }
    const notes = report.count(.note);
    if (notes > 0) {
        try out.print("{d} note{s}:\n", .{ notes, plural(notes) });
        try writeEvery(out, report, .note, limit);
    }
    const compared = report.compared;
    if (!report.one_sided) {
        try out.print("Compared: {d} picture{s}, {d} screen{s}, {d} test{s}, {d} replay{s}{s}.\n", .{
            compared.pictures,                         plural(compared.pictures),
            compared.screens,                          plural(compared.screens),
            compared.tests,                            plural(compared.tests),
            compared.replays,                          plural(compared.replays),
            if (compared.bench) ", the bench" else "",
        });
    }
    if (compared.saves > 0) {
        try out.print("Players' saves: {d} of {d} sample{s} load{s} whole on {s}.\n", .{ compared.saves_whole, compared.saves, plural(compared.saves), if (compared.saves == 1) "s" else "", report.to });
    }
    for (report.steps) |step| {
        try out.print("Brought forward {s} → {s}: ", .{ step.from, step.to });
        if (step.changed.len == 0) {
            try out.writeAll("no file changed\n");
            continue;
        }
        for (step.changed, 0..) |change, index| {
            try out.print("{s}{s}", .{ if (index > 0) ", " else "", change.path });
        }
        try out.writeByte('\n');
    }
    if (report.kept.len == 0) return;
    try out.print("Kept as it was, until you turn it on (Settings, Project details, or `zigame behaviour <dir> on <name>`):\n", .{});
    for (report.kept) |change| {
        try out.print("  {s} (since {s})\n      on:  {s}\n      off: {s}\n", .{ change.name, change.since, change.now, change.before });
    }
}

/// The differences of `severity`, `limit` of them at most.
fn writeEvery(out: *std.Io.Writer, report: Report, severity: Severity, limit: usize) std.Io.Writer.Error!void {
    var written: usize = 0;
    for (report.differences) |difference| {
        if (difference.severity != severity) continue;
        if (written == limit) break;
        try writeDifference(out, difference);
        written += 1;
    }
    const every = report.count(severity);
    if (every > written) try out.print("  … and {d} more\n", .{every - written});
}

fn writeDifference(out: *std.Io.Writer, difference: Difference) std.Io.Writer.Error!void {
    try out.print("  {s:<9} {s} {s}: {s}\n", .{ @tagName(difference.severity), @tagName(difference.kind), difference.name, difference.what });
}

fn plural(count_of: usize) []const u8 {
    return if (count_of == 1) "" else "s";
}

test {
    _ = @import("upgrade_tests.zig");
    _ = @import("upgrade_missed_tests.zig");
    _ = @import("upgrade_migrate.zig");
    _ = @import("upgrade_files.zig");
}
