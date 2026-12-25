//! **Every format of a project's files, its number, and how an older one is read**
//! (docs/PROJECT_FORMAT.md -> "Every file's number"). A format is a row of
//! `table`; a change to what its files say is a `Step`, with the version that
//! brought it.
//!
//! - **A number is 1, and one more for each step**, so it never goes up without
//!   the way there.
//! - **A reader runs the steps a file is behind** on the parsed file, in memory
//!   (`today`, `text`): a player's save, a fetched package and a project nobody
//!   upgraded all open. `zigame upgrade` writes a project's own files anew with
//!   the same steps (`upgrade_migrate.zig`), one version at a time.
//! - **A newer number is refused in words** (`why`), and the file is left alone.
//! - 1.0.0 wrote most formats without a number. No number is 1 there, and a
//!   file says its number from 2 on, so nothing written today changes.
//!
//! A name that changed and kept its meaning needs no step: it is an old name
//! (`ecs/old_name.zig`), which every reader knows for good.
const std = @import("std");
const builtin = @import("builtin");
const json_depth = @import("../util/json_depth.zig");
const json_rewrite = @import("../util/json_rewrite.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Which = enum {
    project,
    scene,
    snapshot,
    save,
    progress,
    replay,
    baseline,
    strings,
    prompts,
    credits,
    material,
    machine,
    moves,
    generator,
    tiles,
    edits,
    recipe,
    import_settings,
    art_export,
    package,
    tripo_job,
    tripo_budget,
    effect,
};

/// When a file of the format says its number.
pub const Says = enum {
    /// Always: one that does not is no file of this format.
    always,
    /// Always when zigame writes it; one made by hand may leave it out, and is a 1.
    may_leave_out,
    /// From 2 on: 1.0.0 had no number for it, and a file without one is a 1.
    from_two,
};

pub const Format = struct {
    which: Which,
    /// "a scene", for a sentence.
    one: []const u8,
    /// The member of the file (of a replay's first line) that holds the number.
    member: []const u8,
    says: Says,
};

pub const table = [_]Format{
    .{ .which = .project, .one = "a project", .member = "zigame_project", .says = .from_two },
    // A screen and a prefab are scenes.
    .{ .which = .scene, .one = "a scene", .member = "zigame_scene", .says = .always },
    .{ .which = .snapshot, .one = "a snapshot", .member = "zigame_snapshot", .says = .always },
    .{ .which = .save, .one = "a saved game", .member = "zigame_save", .says = .always },
    .{ .which = .progress, .one = "a player's progress", .member = "zigame_progress", .says = .always },
    .{ .which = .replay, .one = "a replay", .member = "zigame_replay", .says = .always },
    .{ .which = .baseline, .one = "a bench baseline", .member = "zigame_bench_baseline", .says = .may_leave_out },
    .{ .which = .strings, .one = "a strings file", .member = "zigame_strings", .says = .from_two },
    .{ .which = .prompts, .one = "a prompts file", .member = "zigame_prompts", .says = .from_two },
    .{ .which = .credits, .one = "a credits file", .member = "zigame_credits", .says = .from_two },
    .{ .which = .material, .one = "a material", .member = "zigame_material", .says = .from_two },
    .{ .which = .machine, .one = "a state machine", .member = "zigame_states", .says = .from_two },
    .{ .which = .moves, .one = "a fighter's moves", .member = "zigame_moves", .says = .from_two },
    .{ .which = .generator, .one = "a generator graph", .member = "zigame_generator", .says = .from_two },
    .{ .which = .tiles, .one = "a tile set", .member = "version", .says = .may_leave_out },
    .{ .which = .edits, .one = "a list of terrain edits", .member = "version", .says = .may_leave_out },
    // Its own `version` is the sound generator's, not the file's.
    .{ .which = .recipe, .one = "a sound recipe", .member = "zigame_recipe", .says = .from_two },
    .{ .which = .import_settings, .one = "an asset's import settings", .member = "zigame_import", .says = .from_two },
    .{ .which = .art_export, .one = "an art export", .member = "zigame_export", .says = .from_two },
    .{ .which = .package, .one = "a package", .member = "zigame_package", .says = .from_two },
    .{ .which = .tripo_job, .one = "a Tripo job", .member = "zigame_tripo_job", .says = .always },
    .{ .which = .tripo_budget, .one = "a Tripo budget", .member = "zigame_tripo_budget", .says = .from_two },
    .{ .which = .effect, .one = "an effect", .member = "zigame_effect", .says = .from_two },
};

