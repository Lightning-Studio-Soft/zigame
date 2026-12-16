//! **What a stage takes** (docs/ASSETS.md → "A stage's parameters"): each
//! pipeline stage's script says its parameters in a header the engine reads,
//! so the agent can ask (`blender_stages`) instead of guessing, and a stage
//! given a key it does not read refuses and names the ones it takes — a
//! misspelt key is never silently ignored.
//!
//! The header, after the script's opening comment:
//!
//! ```
//! # params:
//! #   name: string = "Rock" -- the object's name in the file
//! #   size: number[3] = [1.2, 1.0, 0.8] -- width, depth, height (m)
//! #   palette: object{rock, top, moss} = {"rock": "#8e93a4"} -- colours
//! #       (#rrggbb) laid over these, region by region
//! ```
//!
//! - one line a parameter: `#`, three spaces, `name: type[ = default] --
//!   what it does`; a line indented further (five spaces or more) goes on
//!   with the one before;
//! - `object{a, b}` names the keys an object takes (each checked too);
//!   a bare `object` takes any;
//! - `# params: none` — the stage takes nothing;
//! - `# params: from base_mesh, retopo` — it takes those stages' parameters
//!   (`character` runs them in turn with one parameter set).
//!
//! `stage_params_tests.zig` holds every stage's header to the keys its
//! script reads.
const std = @import("std");
const scripts = @import("scripts.zig");

/// One parameter, every slice in the parser's arena (or the source).
pub const Param = struct {
    name: []const u8,
    /// `string`, `number`, `integer`, `boolean`, `number[3]`, `"a" | "b"`,
    /// `object{…}`, `object`, `array`… as the header writes it.
    kind: []const u8,
    /// As the header writes it, or empty: none, or worked out from others.
    default: []const u8,
    /// What it does: one line.
    about: []const u8,
    /// The keys an `object{…}` takes; null takes any.
    keys: ?[]const []const u8 = null,
};

/// A stage's parameters: its own, or those of the stages it runs.
pub const Header = struct {
    params: []const Param,
    /// The stages whose parameters it takes (`# params: from …`), else empty.
    from: []const []const u8 = &.{},
};

pub const ParseError = error{ OutOfMemory, NoHeader, BadHeader };

/// Read the `# params:` header of a stage's `source`.
pub fn parse(arena: std.mem.Allocator, source: []const u8) ParseError!Header {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "# params:")) continue;
        const rest = std.mem.trim(u8, line["# params:".len..], " ");
        if (std.mem.eql(u8, rest, "none")) return .{ .params = &.{} };
        if (std.mem.startsWith(u8, rest, "from ")) {
            var from: std.ArrayList([]const u8) = .empty;
            var names = std.mem.splitScalar(u8, rest["from ".len..], ',');
            while (names.next()) |name| {
                const trimmed = std.mem.trim(u8, name, " ");
                if (trimmed.len == 0) return error.BadHeader;
                try from.append(arena, trimmed);
            }
            return .{ .params = &.{}, .from = from.items };
        }
        if (rest.len != 0) return error.BadHeader;
        return .{ .params = try parseEntries(arena, &lines) };
    }
    return error.NoHeader;
}

fn parseEntries(arena: std.mem.Allocator, lines: *std.mem.SplitIterator(u8, .scalar)) ParseError![]const Param {
    var params: std.ArrayList(Param) = .empty;
    var about: std.ArrayList(u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (std.mem.startsWith(u8, line, "#     ")) {
            // Goes on with the parameter above.
            if (params.items.len == 0) return error.BadHeader;
            try about.append(arena, ' ');
            try about.appendSlice(arena, std.mem.trim(u8, line[1..], " "));
            params.items[params.items.len - 1].about = try arena.dupe(u8, about.items);
            continue;
        }
        if (!std.mem.startsWith(u8, line, "#   ") or line.len < 5 or line[4] == ' ') break;
        const param = try parseEntry(arena, line[4..]);
        about.clearRetainingCapacity();
        try about.appendSlice(arena, param.about);
        try params.append(arena, param);
    }
    if (params.items.len == 0) return error.BadHeader;
    return params.items;
}

