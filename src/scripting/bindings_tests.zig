//! The registry-driven bindings: component tables in and out, add/remove, the
//! world functions and the entity handle. The `Target` component below is
//! registered only by this test — nothing in the engine knows it — which is the
//! point: the bindings are generated from the registry, not written per type.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Transform = support.Transform;
const Spinner = support.components.Spinner;
const LightComponent = support.components.LightComponent;
const CameraComponent = support.components.CameraComponent;
const Entity = core.ecs.Entity;
const null_entity = core.ecs.null_entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

/// A component the engine has never heard of, to prove the bindings are generic.
const Target = struct {
    target: Entity = null_entity,
    strength: f32 = 1.0,
};

const target_fields = [_]core.ecs.FieldDescriptor{
    .{ .name = "target", .field_type = .entity },
    .{ .name = "strength", .field_type = .float, .min = 0, .max = 100 },
};

const target_meta = core.ecs.describe(Target, .{ .name = "Target" }, &target_fields);

test "floats and vectors round-trip through get and set" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/values.lua",
        \\function on_start(self)
        \\  local spinner = self:get("Spinner")
        \\  self:set("Spinner", {
        \\    degrees_per_second = spinner.degrees_per_second * 2,
        \\    axis = { x = 1, y = 0, z = 0 },
        \\    enabled = false,
        \\  })
        \\  -- an array spelling and a partial write both work
        \\  self:set("Transform", { scale = { 2, 3, 4 } })
        \\  self:set("Transform", { position = { y = 9 } })
        \\end
    );
    const entity = try harness.spawnScript("Values", "scripts/values.lua");
    try harness.world.setComponent(entity, Spinner, .{ .degrees_per_second = 45 });
    try harness.world.setComponent(entity, Transform, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    const spinner = harness.world.getComponent(entity, Spinner).?;
    try expectApprox(@as(f32, 90.0), spinner.degrees_per_second, 1e-6);
    try expectApprox(@as(f32, 1.0), spinner.axis[0], 1e-6);
    try expectApprox(@as(f32, 0.0), spinner.axis[1], 1e-6);
    try expect(!spinner.enabled);

    const transform = harness.world.getComponent(entity, Transform).?;
    try expectApprox(@as(f32, 2.0), transform.scale[0], 1e-6);
    try expectApprox(@as(f32, 4.0), transform.scale[2], 1e-6);
    // The partial write moved y and left x and z alone.
    try expectApprox(@as(f32, 0.0), transform.position[0], 1e-6);
    try expectApprox(@as(f32, 9.0), transform.position[1], 1e-6);
}

test "enum, colour and int fields read as names, tables and numbers" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/lights.lua",
        \\function on_start(self)
        \\  local light = self:add("Light", {
        \\    kind = "point",
        \\    intensity = 2.5,
        \\    color = { r = 1, g = 0.5, b = 0.25, a = 1 },
        \\  })
        \\  self.state.kind = light.kind
        \\  self:add("Camera", { mode = "orthographic", priority = -3 })
        \\end
        \\
        \\function on_update(self, dt)
        \\  if self:get("Light").kind == "point" then
        \\    self:set("Light", { kind = "spot" })
        \\  end
        \\  self:set("Spinner", { degrees_per_second = self:get("Camera").priority })
        \\end
    );
    const entity = try harness.spawnScript("Lights", "scripts/lights.lua");
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    const light = harness.world.getComponent(entity, LightComponent).?;
    try expectEqual(support.components.LightKind.spot, light.kind);
    try expectApprox(@as(f32, 2.5), light.intensity, 1e-6);
    try expectApprox(@as(f32, 0.5), light.color[1], 1e-6);

    const camera = harness.world.getComponent(entity, CameraComponent).?;
    try expectEqual(support.components.ProjectionMode.orthographic, camera.mode);
    try expectEqual(@as(i32, -3), camera.priority);
    try expectApprox(@as(f32, -3.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "strings round-trip and over-long ones are rejected" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tags.lua",
        \\function on_start(self)
        \\  self:add("Tag", { value = "enemy" })
        \\  self.state.read_back = self:get("Tag").value
        \\  local ok = pcall(function()
        \\    self:set("Tag", { value = string.rep("x", 1000) })
        \\  end)
        \\  if ok then error("a too-long string should have been rejected") end
        \\  self:set("Spinner", { degrees_per_second = #self.state.read_back })
        \\end
    );
    const entity = try harness.spawnScript("Tagged", "scripts/tags.lua");
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 5.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
    const tag = harness.world.getComponent(entity, support.components.Tag).?;
    try std.testing.expectEqualStrings("enemy", tag.value[0..tag.len]);
}

test "add and remove work on any registered component" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/parts.lua",
        \\function on_start(self)
        \\  self:add("Spinner", { degrees_per_second = 12 })
        \\end
        \\
        \\function on_update(self, dt)
        \\  if self:has("Transform") then
        \\    self:remove("Transform")
        \\  end
        \\end
    );
    const entity = try harness.spawnScript("Parts", "scripts/parts.lua");
    try harness.world.setComponent(entity, Transform, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(harness.world.hasComponent(entity, Spinner));
    try expectApprox(@as(f32, 12.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
    try expect(!harness.world.hasComponent(entity, Transform));
}

test "entity fields become handles both ways" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.registry.register(target_meta);
    try harness.write("scripts/target.lua",
        \\function on_start(self)
        \\  self:add("Target", { target = zigame.world.find("Other"), strength = 2 })
        \\end
        \\
        \\function on_update(self, dt)
        \\  local target = self:get("Target")
        \\  if target.target ~= nil then
        \\    self:set("Target", { strength = target.strength + 1 })
        \\    target.target:set("Spinner", { degrees_per_second = target.target.id })
        \\  end
        \\end
    );
    const other = try harness.world.createNamedEntity("Other");
    try harness.world.setComponent(other, Spinner, .{ .degrees_per_second = 0 });
    const entity = try harness.spawnScript("Seeker", "scripts/target.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    const meta = harness.registry.getMetaByName("Target").?;
    const bytes = harness.world.getComponentByMeta(entity, meta).?;
    const stored: *const Target = @ptrCast(@alignCast(bytes));
    try expectEqual(other, stored.target);
    try expectApprox(@as(f32, 3.0), stored.strength, 1e-6);
    try expectApprox(
        @as(f32, @floatFromInt(other)),
        harness.world.getComponent(other, Spinner).?.degrees_per_second,
        1e-6,
    );
}

test "world find, spawn, destroy and entities" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/world.lua",
        \\function on_start(self)
        \\  local made = zigame.world.spawn("Made")
        \\  made:add("Spinner", { degrees_per_second = 33 })
        \\  self.state.count = #zigame.world.entities()
        \\  local doomed = zigame.world.find("Doomed")
        \\  zigame.world.destroy(doomed)
        \\  self:add("Spinner", { degrees_per_second = self.state.count })
        \\end
    );
    const doomed = try harness.world.createNamedEntity("Doomed");
    const entity = try harness.spawnScript("Maker", "scripts/world.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(!harness.world.isAlive(doomed));

    var made: ?Entity = null;
    var iter = harness.world.entityIterator();
    while (iter.next()) |candidate| {
        const name = harness.world.getName(candidate) orelse continue;
        if (std.mem.eql(u8, name, "Made")) made = candidate;
    }
    try expect(made != null);
    try expectApprox(@as(f32, 33.0), harness.world.getComponent(made.?, Spinner).?.degrees_per_second, 1e-6);
    // Doomed, Maker and Made were alive when the script counted.
    try expectApprox(@as(f32, 3.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "the entity handle exposes id, a live name and equality" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/handle.lua",
        \\function on_start(self)
        \\  local same = zigame.world.find("Handle")
        \\  local score = 0
        \\  if same == self then score = score + 1 end
        \\  if same.id == self.id then score = score + 10 end
        \\  if self.name == "Handle" then score = score + 100 end
        \\  if tostring(self):find("Handle") then score = score + 1000 end
        \\  self:add("Spinner", { degrees_per_second = score })
        \\end
    );
    const entity = try harness.spawnScript("Handle", "scripts/handle.lua");

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 1111.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "an unknown component or field is a clear error" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/typos.lua",
        \\function on_start(self)
        \\  local component_error = select(2, pcall(function() self:get("Transfrom") end))
        \\  local field_error = select(2, pcall(function()
        \\    self:set("Spinner", { degrees_per_secnod = 1 })
        \\  end))
        \\  zigame.emit("report", { component = component_error, field = field_error })
        \\  error(component_error .. " | " .. field_error)
        \\end
    );
    const entity = try harness.spawnScript("Typos", "scripts/typos.lua");
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expect(std.mem.indexOf(u8, failure.message, "unknown component \"Transfrom\"") != null);
    try expect(std.mem.indexOf(u8, failure.message, "Spinner has no field \"degrees_per_secnod\"") != null);
}

test "a rejected set leaves the component untouched" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/reject.lua",
        \\function on_start(self)
        \\  local ok = pcall(function()
        \\    self:set("Spinner", { degrees_per_second = 10, enabled = "yes please" })
        \\  end)
        \\  if ok then error("a bad field should have been rejected") end
        \\end
    );
    const entity = try harness.spawnScript("Reject", "scripts/reject.lua");
    try harness.world.setComponent(entity, Spinner, .{ .degrees_per_second = 45 });

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const spinner = harness.world.getComponent(entity, Spinner).?;
    try expectApprox(@as(f32, 45.0), spinner.degrees_per_second, 1e-6);
    try expect(spinner.enabled);
}