/// One change to what a format's files say.
pub const Step = struct {
    which: Which,
    /// The version whose files are the first to be so.
    since: []const u8,
    /// One line for the upgrade's report.
    what: []const u8,
    /// Changes a parsed file of the number before this step into one of its
    /// own. It leaves alone what already is as it says (a file made by hand has
    /// no number), and names an entity or a component as that file did. A
    /// number may be an `.integer`, a `.float` or a `.number_string`
    /// (`asNumber`). A replay is handed over one line at a time. Null for a step
    /// that only adds: a file of the number before says nothing else than one of
    /// its own would, so no file changes, and none is written anew for it.
    run: ?*const fn (arena: Allocator, file: *Value) error{OutOfMemory}!void,
};

/// **Every step zigame has**, a format's own oldest first. Never deleted: a
/// file of any earlier number takes them all.
///
/// None changes a file yet: what 1.0.0 wrote is as good as what is written today.
pub const steps = [_]Step{
    // A reader of 1 would play the keys and pass over the actions.
    .{ .which = .replay, .since = "1.1.0", .what = "a recording has the game's actions beside the keys behind them", .run = null },
};

pub const Error = error{
    OutOfMemory,
    /// Its number is above the one this zigame writes.
    NewerFile,
    /// It has no number and every file of its format has one, or one that is none.
    NoNumber,
};

pub fn formatOf(which: Which) *const Format {
    return &table[@backingInt(which)];
}

comptime {
    for (table, 0..) |format, index| {
        if (@backingInt(format.which) != index) @compileError("formats.table is in `Which`'s order: " ++ format.one);
    }
}

// ─── The numbers ───────────────────────────────────────────────────────────

/// The number of `which` that this zigame's own steps make. Known while compiling.
pub fn released(which: Which) u32 {
    var count: u32 = 1;
    for (steps) |step| count += @intFromBool(step.which == which);
    return count;
}

/// The number this zigame writes for `which` (`released`, and in a test the
/// steps it pretends).
pub fn number(which: Which) u32 {
    var count = released(which);
    if (builtin.is_test) for (pretended) |step| {
        count += @intFromBool(step.which == which);
    };
    return count;
}

/// The number the steps up to and with `version` make, and those of every
/// version for null. A version still being made counts the steps of its own
/// release: `1.2.0-rc.1` writes what `1.2.0` will.
pub fn numberBy(which: Which, version: ?[]const u8) u32 {
    const by = version orelse return number(which);
    var count: u32 = 1;
    for (lists()) |list| for (list) |step| {
        count += @intFromBool(step.which == which and !isAfter(step.since, by));
    };
    return count;
}

/// Whether `version` is a later one than `other`, whose release candidate counts
/// as the release. What is no version is not.
pub fn isAfter(version: []const u8, other: []const u8) bool {
    var theirs = std.SemanticVersion.parse(other) catch return false;
    const ours = std.SemanticVersion.parse(version) catch return false;
    theirs.pre = null;
    return ours.order(theirs) == .gt;
}

/// The real steps, then the ones a test pretends.
fn lists() [2][]const Step {
    return .{ &steps, if (builtin.is_test) pretended else &.{} };
}

/// Whether no step changes a file: nothing to look for, then.
pub fn none() bool {
    for (lists()) |list| for (list) |step| if (step.run != null) return false;
    return true;
}

/// The number to write into a file of `which`, or null when its files say none yet.
pub fn said(which: Which) ?u32 {
    const now = number(which);
    return if (formatOf(which).says == .from_two and now == 1) null else now;
}

/// The number `file` says, a `file` that is an object.
pub fn numberIn(which: Which, file: Value) error{NoNumber}!u32 {
    const format = formatOf(which);
    return numberOf(file.object.get(format.member) orelse return if (format.says == .always) error.NoNumber else 1);
}

/// The number `value` is, the member a file says its number with.
pub fn numberOf(value: Value) error{NoNumber}!u32 {
    const found: i64 = switch (value) {
        .integer => |whole| whole,
        // Past what an `i64` holds: some zigame's, far newer than this one.
        .number_string => |digits| std.fmt.parseInt(i64, digits, 10) catch |err| switch (err) {
            error.Overflow => if (digits[0] == '-') return error.NoNumber else std.math.maxInt(i64),
            error.InvalidCharacter => return error.NoNumber,
        },
        else => return error.NoNumber,
    };
    if (found < 1) return error.NoNumber;
    return std.math.lossyCast(u32, found);
}

// ─── Reading ───────────────────────────────────────────────────────────────

