//! The pre-release review's Lua findings: a script is a
//! stranger's code, so every number it hands a binding may be NaN, infinite or
//! out of range, every table may run a metamethod in the middle of a binding,
//! and every file it asks for may be a link out of the project. Each test here
//! failed before its fix; the names start `review_lua_L<nn>` so one filter runs
//! one finding.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");
const console = @import("console.zig");
const runtime_mod = @import("runtime.zig");

const Harness = support.Harness;
const Entity = support.Entity;
const components = core.components;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// Run `source` (a script with `on_start`) once on a fresh entity.
fn runScript(harness: *Harness, source: []const u8) !Entity {
    try harness.write("scripts/review.lua", source);
    const entity = try harness.spawnScript("Reviewer", "scripts/review.lua");
    harness.runtime.update(0.016);
    return entity;
}

/// Fill a component's store until its next add must grow (and move) it.
fn fillToGrowthBoundary(harness: *Harness, component: []const u8) !*core.ecs.ErasedStore {
    const meta = harness.registry.getMetaByName(component).?;
    const store = harness.world.getStore(meta.type_id) orelse return error.NoStoreYet;
    while (store.dense_data.items.len + store.elem_size <= store.dense_data.capacity) {
        const filler = try harness.world.createEntity();
        _ = try harness.world.ensureComponentByMeta(filler, meta);
    }
    return store;
}

// ─── L1: self.state into a save ─────────────────────────────────────────────

/// A save hook that does what the session's does with script state: export it.
const StateSaver = struct {
    runtime: *runtime_mod.ScriptRuntime,
    bytes: usize = 0,

    fn hook(self: *StateSaver) runtime_mod.ScriptRuntime.SaveHook {
        return .{ .ctx = self, .write = write, .read = never, .remove = never, .count = none, .slotAt = noSlot };
    }

    fn write(ctx: *anyopaque, slot: []const u8) bool {
        _ = slot;
        const self: *StateSaver = @ptrCast(@alignCast(ctx));
        const json = self.runtime.exportPersistStatesJson(allocator) catch return false;
        defer if (json) |text| allocator.free(text);
        self.bytes = if (json) |text| text.len else 0;
        return true;
    }
    fn never(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    fn none(_: *anyopaque) usize {
        return 0;
    }
    fn noSlot(_: *anyopaque, _: usize, _: []u8) []const u8 {
        return "";
    }
};

fn persistedScript(harness: *Harness, saver: *StateSaver, source: []const u8) !void {
    saver.* = .{ .runtime = harness.runtime };
    harness.runtime.save_hook = saver.hook();
    try harness.write("scripts/review.lua", source);
    const entity = try harness.spawnScript("Saver", "scripts/review.lua");
    try harness.world.setComponent(entity, components.Persist, .{ .active = true });
    harness.runtime.update(0.016);
}

test "review_lua_L01 a self.state that holds itself is refused by save.write with a reason, not written sixteen deep" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var saver: StateSaver = undefined;
    try persistedScript(&harness, &saver,
        \\function on_start(self)
        \\  self.state.score = 3
        \\  self.state.me = self.state
        \\  local ok, why = zigame.save.write("a")
        \\  assert(ok == false, "a state that holds itself was saved")
        \\  assert(type(why) == "string" and why:find("itself"), "no reason: " .. tostring(why))
        \\  -- The reviewer's trigger: eight keys back to the root, 8^16 nodes.
        \\  for i = 1, 8 do self.state["k" .. i] = self.state end
        \\  assert(zigame.save.write("a") == false)
        \\  -- Without the cycle the same state saves.
        \\  self.state.me = nil
        \\  for i = 1, 8 do self.state["k" .. i] = nil end
        \\  assert(zigame.save.write("a") == true, "a plain state was refused")
        \\end
    );
    try harness.expectNoErrors();
    try expect(saver.bytes > 0);
}

test "review_lua_L01 a state shared down many branches stops at the size a save holds" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var saver: StateSaver = undefined;
    // No cycle: one table under four keys at each of ten levels is 4^10
    // leaves, about 12 MB of JSON — more than a save file may hold.
    try persistedScript(&harness, &saver,
        \\function on_start(self)
        \\  local t = { v = 1 }
        \\  for d = 1, 10 do t = { a = t, b = t, c = t, d = t } end
        \\  self.state.big = t
        \\  local ok, why = zigame.save.write("a")
        \\  assert(ok == false, "a state larger than a save was written")
        \\  assert(type(why) == "string" and why:find("larger"), "no reason: " .. tostring(why))
        \\end
    );
    try harness.expectNoErrors();
}
// ─── L9: zigame.require and script files ────────────────────────────────────