test "a value outside a field's range is rejected" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/range.lua",
        \\function on_start(self)
        \\  self:set("Spinner", { degrees_per_second = 99999 })
        \\end
    );
    const entity = try harness.spawnScript("Range", "scripts/range.lua");
    try harness.world.setComponent(entity, Spinner, .{ .degrees_per_second = 45 });

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expect(std.mem.indexOf(u8, failure.message, "must be between") != null);
    try expectApprox(@as(f32, 45.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "a whole number too large for any integer field is an error for the script, not a crash" {
    // `Camera.priority` declares no range, so its limits are ±inf and the range
    // check passed 1e19 on to `@intFromFloat` into an i64 — a safety panic in
    // Debug/ReleaseSafe, undefined behaviour in ReleaseFast.
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/huge.lua",
        \\function on_start(self)
        \\  self:add("Camera", {})
        \\  self:set("Camera", { priority = 1e19 })
        \\end
    );
    const entity = try harness.spawnScript("Huge", "scripts/huge.lua");
    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expect(std.mem.indexOf(u8, failure.message, "priority") != null);
    try expectEqual(@as(i32, 0), harness.world.getComponent(entity, CameraComponent).?.priority);
}

// ─── Re-entrancy: a metamethod that grows the store mid-write ───────────────
//
// Reading a lane out of a vector table runs that table's `__index`, which is a
// Lua function, which can call straight back into these bindings and add the
// same component to another entity. That insert grows the component store and
// frees the page the old one sat on, so a binding holding a raw component
// pointer across the table walk writes into freed memory (the hazard
// `ecs/erased_store.zig` cannot fix from inside the container, and the same one
// that filled duplicated entities with `0x55`). The stores are filled to their
// growth boundary first, so the insert the metamethod triggers is guaranteed to
// reallocate rather than fit in the spare capacity.

/// Add `Transform`s until one more component would reallocate `dense_data`, so
/// the next insert into that store moves every component in it. Returns the
/// store, whose address is stable (the World heap-allocates them).
fn fillToGrowthBoundary(harness: *Harness, component: []const u8) !*core.ecs.ErasedStore {
    const meta = harness.registry.getMetaByName(component).?;
    const store = harness.world.getStore(meta.type_id) orelse return error.NoStoreYet;
    while (store.dense_data.items.len + store.elem_size <= store.dense_data.capacity) {
        const filler = try harness.world.createEntity();
        _ = try harness.world.ensureComponentByMeta(filler, meta);
    }
    return store;
}

test "a metamethod that adds the same component elsewhere cannot corrupt a set" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/reentrant_set.lua",
        \\-- Every read of a lane runs __index, which spawns an entity and gives
        \\-- it a Transform: the store grows under the component being written.
        \\local grown = false
        \\local moving = setmetatable({}, {
        \\  __index = function()
        \\    if not grown then
        \\      grown = true
        \\      zigame.world.spawn("Grower"):add("Transform")
        \\    end
        \\    return 7
        \\  end,
        \\})
        \\
        \\function on_start(self)
        \\  self:set("Transform", { position = moving })
        \\end
    );
    const entity = try harness.spawnScript("Writer", "scripts/reentrant_set.lua");
    try harness.world.setComponent(entity, Transform, .{});
    const store = try fillToGrowthBoundary(&harness, "Transform");
    const before = store.len();

    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    // The metamethod really ran and really grew the store.
    try expectEqual(before + 1, store.len());
    // ... and the write landed on the component, not on the freed page.
    const position = harness.world.getComponent(entity, Transform).?.position;
    try expectApprox(@as(f32, 7.0), position[0], 1e-6);
    try expectApprox(@as(f32, 7.0), position[1], 1e-6);
    try expectApprox(@as(f32, 7.0), position[2], 1e-6);
}

