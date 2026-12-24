//! **The physics project the state-sync tests run** (`state_sync_tests.zig`):
//! the `empty` template plus a floor, three player bodies — slots 1, 2 and 3,
//! each driven by its own slot's actions — and three crates, every moving
//! thing `Replicated`. A player pushes crates about, which is what makes a
//! client's prediction meet the host's truth.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");

const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// Player N moves on x and z at 3 m/s by its own slot's actions; `jump`
/// hops. A body that has nobody pressing (a bot) walks a slow circle.
pub const player_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.human = false
    \\  self.state.t = 0
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local x, z = input.axis("Horizontal"), 0
    \\  if input.action("right") then x = x + 1 end
    \\  if input.action("left") then x = x - 1 end
    \\  if input.action("fire") then z = z - 1 end
    \\  if x ~= 0 or z ~= 0 or input.action("jump") then self.state.human = true end
    \\  self.state.t = self.state.t + dt
    \\  if not self.state.human then
    \\    x, z = math.cos(self.state.t) * 0.5, math.sin(self.state.t) * 0.5
    \\  end
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then
    \\    local vy = v.y
    \\    if input.pressed("jump") and self:get("Transform").position.y < 0.6 then vy = 4 end
    \\    zigame.physics.set_velocity(self.id, { x = x * 3, y = vy, z = z * 3 })
    \\  end
    \\end
;

/// The same player, kept near where it started: from 6 m out it is pulled
/// back, by 10 m wholly, whatever is pressed (a crowded match stays a match,
/// rather than sixteen players wandering off into the dark — `Spec.homing`).
/// The pull grows smoothly: a hard turn at a line would turn a client's
/// predicted player a tick apart from the host's over a millimetre.
pub const homing_player_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.human = false
    \\  self.state.t = 0
    \\  local p = self:get("Transform").position
    \\  self.state.hx, self.state.hz = p.x, p.z
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local x, z = input.axis("Horizontal"), 0
    \\  if input.action("right") then x = x + 1 end
    \\  if input.action("left") then x = x - 1 end
    \\  if input.action("fire") then z = z - 1 end
    \\  if x ~= 0 or z ~= 0 or input.action("jump") then self.state.human = true end
    \\  self.state.t = self.state.t + dt
    \\  if not self.state.human then
    \\    x, z = math.cos(self.state.t) * 0.5, math.sin(self.state.t) * 0.5
    \\  end
    \\  local p = self:get("Transform").position
    \\  local dx, dz = p.x - self.state.hx, p.z - self.state.hz
    \\  local d2 = dx * dx + dz * dz
    \\  if d2 > 36 then
    \\    local d = math.sqrt(d2)
    \\    local k = math.min((d - 6) / 4, 1)
    \\    x, z = x * (1 - k) - dx / d * k, z * (1 - k) - dz / d * k
    \\  end
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then
    \\    local vy = v.y
    \\    if input.pressed("jump") and p.y < 0.6 then vy = 4 end
    \\    zigame.physics.set_velocity(self.id, { x = x * 3, y = vy, z = z * 3 })
    \\  end
    \\end
;

/// Player N as a `CharacterBody`: it walks and jumps by its own slot's actions,
/// asking for each next step with `move` and `jump`, as `PlayerController` does.
pub const walker_script =
    \\function on_start(self) self.slot = self:get("PlayerSlot").slot end
    \\function on_update(self, dt)
    \\  local keys = zigame.input.player(self.slot)
    \\  local x = (keys.action("right") and 1 or 0) - (keys.action("left") and 1 or 0)
    \\  zigame.physics.move(self.id, { x = x * 3, y = 0, z = keys.action("fire") and -3 or 0 })
    \\  if keys.pressed("jump") and zigame.physics.is_grounded(self.id) then zigame.physics.jump(self.id, 4) end
    \\end
;

