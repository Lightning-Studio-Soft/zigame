//! **What a stage takes** (docs/ASSETS.md → "A stage's parameters"): each
//! pipeline stage's script says its parameters in a header the engine reads,
//! so the agent can ask (`blender_stages`) instead of guessing, and a stage
//! given a key it does not read, or a value it cannot use, is refused in words
//! before Blender starts: never a Python traceback, and a misspelt key is never
//! silently ignored.
//!
//! The header, after the script's opening comment:
//!
//! ```
//! # params:
//! #   name: string = "Rock" -- the object's name in the file
//! #   size: number[3](>0) = [1.2, 1.0, 0.8] -- width, depth, height (m)
//! #   palette: object{rock, top} of colour = {"rock": "#8e93a4"} -- colours
//! #       laid over these, region by region
//! #   shape: object -- proportions laid over the preset's, key by key
//! #   shape.ear_length: number(>0) = fox 0.19, kit 0.2 -- how long the ears are
//! ```
//!
//! - one line a parameter: `#`, three spaces, `name: type[ = default] --
//!   what it does`; a line indented further (five spaces or more) goes on
//!   with the one before;
//! - a type is `string`, `boolean`, `colour` ("#rrggbb", [r, g, b] or a
//!   material's `{"color": …}`), `number`, `integer`, `number[3]` (three of
//!   them), choices (`"a" | "b"`), `array` or `array of <type>`, `object` (any
//!   keys), `object{a, b}` (these keys) or `object{a, b} of <type>`;
//! - a number's range follows it: `(>0)`, `(0..1)`, `(1..)`, `(>0..<180)`;
//! - a name with a dot (`shape.ear_length`) is a key of the object above it,
//!   which then takes the keys that have such a line and no other;
//! - a default by preset (`fox 0.19, kit 0.2`) names the choices of the
//!   stage's own `preset`; a preset it leaves out has none (`Plan`);
//! - `# params: none` — the stage takes nothing;
//! - `# params: from base_mesh, retopo` — it takes those stages' parameters
//!   (`character` runs them in turn with one parameter set).
//!
//! A value of `null` is one not given: `withoutNulls` takes it out before the
//! script sees it. `stage_params_tests.zig` holds every stage's header to the
//! keys its script reads.
const std = @import("std");
const scripts = @import("scripts.zig");
const nearest_name = @import("../util/nearest_name.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// One parameter, every slice in the parser's arena (or the source).
pub const Param = struct {
    name: []const u8,
    /// `string`, `number(>0)`, `number[3]`, `"a" | "b"`, `object{…}`… as the
    /// header writes it (`Kind`).
    kind: []const u8,
    /// As the header writes it, or empty: none, or worked out from others.
    default: []const u8,
    /// What it does: one line.
    about: []const u8,
    /// The keys an object takes; null takes any.
    keys: ?[]const []const u8 = null,
    /// Those keys, when each has a line of its own.
    parts: []const Param = &.{},
};

/// A stage's parameters: its own, or those of the stages it runs.
pub const Header = struct {
    params: []const Param,
    /// The stages whose parameters it takes (`# params: from …`), else empty.
    from: []const []const u8 = &.{},
};

pub const ParseError = error{ OutOfMemory, NoHeader, BadHeader };

/// Read the `# params:` header of a stage's `source`.
pub fn parse(arena: Allocator, source: []const u8) ParseError!Header {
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

fn parseEntries(arena: Allocator, lines: *std.mem.SplitIterator(u8, .scalar)) ParseError![]const Param {
    var params: std.ArrayList(Param) = .empty;
    // The keys of each that have a line of their own.
    var parts: std.ArrayList(std.ArrayList(Param)) = .empty;
    var last: ?*Param = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (std.mem.startsWith(u8, line, "#     ")) {
            // Goes on with the one above.
            const above = last orelse return error.BadHeader;
            above.about = try std.fmt.allocPrint(arena, "{s} {s}", .{ above.about, std.mem.trim(u8, line[1..], " ") });
            continue;
        }
        if (!std.mem.startsWith(u8, line, "#   ") or line.len < 5 or line[4] == ' ') break;
        var param = try parseEntry(arena, line[4..]);
        const dot = std.mem.indexOfScalar(u8, param.name, '.') orelse {
            try params.append(arena, param);
            try parts.append(arena, .empty);
            last = &params.items[params.items.len - 1];
            continue;
        };
        const owner = for (params.items, parts.items) |*object, *own| {
            if (std.mem.eql(u8, object.name, param.name[0..dot]) and std.mem.eql(u8, object.kind, "object")) break own;
        } else return error.BadHeader;
        param.name = param.name[dot + 1 ..];
        try owner.append(arena, param);
        last = &owner.items[owner.items.len - 1];
    }
    if (params.items.len == 0) return error.BadHeader;
    for (params.items, parts.items) |*object, own| {
        if (own.items.len == 0) continue;
        const keys = try arena.alloc([]const u8, own.items.len);
        for (own.items, keys) |part, *key| key.* = part.name;
        object.parts = own.items;
        object.keys = keys;
    }
    return params.items;
}

fn parseEntry(arena: Allocator, entry: []const u8) ParseError!Param {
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
    _ = try Kind.read(kind);
    var param: Param = .{ .name = name, .kind = kind, .default = default, .about = about };
    if (std.mem.startsWith(u8, kind, "object{")) {
        const close = std.mem.indexOfScalar(u8, kind, '}') orelse return error.BadHeader;
        var keys: std.ArrayList([]const u8) = .empty;
        var names = std.mem.splitScalar(u8, kind["object{".len..close], ',');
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
pub fn paramsOf(arena: Allocator, stage_name: []const u8) ParseError!?[]const Param {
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

// ─── types ───────────────────────────────────────────────────────────────

/// What a type in a header means.
const Kind = union(enum) {
    string,
    boolean,
    colour,
    number: Number,
    /// `"a" | "b"`, as the header writes it.
    choice: []const u8,
    /// The type of every item, "" for any.
    array: []const u8,
    /// The type of every key's value, "" for any (or for keys with a line each).
    object: []const u8,

    fn read(kind: []const u8) error{BadHeader}!Kind {
        if (kind.len == 0) return error.BadHeader;
        if (std.mem.eql(u8, kind, "string")) return .string;
        if (std.mem.eql(u8, kind, "boolean")) return .boolean;
        if (std.mem.eql(u8, kind, "colour")) return .colour;
        if (kind[0] == '"') return .{ .choice = kind };
        if (std.mem.startsWith(u8, kind, "array")) return .{ .array = try ofWhat(kind["array".len..]) };
        if (std.mem.startsWith(u8, kind, "object")) {
            var rest = kind["object".len..];
            if (rest.len > 0 and rest[0] == '{') rest = rest[(std.mem.indexOfScalar(u8, rest, '}') orelse return error.BadHeader) + 1 ..];
            return .{ .object = try ofWhat(rest) };
        }
        if (std.mem.startsWith(u8, kind, "number")) return .{ .number = try .read(kind["number".len..], false) };
        if (std.mem.startsWith(u8, kind, "integer")) return .{ .number = try .read(kind["integer".len..], true) };
        return error.BadHeader;
    }

    /// " of colour" → "colour"; "" → "".
    fn ofWhat(rest: []const u8) error{BadHeader}![]const u8 {
        if (rest.len == 0) return "";
        if (!std.mem.startsWith(u8, rest, " of ")) return error.BadHeader;
        const each = rest[" of ".len..];
        _ = try Kind.read(each);
        return each;
    }
};

/// `number[3](>0)`, `integer(1..240)`: how many of them, and in which range.
const Number = struct {
    whole: bool,
    /// Null: one, not in an array.
    count: ?usize = null,
    low: ?f64 = null,
    /// `low` itself is not in the range.
    above: bool = false,
    high: ?f64 = null,
    /// `high` itself is not in the range.
    below: bool = false,

    fn read(text: []const u8, whole: bool) error{BadHeader}!Number {
        var number: Number = .{ .whole = whole };
        var rest = text;
        if (rest.len > 0 and rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.BadHeader;
            number.count = std.fmt.parseInt(usize, rest[1..close], 10) catch return error.BadHeader;
            rest = rest[close + 1 ..];
        }
        if (rest.len == 0) return number;
        if (rest.len < 3 or rest[0] != '(' or rest[rest.len - 1] != ')') return error.BadHeader;
        const inside = rest[1 .. rest.len - 1];
        const dots = std.mem.indexOf(u8, inside, "..");
        var low = inside[0 .. dots orelse inside.len];
        if (low.len > 0) {
            number.above = low[0] == '>';
            if (number.above) low = low[1..];
            number.low = std.fmt.parseFloat(f64, low) catch return error.BadHeader;
        }
        // One number alone says no range, but `>` does.
        const at = dots orelse return if (number.above) number else error.BadHeader;
        var high = inside[at + 2 ..];
        if (high.len > 0) {
            number.below = high[0] == '<';
            if (number.below) high = high[1..];
            number.high = std.fmt.parseFloat(f64, high) catch return error.BadHeader;
        }
        return if (number.low == null and number.high == null) error.BadHeader else number;
    }

    fn takes(self: Number, value: f64) bool {
        if (!std.math.isFinite(value) or (self.whole and @floor(value) != value)) return false;
        if (self.low) |low| if (value < low or (self.above and value == low)) return false;
        if (self.high) |high| if (value > high or (self.below and value == high)) return false;
        return true;
    }

    /// "a whole number from 1 to 240", "3 numbers above 0 in an array".
    fn words(self: Number, arena: Allocator, count: ?usize) error{OutOfMemory}![]const u8 {
        var range: []const u8 = "";
        if (self.low) |low| {
            range = if (self.high) |high|
                try std.fmt.allocPrint(arena, " {s} {d} {s} {d}", .{ if (self.above) "above" else "from", low, if (self.below) "and below" else if (self.above) "and at most" else "to", high })
            else
                try std.fmt.allocPrint(arena, " {s} {d}{s}", .{ if (self.above) "above" else "of", low, if (self.above) "" else " or more" });
        } else if (self.high) |high| range = try std.fmt.allocPrint(arena, " {s} {d}", .{ if (self.below) "below" else "of at most", high });
        const kind: []const u8 = if (self.whole) "whole number" else "number";
        if (count) |many| return std.fmt.allocPrint(arena, "{d} {s}s{s} in an array", .{ many, kind, range });
        return std.fmt.allocPrint(arena, "a {s}{s}", .{ kind, range });
    }
};

/// A number as Python reads one: `"3"` is one for a parameter of its own.
fn numberOf(value: Value, words_too: bool) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        .string => |text| if (words_too) std.fmt.parseFloat(f64, text) catch null else null,
        else => null,
    };
}

/// What a colour looks like, for a refusal.
const colour_words = "a colour, \"#rrggbb\" or [r, g, b] from 0 to 1";

/// "#rrggbb", [r, g, b], or a material: one with more keys (`lib.palette_of`).
fn isColour(value: Value) bool {
    switch (value) {
        .string => |text| {
            const digits = std.mem.trimStart(u8, text, "#");
            if (digits.len < 6) return false;
            for (digits[0..6]) |digit| if (!std.ascii.isHex(digit)) return false;
            return true;
        },
        .array => |channels| {
            if (channels.items.len < 3) return false;
            for (channels.items) |channel| {
                const number = numberOf(channel, false) orelse return false;
                if (number < 0 or number > 1) return false;
            }
            return true;
        },
        .object => |keys| {
            if (!isColour(keys.get("color") orelse return false)) return false;
            if (keys.get("emission")) |glow| if (glow != .null and !isColour(glow)) return false;
            for ([_][]const u8{ "strength", "roughness", "metallic" }) |name| {
                if (keys.get(name)) |number| if (numberOf(number, true) == null) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// What is wrong with a value: where in it, and what to give there.
const Wrong = struct {
    place: []const u8 = "",
    value: Value,
    want: []const u8,
};

/// Null when `value` is what `kind` says.
fn wrongIn(arena: Allocator, kind: []const u8, value: Value) ParseError!?Wrong {
    switch (try Kind.read(kind)) {
        .string => return if (value == .string) null else .{ .value = value, .want = "words in quotes" },
        .boolean => {
            const fine = switch (value) {
                .bool => true,
                .integer => |number| number == 0 or number == 1,
                else => false,
            };
            return if (fine) null else .{ .value = value, .want = "true or false" };
        },
        .colour => return if (isColour(value)) null else .{ .value = value, .want = colour_words },
        .choice => |choices| {
            const names = try choiceNames(arena, choices);
            if (value == .string) for (names) |name| if (std.mem.eql(u8, name, value.string)) return null;
            return .{ .value = value, .want = try eitherOf(arena, names) };
        },
        .number => |number| {
            const count = number.count orelse {
                if (numberOf(value, true)) |one| if (number.takes(one)) return null;
                return .{ .value = value, .want = try number.words(arena, null) };
            };
            if (value != .array or value.array.items.len != count) return .{ .value = value, .want = try number.words(arena, count) };
            for (value.array.items, 0..) |item, index| {
                if (numberOf(item, false)) |one| if (number.takes(one)) continue;
                return .{ .place = try std.fmt.allocPrint(arena, "[{d}]", .{index}), .value = item, .want = try number.words(arena, null) };
            }
            return null;
        },
        .array => |each| {
            if (value != .array) return .{ .value = value, .want = "an array: [\u{2026}]" };
            if (each.len > 0) for (value.array.items, 0..) |item, index| if (try wrongIn(arena, each, item)) |inner| {
                return .{ .place = try std.fmt.allocPrint(arena, "[{d}]{s}", .{ index, inner.place }), .value = inner.value, .want = inner.want };
            };
            return null;
        },
        .object => |each| {
            if (value != .object) return .{ .value = value, .want = "an object: {\"key\": value}" };
            if (each.len == 0) return null;
            var items = value.object.iterator();
            while (items.next()) |item| {
                if (item.value_ptr.* == .null) continue;
                const inner = (try wrongIn(arena, each, item.value_ptr.*)) orelse continue;
                return .{ .place = try std.fmt.allocPrint(arena, ".{s}{s}", .{ item.key_ptr.*, inner.place }), .value = inner.value, .want = inner.want };
            }
            return null;
        },
    }
}

/// `"fox" | "cat"` → fox, cat.
fn choiceNames(arena: Allocator, choices: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var each = std.mem.splitScalar(u8, choices, '|');
    while (each.next()) |name| try names.append(arena, std.mem.trim(u8, name, " \""));
    return names.items;
}

/// `"fox", "cat" or "kit"`.
fn eitherOf(arena: Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, index| {
        if (index > 0) try text.appendSlice(arena, if (index + 1 == names.len) " or " else ", ");
        try text.print(arena, "\"{s}\"", .{name});
    }
    return text.items;
}

// ─── a description started from a preset ─────────────────────────────────

/// **What a `preset` and a `kind` make of the keys** (`creature`): a key has
/// its default by preset, and the presets of one `kind` say together which
/// keys that kind takes. A preset turned into another kind has no number for
/// some of them.
const Plan = struct {
    presets: []const []const u8,
    preset: []const u8,
    kinds: Param,
    kind: []const u8,

    fn of(arena: Allocator, params: []const Param, given: std.json.ObjectMap) ParseError!?Plan {
        const preset = find(params, "preset") orelse return null;
        const kinds = find(params, "kind") orelse return null;
        const presets = try choiceNames(arena, preset.kind);
        const chosen = stringIn(given, "preset") orelse std.mem.trim(u8, preset.default, "\"");
        return .{
            .presets = presets,
            .preset = chosen,
            .kinds = kinds,
            .kind = stringIn(given, "kind") orelse defaultFor(kinds, presets, chosen) orelse return error.BadHeader,
        };
    }

    /// Whether this kind takes `key`: a preset of it has a default for it.
    fn takes(self: Plan, key: Param) bool {
        for (self.presets) |preset| {
            const kind = defaultFor(self.kinds, self.presets, preset) orelse continue;
            if (std.mem.eql(u8, kind, self.kind) and defaultFor(key, self.presets, preset) != null) return true;
        }
        return false;
    }

    /// "a kit (biped)".
    fn words(self: Plan, arena: Allocator) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "a {s} ({s})", .{ self.preset, self.kind });
    }
};

/// `param`'s default for `preset`: its own when the header gives them by
/// preset (null when it leaves this one out), else the one they share.
pub fn defaultFor(param: Param, presets: []const []const u8, preset: []const u8) ?[]const u8 {
    if (!isByPreset(param.default, presets)) return param.default;
    var each = std.mem.splitSequence(u8, param.default, ", ");
    while (each.next()) |one| {
        const space = std.mem.indexOfScalar(u8, one, ' ') orelse continue;
        if (std.mem.eql(u8, one[0..space], preset)) return one[space + 1 ..];
    }
    return null;
}

fn isByPreset(default: []const u8, presets: []const []const u8) bool {
    const space = std.mem.indexOfScalar(u8, default, ' ') orelse return false;
    return contains(presets, default[0..space]);
}

fn stringIn(given: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = given.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

// ─── refusing ────────────────────────────────────────────────────────────

/// Why `params_json` does not suit `stage_name`, in words that say what does:
/// a key it does not take (at the top or in an object), a value it cannot use,
/// a preset of another kind without the keys that kind needs. Null when it
/// suits. Not an object, or not JSON at all, is the bridge's to refuse.
pub fn refusal(arena: Allocator, stage_name: []const u8, params_json: []const u8) ParseError!?[]const u8 {
    const params = (try paramsOf(arena, stage_name)) orelse return null;
    const text = std.mem.trim(u8, params_json, " \t\r\n");
    if (text.len == 0) return null;
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return null;
    if (value != .object) return null;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const param = find(params, name) orelse {
            const names = try arena.alloc([]const u8, params.len);
            for (params, names) |param, *slot| slot.* = param.name;
            return try std.fmt.allocPrint(arena, "stage {s} takes no parameter \"{s}\"{s}; it takes {s} (blender_stages stage={s} says what each does)", .{
                stage_name, name, try didYouMean(arena, name, names), if (names.len == 0) "nothing" else try std.mem.join(arena, ", ", names), stage_name,
            });
        };
        if (entry.value_ptr.* == .null) continue;
        if (try wrongIn(arena, param.kind, entry.value_ptr.*)) |wrong| return try wrongWords(arena, stage_name, name, wrong);
    }
    // Every value has its type by now, the preset and the kind too.
    const plan = try Plan.of(arena, params, value.object);
    for (params) |param| {
        const given = value.object.get(param.name);
        if (try wrongKeys(arena, stage_name, param, plan, if (given != null and given.? == .object) given.?.object else null)) |words| return words;
    }
    return null;
}

/// The keys of an object: one it does not take, one whose value it cannot use,
/// and what a preset of another kind leaves out.
fn wrongKeys(arena: Allocator, stage_name: []const u8, param: Param, plan: ?Plan, given: ?std.json.ObjectMap) ParseError!?[]const u8 {
    const named = param.keys orelse return null;
    // Those this preset and kind take.
    var taken: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    if (param.parts.len == 0) try taken.appendSlice(arena, named);
    for (param.parts) |part| {
        if (plan) |ours| {
            if (!ours.takes(part)) continue;
            const has = given != null and given.?.get(part.name) != null and given.?.get(part.name).? != .null;
            if (!has and defaultFor(part, ours.presets, ours.preset) == null) try missing.append(arena, part.name);
        }
        try taken.append(arena, part.name);
    }
    if (given) |keys| {
        var entries = keys.iterator();
        while (entries.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!contains(taken.items, key)) {
                const whose = if (plan != null and contains(named, key)) try std.fmt.allocPrint(arena, " for {s}", .{try plan.?.words(arena)}) else "";
                return try std.fmt.allocPrint(arena, "stage {s}'s {s} takes no \"{s}\"{s}{s}; it takes {s}", .{
                    stage_name, param.name, key, whose, if (whose.len > 0) "" else try didYouMean(arena, key, taken.items), try std.mem.join(arena, ", ", taken.items),
                });
            }
            const part = find(param.parts, key) orelse continue;
            if (entry.value_ptr.* == .null) continue;
            const wrong = (try wrongIn(arena, part.kind, entry.value_ptr.*)) orelse continue;
            return try wrongWords(arena, stage_name, try std.fmt.allocPrint(arena, "{s}.{s}", .{ param.name, key }), wrong);
        }
    }
    if (missing.items.len == 0) return null;
    const ours = plan.?;
    var alike: std.ArrayList([]const u8) = .empty;
    for (ours.presets) |preset| {
        if (std.mem.eql(u8, defaultFor(ours.kinds, ours.presets, preset) orelse "", ours.kind)) try alike.append(arena, preset);
    }
    return try std.fmt.allocPrint(arena, "stage {s}'s preset \"{s}\" is a {s} and has no numbers for a {s}: start from {s}, or give {s} these too: {s}", .{
        stage_name,                       ours.preset, defaultFor(ours.kinds, ours.presets, ours.preset).?, ours.kind,
        try eitherOf(arena, alike.items), param.name,  try std.mem.join(arena, ", ", missing.items),
    });
}

/// `stage rock's size[1] is -3: give a number above 0`.
fn wrongWords(arena: Allocator, stage_name: []const u8, name: []const u8, wrong: Wrong) error{OutOfMemory}![]const u8 {
    var shown = try std.json.Stringify.valueAlloc(arena, wrong.value, .{});
    if (shown.len > 60) shown = try std.fmt.allocPrint(arena, "{s}\u{2026}", .{cutWhole(shown, 57)});
    return std.fmt.allocPrint(arena, "stage {s}'s {s}{s} is {s}: give {s} (blender_stages stage={s} says what each does)", .{ stage_name, name, wrong.place, shown, wrong.want, stage_name });
}

/// `text` in at most `most` bytes, never half a character.
fn cutWhole(text: []const u8, most: usize) []const u8 {
    var end = @min(text.len, most);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

fn didYouMean(arena: Allocator, wanted: []const u8, names: []const []const u8) error{OutOfMemory}![]const u8 {
    var nearest: nearest_name.Nearest = .init(wanted);
    for (names) |name| nearest.consider(name);
    const best = nearest.best orelse return "";
    return std.fmt.allocPrint(arena, " (did you mean \"{s}\"?)", .{best});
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

/// `params_json` without its nulls, at the top and in its objects: a script
/// asks for a key with a default (`p.get("fps", 30)`) and would get the null.
/// The same text when it has none, or is no object.
pub fn withoutNulls(arena: Allocator, params_json: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOf(u8, params_json, "null") == null) return params_json;
    var value = std.json.parseFromSliceLeaky(Value, arena, params_json, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else params_json;
    if (value != .object) return params_json;
    dropNulls(&value.object);
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn dropNulls(object: *std.json.ObjectMap) void {
    var index: usize = 0;
    while (index < object.count()) {
        const value = &object.values()[index];
        if (value.* == .null) {
            object.orderedRemoveAt(index);
            continue;
        }
        if (value.* == .object) dropNulls(&value.object);
        index += 1;
    }
}

test {
    _ = @import("stage_params_tests.zig");
}