test "a metamethod that adds the same component elsewhere cannot corrupt an add" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/reentrant_add.lua",
        \\local grown = false
        \\local moving = setmetatable({}, {
        \\  __index = function()
        \\    if not grown then
        \\      grown = true
        \\      zigame.world.spawn("Grower"):add("Transform")
        \\    end
        \\    return 3
        \\  end,
        \\})
        \\
        \\function on_start(self)
        \\  -- `add` returns the component it wrote; both must agree with the store.
        \\  local written = self:add("Transform", { scale = moving })
        \\  self.state.scale_x = written.scale.x
        \\end
    );
    const entity = try harness.spawnScript("Adder", "scripts/reentrant_add.lua");
    try harness.world.setComponent(entity, Transform, .{});
    const store = try fillToGrowthBoundary(&harness, "Transform");
    const before = store.len();

    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    try expectEqual(before + 1, store.len());
    const scale = harness.world.getComponent(entity, Transform).?.scale;
    try expectApprox(@as(f32, 3.0), scale[0], 1e-6);
    try expectApprox(@as(f32, 3.0), scale[1], 1e-6);
    try expectApprox(@as(f32, 3.0), scale[2], 1e-6);
    try expectApprox(@as(f64, 3.0), try stateNumber(&harness, entity, "scale_x"), 1e-6);
}

// ─── zigame.physics.* and the collision event (docs/PHYSICS.md) ────────

const physics = @import("../physics/physics.zig");
const RigidBody = support.components.RigidBody;
const Collider = support.components.Collider;
const CharacterBody = support.components.CharacterBody;

/// Give the harness a simulation and a ground plane, and return it. The caller
/// destroys it.
fn attachPhysics(harness: *Harness) !*physics.PhysicsWorld {
    const world = try physics.PhysicsWorld.create(std.testing.allocator);
    harness.runtime.physics = world;
    return world;
}

test "a collision event reaches a listener with both entities, the point and the normal" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/listen.lua",
        \\function on_start(self)
        \\  self.state.count = 0
        \\  self.state.ended = 0
        \\  zigame.on("collision", function(e)
        \\    if e.began then
        \\      self.state.count = self.state.count + 1
        \\      self.state.a = e.a.id
        \\      self.state.b = e.b.id
        \\      self.state.px = e.point.x
        \\      self.state.ny = e.normal[2]
        \\    else
        \\      self.state.ended = self.state.ended + 1
        \\    end
        \\  end)
        \\end
    );
    const listener = try harness.spawnScript("Listener", "scripts/listen.lua");
    const other = try harness.world.createNamedEntity("Other");
    harness.runtime.update(0.0);
    try expect(harness.firstError() == null);

    // A contact starting, then the same contact ending. The runtime is fed the
    // events the way `Session.tickSystems` feeds them: queued between the step
    // and `update`, so they are delivered on the very next frame.
    harness.runtime.queueCollision(.{
        .a = listener,
        .b = other,
        .began = true,
        .point = core.math.vec3(1.5, 0, 0),
        .normal = core.math.vec3(0, 1, 0),
    });
    harness.runtime.update(0.016);
    harness.runtime.queueCollision(.{ .a = listener, .b = other, .began = false });
    harness.runtime.update(0.016);
    try expect(harness.firstError() == null);

    try expectEqual(@as(f64, 1), try stateNumber(&harness, listener, "count"));
    try expectEqual(@as(f64, 1), try stateNumber(&harness, listener, "ended"));
    try expectEqual(@as(f64, @floatFromInt(listener)), try stateNumber(&harness, listener, "a"));
    try expectEqual(@as(f64, @floatFromInt(other)), try stateNumber(&harness, listener, "b"));
    try expectEqual(@as(f64, 1.5), try stateNumber(&harness, listener, "px"));
    // `normal[2]` is the y lane: vectors carry both spellings.
    try expectEqual(@as(f64, 1), try stateNumber(&harness, listener, "ny"));
}

test "the physics bindings push, read and cast against a live simulation" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();

    const ground = try harness.world.createNamedEntity("Ground");
    try harness.world.setComponent(ground, Transform, .{});
    try harness.world.setComponent(ground, RigidBody, .{ .motion = .static });
    try harness.world.setComponent(ground, Collider, .{ .shape = .plane });

    const ball = try harness.world.createNamedEntity("Ball");
    try harness.world.setComponent(ball, Transform, .{ .position = core.math.vec3(0, 4, 0) });
    try harness.world.setComponent(ball, RigidBody, .{ .gravity_scale = 0 });
    try harness.world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });
    simulation.sync(&harness.world);

    try harness.write("scripts/drive.lua",
        \\function on_start(self)
        \\  local ball = zigame.world.find("Ball")
        \\  -- three spellings of a vector, all accepted
        \\  self.state.set = zigame.physics.set_velocity(ball, { x = 2, y = 0, z = 0 })
        \\  self.state.pushed = zigame.physics.apply_impulse(ball, { 1, 0, 0 })
        \\  self.state.vx = zigame.physics.get_velocity(ball).x
        \\  -- a static body has no velocity to read or set
        \\  self.state.static_v = zigame.physics.get_velocity(zigame.world.find("Ground"))
        \\  self.state.static_set = zigame.physics.set_velocity(zigame.world.find("Ground"), 0, 0, 0)
        \\  local hit = zigame.physics.raycast({ x = 0, y = 3, z = 0 }, { x = 0, y = -1, z = 0 }, 10)
        \\  self.state.hit_id = hit.entity.id
        \\  self.state.hit_y = hit.point.y
        \\  self.state.hit_d = hit.distance
        \\  self.state.miss = zigame.physics.raycast({ x = 60, y = 3, z = 60 }, { x = 0, y = 1, z = 0 }, 5)
        \\end
    );
    const driver = try harness.spawnScript("Driver", "scripts/drive.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() == null);

    try expect(try stateBool(&harness, driver, "set"));
    try expect(try stateBool(&harness, driver, "pushed"));
    // 2 m/s set, then a 1 N·s impulse on a 1 kg body: 3 m/s.
    try expectApprox(@as(f64, 3), try stateNumber(&harness, driver, "vx"), 1e-4);
    try expect(try stateIsNil(&harness, driver, "static_v"));
    try expect(!try stateBool(&harness, driver, "static_set"));
    try expectEqual(@as(f64, @floatFromInt(ground)), try stateNumber(&harness, driver, "hit_id"));
    try expectApprox(@as(f64, 0), try stateNumber(&harness, driver, "hit_y"), 1e-3);
    try expectApprox(@as(f64, 3), try stateNumber(&harness, driver, "hit_d"), 1e-3);
    try expect(try stateIsNil(&harness, driver, "miss"));
}