/// A second in, the host drops a ball (a replicated entity made while
/// playing); two seconds later it takes it away again.
pub const dropper_script =
    \\function on_start(self)
    \\  self.state.t = 0
    \\end
    \\function on_update(self, dt)
    \\  self.state.t = self.state.t + dt
    \\  if self.state.t >= 1 and not self.state.ball then
    \\    local ball = zigame.world.spawn("Ball")
    \\    ball:add("Transform", { position = { x = 0, y = 3, z = 2 } })
    \\    ball:add("MeshRenderer", { mesh = "sphere", material = "gold" })
    \\    ball:add("RigidBody", { mass = 1 })
    \\    ball:add("Collider", { shape = "sphere", radius = 0.25 })
    \\    ball:add("Replicated", {})
    \\    self.state.ball = ball
    \\  end
    \\  if self.state.t >= 3 and self.state.ball and not self.state.gone then
    \\    zigame.world.destroy(self.state.ball)
    \\    self.state.gone = true
    \\  end
    \\end
;

pub const Created = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn deinit(self: *Created) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// One more file of the project.
    pub fn write(self: *const Created, path: []const u8, contents: []const u8) !void {
        return writeFile(self.root, path, contents);
    }
};

const body = "\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":2,\"friction\":0.4,\"restitution\":0.1,\"lock_rotation\":true},\"Collider\":{\"shape\":\"box\",\"size\":[0.4,0.4,0.4],\"layer\":\"players\"}";
const walker_body = "\"CharacterBody\":{\"height\":0.8,\"layer\":\"players\"}";
const crate = "\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":1,\"friction\":0.6,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}";

/// What `createWith` makes beyond the floor: the players, the crates, the
/// dropper, and a test's own entities and scripts.
pub const Spec = struct {
    /// Player bodies, slots 1 to `players` (One, Two, Three, then P4…).
    players: u8 = 3,
    /// 0: the players in a row 3 m apart; more: on a square grid this many
    /// metres apart, each with its crate beside it.
    grid: f32 = 0,
    /// Crates (with `grid`, one beside each player up to `players`).
    crates: u8 = 3,
    /// `Replicated.relevance` on the players and crates (0: always).
    relevance: f32 = 0,
    dropper: bool = true,
    /// The players are pulled back home past 6 m (`homing_player_script`).
    homing: bool = false,
    /// The players are `CharacterBody`s (`walker_script`).
    walkers: bool = false,
    /// Entities spawned after the rest, in order.
    extra: []const Extra = &.{},
    /// `{project-relative path, contents}` written before the scene is made.
    files: []const [2][]const u8 = &.{},
    /// `project.json`'s `net`, as JSON ("": none).
    net: []const u8 = "",
    /// Other keys of `project.json`, each with its value as JSON.
    manifest: []const [2][]const u8 = &.{},
};

/// A test's own entity: its name, its components as JSON, and the name of
/// an earlier extra to put it under ("" for none).
pub const Extra = struct {
    name: []const u8,
    json: []const u8,
    parent: []const u8 = "",
};

/// Make the project in a temp directory and save its default scene.
pub fn create() !Created {
    return createWith(.{});
}