test "review_lua_L09 require loads only .lua files: a secret beside the scripts is not read" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // Lua reads the first word as a statement and quotes the next one in its
    // syntax error: "syntax error near 'hunter2'".
    try harness.write(".env", "SECRET_TOKEN hunter2\n");
    try harness.write("scripts/lib.lua", "return { answer = 42 }\n");
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local ok, err = pcall(zigame.require, ".env")
        \\  assert(not ok, ".env was loaded as a module")
        \\  assert(not tostring(err):find("hunter2"), "the secret reached the error text: " .. tostring(err))
        \\  assert(zigame.require("lib").answer == 42)
        \\  assert(zigame.require("scripts/lib.lua").answer == 42)
        \\end
    );
    try harness.expectNoErrors();
}

test "review_lua_L09 a script reached through a symbolic link is refused, by require and as a Script" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // The "secret" lives outside the project (a sibling temp folder).
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "id_ed25519", .data = "return 'hunter2'\n" });
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "mod.lua", .data = "return 'hunter2'\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try outside.dir.realPath(std.testing.io, &buffer);
    const target = try std.fs.path.join(allocator, &.{ buffer[0..len], "id_ed25519" });
    defer allocator.free(target);
    harness.tmp.dir.symLink(std.testing.io, target, "scripts/key.lua", .{}) catch return error.SkipZigTest;
    harness.tmp.dir.symLink(std.testing.io, buffer[0..len], "scripts/linked", .{ .is_directory = true }) catch return error.SkipZigTest;

    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local ok, err = pcall(zigame.require, "scripts/key.lua")
        \\  assert(not ok, "a linked module was loaded")
        \\  assert(not tostring(err):find("hunter2"), tostring(err))
        \\  local ok2 = pcall(zigame.require, "scripts/linked/mod.lua")
        \\  assert(not ok2, "a module under a linked folder was loaded")
        \\end
    );
    try harness.expectNoErrors();
    // A Script component pointing at the link fails to load, by name.
    _ = try harness.spawnScript("Linked", "scripts/key.lua");
    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.LinkedScriptLoaded;
    try expect(std.mem.indexOf(u8, failure.message, "hunter2") == null);
}
// ─── L2, L3: zigame.fight.set_input ─────────────────────────────────────────

test "review_lua_L02 fight.set_input takes NaN, infinite and huge numbers as no input, not a crash" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const fighter = try harness.world.createNamedEntity("F");
    try harness.world.setComponent(fighter, components.Fighter, .{});
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local F = zigame.world.find("F")
        \\  zigame.fight.set_input(F, { dir = 1e10 })
        \\  zigame.fight.set_input(F, { dir = -1/0 })
        \\  zigame.fight.set_input(F, { dir = 0/0 })
        \\  zigame.fight.set_input(F, { buttons = { 0/0, 1e300, -1/0 } })
        \\  zigame.fight.set_input(F, { buttons = 0/0 })
        \\  zigame.fight.set_input(F, { buttons = 1e300 })
        \\  -- It answers true, as documented (it used to answer the `buttons`
        \\  -- field it left on the stack: nil without one).
        \\  assert(zigame.fight.set_input(F, { dir = 0/0 }) == true, "set_input did not answer true")
        \\end
    );
    try harness.expectNoErrors();
    const live = harness.world.getComponent(fighter, components.Fighter).?;
    try expect(live.override_active);
    try expectEqual(@as(@TypeOf(live.override_input.buttons), 0), live.override_input.buttons);
    try expect(!live.override_input.stick.left and !live.override_input.stick.right);
}

test "review_lua_L03 fight.set_input writes the live fighter when the input table's metamethod grows the store" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const fighter = try harness.world.createNamedEntity("F");
    try harness.world.setComponent(fighter, components.Fighter, .{});
    const store = try fillToGrowthBoundary(&harness, "Fighter");
    const before = store.len();
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local F = zigame.world.find("F")
        \\  local grown = false
        \\  local input = setmetatable({}, { __index = function()
        \\    if not grown then
        \\      grown = true
        \\      for i = 1, 64 do zigame.world.spawn():add("Fighter", {}) end
        \\    end
        \\    return nil
        \\  end })
        \\  assert(zigame.fight.set_input(F, input))
        \\end
    );
    try harness.expectNoErrors();
    try expect(store.len() >= before + 64);
    try expect(harness.world.getComponent(fighter, components.Fighter).?.override_active);
}
// ─── L4: zigame.tilemap.world_to_cell ───────────────────────────────────────

