//! **A game with something for every call of the agent's Lua to reach**, and
//! those calls: what the tests of a chunk that fails play
//! (`lua_take_back_twin_tests.zig`, `lua_take_back_net_tests.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const ops_mod = @import("ops.zig");

const Project = ops_mod.Project;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;

/// What the game is played with.
pub const Kind = enum {
    three_d,
    two_d,
    /// Bodies in 3D, and a hill that is not solid: no match with rollback can
    /// save ground that each machine builds for itself.
    soft_hill,
    /// No body anywhere.
    no_bodies,
};

/// How many pieces the vase breaks into.
pub const vase_pieces = 6;

/// One entity of the scene: the inside of its components' JSON object, and
/// what a game with bodies adds to it.
const Row = struct { name: []const u8, components: []const u8, body: []const u8 = "" };

const rows = [_]Row{
    .{ .name = "Ground", .components =
    \\"Transform":{}
    , .body =
    \\"RigidBody":{"motion":"static"},"Collider":{"shape":"plane"}
    },
    .{ .name = "Ball", .components =
    \\"Transform":{"position":[0,3,0]},"MeshRenderer":{"mesh":"sphere","material":"red"}
    , .body =
    \\"RigidBody":{"restitution":0.8},"Collider":{"shape":"sphere","radius":0.5}
    },
    .{ .name = "Ball2", .components =
    \\"Transform":{"position":[0.3,5,0]},"MeshRenderer":{"mesh":"sphere","material":"blue"}
    , .body =
    \\"RigidBody":{"restitution":0.5},"Collider":{"shape":"sphere","radius":0.5}
    },
    .{ .name = "Vase", .components =
    \\"Transform":{"position":[3,0.5,3]},"MeshRenderer":{"mesh":"cube"}
    , .body =
    \\"RigidBody":{},"Collider":{"shape":"box"},"Breakable":{"pieces":"assets/vase.glb"}
    },
    // Hangs on the vase (`Game.init`).
    .{ .name = "Bob", .components =
    \\"Transform":{"position":[4.2,0.9,3]}
    , .body =
    \\"RigidBody":{"mass":0.5},"Collider":{"shape":"sphere","radius":0.15}
    },
    .{ .name = "Hero", .components =
    \\"Transform":{"position":[-3,1.2,3]}
    , .body =
    \\"CharacterBody":{}
    },
    .{ .name = "Counter", .components =
    \\"Transform":{"position":[-6,10,0]},"Script":{"path":"scripts/counter.lua"}
    },
    .{ .name = "Horde", .components =
    \\"Transform":{"position":[0,0,20]},"Crowd":{"capacity":40,"region_size":40,"spawn_at_start":10,"spawn_radius":4,"speed":3}
    },
    .{ .name = "Tiles", .components =
    \\"Transform":{"position":[0,-20,0]},"Tilemap":{}
    },
    .{ .name = "Sparks", .components =
    \\"Transform":{"position":[2,2,0]},"ParticleEmitter":{}
    },
    .{ .name = "Hill", .components =
    \\"Transform":{"position":[24,0,0]},"TerrainVolume":{"size":[32,16,32],"resolution":8,"max_height":4}
    },
    // Falls on the hill and lies there from about the ninetieth frame.
    .{ .name = "Roller", .components =
    \\"Transform":{"position":[24,9,0]}
    , .body =
    \\"RigidBody":{},"Collider":{"shape":"sphere","radius":0.5}
    },
    .{ .name = "Game", .components =
    \\"Transform":{"position":[0,-50,0]},"Variables":{"vars":[{"name":"coins","number":0}]},
    \\"Trigger":{"size":[1,1,1],"reactions":[{"on":"custom","event":"bell","do":"add_to_variable","target":"coins","value":"1"}]},
    \\"Screens":{"screens":[{"name":"menu"},{"name":"win"}]}
    },
    .{ .name = "One", .components =
    \\"Transform":{"position":[-2,0,-6]},"PlayerSlot":{"slot":1},"Script":{"path":"scripts/pawn.lua"}
    },
    .{ .name = "Two", .components =
    \\"Transform":{"position":[2,0,-6]},"PlayerSlot":{"slot":2},"Script":{"path":"scripts/pawn.lua"}
    },
    .{ .name = "Table", .components =
    \\"Transform":{"position":[4,1,0]}
    },
};

const screen_json =
    \\{"zigame_scene":1,"entities":[
    \\ {"id":0,"name":"Root","parent":null,"components":{"Screen":{"name":"menu"},"Panel":{}}},
    \\ {"id":1,"name":"Title","parent":0,"components":{"Text":{"text":"Start"}}},
    \\ {"id":2,"name":"Go","parent":0,"components":{"Button":{}}}]}