test "physics calls in a session without a simulation fail the script, not the engine" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // `harness.runtime.physics` stays null, as it is when Jolt could not start.
    try harness.write("scripts/nophysics.lua",
        \\function on_start(self)
        \\  zigame.physics.set_velocity(self, { x = 1, y = 0, z = 0 })
        \\end
    );
    _ = try harness.spawnScript("NoPhysics", "scripts/nophysics.lua");
    harness.runtime.update(0.0);
    const failure = harness.firstError() orelse return error.ExpectedAFailure;
    try expect(std.mem.indexOf(u8, failure.message, "physics is not running") != null);
}

test "the physics table cannot be reshaped by a script" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tamper.lua",
        \\function on_start(self)
        \\  zigame.physics.raycast = function() return nil end
        \\end
    );
    _ = try harness.spawnScript("Tamper", "scripts/tamper.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() != null);
}

test "the platformer snippet drives a character from input" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();

    const ground = try harness.world.createNamedEntity("Ground");
    try harness.world.setComponent(ground, Transform, .{});
    try harness.world.setComponent(ground, RigidBody, .{ .motion = .static });
    try harness.world.setComponent(ground, Collider, .{ .shape = .plane });

    const coin = try harness.world.createNamedEntity("Coin");
    try harness.world.setComponent(coin, Transform, .{ .position = core.math.vec3(3, 1, 0) });
    try harness.world.setComponent(coin, RigidBody, .{ .motion = .static, .is_trigger = true });
    try harness.world.setComponent(coin, Collider, .{ .shape = .sphere, .radius = 0.4 });

    // The snippet from docs/SCRIPTING.md, unchanged.
    try harness.write("scripts/player.lua",
        \\function on_start(self)
        \\  self.state.jumps = 0
        \\  self.state.picked = 0
        \\  zigame.on("collision", function(e)
        \\    if e.began and (e.a.id == self.id or e.b.id == self.id) then
        \\      self.state.picked = self.state.picked + 1
        \\    end
        \\  end)
        \\end
        \\
        \\function on_update(self, dt)
        \\  local h = zigame.input.axis("Horizontal")
        \\  zigame.physics.move(self.id, { x = h * 6, y = 0, z = 0 })
        \\  if zigame.input.pressed("Space") and zigame.physics.is_grounded(self.id) then
        \\    zigame.physics.jump(self.id, 7)
        \\    self.state.jumps = self.state.jumps + 1
        \\  end
        \\  self.state.grounded = zigame.physics.is_grounded(self.id)
        \\  self.state.vy = zigame.physics.velocity(self.id).y
        \\  self.state.on_coin = zigame.physics.overlaps(self.id, zigame.world.find("Coin"))
        \\end
    );
    const hero = try harness.spawnScript("Hero", "scripts/player.lua");
    try harness.world.setComponent(hero, Transform, .{ .position = core.math.vec3(0, 0.9, 0) });
    try harness.world.setComponent(hero, CharacterBody, .{});

    // One frame in the order `Session.tickSystems` uses: sync, step, write back,
    // collisions to the bus, then the scripts.
    const tick = struct {
        fn run(state: *Harness, world: *physics.PhysicsWorld) void {
            world.sync(&state.world);
            world.step(physics.fixed_dt);
            world.writeBack(&state.world);
            for (world.events()) |event| state.runtime.queueCollision(event);
            state.runtime.update(physics.fixed_dt);
        }
    }.run;

    // Settle on the ground, then hold right for a second.
    var frame: u32 = 0;
    while (frame < 10) : (frame += 1) tick(&harness, simulation);
    try expect(harness.firstError() == null);
    try expect(try stateBool(&harness, hero, "grounded"));

    try harness.runtime.input.setAxis("Horizontal", 1);
    frame = 0;
    while (frame < 60) : (frame += 1) tick(&harness, simulation);
    try expect(harness.firstError() == null);
    // Six metres in a second, less the one frame it takes a script's request to
    // reach the solver (the tick order is step, then scripts). It went through
    // the coin on the way.
    try expectApprox(
        @as(f64, 6),
        harness.world.getComponent(hero, Transform).?.position[0],
        0.2,
    );
    try expect(try stateNumber(&harness, hero, "picked") >= 1);
    try expect(!try stateBool(&harness, hero, "on_coin"));

    // A tap of Space while grounded jumps once and the character leaves the floor.
    try harness.runtime.input.setAxis("Horizontal", 0);
    try harness.runtime.input.setKey("Space", true);
    tick(&harness, simulation);
    try harness.runtime.input.setKey("Space", false);
    var airborne = false;
    frame = 0;
    while (frame < 30) : (frame += 1) {
        tick(&harness, simulation);
        if (!try stateBool(&harness, hero, "grounded")) airborne = true;
    }
    try expect(harness.firstError() == null);
    try expectEqual(@as(f64, 1), try stateNumber(&harness, hero, "jumps"));
    try expect(airborne);
    // `velocity` is the character's own, so it reads the fall.
    try expect(try stateNumber(&harness, hero, "vy") != 0);

    // Land again.
    frame = 0;
    while (frame < 90) : (frame += 1) tick(&harness, simulation);
    try expect(try stateBool(&harness, hero, "grounded"));
}