/// **`file` as this zigame would have written it**: itself when it is at today's
/// number, else a copy in `arena`, which borrows `file`'s text, with every step
/// it is behind run on it. A number 1.0.0 did not have is not in the answer, so
/// a reader that refuses a key it does not know has nothing to learn. What is
/// not an object is answered as it is: its reader says what it wants.
pub fn today(arena: Allocator, which: Which, file: Value) Error!Value {
    if (file != .object) return file;
    const at = try numberIn(which, file);
    const now = number(which);
    if (at > now) return error.NewerFile;
    const format = formatOf(which);
    const hidden = format.says == .from_two and file.object.contains(format.member);
    if (at == now and !hidden) return file;
    var copy: Value = if (at == now) .{ .object = try file.object.clone(arena) } else try clone(arena, file, 0);
    try runFrom(arena, which, at, now, &copy);
    if (copy != .object) return copy;
    if (format.says == .from_two) {
        _ = copy.object.orderedRemove(format.member);
    } else try copy.object.put(arena, format.member, .{ .integer = now });
    return copy;
}

/// How a file is parsed that is read as text next: a reader that leaves out
/// the keys it does not know takes a file with one of them twice (two `"//"`
/// comments), so its number counts there too.
const as_read: std.json.ParseOptions = .{ .parse_numbers = false, .duplicate_field_behavior = .use_last };

/// **A file's text as this zigame would have written it**, for a reader that
/// parses straight into a struct: `bytes` itself when there is nothing to do,
/// else written anew in `arena`. What does not parse is answered as it is.
pub fn text(arena: Allocator, which: Which, bytes: []const u8) Error![]const u8 {
    // No file of this format has a step or a number to look at.
    if (number(which) == 1 and formatOf(which).says == .from_two and std.mem.indexOf(u8, bytes, formatOf(which).member) == null) return bytes;
    if (json_depth.exceeds(bytes, json_depth.max_depth)) return bytes;
    const file = std.json.parseFromSliceLeaky(Value, arena, bytes, as_read) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return bytes,
    };
    if (file != .object) return bytes;
    const at = numberIn(which, file) catch return error.NoNumber;
    if (at == number(which)) return bytes;
    return json_rewrite.encode(arena, try today(arena, which, file));
}

/// Run on `file` the steps of `which` that take it from number `at` to `to`.
pub fn runFrom(arena: Allocator, which: Which, at: u32, to: u32, file: *Value) error{OutOfMemory}!void {
    var reached: u32 = 1;
    for (lists()) |list| for (list) |step| {
        if (step.which != which) continue;
        reached += 1;
        if (reached <= at or reached > to) continue;
        if (step.run) |run| try run(arena, file);
    };
}

/// **A project's own file written anew** by the steps up to `version` (all of
/// them for null), every other byte its own, in `arena`; the steps that changed
/// something in it join `took`. Null when none does: the file is as good as one
/// of today's, and stays as it is.
pub fn forward(arena: Allocator, which: Which, bytes: []const u8, version: ?[]const u8, took: *std.ArrayList(*const Step)) Error!?[]const u8 {
    // The world in a snapshot is a scene, with a number of its own.
    const holds_scene = which == .snapshot and numberBy(.scene, version) != 1;
    if (numberBy(which, version) == 1 and !holds_scene) return null;
    if (json_depth.exceeds(bytes, json_depth.max_depth)) return null;
    var file = std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (file != .object) return null;
    var now = bytes;
    try take(arena, which, &file, &file, version, &now, took);
    if (holds_scene and file == .object) {
        if (file.object.getPtr("world")) |world| {
            if (world.* == .object) try take(arena, .scene, world, &file, version, &now, took);
        }
    }
    return if (now.ptr == bytes.ptr) null else now;
}

/// Run on `part`, a file of `which` that is `whole` or stands in it, the steps
/// it is behind, and keep `whole`'s text in `now`.
fn take(arena: Allocator, which: Which, part: *Value, whole: *Value, version: ?[]const u8, now: *[]const u8, took: *std.ArrayList(*const Step)) Error!void {
    const at = try numberIn(which, part.*);
    const to = numberBy(which, version);
    if (at > number(which)) return error.NewerFile;
    const before = now.*;
    var reached: u32 = 1;
    for (lists()) |list| for (list) |*step| {
        if (step.which != which) continue;
        reached += 1;
        if (reached <= at or reached > to) continue;
        const run = step.run orelse continue;
        try run(arena, part);
        const written = try json_rewrite.rewrite(arena, now.*, whole.*);
        if (written.ptr == now.ptr) continue;
        try took.append(arena, step);
        now.* = written;
    };
    if (now.ptr == before.ptr or part.* != .object) return;
    // The number is the first member, as zigame writes it.
    const member = formatOf(which).member;
    if (part.object.getPtr(member)) |said_now| {
        said_now.* = .{ .integer = to };
    } else {
        var numbered: std.json.ObjectMap = .empty;
        try numbered.ensureTotalCapacity(arena, part.object.count() + 1);
        numbered.putAssumeCapacity(member, .{ .integer = to });
        for (part.object.keys(), part.object.values()) |key, value| numbered.putAssumeCapacity(key, value);
        part.* = .{ .object = numbered };
    }
    now.* = try json_rewrite.rewrite(arena, before, whole.*);
}