test "review_lua_L04 tilemap.world_to_cell answers nil for a point no cell holds, not a crash" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const map = try harness.world.createNamedEntity("T");
    try harness.world.setComponent(map, components.Tilemap, .{});
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local T = zigame.world.find("T")
        \\  local cell = zigame.tilemap.world_to_cell(T, { x = 2.5, y = -1.5, z = 0 })
        \\  assert(cell ~= nil and cell.col == 2 and cell.row == 1, "a plain point lost its cell")
        \\  assert(zigame.tilemap.world_to_cell(T, { x = 1e30, y = 0, z = 0 }) == nil)
        \\  assert(zigame.tilemap.world_to_cell(T, { x = 0/0, y = 0, z = 0 }) == nil)
        \\  assert(zigame.tilemap.world_to_cell(T, { x = 0, y = -1/0, z = 0 }) == nil)
        \\end
    );
    try harness.expectNoErrors();
}
// ─── L5, L6, L8, L10, L12: zigame.cloth.* ───────────────────────────────────

/// A harness with a cloth system and one small sheet named `name`, built.
const ClothRig = struct {
    harness: Harness = undefined,
    cloths: core.cloth.Cloths = undefined,

    fn start(self: *ClothRig) !void {
        try self.harness.start(.{});
        self.cloths = core.cloth.Cloths.init(allocator, std.testing.io);
        self.harness.runtime.cloths = &self.cloths;
    }

    fn deinit(self: *ClothRig) void {
        self.harness.runtime.cloths = null;
        self.cloths.deinit();
        self.harness.deinit();
    }

    fn garment(self: *ClothRig, name: []const u8) !Entity {
        const entity = try self.harness.world.createNamedEntity(name);
        try self.harness.world.setComponent(entity, support.Transform, .{});
        try self.harness.world.setComponent(entity, components.Cloth, .{ .cols = 6, .rows = 6 });
        return entity;
    }
};

test "review_lua_L05 cloth.pin and cloth.unpin answer false for an index past 32 bits, not a crash" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    const sheet = try rig.garment("Sheet");
    try rig.cloths.sync(&rig.harness.world, null);
    try expect(rig.cloths.instanceOf(sheet) != null);
    _ = try runScript(&rig.harness,
        \\function on_start(self)
        \\  local S = zigame.world.find("Sheet")
        \\  assert(zigame.cloth.pin(S, 1 << 32, { x = 0, y = 0, z = 0 }) == false)
        \\  assert(zigame.cloth.unpin(S, 1 << 32) == false)
        \\  assert(zigame.cloth.pin(S, math.maxinteger, { x = 0, y = 0, z = 0 }) == false)
        \\  assert(zigame.cloth.particle(S, 1 << 32) == nil)
        \\  assert(zigame.cloth.pin(S, 0, { x = 0, y = 1, z = 0 }) == true)
        \\  assert(zigame.cloth.unpin(S, 0) == true)
        \\end
    );
    try rig.harness.expectNoErrors();
}
test "review_lua_L06 a cloth binding whose vector argument removes the cloth works on what is left, not on freed memory" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    const sheet = try rig.garment("E");
    try rig.cloths.sync(&rig.harness.world, null);
    try expect(rig.cloths.instanceOf(sheet) != null);
    // A second garment the system has not built yet: asking for its stats
    // syncs, and the sync drops E's instance once E has no Cloth.
    _ = try rig.garment("F");
    _ = try runScript(&rig.harness,
        \\function on_start(self)
        \\  local e, f = zigame.world.find("E"), zigame.world.find("F")
        \\  local centre = setmetatable({}, { __index = function(_, k)
        \\    if k == "x" then e:remove("Cloth"); zigame.cloth.stats(f) end
        \\    return 0
        \\  end })
        \\  assert(zigame.cloth.impulse(e, centre, 0.5, { x = 0, y = 0, z = 1 }) == 0)
        \\end
    );
    try rig.harness.expectNoErrors();
    try expect(rig.cloths.instanceOf(sheet) == null);
}

/// A `__index` that removes `victim`'s Cloth, then asks for `other`'s stats:
/// the sync that builds `other` frees `victim`'s instance.
const cloth_remover =
    \\local function remover(victim, other)
    \\  return setmetatable({}, { __index = function(_, k)
    \\    if k == "x" then victim:remove("Cloth"); zigame.cloth.stats(other) end
    \\    return 0
    \\  end })
    \\end
    \\
