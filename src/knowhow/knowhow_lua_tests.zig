//! **`how_to` never teaches what is not so**: every function a script can call
//! has its line in the reference (so it is found), every code block an answer
//! can quote compiles, and every component example loads.
const std = @import("std");
const zlua = @import("zlua");
const knowhow = @import("knowhow.zig");
const games = @import("games.zig");
const components = @import("../components/mod.zig");
const schema = @import("../schema/schema.zig");
const serialization = @import("../scene/serialization.zig");
const test_support = @import("../scripting/test_support.zig");

const testing = std.testing;

fn lineOf(engine: *const knowhow.Engine, name: []const u8) bool {
    for (engine.index.entries) |*entry| {
        if (entry.kind != .lua) continue;
        for (entry.names) |own| if (std.mem.eql(u8, own, name)) return true;
    }
    return false;
}

/// Every function under a table, and how many have no row.
const Walk = struct {
    lua: *zlua.Lua,
    engine: *const knowhow.Engine,
    functions: usize = 0,
    missing: usize = 0,

    /// The table on top of the stack, taken off it.
    fn table(self: *Walk, path: []const u8, depth: usize) !void {
        const lua = self.lua;
        defer lua.pop(1);
        // A sealed table is empty, its functions behind `__index`.
        if (lua.getMetatable(-1)) |_| {
            _ = lua.getField(-1, "__index");
            lua.remove(-2);
            lua.remove(-2);
        } else |_| {}
        if (lua.typeOf(-1) != .table or depth > 4) return;
        lua.pushNil();
        while (lua.next(-2)) {
            if (lua.typeOf(-2) != .string) {
                lua.pop(1);
                continue;
            }
            var buffer: [128]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "{s}.{s}", .{ path, try lua.toString(-2) });
            if (lua.typeOf(-1) == .function) {
                self.functions += 1;
                if (!lineOf(self.engine, name)) {
                    self.missing += 1;
                    std.debug.print("{s} has no row in docs/SCRIPTING.md\n", .{name});
                }
                lua.pop(1);
            } else try self.table(name, depth + 1);
        }
    }
};

test "how_to: every function of zigame.* and of an entity's handle has its row in the reference" {
    const engine = try knowhow.Engine.create(testing.allocator);
    defer engine.destroy();
    var harness: test_support.Harness = .{};
    try harness.start(.{});
    defer harness.deinit();
    // The real table, as a script sees it: sealed, so walked from here.
    const lua = harness.runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    harness.runtime.pushRef(harness.runtime.base_ref);
    _ = lua.getField(-1, "zigame");
    var walk: Walk = .{ .lua = lua, .engine = engine };
    try walk.table("zigame", 0);
    try testing.expect(walk.functions > 150);
    var missing = walk.missing;

    // A handle's methods, from where they are bound.
    const bindings = @embedFile("../scripting/bindings.zig");
    const from = std.mem.indexOf(u8, bindings, "fn installEntityMeta(").?;
    const body = bindings[from..std.mem.indexOfPos(u8, bindings, from, "\n}\n").?];
    var calls = std.mem.splitSequence(u8, body, "setFn(lua, \"");
    _ = calls.next();
    var methods: usize = 0;
    while (calls.next()) |call| {
        const method = call[0..std.mem.indexOfScalar(u8, call, '"').?];
        if (std.mem.startsWith(u8, method, "__")) continue;
        methods += 1;
        var buffer: [64]u8 = undefined;
        if (lineOf(engine, try std.fmt.bufPrint(&buffer, "self:{s}", .{method}))) continue;
        missing += 1;
        std.debug.print("self:{s} has no row in docs/SCRIPTING.md\n", .{method});
    }
    try testing.expect(methods > 10);
    try testing.expectEqual(@as(usize, 0), missing);
}

test "how_to: every Lua block of the docs an answer can quote compiles" {
    const engine = try knowhow.Engine.create(testing.allocator);
    defer engine.destroy();
    const lua = try zlua.Lua.init(testing.allocator);
    defer lua.deinit();
    var blocks: usize = 0;
    var broken: usize = 0;
    for (engine.blocks) |block| {
        if (!std.mem.eql(u8, block.language, "lua")) continue;
        blocks += 1;
        lua.loadBuffer(block.text, "=doc", .text) catch {
            broken += 1;
            std.debug.print("{s}:{d} does not compile: {s}\n", .{ block.path, block.line, lua.toString(-1) catch "?" });
        };
        lua.setTop(0);
    }
    try testing.expect(blocks > 40);
    try testing.expectEqual(@as(usize, 0), broken);
}

test "how_to: every component's example loads" {
    const engine = try knowhow.Engine.create(testing.allocator);
    defer engine.destroy();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var broken: usize = 0;
    var from_games: usize = 0;
    for (&components.builtin_metas) |*meta| {
        const described = try std.json.parseFromSliceLeaky(std.json.Value, arena, try schema.componentSchema(arena, meta), .{ .parse_numbers = false });
        const properties = described.object.get("properties");
        const use = try games.component(arena, meta.name, if (properties) |fields| fields.object else null, &.{}, engine.blocks) orelse continue;
        // The template tests load the games' own files.
        if (use.fromGame()) {
            from_games += 1;
            continue;
        }
        const defaults = meta.default_bytes.?;
        const bytes = try arena.alignedAlloc(u8, .@"16", defaults.len);
        @memcpy(bytes, defaults);
        var diag: serialization.Diag = .{};
        serialization.applyComponentJsonText(arena, meta, bytes.ptr, use.text, &diag) catch |err| {
            broken += 1;
            std.debug.print("{s} from {s} {s}: {s} ({s})\n", .{ meta.name, use.owner, use.path, @errorName(err), diag.message() });
        };
    }
    try testing.expect(from_games > 30);
    try testing.expectEqual(@as(usize, 0), broken);
}