;

const File = struct { path: []const u8, text: []const u8 };

const files = [_]File{
    .{ .path = "ui/menu.json", .text = screen_json },
    .{ .path = "ui/win.json", .text = screen_json },
    .{ .path = "prefabs/crate.json", .text =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Crate","components":{"Transform":{},"RigidBody":{},"Collider":{"shape":"box"}}}]}
    },
    .{ .path = "scenes/more.json", .text =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"More","components":{"Transform":{"position":[0,30,0]}}}]}
    },
    // Draws from `math.random` now and then, where the digest sees it.
    .{ .path = "scripts/counter.lua", .text =
    \\function on_start(self) self.state.n = 0; self.state.drawn = 0 end
    \\function on_update(self, dt)
    \\  self.state.n = self.state.n + 1
    \\  if self.state.n % 5 == 0 then self.state.drawn = math.random(1, 1000) end
    \\  self:set("Transform", { position = { x = -6, y = 10 + (self.state.n % 50) * 0.1 + self.state.drawn * 0.001, z = 0 } })
    \\end
    },
    .{ .path = "scripts/pawn.lua", .text =
    \\function on_start(self) self.state.slot = self:get("PlayerSlot").slot end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local position = self:get("Transform").position
    \\  if input.action("right") then position.x = position.x + 2 * dt end
    \\  if input.action("left") then position.x = position.x - 2 * dt end
    \\  self:set("Transform", { position = position })
    \\end
    },
};

/// The game's project on the disk, to be opened as often as a test needs it.
pub const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn init(kind: Kind) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "Lua", .{ .git = false });
            defer project.deinit();
            for (files) |file| try project.writeFile(file.path, file.text);
            const vase = try fixtures.fracturedBoxGlb(allocator, .{ 0.5, 0.5, 0.5 }, vase_pieces, 7);
            defer allocator.free(vase);
            try project.writeFile("assets/vase.glb", vase);
        }

        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        if (kind == .two_d) try ops.setPhysicsSettings("{\"mode\":\"2d\"}");
        for (rows) |row| {
            const has_body = kind != .no_bodies and row.body.len > 0;
            const json = try std.fmt.allocPrint(allocator, "{{{s}{s}{s}}}", .{ row.components, if (has_body) "," else "", if (has_body) row.body else "" });
            defer allocator.free(json);
            _ = try ops.spawn(.{ .name = row.name, .components_json = json });
        }
        if (kind == .soft_hill) session.world.getComponentMut(session.findEntityByName("Hill").?, components.TerrainVolume).?.collision = false;
        if (kind != .no_bodies) {
            const vase = session.findEntityByName("Vase").?;
            const bob = session.findEntityByName("Bob").?;
            try session.world.setComponent(bob, components.Joint, .{ .kind = .point, .target = vase, .anchor = .{ -1, 0, 0, 0 } });
        }
        _ = try ops.spawn(.{ .name = "Lamp", .parent = session.findEntityByName("Table").?, .components_json = "{\"Transform\":{\"position\":[0,1,0]}}" });
        try ops.saveScene(session.project.defaultScenePath());
        return .{ .tmp = tmp, .root = root };
    }

    pub fn deinit(self: *Game) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The game with its scene open, not playing. The caller owns the session.
    pub fn open(self: *const Game) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return session;
    }

    /// The game `frames` steps after Play.
    pub fn play(self: *const Game, frames: u32) !*Session {
        const session = try self.open();
        errdefer session.deinit();
        try session.ops().setPlayState(.playing);
        if (frames > 0) try session.ops().step(frames);
        return session;
    }
};

/// One thing a chunk can do.
pub const Call = struct {
    source: []const u8,
    /// It does what it says only in a game with bodies.
    bodies: bool = false,
    /// It moves shapes, or takes some away, in the physics world itself.
    /// Box2D then goes through its contacts in another order (docs/PHYSICS.md
    /// → "A trial").
    shapes: bool = false,
};