;

test "review_lua_L06 cloth.grab parses its vectors before it holds the garment" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.garment("E");
    try rig.cloths.sync(&rig.harness.world, null);
    _ = try rig.garment("F");
    _ = try runScript(&rig.harness, cloth_remover ++
        \\function on_start(self)
        \\  local e, f = zigame.world.find("E"), zigame.world.find("F")
        \\  assert(zigame.cloth.grab(e, remover(e, f), 0.5, { x = 0, y = 1, z = 0 }) == 0)
        \\end
    );
    try rig.harness.expectNoErrors();
}

test "review_lua_L06 cloth.pin parses its vector before it holds the garment" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.garment("F");
    try rig.cloths.sync(&rig.harness.world, null);
    _ = try runScript(&rig.harness, cloth_remover ++
        \\function on_start(self)
        \\  local f = zigame.world.find("F")
        \\  -- A garment added now is what makes the next sync: it frees F's
        \\  -- instance while pin reads its vector.
        \\  local h = zigame.world.spawn()
        \\  h:add("Cloth", { cols = 6, rows = 6 })
        \\  assert(zigame.cloth.pin(f, 0, remover(f, h)) == false)
        \\end
    );
    try rig.harness.expectNoErrors();
}

test "review_lua_L12 cloth.set_wind and the other cloth calls refuse NaN and infinite numbers" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    const sheet = try rig.garment("Sheet");
    try rig.cloths.sync(&rig.harness.world, null);
    _ = try runScript(&rig.harness,
        \\function on_start(self)
        \\  local S = zigame.world.find("Sheet")
        \\  local bad = {
        \\    function() return zigame.cloth.set_wind(S, { x = 0/0, y = 0, z = 0 }) end,
        \\    function() return zigame.cloth.set_wind(S, 1/0, 0, 0) end,
        \\    function() return zigame.cloth.set_wind(S, { x = 1, y = 0, z = 0 }, 0/0) end,
        \\    function() return zigame.cloth.impulse(S, { x = 0, y = 0, z = 0 }, 1, { x = 0/0, y = 0, z = 0 }) end,
        \\    function() return zigame.cloth.impulse(S, { x = 0, y = 0, z = 0 }, 1/0, { x = 0, y = 0, z = 1 }) end,
        \\    function() return zigame.cloth.grab(S, { x = 0, y = 0, z = 0 }, 1, { x = 1/0, y = 0, z = 0 }) end,
        \\    function() return zigame.cloth.pin(S, 0, { x = 0, y = 0/0, z = 0 }) end,
        \\  }
        \\  for i, call in ipairs(bad) do
        \\    local ok, err = pcall(call)
        \\    assert(not ok, "bad call " .. i .. " was taken")
        \\    assert(tostring(err):find("finite"), "bad call " .. i .. ": " .. tostring(err))
        \\  end
        \\  -- Turbulence past the field's range is clamped to it, not taken as is.
        \\  assert(zigame.cloth.set_wind(S, { x = 1, y = 0, z = 0 }, 1e9))
        \\end
    );
    try rig.harness.expectNoErrors();
    const cloth = rig.harness.world.getComponent(sheet, components.Cloth).?;
    try expect(cloth.turbulence <= 50);
    const inst = rig.cloths.instanceOf(sheet).?;
    for (inst.sim.positions) |p| try expect(std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]));
    try expect(std.math.isFinite(inst.sim.settings.wind[0]));
}
test "review_lua_L08 a read-only line asking for an unbuilt cloth's stats builds nothing" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    const sheet = try rig.garment("Sheet");
    var envs: console.Envs = .{};
    var buffer: [console.max_output]u8 = undefined;
    const revision = rig.harness.world.write_revision;
    const outcome = console.evaluate(rig.harness.runtime, &envs, "cloth.stats(Sheet)", .read_only, &buffer);
    try expect(outcome.ok);
    try expect(rig.cloths.instanceOf(sheet) == null);
    try expectEqual(revision, rig.harness.world.write_revision);
    // A writing line still builds it, as before.
    const built = console.evaluate(rig.harness.runtime, &envs, "zigame.cloth.stats(Sheet).particles", .write, &buffer);
    try expect(built.ok);
    try expect(rig.cloths.instanceOf(sheet) != null);
}

