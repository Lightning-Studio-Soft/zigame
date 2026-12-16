//! What the fuzz targets share: the oracle reports (a property broken, with
//! the first difference shown), the registry every scene target loads with,
//! and the component and field names the JSON mutator inserts.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const components = @import("../../components/mod.zig");
const registry_mod = @import("../../ecs/component_registry.zig");

const Allocator = std.mem.Allocator;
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