test "zigame.physics.crouch asks a character down, is_crouched says whether it is" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();
    // Floor at 0 and, over the hero, a slab whose underside is at 1.2 m.
    var slab: u32 = 0;
    for ([_]struct { []const u8, f32 }{ .{ "Floor", -0.5 }, .{ "Slab", 1.7 } }) |spot| {
        const entity = try harness.world.createNamedEntity(spot[0]);
        slab = entity;
        try harness.world.setComponent(entity, Transform, .{ .position = core.math.vec3(0, spot[1], 0) });
        try harness.world.setComponent(entity, core.components.RigidBody, .{ .motion = .static });
        try harness.world.setComponent(entity, core.components.Collider, .{ .shape = .box, .size = core.math.vec3(5, 0.5, 5) });
    }
    try harness.write("scripts/sneak.lua",
        \\function on_update(self, dt)
        \\  self.state.ticks = (self.state.ticks or 0) + 1
        \\  self.state.reached = zigame.physics.crouch(self.id, self.state.ticks < 10)
        \\  self.state.down = zigame.physics.is_crouched(self.id)
        \\  self.state.other = zigame.physics.crouch(zigame.world.find("Floor"), true)
        \\  self.state.none = zigame.physics.is_crouched(zigame.world.find("Floor"))
        \\end
    );
    const hero = try harness.spawnScript("Hero", "scripts/sneak.lua");
    try harness.world.setComponent(hero, Transform, .{ .position = core.math.vec3(0, 0.9, 0) });
    try harness.world.setComponent(hero, CharacterBody, .{ .crouch = true });
    const tick = struct {
        fn run(state: *Harness, world: *physics.PhysicsWorld) void {
            world.sync(&state.world);
            world.step(physics.fixed_dt);
            world.writeBack(&state.world);
            state.runtime.update(physics.fixed_dt);
        }
    }.run;
    for (0..30) |_| tick(&harness, simulation);
    try expect(harness.firstError() == null);
    try expect(try stateBool(&harness, hero, "reached"));
    try expect(!try stateBool(&harness, hero, "other"));
    try expect(try stateIsNil(&harness, hero, "none"));
    // It has asked to stand for 20 steps, and the slab is still there.
    try expect(!harness.world.getComponent(hero, CharacterBody).?.crouch);
    try expect(try stateBool(&harness, hero, "down"));
    harness.world.getComponentMut(slab, Transform).?.position[1] += 3;
    for (0..3) |_| tick(&harness, simulation);
    try expect(!try stateBool(&harness, hero, "down"));
}

test "zigame.physics.ground says how fast the floor moves under a character, which physics already carries it at" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();

    const platform = try harness.world.createNamedEntity("Platform");
    try harness.world.setComponent(platform, Transform, .{});
    try harness.world.setComponent(platform, RigidBody, .{ .motion = .kinematic });
    try harness.world.setComponent(platform, Collider, .{ .shape = .box, .size = core.math.vec3(2, 0.25, 2) });
    try harness.write("scripts/rider.lua",
        \\function on_update(self, dt)
        \\  local ground = zigame.physics.ground(self.id)
        \\  self.state.vx = ground.velocity.x
        \\  self.state.vy = ground.velocity.y
        \\  self.state.grounded = ground.grounded
        \\end
    );
    const rider = try harness.spawnScript("Rider", "scripts/rider.lua");
    try harness.world.setComponent(rider, Transform, .{ .position = core.math.vec3(0, 1.16, 0) });
    try harness.world.setComponent(rider, CharacterBody, .{});

    // The platform slides along x at 1.5 m/s, moved before each step as a
    // `Mover` is (docs/PHYSICS.md -> "Moving platforms").
    for (0..40) |frame| {
        if (frame >= 10) harness.world.getComponentMut(platform, Transform).?.position[0] += 1.5 * physics.fixed_dt;
        simulation.sync(&harness.world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&harness.world);
        harness.runtime.update(physics.fixed_dt);
    }
    try expect(harness.firstError() == null);
    try expect(try stateBool(&harness, rider, "grounded"));
    try expectApprox(@as(f64, 1.5), try stateNumber(&harness, rider, "vx"), 0.001);
    try expectApprox(@as(f64, 0), try stateNumber(&harness, rider, "vy"), 0.001);
}

test "the character calls answer false for an entity that is not a character" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();

    const rock = try harness.world.createNamedEntity("Rock");
    try harness.world.setComponent(rock, Transform, .{});
    try harness.world.setComponent(rock, RigidBody, .{ .motion = .static });
    try harness.world.setComponent(rock, Collider, .{});
    simulation.sync(&harness.world);

    try harness.write("scripts/ask.lua",
        \\function on_start(self)
        \\  local rock = zigame.world.find("Rock")
        \\  self.state.moved = zigame.physics.move(rock, { x = 1, y = 0, z = 0 })
        \\  self.state.jumped = zigame.physics.jump(rock, 5)
        \\  self.state.grounded = zigame.physics.is_grounded(rock)
        \\  self.state.touching = zigame.physics.overlaps(rock, self.id)
        \\end
    );
    const asker = try harness.spawnScript("Asker", "scripts/ask.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() == null);
    try expect(!try stateBool(&harness, asker, "moved"));
    try expect(!try stateBool(&harness, asker, "jumped"));
    // Not a character, so there is no ground answer at all.
    try expect(try stateIsNil(&harness, asker, "grounded"));
    try expect(!try stateBool(&harness, asker, "touching"));
}

test "a script reads a joint's angle and a car's gauges, and nil for anything else" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();

    // A bar hinged at its left end, swinging down under gravity.
    const bar = try harness.world.createNamedEntity("Bar");
    try harness.world.setComponent(bar, Transform, .{ .position = .{ 1, 5, 0, 0 } });
    try harness.world.setComponent(bar, RigidBody, .{});
    try harness.world.setComponent(bar, Collider, .{ .shape = .box, .size = .{ 1, 0.1, 0.1, 0 } });
    try harness.world.setComponent(bar, support.components.Joint, .{ .kind = .hinge, .anchor = .{ -1, 0, 0, 0 }, .axis = .{ 0, 0, 1, 0 } });
    const car = try harness.world.createNamedEntity("Car");
    try harness.world.setComponent(car, support.components.Vehicle, .{});

    try harness.write("scripts/gauges.lua",
        \\function on_update(self, dt)
        \\  local hinge = zigame.physics.joint(zigame.world.find("Bar"))
        \\  self.state.angle = hinge.value
        \\  self.state.broken = hinge.broken
        \\  local car = zigame.physics.vehicle(zigame.world.find("Car"))
        \\  self.state.gear = car.gear
        \\  self.state.speed = car.speed
        \\  self.state.no_joint = zigame.physics.joint(zigame.world.find("Car")) == nil
        \\  self.state.no_car = zigame.physics.vehicle(zigame.world.find("Bar")) == nil
        \\end
    );
    const reader = try harness.spawnScript("Reader", "scripts/gauges.lua");
    for (0..30) |_| {
        simulation.sync(&harness.world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&harness.world);
        harness.runtime.update(physics.fixed_dt);
    }
    try expect(harness.firstError() == null);
    const angle = harness.world.getComponent(bar, support.components.Joint).?.value;
    try expect(angle < -5);
    try std.testing.expectApproxEqAbs(@as(f64, angle), try stateNumber(&harness, reader, "angle"), 1e-6);
    try expect(!try stateBool(&harness, reader, "broken"));
    try expectEqual(@as(f64, 0), try stateNumber(&harness, reader, "gear"));
    try expect(try stateBool(&harness, reader, "no_joint"));
    try expect(try stateBool(&harness, reader, "no_car"));
}

