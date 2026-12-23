//! The walk over the Lua heap (`heap_walk.zig`): which script holds what, by
//! the name the script has for it, and bytes that are what Lua took.
const std = @import("std");
const heap_walk = @import("heap_walk.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// The walk's answer, in an arena of its own.
const Looked = struct {
    arena: std.heap.ArenaAllocator,
    found: heap_walk.Found,

    fn at(harness: *Harness) !Looked {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const found = try heap_walk.look(harness.runtime, arena.allocator(), allocator);
        return .{ .arena = arena, .found = found };
    }

    fn deinit(self: *Looked) void {
        self.arena.deinit();
    }

    fn of(self: *const Looked, path: []const u8) !*const heap_walk.Kept {
        for (self.found.kept) |*kept| if (std.mem.eql(u8, kept.path, path)) return kept;
        return error.NotThere;
    }
};

fn play(harness: *Harness, frames: usize) !void {
    for (0..frames) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
}

test "the list a script never empties is named, with how much is in it" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/player.lua",
        \\function on_start(self)
        \\  self.state.speed = 4
        \\  self.colours = { red = {1, 0, 0}, blue = {0, 0, 1} }
        \\  self.state.trail = {}
        \\end
        \\function on_update(self, dt)
        \\  local trail = self.state.trail
        \\  for step = 1, 500 do trail[#trail + 1] = { x = step, y = 2 } end
        \\end
        \\
    );
    try harness.write("scripts/coin.lua", "function on_update(self, dt) self.turns = (self.turns or 0) + 1 end\n");
    const player = try harness.spawnScript("Player", "scripts/player.lua");
    _ = try harness.spawnScript("Coin", "scripts/coin.lua");
    try play(&harness, 4);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    const most = &looked.found.kept[0];
    try expectEqualStrings("scripts/player.lua", most.path);
    try expectEqual(player, most.entity.?);
    try expectEqual(1, most.copies);
    try expectEqualStrings("self.state.trail", most.table);
    try expectEqual(2000, most.entries);
    try expect(most.table_bytes > most.bytes * 9 / 10 and most.table_bytes <= most.bytes);
    try expect((try looked.of("scripts/coin.lua")).bytes < 2048);
    try expect(looked.found.whole);
}

test "a file's own local and a global are named as the file writes them" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/local.lua",
        \\local kept = {}
        \\function on_update(self, dt)
        \\  for step = 1, 300 do kept[#kept + 1] = "a line of its own " .. #kept end
        \\end
        \\
    );
    try harness.write("scripts/global.lua",
        \\rooms = { ["north gate"] = {} }
        \\function on_update(self, dt)
        \\  for step = 1, 300 do rooms["north gate"][step] = { step } end
        \\end
        \\
    );
    _ = try harness.spawnScript("Writer", "scripts/local.lua");
    _ = try harness.spawnScript("House", "scripts/global.lua");
    try play(&harness, 1);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    try expectEqualStrings("kept", (try looked.of("scripts/local.lua")).table);
    try expectEqual(300, (try looked.of("scripts/local.lua")).entries);
    try expectEqualStrings("rooms[\"north gate\"]", (try looked.of("scripts/global.lua")).table);
}

test "a script that many entities run is one row, and a module's tables are the module's" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/pool.lua",
        \\local pool = { free = {} }
        \\for step = 1, 1000 do pool.free[step] = { step } end
        \\return pool
        \\
    );
    try harness.write("scripts/guard.lua",
        \\local pool = zigame.require("scripts/pool.lua")
        \\function on_start(self)
        \\  self.pool = pool
        \\  self.path = {}
        \\  for step = 1, 40 do self.path[step] = { step, step } end
        \\end
        \\
    );
    for (0..5) |_| _ = try harness.spawnScript("Guard", "scripts/guard.lua");
    try play(&harness, 1);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    const pool = try looked.of("scripts/pool.lua");
    try expectEqual(null, pool.entity);
    try expectEqual(0, pool.copies);
    try expectEqualStrings("free", pool.table);
    try expectEqual(1000, pool.entries);
    const guard = try looked.of("scripts/guard.lua");
    try expectEqual(5, guard.copies);
    try expectEqualStrings("self.path", guard.table);
    try expectEqual(200, guard.entries);
    try expect(guard.bytes < pool.bytes);
}

test "a list of everything there is leaves the lists beside it their names" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // More tables than can have a name, in the script that is walked first
    // and before the longer list of its own.
    try harness.write("scripts/hoard.lua",
        \\function on_start(self)
        \\  self.grid = {}
        \\  for row = 1, 250 do
        \\    self.grid[row] = {}
        \\    for column = 1, 250 do self.grid[row][column] = { column } end
        \\  end
        \\  self.trail = {}
        \\  for step = 1, 90000 do self.trail[step] = { step } end
        \\end
        \\
    );
    try harness.write("scripts/guard.lua",
        \\function on_start(self)
        \\  self.seen = {}
        \\  for step = 1, 900 do self.seen[step] = { step } end
        \\end
        \\
    );
    _ = try harness.spawnScript("Hoard", "scripts/hoard.lua");
    _ = try harness.spawnScript("Guard", "scripts/guard.lua");
    try play(&harness, 1);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    const hoard = try looked.of("scripts/hoard.lua");
    try expectEqualStrings("self.trail", hoard.table);
    try expectEqual(90_000, hoard.entries);
    const guard = try looked.of("scripts/guard.lua");
    try expectEqualStrings("self.seen", guard.table);
    try expectEqual(900, guard.entries);
    try expect(looked.found.whole);
}