test "review_lua_L10 the cloth bindings that change a garment refuse while the runtime is read-only" {
    var rig: ClothRig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.garment("Sheet");
    try rig.cloths.sync(&rig.harness.world, null);
    // The console's read-only env offers only `stats` and `particle`; the flag
    // a watch or the agent's eval sets is what every mutator must answer to,
    // wherever the function value came from, so run a script under it.
    rig.harness.runtime.read_only = true;
    defer rig.harness.runtime.read_only = false;
    _ = try runScript(&rig.harness,
        \\function on_start(self)
        \\  local S = zigame.world.find("Sheet")
        \\  local calls = {
        \\    function() return zigame.cloth.set_wind(S, { x = 1, y = 0, z = 0 }) end,
        \\    function() return zigame.cloth.impulse(S, { x = 0, y = 0, z = 0 }, 1, { x = 0, y = 0, z = 1 }) end,
        \\    function() return zigame.cloth.grab(S, { x = 0, y = 0, z = 0 }, 1, { x = 0, y = 1, z = 0 }) end,
        \\    function() return zigame.cloth.pin(S, 0, { x = 0, y = 1, z = 0 }) end,
        \\    function() return zigame.cloth.unpin(S, 0) end,
        \\    function() return zigame.cloth.reset(S) end,
        \\  }
        \\  for i, call in ipairs(calls) do
        \\    local ok, err = pcall(call)
        \\    assert(not ok, "cloth mutator " .. i .. " ran read-only")
        \\    assert(tostring(err):find("read%-only"), tostring(err))
        \\  end
        \\  assert(zigame.cloth.stats(S) ~= nil)
        \\end
    );
    try rig.harness.expectNoErrors();
}
// ─── L7: zigame.crowd.* ─────────────────────────────────────────────────────

test "review_lua_L07 a crowd query whose point removes the crowd answers nothing, not freed memory" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var crowds = core.crowd.Crowds.init(allocator, std.testing.io);
    harness.runtime.crowds = &crowds;
    defer {
        harness.runtime.crowds = null;
        crowds.deinit();
    }
    const settings: components.Crowd = .{ .capacity = 64, .region_size = 16 };
    const swarm = try harness.world.createNamedEntity("C");
    try harness.world.setComponent(swarm, support.Transform, .{});
    try harness.world.setComponent(swarm, components.Crowd, settings);
    try crowds.sync(&harness.world);
    try expect(crowds.instanceOf(swarm) != null);
    const later = try harness.world.createNamedEntity("D");
    try harness.world.setComponent(later, support.Transform, .{});
    try harness.world.setComponent(later, components.Crowd, settings);
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local C, D = zigame.world.find("C"), zigame.world.find("D")
        \\  local function remover()
        \\    return setmetatable({}, { __index = function()
        \\      if C:get("Crowd") ~= nil then C:remove("Crowd"); zigame.crowd.count(D) end
        \\      return 0
        \\    end })
        \\  end
        \\  assert(zigame.crowd.flow_at(C, remover()) == nil)
        \\  C:add("Crowd", { capacity = 64, region_size = 16 })
        \\  zigame.crowd.count(C)
        \\  assert(#zigame.crowd.in_radius(C, remover(), 5) == 0)
        \\  C:add("Crowd", { capacity = 64, region_size = 16 })
        \\  zigame.crowd.count(C)
        \\  assert(zigame.crowd.nearest(C, remover(), 5) == nil)
        \\  C:add("Crowd", { capacity = 64, region_size = 16 })
        \\  zigame.crowd.count(C)
        \\  assert(#zigame.crowd.in_cone(C, remover(), { x = 1, z = 0 }, 5, 90) == 0)
        \\end
    );
    try harness.expectNoErrors();
}
// ─── L11: zigame.camera.shake ───────────────────────────────────────────────

test "review_lua_L11 camera.shake ignores an infinite or NaN intensity and duration" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const camera = try harness.world.createNamedEntity("Cam");
    try harness.world.setComponent(camera, components.CameraComponent, .{});
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  zigame.camera.shake(1/0)
        \\  zigame.camera.shake(0/0, 1)
        \\  zigame.camera.shake(0.5, 1/0)
        \\end
    );
    try harness.expectNoErrors();
    const cam = harness.world.getComponent(camera, components.CameraComponent).?;
    const offset = cam.shakeOffset();
    for (offset) |lane| try expect(std.math.isFinite(lane));
    try expect(std.math.isFinite(cam.shake_duration));
}
// ─── L14: zigame.net.host's model string ────────────────────────────────────