test "zigame.ragdoll poses an active ragdoll by part name and turns its dials, and names what is wrong" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const doll = try physics.ragdoll.spawnHumanoid(&harness.world, .{ .at = core.math.vec3(0, 0, 0), .name = "Worker" });
    try harness.world.setComponent(doll.root, support.components.ActiveRagdoll, .{});

    try harness.write("scripts/puppet.lua",
        \\function on_start(self)
        \\  local worker = zigame.world.find("Worker")
        \\  zigame.ragdoll.set_pose(worker, {
        \\    ForearmLeft = 90,
        \\    UpperArmRight = { 0, 60, 0 },
        \\    Head = { angle = 10, strength = 0.5 },
        \\  })
        \\  zigame.ragdoll.strength(worker, 1.5)
        \\  zigame.ragdoll.balance(worker, 7)
        \\  zigame.ragdoll.limp(worker, true)
        \\end
    );
    _ = try harness.spawnScript("Puppeteer", "scripts/puppet.lua");
    harness.runtime.update(0.0);
    try harness.expectNoErrors();
    const active = harness.world.getComponent(doll.root, support.components.ActiveRagdoll).?;
    // The humanoid's children in order: Pelvis, Chest, Head, UpperArmLeft,
    // UpperArmRight, ForearmLeft, …
    try expect(active.pose[5].set);
    try expectApprox(@as(f32, 90), active.pose[5].angle, 1e-6);
    try expect(active.pose[4].set);
    try expect(active.pose[4].orientation[3] < 1);
    try expectApprox(@as(f32, 0.5), active.pose[2].strength, 1e-6);
    try expect(!active.pose[0].set);
    try expectApprox(@as(f32, 1.5), active.strength, 1e-6);
    // A dial past its range is held to it.
    try expectApprox(@as(f32, 2), active.balance, 1e-6);
    try expect(active.limp);

    // false puts a part back to the rest pose.
    try harness.write("scripts/rest.lua",
        \\function on_start(self)
        \\  zigame.ragdoll.set_pose(zigame.world.find("Worker"), { ForearmLeft = false })
        \\end
    );
    _ = try harness.spawnScript("Rester", "scripts/rest.lua");
    harness.runtime.update(0.0);
    try harness.expectNoErrors();
    try expect(!harness.world.getComponent(doll.root, support.components.ActiveRagdoll).?.pose[5].set);

    // A part it does not have is an error that names it.
    try harness.write("scripts/tail.lua",
        \\function on_start(self)
        \\  zigame.ragdoll.set_pose(zigame.world.find("Worker"), { Tail = 30 })
        \\end
    );
    _ = try harness.spawnScript("Wagger", "scripts/tail.lua");
    harness.runtime.update(0.0);
    const failure = harness.firstError() orelse return error.TestExpectedError;
    try expect(std.mem.indexOf(u8, failure.message, "no part named \"Tail\"") != null);

    // A NaN or endless angle, or a NaN strength, is an error the script sees,
    // never a NaN quaternion handed to Jolt (which aborts on IsNormalized).
    const before = harness.world.getComponent(doll.root, support.components.ActiveRagdoll).?.pose;
    try harness.write("scripts/nan.lua",
        \\function on_start(self)
        \\  local ok1 = pcall(zigame.ragdoll.set_pose, zigame.world.find("Worker"), { UpperArmLeft = { 0/0, 0, 0 } })
        \\  local ok2 = pcall(zigame.ragdoll.set_pose, zigame.world.find("Worker"), { Head = { angle = 10, strength = 0/0 } })
        \\  local ok3 = pcall(zigame.ragdoll.set_pose, zigame.world.find("Worker"), { ForearmLeft = math.huge })
        \\  assert(not ok1 and not ok2 and not ok3, "a NaN pose was accepted")
        \\end
    );
    _ = try harness.spawnScript("NotANumber", "scripts/nan.lua");
    harness.runtime.update(0.0);
    const after = harness.world.getComponent(doll.root, support.components.ActiveRagdoll).?.pose;
    for (before, after) |was, now| {
        try expect(was.set == now.set);
        try expect(std.math.isFinite(now.angle) and std.math.isFinite(now.strength));
        for (now.orientation) |lane| try expect(std.math.isFinite(lane));
    }
    for (harness.runtime.failures.items) |recorded| {
        try expect(std.mem.indexOf(u8, recorded.message, "NaN pose was accepted") == null);
    }
}

// ─── zigame.audio.* (docs/AUDIO.md) ────────────────────────────────────

const audio = @import("../audio/audio.zig");

/// Give the harness a `no_device` mixer over its own project directory, and a
/// clip to play. The caller destroys the engine.
fn attachAudio(harness: *Harness) !*audio.AudioEngine {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const clip = try std.fmt.bufPrint(&buf, "{s}/assets/blip.wav", .{harness.root()});
    try harness.tmp.dir.createDirPath(std.testing.io, "assets");
    try audio.wav.writeBlip(std.testing.allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 440);
    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = harness.root() });
    harness.runtime.audio = engine;
    return engine;
}

/// Loudness of one channel of a block the engine mixed.
fn pullRms(engine: *audio.AudioEngine, channel: usize) !f64 {
    const frames = 800;
    const buffer = try std.testing.allocator.alloc(f32, frames * 2);
    defer std.testing.allocator.free(buffer);
    const read = engine.readFrames(buffer);
    var sum: f64 = 0;
    var index = channel;
    while (index < read * 2) : (index += 2) sum += @as(f64, buffer[index]) * @as(f64, buffer[index]);
    return @sqrt(sum / @as(f64, @floatFromInt(@max(read, 1))));
}

test "a script plays a one-shot, places one and moves the bus sliders" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const engine = try attachAudio(&harness);
    defer engine.destroy();

    try harness.write("scripts/noise.lua",
        \\function on_start(self)
        \\  zigame.audio.play("assets/blip.wav", { volume = 0.9, bus = "ui" })
        \\  zigame.audio.play_at("assets/blip.wav", { x = 3, y = 0, z = 0 })
        \\  zigame.audio.set_bus_volume("music", 0.25)
        \\end
    );
    _ = try harness.spawnScript("Noise", "scripts/noise.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() == null);

    try expectEqual(@as(usize, 2), engine.oneShotCount());
    try expectEqual(@as(?f32, 0.25), engine.busVolume("music"));
    // And it is really in the mix, not just counted.
    try expect(try pullRms(engine, 0) > 0.01);
}

