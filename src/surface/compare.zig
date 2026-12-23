//! **What a newer engine may change of an older one's surface** (docs/PROJECT_FORMAT.md
//! -> "What a version promises"), over two texts in `surface.zig`'s format.
//!
//! Inside a major version it may only add. These break a project, a script, a
//! command line or an agent that worked:
//!
//! - a name gone: a component, field, tool, argument, command, flag, Lua
//!   function or `project.json` key;
//! - another default: a file that never wrote the field now means something else;
//! - another type, or one of the accepted types or words (`values`) gone;
//! - a narrower range, a shorter string, fewer rows (`min*` raised, `max*`
//!   lowered, or a bound where there was none);
//! - an argument that must be given and was not, a new one included;
//! - an older `version` of a file format, or another one of the native ABI;
//! - a function of the engine's shaders that takes or gives another thing, or a
//!   structure or variable of theirs with another type.
//!
//! **A renamed thing breaks nothing while its old name is still taken**: the
//! newer text has a line for that name, `old field Grip.range  now=field
//! Grip.reach`, and the two are compared as one thing. A renamed word's is
//! `old word field Grip.shape cube  now=box`. A format's number may go up:
//! `project/formats.zig` carries a file of an earlier one forward.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Kind = enum { breaks, adds };

pub const Change = struct {
    kind: Kind,
    /// The line's `<kind> <name>`.
    name: []const u8,
    /// What happened to it, in words.
    what: []const u8,
};

/// What to do about the breaks in `changes`, a line for each sort of them;
/// empty without one.
pub fn advice(changes: []const Change) [2][]const u8 {
    var lines: [2][]const u8 = .{ "", "" };
    for (changes) |change| {
        if (change.kind != .breaks) continue;
        if (isShader(change.name)) {
            lines[1] = "A project's shader calls these by name: keep the old one as it was in src/shaders, and give the new one a name of its own (docs/RENDERING.md -> \"Custom materials\").\n";
        } else {
            lines[0] = "Only a new major version may take these from a project that uses them: keep the old name or default beside the new one (docs/PROJECT_FORMAT.md -> \"What a version promises\").\n";
        }
    }
    return lines;
}

/// Every difference from `old` to `new`, breaks first, each in `old`'s or
/// `new`'s order. The result and its text live in `arena`; names borrow the inputs.
pub fn compare(arena: Allocator, old: []const u8, new: []const u8) error{OutOfMemory}![]const Change {
    const before = try parse(arena, old);
    const after = try parse(arena, new);
    var changes: std.ArrayList(Change) = .empty;
    // What has another name now, under that one.
    var renamed: std.StringArrayHashMapUnmanaged(void) = .empty;

    for (before.keys(), before.values()) |name, was| {
        if (isOldName(name)) {
            if (!after.contains(name)) try changes.append(arena, .{ .kind = .breaks, .name = name, .what = "is no longer taken" });
            continue;
        }
        const found = after.getEntry(name) orelse if (try nameNow(arena, &after, name)) |now| after.getEntry(now) else null;
        const is = if (found) |entry| entry.value_ptr.* else {
            // A part of something gone is gone with it: one line says so.
            if (try parentOf(arena, name)) |parent| {
                if (before.contains(parent) and !after.contains(parent)) continue;
            }
            try changes.append(arena, .{ .kind = .breaks, .name = name, .what = "is gone" });
            continue;
        };
        const now = found.?.key_ptr.*;
        if (!std.mem.eql(u8, now, name)) try renamed.put(arena, now, {});
        try compareAttributes(arena, &changes, &after, .{ .was = name, .is = now }, was, is);
    }
    for (after.keys(), after.values()) |name, is| {
        if (before.contains(name) or renamed.contains(name)) continue;
        const parent_is_old = if (try parentOf(arena, name)) |parent| before.contains(parent) else false;
        if (parent_is_old and is.get("required") != null) {
            try changes.append(arena, .{ .kind = .breaks, .name = name, .what = "is new and must be given, so a call that worked is refused" });
        }
    }
    for (after.keys(), after.values()) |name, is| {
        if (before.contains(name) or renamed.contains(name)) continue;
        if (isOldName(name)) {
            const now = is.get("now") orelse "";
            try changes.append(arena, .{ .kind = .adds, .name = name, .what = try std.fmt.allocPrint(arena, "is {s} now, and still taken", .{now}) });
            continue;
        }
        if (try parentOf(arena, name)) |parent| {
            if (!before.contains(parent) and after.contains(parent)) continue;
        }
        try changes.append(arena, .{ .kind = .adds, .name = name, .what = "is new" });
    }
    return changes.items;
}