/// Whether an upgrade leaves the files of `which` as they were written. A
/// player's save and progress, and a recording, are read by the engine they
/// came from as well (a replay plays there): each is brought forward in memory,
/// every time it is read.
pub fn staysAsWritten(which: Which) bool {
    return switch (which) {
        .save, .progress, .replay => true,
        else => false,
    };
}

/// A sentence for a file `today` refused: "a newer zigame wrote this scene
/// (its zigame_scene is 3, and this one reads up to 1): …".
pub fn why(buffer: []u8, which: Which, file: Value, refused: Error) []const u8 {
    const format = formatOf(which);
    return switch (refused) {
        error.NewerFile => newer(buffer, which, if (file == .object) numberIn(which, file) catch 0 else 0),
        error.NoNumber => std.fmt.bufPrint(buffer, "not {s}: it has no \"{s}\" number (this zigame writes {d})", .{ format.one, format.member, number(which) }) catch "it does not say its number",
        error.OutOfMemory => "out of memory",
    };
}

/// The sentence for a file whose number is `found`, above this zigame's.
pub fn newer(buffer: []u8, which: Which, found: u32) []const u8 {
    const format = formatOf(which);
    const bare = format.one[(std.mem.indexOfScalar(u8, format.one, ' ') orelse 0) + 1 ..];
    return std.fmt.bufPrint(buffer, "a newer zigame wrote this {s} (its {s} is {d}, and this one reads up to {d}): open it with that zigame, or update this one", .{
        bare,
        format.member,
        found,
        number(which),
    }) catch "a newer zigame wrote it: open it with that zigame, or update this one";
}

/// **Why a reader makes nothing of `bytes`**, a file of `which`, in `arena`: it
/// is not JSON, or what `why` says of its number. Null when it is neither. For
/// a reader that answers with an error alone, and somebody who has to know what
/// to do about it.
pub fn whyNot(arena: Allocator, which: Which, bytes: []const u8) error{OutOfMemory}!?[]const u8 {
    // A recording says its number on its first line.
    const said_in = if (which == .replay) bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len] else bytes;
    if (json_depth.exceeds(said_in, json_depth.max_depth)) return "it is nested deeper than zigame reads";
    const file = std.json.parseFromSliceLeaky(Value, arena, said_in, as_read) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else "it is not JSON";
    _ = today(arena, which, file) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        return try arena.dupe(u8, why(&words, which, file, err));
    };
    return null;
}

/// A number in a parsed file, however its reader keeps numbers.
pub fn asNumber(value: Value) ?f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |float| float,
        .number_string => |digits| std.fmt.parseFloat(f64, digits) catch null,
        else => null,
    };
}

/// A copy of `value` whose objects and lists are `arena`'s own; its text is
/// `value`'s.
fn clone(arena: Allocator, value: Value, depth: usize) error{OutOfMemory}!Value {
    // Deeper than any file zigame writes: it stays the hostile file's own.
    if (depth > json_depth.max_depth) return value;
    switch (value) {
        .object => |object| {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureTotalCapacity(arena, object.count());
            for (object.keys(), object.values()) |key, member| copy.putAssumeCapacity(key, try clone(arena, member, depth + 1));
            return .{ .object = copy };
        },
        .array => |array| {
            var copy: std.json.Array = try .initCapacity(arena, array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try clone(arena, item, depth + 1));
            return .{ .array = copy };
        },
        else => return value,
    }
}

// ─── Writing ───────────────────────────────────────────────────────────────

/// Write the number of `which`, the first member of its object; nothing for a
/// format whose files say none yet.
pub fn write(json: *std.json.Stringify, which: Which) std.json.Stringify.Error!void {
    const now = said(which) orelse return;
    try json.objectField(formatOf(which).member);
    try json.write(now);
}