test "a script that names a bus that does not exist is told which ones do" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const engine = try attachAudio(&harness);
    defer engine.destroy();

    try harness.write("scripts/typo.lua",
        \\function on_start(self)
        \\  zigame.audio.set_bus_volume("muzak", 0.5)
        \\end
    );
    _ = try harness.spawnScript("Typo", "scripts/typo.lua");
    harness.runtime.update(0.0);
    const failure = harness.firstError() orelse return error.ExpectedAFailure;
    try expect(std.mem.indexOf(u8, failure.message, "unknown bus") != null);
    // The message names the built-ins AND says a project may declare more,
    // because since Phase 10 the set is the project's, not the engine's.
    try expect(std.mem.indexOf(u8, failure.message, "sfx, music, ui, voice") != null);
    try expect(std.mem.indexOf(u8, failure.message, "this project declares") != null);
}

test "audio calls in a session with no engine are silent, not an error" {
    // The opposite rule to physics on purpose: a machine with no working sound
    // device should still play the game.
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/quiet.lua",
        \\function on_start(self)
        \\  zigame.audio.play("assets/blip.wav")
        \\  zigame.audio.stop_all()
        \\  zigame.audio.set_bus_volume("sfx", 0.5)
        \\  self.state.survived = true
        \\end
    );
    const entity = try harness.spawnScript("Quiet", "scripts/quiet.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() == null);
    try expect(try stateBool(&harness, entity, "survived"));
}

test "the audio table cannot be reshaped by a script" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tamper_audio.lua",
        \\function on_start(self)
        \\  zigame.audio.play = function() end
        \\end
    );
    _ = try harness.spawnScript("TamperAudio", "scripts/tamper_audio.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() != null);
}

test "a script reads ACTIONS, and the older key spelling still answers" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const action_map = @import("../runtime/action_map.zig");

    try harness.write("scripts/reader.lua",
        \\function on_update(self, dt)
        \\  self.state.jumping = zigame.input.action("jump")
        \\  self.state.tapped  = zigame.input.pressed("jump")
        \\  self.state.let_go  = zigame.input.released("jump")
        \\  self.state.walk    = zigame.input.axis("Horizontal")
        \\  self.state.raw_key = zigame.input.down("Space")
        \\  self.state.nothing = zigame.input.action("teleport")
        \\end
    );
    const entity = try harness.spawnScript("Reader", "scripts/reader.lua");

    // The host writes RAW input; the session's map turns it into actions. Here
    // the test IS the session, and it takes exactly the same two steps.
    try harness.runtime.input.setKey("Space", true);
    try harness.runtime.input.setAxis("leftx", 1);
    action_map.builtin_map.apply(&harness.runtime.input);
    harness.runtime.update(0.0);
    try expect(harness.firstError() == null);
    try expect(try stateBool(&harness, entity, "jumping"));
    try expect(try stateBool(&harness, entity, "tapped"));
    try expect(!try stateBool(&harness, entity, "let_go"));
    // The stick reached the action, and the deprecated key spelling still works.
    try expectApprox(@as(f64, 1), try stateNumber(&harness, entity, "walk"), 0.001);
    try expect(try stateBool(&harness, entity, "raw_key"));
    // An action nobody declared is simply not down, never an error.
    try expect(!try stateBool(&harness, entity, "nothing"));

    // Letting go is a release, exactly once, on the ACTION.
    try harness.runtime.input.setKey("Space", false);
    action_map.builtin_map.apply(&harness.runtime.input);
    harness.runtime.update(0.0);
    try expect(try stateBool(&harness, entity, "let_go"));
    try expect(!try stateBool(&harness, entity, "jumping"));
}

test "zigame.save answers rather than throwing, with or without a host" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();

    try harness.write("scripts/saver.lua",
        \\function on_start(self)
        \\  self.state.wrote = zigame.save.write("slot1")
        \\  self.state.read  = zigame.save.read("slot1")
        \\  self.state.slots = #zigame.save.list()
        \\  self.state.gone  = zigame.save.delete("slot1")
        \\end
    );
    const entity = try harness.spawnScript("Saver", "scripts/saver.lua");
    harness.runtime.update(0.0);
    // No host wired one up, so every call answers false and the list is empty —
    // a game must not die because it is being run without a session.
    try expect(harness.firstError() == null);
    try expect(!try stateBool(&harness, entity, "wrote"));
    try expect(!try stateBool(&harness, entity, "read"));
    try expect(!try stateBool(&harness, entity, "gone"));
    try expectApprox(@as(f64, 0), try stateNumber(&harness, entity, "slots"), 0.001);
}

test "the save table cannot be reshaped by a script" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tamper_save.lua",
        \\function on_start(self)
        \\  zigame.save.write = function() end
        \\end
    );
    _ = try harness.spawnScript("TamperSave", "scripts/tamper_save.lua");
    harness.runtime.update(0.0);
    try expect(harness.firstError() != null);
}