test "the bytes are what Lua took for them" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/hoard.lua",
        \\function on_update(self, dt)
        \\  self.list = {}
        \\  for step = 1, 20000 do
        \\    self.list[step] = { x = step, y = step, name = "number " .. step, place = { step, 0, step } }
        \\  end
        \\end
        \\
    );
    _ = try harness.spawnScript("Hoarder", "scripts/hoard.lua");
    harness.runtime.lua.gcCollect();
    const before = harness.runtime.limiter.used;
    try play(&harness, 1);
    harness.runtime.lua.gcCollect();
    harness.runtime.lua.gcCollect();
    const took: f64 = @floatFromInt(harness.runtime.limiter.used - before);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    const said: f64 = @floatFromInt((try looked.of("scripts/hoard.lua")).bytes);
    try std.testing.expectApproxEqRel(took, said, 0.02);
}

test "the libraries' functions cost nothing beside the entry they are in, so no more is told than Lua has" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/coin.lua", "function on_update(self, dt) self.turns = (self.turns or 0) + 1 end\n");
    _ = try harness.spawnScript("Coin", "scripts/coin.lua");
    try play(&harness, 1);
    harness.runtime.lua.gcCollect();
    harness.runtime.lua.gcCollect();
    const used = harness.runtime.limiter.used;
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    // The rest is code, and Lua's own stack and list of names, which the walk
    // does not see: a few kilobytes, in a heap this small a good part of it.
    if (looked.found.bytes > used or looked.found.bytes < used / 5 * 4) {
        std.debug.print("told {d}, Lua has {d}\n", .{ looked.found.bytes, used });
        return error.ToldWrong;
    }
}

/// The length a script is told of a list in which places are emptied by
/// themselves; `look`: somebody asks what the scripts keep after each frame.
fn lengthOfHoled(look: bool) !f32 {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/waves.lua",
        \\function on_start(self)
        \\  self.frame, self.enemies = 0, { 1, 2, 3, 4, 5, 6, 7, 8 }
        \\end
        \\function on_update(self, dt)
        \\  self.frame = self.frame + 1
        \\  local enemies = self.enemies
        \\  if self.frame == 1 then enemies[4], enemies[8] = nil, nil end
        \\  if self.frame == 2 then enemies[7] = nil end
        \\  if self.frame == 3 then self:set_position(#enemies, 0, 0) end
        \\end
        \\
    );
    const waves = try harness.spawnScript("Waves", "scripts/waves.lua");
    try harness.world.setComponent(waves, support.Transform, support.Transform.ident);
    for (0..3) |_| {
        try play(&harness, 1);
        if (!look) continue;
        var looked = try Looked.at(&harness);
        looked.deinit();
    }
    return (harness.world.getComponent(waves, support.Transform) orelse return error.NoTransform).position[0];
}

test "a script with a list that has holes plays the same, whenever somebody looks" {
    // 3 and 6 are both a length of what is left, and Lua's answer goes by
    // where `#` found an end before.
    const alone = try lengthOfHoled(false);
    try expect(alone == 3 or alone == 6);
    try expectEqual(alone, try lengthOfHoled(true));
}

test "a list with holes takes what its whole length does" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/pool.lua",
        \\function on_start(self)
        \\  self.pool = {}
        \\  for i = 1, 20000 do self.pool[i] = i end
        \\  for i = 1, 20000, 3 do self.pool[i] = nil end
        \\end
        \\
    );
    _ = try harness.spawnScript("Pool", "scripts/pool.lua");
    try play(&harness, 1);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    const pool = try looked.of("scripts/pool.lua");
    try expectEqualStrings("self.pool", pool.table);
    try expectEqual(13_333, pool.entries);
    // Lua's list grew by doubling and stays: 32,768 places of 16 bytes.
    try std.testing.expectApproxEqRel(@as(f64, 32_768 * 16), @as(f64, @floatFromInt(pool.table_bytes)), 0.02);
}

test "a script that keeps one long text is told by the name of that" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/diary.lua",
        \\function on_start(self)
        \\  self.state.log = string.rep("he came, he saw, he went home again. ", 20000)
        \\  self.state.name = "Ada"
        \\end
        \\
    );
    _ = try harness.spawnScript("Diary", "scripts/diary.lua");
    try play(&harness, 1);
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    const diary = try looked.of("scripts/diary.lua");
    try expectEqualStrings("self.state.log", diary.table);
    try expect(diary.is_text);
    try expectEqual(0, diary.entries);
    try expect(diary.table_bytes > 37 * 20_000 and diary.table_bytes < 37 * 20_000 + 100);
}

test "a chain as deep as it is long is walked to its end, and nothing of the script's runs" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/chain.lua",
        \\local trap = setmetatable({}, {
        \\  __index = function() error("looked up") end,
        \\  __pairs = function() error("walked") end,
        \\  __len = function() error("measured") end,
        \\})
        \\function on_start(self)
        \\  self.trap = trap
        \\  self.round = {}
        \\  self.round.again = self.round
        \\  local last
        \\  for step = 1, 100000 do last = { next = last } end
        \\  self.chain = last
        \\end
        \\
    );
    _ = try harness.spawnScript("Chain", "scripts/chain.lua");
    try play(&harness, 1);
    const top = harness.runtime.lua.getTop();
    const run = harness.runtime.instructions_total;
    var looked = try Looked.at(&harness);
    defer looked.deinit();
    try expect(looked.found.whole);
    const chain = try looked.of("scripts/chain.lua");
    // A table of one entry is 80 bytes.
    try expect(chain.bytes > 100_000 * 80 and chain.bytes < 100_000 * 90);
    try expectEqual(top, harness.runtime.lua.getTop());
    try expectEqual(run, harness.runtime.instructions_total);
    try harness.expectNoErrors();
}