/// The project with `spec`'s players, crates and extras.
pub fn createWith(spec: Spec) !Created {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "syncgame" });
    errdefer allocator.free(root);
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "syncgame", .{ .git = false });
        defer project.deinit();
        for (spec.manifest) |entry| try project.setManifestKey(allocator, entry[0], entry[1]);
    }
    // Players pass through each other (docs/NETWORKING.md -> "State sync":
    // another player's body is drawn in the past, so a bump is not predicted).
    try addToManifest(root, "\"collision\":{\"layers\":[\"default\",\"players\"],\"ignore\":[[\"players\",\"players\"]]},");
    if (spec.net.len > 0) {
        const net = try std.fmt.allocPrint(allocator, "\"net\":{s},", .{spec.net});
        defer allocator.free(net);
        try addToManifest(root, net);
    }
    try writeFile(root, "scripts/player.lua", if (spec.walkers) walker_script else if (spec.homing) homing_player_script else player_script);
    try writeFile(root, "scripts/dropper.lua", dropper_script);
    for (spec.files) |file| try writeFile(root, file[0], file[1]);
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    _ = try session.ops().spawn(.{ .name = "Floor", .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"ground\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}" });
    var replicated_buffer: [64]u8 = undefined;
    const replicated = if (spec.relevance > 0) try std.fmt.bufPrint(&replicated_buffer, "{{\"relevance\":{d}}}", .{spec.relevance}) else "{}";
    const columns: usize = std.math.sqrt(@as(usize, @max(spec.players, 1)) - 1) + 1;
    const player_names = [_][]const u8{ "One", "Two", "Three" };
    for (0..spec.players) |index| {
        var name_buffer: [16]u8 = undefined;
        const name = if (index < player_names.len) player_names[index] else try std.fmt.bufPrint(&name_buffer, "P{d}", .{index + 1});
        const at = place(spec, columns, index, 3, 0);
        var json: [640]u8 = undefined;
        const text = try std.fmt.bufPrint(&json, "{{\"Transform\":{{\"position\":[{d},0.4,{d}]}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"blue\"}},{s},\"PlayerSlot\":{{\"slot\":{d}}},\"Script\":{{\"path\":\"scripts/player.lua\"}},\"Replicated\":{s}}}", .{ at[0], at[1], if (spec.walkers) walker_body else body, index + 1, replicated });
        _ = try session.ops().spawn(.{ .name = name, .components_json = text });
    }
    const crate_names = [_][]const u8{ "CrateA", "CrateB", "CrateC" };
    for (0..spec.crates) |index| {
        var name_buffer: [16]u8 = undefined;
        const name = if (index < crate_names.len) crate_names[index] else try std.fmt.bufPrint(&name_buffer, "Crate{d}", .{index + 1});
        const at = place(spec, columns, index, 2, -1.5);
        var json: [640]u8 = undefined;
        const text = try std.fmt.bufPrint(&json, "{{\"Transform\":{{\"position\":[{d},0.3,{d}]}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"orange\"}},{s},\"Replicated\":{s}}}", .{ at[0], at[1], crate, replicated });
        _ = try session.ops().spawn(.{ .name = name, .components_json = text });
    }
    if (spec.dropper) _ = try session.ops().spawn(.{ .name = "Dropper", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/dropper.lua\"}}" });
    var made: [128]u32 = undefined;
    for (spec.extra, 0..) |extra, index| {
        var parent: ?u32 = null;
        for (spec.extra[0..index], made[0..index]) |earlier, entity| {
            if (extra.parent.len > 0 and std.mem.eql(u8, earlier.name, extra.parent)) parent = entity;
        }
        made[index] = try session.ops().spawn(.{ .name = extra.name, .components_json = extra.json, .parent = parent });
    }
    try session.ops().saveScene(session.project.defaultScenePath());
    return .{ .tmp = tmp, .root = root };
}

/// Where the `index`-th player or crate stands (x, z): in a row `step`
/// metres apart, or on `spec.grid`'s square (a crate 1.5 m in front of its
/// player).
fn place(spec: Spec, columns: usize, index: usize, step: i32, z: f32) [2]f32 {
    if (spec.grid > 0) {
        const column: f32 = @floatFromInt(index % columns);
        const row: f32 = @floatFromInt(index / columns);
        return .{ column * spec.grid, row * spec.grid + z };
    }
    return .{ @floatFromInt(@as(i32, @intCast(index)) * step - step), z };
}

/// How many entities of `session` are called `name`: a script tells a test of
/// something by an entity of that name.
pub fn countNamed(session: *const ops_mod.Session, name: []const u8) u32 {
    var count: u32 = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) count += 1;
    }
    return count;
}

fn addToManifest(root: []const u8, keys: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, "project.json" });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
    defer allocator.free(text);
    const brace = std.mem.indexOfScalar(u8, text, '{') orelse return error.TestUnexpectedResult;
    const with = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ text[0 .. brace + 1], keys, text[brace + 1 ..] });
    defer allocator.free(with);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = with });
}

fn writeFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}