test "zigame.physics spatial queries, dynamics, gravity, teleport, wall, ground handle, and collision impulse/is_trigger work from Lua" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const simulation = try attachPhysics(&harness);
    defer simulation.destroy();

    const floor = try harness.world.createNamedEntity("ArenaFloor");
    try harness.world.setComponent(floor, Transform, .{ .position = core.math.vec3(0, -0.5, 0) });
    try harness.world.setComponent(floor, RigidBody, .{ .motion = .static });
    try harness.world.setComponent(floor, Collider, .{ .shape = .box, .size = core.math.vec3(15, 0.5, 15) });

    const trig = try harness.world.createNamedEntity("Zone");
    try harness.world.setComponent(trig, Transform, .{ .position = core.math.vec3(3, 1, 0) });
    try harness.world.setComponent(trig, RigidBody, .{ .motion = .static, .is_trigger = true });
    try harness.world.setComponent(trig, Collider, .{ .shape = .box, .size = core.math.vec3(0.5, 1, 1) });

    const crate = try harness.world.createNamedEntity("Crate");
    try harness.world.setComponent(crate, Transform, .{ .position = core.math.vec3(6, 1, 0) });
    try harness.world.setComponent(crate, RigidBody, .{ .motion = .dynamic, .mass = 2.0 });
    try harness.world.setComponent(crate, Collider, .{ .shape = .box, .size = core.math.vec3(0.5, 0.5, 0.5) });

    try harness.write("scripts/phys_upgrades.lua",
        \\function on_start(self)
        \\  self.state.saw_trigger_flag = false
        \\  self.state.saw_impulse = false
        \\  zigame.on("collision", function(ev)
        \\    if ev.is_trigger then self.state.saw_trigger_flag = true end
        \\    if ev.impulse and ev.impulse > 0 then self.state.saw_impulse = true end
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  local crate = zigame.world.find("Crate")
        \\  local hit = zigame.physics.raycast({x=0, y=1, z=0}, {x=1, y=0, z=0}, 20, {ignore={self.id}})
        \\  self.state.default_hit_crate = (hit ~= nil and hit.entity.name == "Crate")
        \\  local all = zigame.physics.raycast_all({x=0, y=1, z=0}, {x=1, y=0, z=0}, 20, {ignore={self.id}, include_triggers=true})
        \\  self.state.all_count = #all
        \\  local sweep = zigame.physics.sphere_cast({x=1, y=1.3, z=0}, 0.5, {x=1, y=0, z=0}, 20)
        \\  self.state.sweep_hit = (sweep ~= nil and sweep.entity.name == "Crate")
        \\  local ov = zigame.physics.overlap_sphere({x=6, y=1, z=0}, 1.0)
        \\  self.state.overlap_count = #ov
        \\  local g = zigame.physics.ground(self.id)
        \\  self.state.ground_is_handle = (g ~= nil and g.entity ~= nil and g.entity.name == "ArenaFloor")
        \\  local w = zigame.physics.wall(self.id)
        \\  self.state.wall_ok = (w ~= nil and w.touching == false)
        \\  zigame.physics.apply_force(crate, {x=0, y=5, z=0})
        \\  zigame.physics.set_angular_velocity(crate, {x=0, y=2.5, z=0})
        \\  local av = zigame.physics.angular_velocity(crate)
        \\  self.state.ang_y = av and av.y or 0
        \\  local grav = zigame.physics.gravity()
        \\  self.state.grav_y = grav.y
        \\end
    );
    const hero = try harness.spawnScript("Hero", "scripts/phys_upgrades.lua");
    try harness.world.setComponent(hero, Transform, .{ .position = core.math.vec3(0, 1.0, 0) });
    try harness.world.setComponent(hero, CharacterBody, .{});

    for (0..25) |_| {
        simulation.sync(&harness.world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&harness.world);
        for (simulation.events()) |event| harness.runtime.queueCollision(event);
        harness.runtime.update(physics.fixed_dt);
    }
    try expect(harness.firstError() == null);
    try expect(try stateBool(&harness, hero, "default_hit_crate"));
    try expectApprox(@as(f64, 2.0), try stateNumber(&harness, hero, "all_count"), 0.01);
    try expect(try stateBool(&harness, hero, "sweep_hit"));
    try expect(try stateNumber(&harness, hero, "overlap_count") >= 1.0);
    try expect(try stateBool(&harness, hero, "ground_is_handle"));
    try expect(try stateBool(&harness, hero, "wall_ok"));
    try expectApprox(@as(f64, 2.5), try stateNumber(&harness, hero, "ang_y"), 0.1);
    try expectApprox(@as(f64, -9.81), try stateNumber(&harness, hero, "grav_y"), 0.01);
    try expect(try stateBool(&harness, hero, "saw_impulse"));
}

/// Read `self.state.<key>` from a script instance as a number.
fn stateNumber(harness: *Harness, entity: Entity, key: [:0]const u8) !f64 {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    return lua.toNumber(-1) catch error.NotANumber;
}

fn stateBool(harness: *Harness, entity: Entity, key: [:0]const u8) !bool {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    return lua.toBoolean(-1);
}

fn stateIsNil(harness: *Harness, entity: Entity, key: [:0]const u8) !bool {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    return lua.isNil(-1);
}

fn pushState(harness: *Harness, entity: Entity, key: [:0]const u8) !void {
    const instance = harness.runtime.find(entity) orelse return error.NoInstance;
    const lua = harness.runtime.lua;
    harness.runtime.pushRef(instance.self_ref);
    _ = lua.getField(-1, "state");
    _ = lua.getField(-1, key);
}

test "zigame.fight.projectiles lists player 2's projectile as side 2" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // `side` is a person (a u1) plus one: computed in the person's own type,
    // side 2 overflowed it and a Debug build stopped on the first projectile
    // player 2 threw.
    try harness.write("scripts/sides.lua",
        \\function on_start(self)
        \\  local list = zigame.fight.projectiles(self)
        \\  self:set("Transform", { position = { x = #list, y = list[1].side, z = list[2].side } })
        \\end
    );
    const stage_entity = try harness.spawnScript("Stage", "scripts/sides.lua");
    try harness.world.setComponent(stage_entity, Transform, .{});
    var stage = support.components.FightStage{};
    stage.projectiles[0] = .{ .active = true, .owner = 0, .remaining = 30 };
    stage.projectiles[1] = .{ .active = true, .owner = 1, .remaining = 30 };
    try harness.world.setComponent(stage_entity, support.components.FightStage, stage);

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const position = harness.world.getComponent(stage_entity, Transform).?.position;
    try expectEqual([3]f32{ 2, 1, 2 }, [3]f32{ position[0], position[1], position[2] });
}

test "zigame.require takes a module with the longest name it allows" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    // The path made of it, with the folder and the ending, is longer than the
    // name: it did not fit where the modules being loaded are kept.
    const name = @as([120]u8, @splat('m'));
    try harness.write("scripts/" ++ name ++ ".lua", "return { answer = 42 }\n");
    try harness.write("scripts/reader.lua", "function on_start(self) assert(zigame.require(\"" ++ name ++ "\").answer == 42) end\n");
    _ = try harness.spawnScript("Reader", "scripts/reader.lua");
    harness.runtime.update(0);
    try harness.expectNoErrors();
}

test "zigame.require in every step reads the file of a module once, and again when it has changed" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/lib.lua", "return { answer = 42 }\n");
    try harness.write("scripts/reader.lua",
        \\function on_update(self)
        \\  local lib = zigame.require("scripts/lib.lua")
        \\  assert(lib == zigame.require("lib"))
        \\  self:set("Spinner", { degrees_per_second = lib.answer })
        \\end
        \\
    );
    const entity = try harness.spawnScript("Reader", "scripts/reader.lua");
    try harness.world.setComponent(entity, Spinner, .{});
    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    // Without the file, only what is loaded can answer.
    try harness.tmp.dir.deleteFile(std.testing.io, "scripts/lib.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f32, 42), harness.world.getComponent(entity, Spinner).?.degrees_per_second);

    // Somebody saves the file while the game runs.
    try harness.write("scripts/lib.lua", "return { answer = 43 }\n");
    harness.runtime.reloadPath("scripts/lib.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f32, 43), harness.world.getComponent(entity, Spinner).?.degrees_per_second);
}
