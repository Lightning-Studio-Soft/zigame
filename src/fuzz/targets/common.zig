//! What the fuzz targets share: the oracle reports (a property broken, with
//! the first difference shown), the registry every scene target loads with,
//! and the component and field names the JSON mutator inserts.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const components = @import("../../components/mod.zig");
const registry_mod = @import("../../ecs/component_registry.zig");
const formats = @import("../../project/formats.zig");
const old_names = @import("../../scene/old_names.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ComponentRegistry = registry_mod.ComponentRegistry;

/// A property failed: say what, show the two texts' first difference, and
/// answer the oracle error.
pub fn oracle(comptime what: []const u8, first: []const u8, second: []const u8) error{FuzzOracle} {
    var at: usize = 0;
    while (at < first.len and at < second.len and first[at] == second[at]) at += 1;
    const from = at -| 80;
    std.debug.print("\nfuzz oracle: " ++ what ++ "\n  first differs at byte {d}\n  wrote:  ", .{at});
    fuzz.printEscaped(first[from..], 240);
    std.debug.print("\n  reread: ", .{});
    fuzz.printEscaped(second[@min(from, second.len)..], 240);
    std.debug.print("\n", .{});
    return error.FuzzOracle;
}

/// A property failed on a file that did not load at all.
pub fn oracleRefused(comptime what: []const u8, text: []const u8, err: anyerror) error{FuzzOracle} {
    std.debug.print("\nfuzz oracle: " ++ what ++ " ({s})\n  wrote: ", .{@errorName(err)});
    fuzz.printEscaped(text, 480);
    std.debug.print("\n", .{});
    return error.FuzzOracle;
}

/// The places a finder of old names gives are in `text`, each after the one
/// before it.
pub fn placesInOrder(comptime what: []const u8, text: []const u8, found: []const old_names.Found) error{FuzzOracle}!void {
    var after: usize = 0;
    for (found) |place| {
        if (place.start < after or place.end < place.start or place.end > text.len or place.line == 0) {
            std.debug.print("\nfuzz oracle: a place at {d} to {d}, after {d}\n", .{ place.start, place.end, after });
            return oracleRefused(what ++ ": a place to rewrite is not in the text after the one before", text, error.Misplaced);
        }
        // One that is left as it is may hold another.
        after = if (place.left.len == 0) place.end else place.start;
    }
}

/// `bytes` parsed the way an upgrade does: its numbers as they are written.
pub fn parseJson(arena: Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false });
}

/// Whether two values say the same, whatever the order of their members.
pub fn sameJson(first: Value, second: Value) bool {
    switch (first) {
        .object => |object| {
            if (second != .object or second.object.count() != object.count()) return false;
            for (object.keys(), object.values()) |key, member| {
                if (!sameJson(member, second.object.get(key) orelse return false)) return false;
            }
            return true;
        },
        .array => |array| {
            if (second != .array or second.array.items.len != array.items.len) return false;
            for (array.items, second.array.items) |item, other| if (!sameJson(item, other)) return false;
            return true;
        },
        .string => |text| return second == .string and std.mem.eql(u8, text, second.string),
        .bool => |on| return second == .bool and second.bool == on,
        .null => return second == .null,
        .integer, .float, .number_string => return (formats.asNumber(first) orelse return false) == (formats.asNumber(second) orelse return false),
    }
}

/// A registry with every built-in component, as a project has.
pub fn builtinRegistry(allocator: Allocator) !ComponentRegistry {
    var registry = ComponentRegistry.init(allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

/// Every component name and field name, for the JSON mutator to insert and to
/// rename keys to.
pub const component_dictionary = blk: {
    @setEvalBranchQuota(100_000);
    var count = 0;
    for (components.builtin_metas) |meta| count += 1 + meta.fields.len + meta.rows.len;
    var words: [count][]const u8 = undefined;
    var at = 0;
    for (components.builtin_metas) |meta| {
        words[at] = meta.name;
        at += 1;
        for (meta.fields) |field| {
            words[at] = field.name;
            at += 1;
        }
        for (meta.rows) |table| {
            words[at] = table.name;
            at += 1;
        }
    }
    const final = words;
    break :blk final;
};

pub const scene_keys = [_][]const u8{ "zigame_scene", "entities", "roots", "id", "name", "parent", "children", "components", "prefab", "source", "ids", "overrides" };
/// The scene format's own keys and every component's names.
pub const scene_dictionary = scene_keys ++ component_dictionary;