/// What every chunk here starts with.
pub const head =
    \\local world, physics, ui = zigame.world, zigame.physics, zigame.ui
    \\local function f(name) return world.find(name) end
    \\local function body(name, x, y, z)
    \\  local made = world.spawn(name)
    \\  made:add('Transform', { position = { x = x, y = y, z = z } })
    \\  made:add('RigidBody', { motion = 'dynamic' })
    \\  made:add('Collider', { shape = 'sphere' })
    \\  return made
    \\end
    \\-- A crowd of its own, away from the others.
    \\local function herd(name, x)
    \\  local made = world.spawn(name)
    \\  made:add('Transform', { position = { x = x, y = 0, z = -20 } })
    \\  made:add('Crowd', { capacity = 40, region_size = 10, spawn_at_start = 6, spawn_radius = 2, speed = 3 })
    \\  return made
    \\end
    \\-- A hole or a heap of `r` metres where the ground is at `x`, `z`.
    \\local function dig(x, z, r)
    \\  local at = zigame.planet.ground(x, 0, z)
    \\  zigame.planet.dig(x, at.y - 0.5, z, r)
    \\  assert(zigame.planet.density(x, at.y - 0.5, z) > 0)
    \\end
    \\local function fill(x, z, r)
    \\  local at = zigame.planet.ground(x, 0, z)
    \\  zigame.planet.fill(x, at.y + 0.5, z, r)
    \\  assert(zigame.planet.density(x, at.y + 0.5, z) < 0)
    \\end
    \\
;

/// Each part of a game that a chunk can reach, by the call that reaches it. One
/// that answers whether it worked is held to it.
pub const calls = [_]Call{
    .{ .source = "world.spawn('A')" },
    .{ .source = "world.spawn('B'):add('Transform', { position = { x = 1, y = 2, z = 3 } })" },
    .{ .source = "body('C', 2, 6, 1)" },
    .{ .source = "world.destroy(f('Ball2'))" },
    .{ .source = "world.destroy(f('Table'))" },
    .{ .source = "world.destroy(f('Ground'))" },
    .{ .source = "world.destroy(f('Hero'))" },
    .{ .source = "world.destroy(f('Counter'))" },
    .{ .source = "for _, each in ipairs(world.entities()) do world.destroy(each) end" },
    .{ .source = "assert(world.spawn_prefab('prefabs/crate.json', { x = 1, y = 9, z = 2 }))" },
    .{ .source = "world.set_many({ f('Ball'), f('Lamp') }, 'Transform', 'position', { 1, 2 }, { 5, 6 }, { 0, 0 })" },
    .{ .source = "f('Ball'):set('Transform', { position = { x = 1, y = 8, z = 1 } })" },
    .{ .source = "f('Ball'):add('Spinner', { degrees_per_second = 90 })" },
    .{ .source = "assert(f('Ball'):remove('Collider'))", .bodies = true },
    .{ .source = "assert(f('Ball'):remove('RigidBody'))", .bodies = true },
    .{ .source = "assert(f('Lamp'):set_parent(nil))" },
    .{ .source = "assert(f('Table'):set_parent(f('Ball')))" },
    .{ .source = "assert(f('Ball'):set_parent(f('Table')))" },
    .{ .source = "zigame.vars.set('coins', 5)" },
    .{ .source = "zigame.vars.add('coins', 2)" },
    .{ .source = "zigame.emit('bell')" },
    .{ .source = "zigame.emit('bell', { n = 1 })" },
    .{ .source = "assert(physics.apply_impulse(f('Ball'), { x = 3, y = 9, z = 0 }))", .bodies = true },
    .{ .source = "assert(physics.apply_force(f('Ball'), { x = 300, y = 0, z = 0 }))", .bodies = true },
    .{ .source = "assert(physics.apply_torque(f('Ball2'), { x = 0, y = 50, z = 9 }))", .bodies = true },
    .{ .source = "assert(physics.apply_angular_impulse(f('Ball2'), { x = 0, y = 5, z = 5 }))", .bodies = true },
    .{ .source = "assert(physics.set_velocity(f('Ball'), { x = 0, y = 30, z = 1 }))", .bodies = true },
    .{ .source = "assert(physics.set_angular_velocity(f('Ball'), { x = 0, y = 7, z = 1 }))", .bodies = true },
    .{ .source = "assert(physics.teleport(f('Ball'), { x = 0, y = 20, z = 0 }))", .bodies = true, .shapes = true },
    .{ .source = "physics.set_gravity({ x = 0, y = -1, z = 0 })" },
    .{ .source = "assert(physics.jump(f('Hero'), 6))", .bodies = true },
    .{ .source = "assert(physics.move(f('Hero'), { x = 4, y = 0, z = 0 }))", .bodies = true },
    .{ .source = "assert(physics.crouch(f('Hero'), true))", .bodies = true },
    .{ .source = std.fmt.comptimePrint("assert(physics.break_now(f('Vase')) == {d})", .{vase_pieces}), .bodies = true, .shapes = true },
    .{ .source = "zigame.time.set_scale(2)" },
    .{ .source = "zigame.time.set_scale(0)" },
    .{ .source = "assert(ui.show('menu'))" },
    .{ .source = "assert(ui.show('win'))" },
    .{ .source = "ui.hide()" },
    .{ .source = "ui.show('menu') assert(ui.toggle('menu'))" },
    .{ .source = "ui.show('menu') assert(ui.set_text('menu', 'Title', 'Other'))" },
    .{ .source = "ui.show('menu') assert(ui.set_visible('menu', 'Title', false))" },
    .{ .source = "ui.show('menu') assert(ui.set_focus('menu', 'Go'))" },
    .{ .source = "ui.fade(1, 0.5)" },
    .{ .source = "assert(zigame.scene.load('scenes/more.json', 'additive'))" },
    .{ .source = "assert(zigame.scene.load('scenes/main.json'))" },
    .{ .source = "assert(zigame.scene.unload('scenes/more.json'))" },
    .{ .source = "assert(zigame.scene.set_persistent(f('Ball'), true))" },
    .{ .source = "assert(zigame.tilemap.set(f('Tiles'), 1, 1, 2))" },
    .{ .source = "dig(24, 0, 3)" },
    .{ .source = "fill(24, 0, 3)" },
    .{ .source = "assert(zigame.crowd.spawn(f('Horde'), 5) == 5)" },
    .{ .source = "assert(zigame.crowd.damage(f('Horde'), { x = 0, y = 0, z = 20 }, 30) > 0)" },
    .{ .source = "zigame.crowd.clear(f('Horde'))" },
    .{ .source = "assert(zigame.crowd.set_target(f('Horde'), { x = 5, y = 0, z = 5 }))" },
    .{ .source = "assert(f('Horde'):remove('Crowd'))" },
    .{ .source = "f('Horde'):set('Crowd', { capacity = 80 })" },
    .{ .source = "f('Horde'):set('Transform', { position = { x = 3, y = 0, z = 20 } })" },
    .{ .source = "herd('Herd', 12)" },
    // It is asked for before a step has seen it.
    .{ .source = "assert(zigame.crowd.spawn(herd('Herd', 24), 2) == 2)" },
    .{ .source = "assert(zigame.crowd.spawn(f('Herd') or f('Horde'), 3) == 3)" },
    .{ .source = "zigame.camera.shake(1, 1)" },
    .{ .source = "zigame.particles.burst(f('Sparks'))" },
    .{ .source = "zigame.particles.clear(f('Sparks'))" },
    .{ .source = "math.random()" },
    .{ .source = "math.randomseed(5)" },
    .{ .source = "zigame.input.set_cursor_locked(true)" },
    .{ .source = "zigame.input.set_cursor_visible(false)" },
    .{ .source = "zigame.app.quit()" },
    .{ .source = "zigame.save.read('none')" },
};