const NetSpy = struct {
    model: [64]u8 = undefined,
    model_len: usize = 0,

    fn hook(self: *NetSpy) runtime_mod.ScriptRuntime.NetHook {
        return .{ .ctx = self, .info = info, .peers = peers, .send = send, .host = host, .join = join, .leave = leave };
    }
    fn info(_: *anyopaque) runtime_mod.ScriptRuntime.NetInfo {
        return .{};
    }
    fn peers(_: *anyopaque, _: []runtime_mod.ScriptRuntime.NetPeerRow) usize {
        return 0;
    }
    fn send(_: *anyopaque, _: u8, _: []const u8, _: []const u8) bool {
        return false;
    }
    fn host(ctx: *anyopaque, _: u16, model: []const u8, _: u8, _: u8) bool {
        const self: *NetSpy = @ptrCast(@alignCast(ctx));
        self.model_len = @min(model.len, self.model.len);
        @memcpy(self.model[0..self.model_len], model[0..self.model_len]);
        return true;
    }
    fn join(_: *anyopaque, _: []const u8, _: []const u8) bool {
        return false;
    }
    fn leave(_: *anyopaque) void {}
};

test "review_lua_L14 net.host keeps the model it read even when a later field's metamethod collects garbage" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var spy: NetSpy = .{};
    harness.runtime.net_hook = spy.hook();
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local options = setmetatable({}, { __index = function(_, k)
        \\    if k == "model" then
        \\      -- A string nothing else holds once the binding pops it.
        \\      return string.rep("lock", 2) .. "step_" .. tostring(math.pi)
        \\    end
        \\    -- Churn enough to finish a collection cycle.
        \\    for i = 1, 200000 do local t = { i } end
        \\    return nil
        \\  end })
        \\  assert(zigame.net.host(4242, options))
        \\end
    );
    try harness.expectNoErrors();
    const expected = "locklockstep_3.1415926535898";
    try std.testing.expectEqualStrings(expected, spy.model[0..spy.model_len]);
}
// ─── L13: a result built while a finalizer runs ─────────────────────────────

test "review_lua_L13 entity:children() answers its real children when a finalizer reparents mid-call" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const parent = try harness.world.createNamedEntity("P");
    for (0..16) |_| {
        const child = try harness.world.createEntity();
        try harness.world.setParent(child, parent);
    }
    // Building the answer allocates Lua tables, and an allocation may run a
    // pending `__gc`. These give 32 new parents a child each, which grows the
    // children store the binding was reading from.
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local P = zigame.world.find("P")
        \\  local strays = 0
        \\  for round = 1, 200 do
        \\    setmetatable({}, { __gc = function()
        \\      for i = 1, 32 do zigame.world.spawn():set_parent(zigame.world.spawn()) end
        \\    end })
        \\    for i = 1, 20 do
        \\      local kids = P:children()
        \\      assert(#kids == 16, "children: " .. #kids)
        \\      for _, kid in ipairs(kids) do
        \\        if kid:parent() ~= P then strays = strays + 1 end
        \\      end
        \\    end
        \\  end
        \\  assert(strays == 0, strays .. " children were read from freed memory")
        \\end
    );
    try harness.expectNoErrors();
}

// ─── P5: zigame.physics.teleport ────────────────────────────────────────────

test "review_lua_P05 teleport writes the unit rotation it handed the engine to the Transform, not the script's" {
    const physics = @import("../physics/physics.zig");
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try physics.PhysicsWorld.create(allocator);
    defer simulation.destroy();
    harness.runtime.physics = simulation;

    const crate = try harness.world.createNamedEntity("Crate");
    try harness.world.setComponent(crate, support.Transform, .{});
    try harness.world.setComponent(crate, components.RigidBody, .{ .gravity_scale = 0 });
    try harness.world.setComponent(crate, components.Collider, .{ .shape = .box });
    simulation.sync(&harness.world);

    // 1.0004² is 0.08 % off unit length: inside the door's tolerance, so the
    // teleport happens with the rotation normalized.
    _ = try runScript(&harness,
        \\function on_start(self)
        \\  local crate = zigame.world.find("Crate")
        \\  assert(zigame.physics.teleport(crate, { x = 0, y = 2, z = 0 }, { x = 0, y = 0, z = 0, w = 1.0004 }))
        \\end
    );
    try harness.expectNoErrors();
    const rotation = harness.world.getComponent(crate, support.Transform).?.rotation;
    try std.testing.expectApproxEqAbs(@as(f32, 1), rotation[3], 1e-6);
}