const Attributes = std.StringArrayHashMapUnmanaged([]const u8);
const Lines = std.StringArrayHashMapUnmanaged(Attributes);

fn parse(arena: Allocator, text: []const u8) error{OutOfMemory}!Lines {
    var lines: Lines = .empty;
    var split = std.mem.tokenizeScalar(u8, text, '\n');
    while (split.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const entry = try lines.getOrPut(arena, parts.first());
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        while (parts.next()) |part| {
            const equals = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            // Two usage lines may each name some of a flag's words.
            const attribute = try entry.value_ptr.getOrPut(arena, part[0..equals]);
            const value = part[equals + 1 ..];
            attribute.value_ptr.* = if (attribute.found_existing and isList(part[0..equals]))
                try std.fmt.allocPrint(arena, "{s}|{s}", .{ attribute.value_ptr.*, value })
            else
                value;
        }
    }
    return lines;
}

/// The line of a name that is only the old one of something.
fn isOldName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "old ");
}

/// What `name` is called in `after`, which has it under no such name: itself or
/// what it is a part of was renamed, a few times over perhaps. Null when it is
/// in there under no name.
fn nameNow(arena: Allocator, after: *const Lines, name: []const u8) error{OutOfMemory}!?[]const u8 {
    var now = name;
    for (0..max_renames) |_| {
        if (after.contains(now)) return now;
        now = try renamedOnce(arena, after, now) orelse return null;
    }
    return null;
}

/// More renames than one name goes through, its component's and its table's
/// counted; past it two old names point at each other.
const max_renames = 16;

fn renamedOnce(arena: Allocator, after: *const Lines, name: []const u8) error{OutOfMemory}!?[]const u8 {
    var part: ?[]const u8 = name;
    while (part) |whole| : (part = try parentOf(arena, whole)) {
        const line = after.get(try std.fmt.allocPrint(arena, "old {s}", .{whole})) orelse continue;
        const now = line.get("now") orelse continue;
        // `field Clasp.reach`, a part of `component Clasp`, is `field Grip.reach`.
        const kind = name[0..std.mem.indexOfScalar(u8, name, ' ').?];
        const suffix = rest(name)[rest(whole).len..];
        return try std.fmt.allocPrint(arena, "{s} {s}{s}", .{ kind, rest(now), suffix });
    }
    return null;
}

/// A line's name without its kind: `Grip.reach` of `field Grip.reach`.
fn rest(name: []const u8) []const u8 {
    return name[(std.mem.indexOfScalar(u8, name, ' ') orelse return name) + 1 ..];
}

/// What `name` is a part of, as a line's name: a field's component or the
/// field it is inside, an argument's tool, a flag's command, a Lua function's
/// table. Null for what stands alone.
fn parentOf(arena: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
    const space = std.mem.indexOfScalar(u8, name, ' ') orelse return null;
    const kind = name[0..space];
    const parts = name[space + 1 ..];
    const cut = std.mem.lastIndexOfAny(u8, parts, ".[ ") orelse return null;
    const parent = parts[0..cut];
    const is_whole = std.mem.indexOfAny(u8, parent, ".[") == null;
    const parent_kind = if (std.mem.eql(u8, kind, "flag"))
        "command"
    else if (is_whole and std.mem.eql(u8, kind, "field"))
        "component"
    else if (is_whole and std.mem.eql(u8, kind, "arg"))
        "tool"
    else
        kind;
    return try std.fmt.allocPrint(arena, "{s} {s}", .{ parent_kind, parent });
}

/// One thing's name in each of the two texts.
const Names = struct { was: []const u8, is: []const u8 };