/// How a chunk here fails, once it has done all it was to do.
pub const stop = "error('stop')\n";

/// A chunk of one to seven of the calls, picked at random, each whatever
/// became of the ones before it, with `ending` last: `stop`, or nothing for one
/// that ends well. The caller frees it.
pub fn mix(random: std.Random, ending: []const u8) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(allocator);
    try source.appendSlice(allocator, head);
    for (0..random.intRangeAtMost(usize, 1, 7)) |_| {
        const call = calls[random.uintLessThan(usize, calls.len)];
        try source.print(allocator, "pcall(function() {s} end)\n", .{call.source});
    }
    try source.appendSlice(allocator, ending);
    return source.toOwnedSlice(allocator);
}

/// Have the agent run a chunk that has to fail with `why` in its error, and to
/// be taken back whole.
pub fn fails(session: *Session, source: []const u8, why: []const u8) !void {
    var ran = try session.agentOps().runLua(allocator, .{ .source = source });
    defer ran.deinit();
    if (std.mem.indexOf(u8, ran.err, why) == null) {
        std.debug.print("expected an error with \"{s}\", got \"{s}\" from\n{s}\n", .{ why, ran.err, source });
        return error.TestUnexpectedResult;
    }
    if (ran.taken_back != null and ran.not_taken_back.len == 0) return;
    std.debug.print("taken back: {any}, said to stay:", .{ran.taken_back});
    for (ran.not_taken_back) |name| std.debug.print(" {s}", .{name});
    std.debug.print(", after\n{s}\n", .{source});
    return error.TestUnexpectedResult;
}

/// What a chunk the agent runs answers, as JSON. The caller frees it.
pub fn answer(session: *Session, source: []const u8) ![]u8 {
    var ran = try session.agentOps().runLua(allocator, .{ .source = source });
    defer ran.deinit();
    if (ran.err.len == 0) return allocator.dupe(u8, ran.value_json);
    std.debug.print("expected an answer, got \"{s}\" from\n{s}\n", .{ ran.err, source });
    return error.TestUnexpectedResult;
}