/// `bytes`, an object as text, with its format's number as the first member, for
/// a writer that has no word for it. Takes `bytes`, and answers it as it is
/// while the format's files say no number. Caller frees.
pub fn stamp(allocator: Allocator, which: Which, bytes: []u8) error{OutOfMemory}![]u8 {
    const now = said(which) orelse return bytes;
    defer allocator.free(bytes);
    const open = std.mem.indexOfScalar(u8, bytes, '{') orelse return allocator.dupe(u8, bytes);
    const rest = bytes[open + 1 ..];
    const first = std.mem.indexOfNone(u8, rest, " \t\r\n") orelse rest.len;
    const lone = first == rest.len or rest[first] == '}';
    return std.fmt.allocPrint(allocator, "{s}{s}\"{s}\": {d}{s}{s}{s}", .{
        bytes[0 .. open + 1],
        // On its own line where the others are.
        if (lone) "\n  " else rest[0..first],
        formatOf(which).member,
        now,
        if (lone) "\n" else ",",
        if (lone) "" else if (first == 0) " " else rest[0..first],
        rest[first..],
    });
}

// ─── Where a project keeps them ────────────────────────────────────────────

const Place = struct {
    which: Which,
    under: []const u8 = "",
    ends: []const u8 = "",
    path: []const u8 = "",
    /// Beside the others only: what stands between is no folder.
    is_flat: bool = false,
};

/// The first that fits a path is what the file is.
const places = [_]Place{
    .{ .which = .project, .path = "project.json" },
    .{ .which = .prompts, .path = "prompts.json" },
    .{ .which = .credits, .path = "credits.json" },
    .{ .which = .strings, .path = "strings.json" },
    // The same lines in another language (`ui/languages.zig`).
    .{ .which = .strings, .under = "strings.", .ends = ".json", .is_flat = true },
    .{ .which = .baseline, .path = "bench/baseline.json" },
    .{ .which = .tripo_budget, .path = "art/tripo/budget.json" },
    .{ .which = .tripo_job, .under = "art/tripo/", .ends = "/job.json" },
    .{ .which = .art_export, .under = "art/", .ends = ".export.json" },
    .{ .which = .scene, .under = "scenes/", .ends = ".json" },
    .{ .which = .scene, .under = "ui/", .ends = ".json" },
    .{ .which = .scene, .under = "prefabs/", .ends = ".json" },
    .{ .which = .snapshot, .under = "snapshots/", .ends = ".json" },
    .{ .which = .progress, .path = "saves/progress.json" },
    .{ .which = .save, .under = "saves/", .ends = ".json" },
    .{ .which = .replay, .ends = ".replay" },
    .{ .which = .effect, .under = "effects/", .ends = ".effect.json" },
    .{ .which = .import_settings, .under = "assets/", .ends = ".import.json" },
    .{ .which = .recipe, .under = "assets/", .ends = ".recipe.json" },
    .{ .which = .moves, .under = "assets/", .ends = ".moves.json" },
    .{ .which = .machine, .under = "assets/", .ends = ".states.json" },
    .{ .which = .generator, .under = "assets/", .ends = ".gen.json" },
    .{ .which = .tiles, .under = "assets/", .ends = ".wfc.json" },
    .{ .which = .edits, .under = "assets/", .ends = ".edits.json" },
    .{ .which = .material, .under = "assets/", .ends = ".json" },
};

/// What the file at `path` is (project-relative, with `/`), by where it is and
/// what it is called, or null for one zigame does not write. A game may keep
/// JSON of its own under `assets/`: a step looks before it changes a material.
pub fn whichAt(path: []const u8) ?Which {
    if (inPackage(path)) |rest| return if (std.mem.eql(u8, rest, "package.json")) .package else whichAt(rest);
    for (places) |place| {
        if (place.path.len != 0) {
            if (std.mem.eql(u8, path, place.path)) return place.which;
        } else if (path.len > place.under.len + place.ends.len and std.mem.startsWith(u8, path, place.under) and std.mem.endsWith(u8, path, place.ends)) {
            if (!place.is_flat or std.mem.indexOfScalarPos(u8, path, place.under.len, '/') == null) return place.which;
        }
    }
    return null;
}

/// The path inside its package of a file under `packages/<name>/`, or null.
pub fn inPackage(path: []const u8) ?[]const u8 {
    const folder = "packages/";
    if (!std.mem.startsWith(u8, path, folder)) return null;
    const slash = std.mem.indexOfScalarPos(u8, path, folder.len, '/') orelse return null;
    return path[slash + 1 ..];
}

// ─── A test's own steps ────────────────────────────────────────────────────

/// The steps a test pretends this zigame has, after the real ones.
var pretended: []const Step = &.{};

/// Pretend `list`, until the answer is handed to `pretend` again. Only a test
/// build looks at it.
pub fn pretend(list: []const Step) []const Step {
    defer pretended = list;
    return pretended;
}

test {
    _ = @import("formats_tests.zig");
    _ = @import("newer_file.zig");
}