fn compareAttributes(arena: Allocator, changes: *std.ArrayList(Change), after: *const Lines, names: Names, was: Attributes, is: Attributes) error{OutOfMemory}!void {
    const name = names.was;
    for (was.keys(), was.values()) |key, old_value| {
        const new_value = is.get(key) orelse {
            // A bound or a requirement lifted lets more through.
            if (bound(key) != null or std.mem.eql(u8, key, "required")) continue;
            if (std.mem.eql(u8, key, "values")) continue;
            try note(arena, changes, name, "no longer says its {s} (it was {s})", .{ key, old_value });
            continue;
        };
        if (std.mem.eql(u8, old_value, new_value)) continue;
        // A default that is a word, by the name it has now.
        if (std.mem.eql(u8, key, "default") and try holdsOldWord(arena, after, names.is, std.mem.trim(u8, new_value, "\""), std.mem.trim(u8, old_value, "\""))) continue;
        if (isList(key) and !isShader(name)) {
            var words = std.mem.splitScalar(u8, old_value, '|');
            while (words.next()) |word| {
                if (!holdsWord(new_value, word) and !try holdsOldWord(arena, after, names.is, new_value, word)) try note(arena, changes, name, "no longer takes the {s} {s}", .{ if (std.mem.eql(u8, key, "type")) "type" else "word", word });
            }
        } else if (bound(key)) |side| {
            const old_number = std.fmt.parseFloat(f64, old_value) catch std.math.nan(f64);
            const new_number = std.fmt.parseFloat(f64, new_value) catch std.math.nan(f64);
            const widened = switch (side) {
                .lowest => new_number <= old_number,
                .highest => new_number >= old_number,
            };
            if (!widened) try note(arena, changes, name, "its {s} went from {s} to {s}, which refuses values that worked", .{ key, old_value, new_value });
        } else if (std.mem.eql(u8, key, "version") and std.mem.startsWith(u8, name, "format ")) {
            const old_number = std.fmt.parseInt(u32, old_value, 10) catch 0;
            const new_number = std.fmt.parseInt(u32, new_value, 10) catch 0;
            if (new_number < old_number) try note(arena, changes, name, "its version went from {s} back to {s}, so a file that was read is refused", .{ old_value, new_value });
        } else try note(arena, changes, name, "its {s} went from {s} to {s}", .{ key, old_value, new_value });
    }
    for (is.keys(), is.values()) |key, new_value| {
        if (was.contains(key)) continue;
        if (std.mem.eql(u8, key, "required")) {
            try note(arena, changes, name, "must be given now, so a call that worked is refused", .{});
        } else if (bound(key) != null or std.mem.eql(u8, key, "values")) {
            try note(arena, changes, name, "has a {s} of {s} now and had none", .{ key, new_value });
        }
    }
}

fn note(arena: Allocator, changes: *std.ArrayList(Change), name: []const u8, comptime format: []const u8, arguments: anytype) error{OutOfMemory}!void {
    try changes.append(arena, .{ .kind = .breaks, .name = name, .what = try std.fmt.allocPrint(arena, format, arguments) });
}

/// Whether a line is of the engine's shaders. A type there is one type, not
/// those a value may have.
pub fn isShader(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "shader ");
}

fn isList(key: []const u8) bool {
    return std.mem.eql(u8, key, "type") or std.mem.eql(u8, key, "values");
}

fn bound(key: []const u8) ?enum { lowest, highest } {
    if (std.mem.startsWith(u8, key, "min")) return .lowest;
    if (std.mem.startsWith(u8, key, "max")) return .highest;
    return null;
}

/// Whether `word` is one that thing `name` took before, for a word in `list`.
fn holdsOldWord(arena: Allocator, after: *const Lines, name: []const u8, list: []const u8, word: []const u8) error{OutOfMemory}!bool {
    const line = after.get(try std.fmt.allocPrint(arena, "old word {s} {s}", .{ name, word })) orelse return false;
    return holdsWord(list, line.get("now") orelse return false);
}

fn holdsWord(list: []const u8, word: []const u8) bool {
    var words = std.mem.splitScalar(u8, list, '|');
    while (words.next()) |each| {
        if (std.mem.eql(u8, each, word)) return true;
    }
    // Every integer is a number.
    return std.mem.eql(u8, word, "integer") and holdsWord(list, "number");
}