fn parseEntry(arena: std.mem.Allocator, entry: []const u8) ParseError!Param {
    const colon = std.mem.indexOf(u8, entry, ": ") orelse return error.BadHeader;
    const name = entry[0..colon];
    if (name.len == 0 or std.mem.indexOfAny(u8, name, " \"{}") != null) return error.BadHeader;
    const rest = entry[colon + 2 ..];
    const dash = std.mem.indexOf(u8, rest, " -- ") orelse return error.BadHeader;
    const about = std.mem.trim(u8, rest[dash + 4 ..], " ");
    if (about.len == 0) return error.BadHeader;
    const typed = rest[0..dash];
    var kind = typed;
    var default: []const u8 = "";
    if (std.mem.indexOf(u8, typed, " = ")) |equals| {
        kind = typed[0..equals];
        default = std.mem.trim(u8, typed[equals + 3 ..], " ");
    }
    kind = std.mem.trim(u8, kind, " ");
    if (kind.len == 0) return error.BadHeader;
    var param: Param = .{ .name = name, .kind = kind, .default = default, .about = about };
    if (std.mem.startsWith(u8, kind, "object{")) {
        if (kind[kind.len - 1] != '}') return error.BadHeader;
        var keys: std.ArrayList([]const u8) = .empty;
        var names = std.mem.splitScalar(u8, kind["object{".len .. kind.len - 1], ',');
        while (names.next()) |key| {
            const trimmed = std.mem.trim(u8, key, " ");
            if (trimmed.len == 0) return error.BadHeader;
            try keys.append(arena, trimmed);
        }
        param.keys = keys.items;
    }
    return param;
}

/// Every parameter `stage_name` takes, its `from` stages' laid out in turn
/// (the first of a name wins). Null for a stage nobody knows.
pub fn paramsOf(arena: std.mem.Allocator, stage_name: []const u8) ParseError!?[]const Param {
    const named = scripts.stage(stage_name) orelse return null;
    const header = try parse(arena, named.source);
    if (header.from.len == 0) return header.params;
    var all: std.ArrayList(Param) = .empty;
    for (header.from) |from| {
        const inner = (try paramsOf(arena, from)) orelse return error.BadHeader;
        next: for (inner) |param| {
            for (all.items) |seen| {
                if (std.mem.eql(u8, seen.name, param.name)) continue :next;
            }
            try all.append(arena, param);
        }
    }
    return all.items;
}

/// Why `params_json` does not suit `stage_name` (a key it does not take,
/// at the top or inside an `object{…}`), naming what it takes; null when
/// it does. Not an object, or not JSON at all, is the bridge's to refuse.
pub fn refusal(arena: std.mem.Allocator, stage_name: []const u8, params_json: []const u8) ParseError!?[]const u8 {
    const params = (try paramsOf(arena, stage_name)) orelse return null;
    const text = std.mem.trim(u8, params_json, " \t\r\n");
    if (text.len == 0) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return null;
    if (value != .object) return null;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const param = find(params, entry.key_ptr.*) orelse {
            return try std.fmt.allocPrint(arena, "stage {s} takes no parameter \"{s}\"; it takes {s} (blender_stages stage={s} says what each does)", .{
                stage_name, entry.key_ptr.*, try namesOf(arena, params), stage_name,
            });
        };
        const keys = param.keys orelse continue;
        if (entry.value_ptr.* != .object) continue;
        var inner = entry.value_ptr.object.iterator();
        while (inner.next()) |key| {
            if (contains(keys, key.key_ptr.*)) continue;
            return try std.fmt.allocPrint(arena, "stage {s}'s {s} takes no \"{s}\"; it takes {s}", .{
                stage_name, param.name, key.key_ptr.*, try std.mem.join(arena, ", ", keys),
            });
        }
    }
    return null;
}

fn find(params: []const Param, name: []const u8) ?Param {
    for (params) |param| {
        if (std.mem.eql(u8, param.name, name)) return param;
    }
    return null;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

fn namesOf(arena: std.mem.Allocator, params: []const Param) error{OutOfMemory}![]const u8 {
    if (params.len == 0) return "nothing";
    var out: std.ArrayList(u8) = .empty;
    for (params, 0..) |param, index| {
        if (index > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, param.name);
    }
    return out.items;
}

test {
    _ = @import("stage_params_tests.zig");
}
