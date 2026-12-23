//! Fuzz target: the old names in a script (`scripting/lua_old_names.zig`),
//! which reads a project's Lua by its own parser and says where to rewrite it.
//! The renames are made up (`old_lua_tests.rows`, `ecs/renamed_fixture.zig`).
//! What it finds is in the text, one after the other; the script it makes has
//! nothing left to rewrite; and one that compiled still does.
const std = @import("std");
const zlua = @import("zlua");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const renamed_fixture = @import("../../ecs/renamed_fixture.zig");
const old_names = @import("../../scene/old_names.zig");
const lua_old_names = @import("../../scripting/lua_old_names.zig");
const old_lua_names = @import("../../scripting/old_lua_names.zig");
const old_lua_tests = @import("../../scripting/old_lua_tests.zig");
const ComponentRegistry = @import("../../ecs/component_registry.zig").ComponentRegistry;

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// Old names in a project's Lua (`scripting/lua_old_names.zig`).
pub const target = Target{
    .name = "old_script",
    .format = .text,
    .run = runOldScript,
    .dictionary = &.{
        "zigame.world.locate(",            "zigame.locate(",       "zigame.scenery.", "say(",   "entity:shift(", "handle:stop()",   "function script:on_frame(dt)", " end ",
        "local ",                          " = ",                  "zigame",          ".world", "[\"Clasp\"]",   "\"Clasp.range\"", "{ range = 1, digits = {} }",   "entity:get(\"Clasp\")",
        "entity:set(\"Clasp\", {",         "for index, value in ", "if ",             " then ", "return ",       "[[",              "]]",                           "--[==[",
        "::again::",                       "goto again",           "<const>",         "...",    "\\z",           "\\u{41}",         "0x1p4",                        "function(",
        "zigame.after(1, function() end)", "repeat ",              "until ",          "--",     "\n",            "(",               ")",                            "..",
    },
};

fn runOldScript(allocator: Allocator, input: []const u8) anyerror!void {
    const before = old_lua_names.pretend(&old_lua_tests.rows);
    defer _ = old_lua_names.pretend(before);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    try renamed_fixture.register(&registry);

    var own: lua_old_names.Own = .{};
    try own.add(arena, input);
    const found = try namesIn(arena, &registry, &own, input) orelse {
        // Then nobody is told of an old name in it, so Lua must not take it either.
        if (try compiles(allocator, input)) return common.oracle("old_script: a script that Lua takes can't be read", input, "");
        return error.NotLua;
    };
    try common.placesInOrder("old_script", input, found);
    const today = try old_names.rewrite(arena, input, found);
    for (try namesIn(arena, &registry, &own, today) orelse return common.oracle("old_script: a script can't be read once its names are rewritten", input, today)) |again| {
        if (again.left.len == 0) return common.oracle("old_script: a script rewritten in today's names says an old one", input, today);
    }
    if (!try compiles(allocator, input)) return error.NotLua;
    if (!try compiles(allocator, today)) return common.oracle("old_script: a script that compiled does not once its names are rewritten", input, today);
}

/// The old names in `text`; null when it can't be read.
fn namesIn(arena: Allocator, registry: *const ComponentRegistry, own: *const lua_old_names.Own, text: []const u8) error{OutOfMemory}!?[]const old_names.Found {
    return lua_old_names.find(arena, registry, own, text) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// Whether Lua itself takes `text`.
fn compiles(allocator: Allocator, text: []const u8) !bool {
    const lua = try zlua.Lua.init(allocator);
    defer lua.deinit();
    lua.loadBuffer(text, "=fuzz", .text) catch return false;
    return true;
}
