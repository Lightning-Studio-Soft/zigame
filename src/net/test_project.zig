//! **The physics-free two-player project the net tests run** (the gate,
//! `sim_harness_tests.zig`): the `empty` template plus one script that moves
//! each player's entity by its own slot's actions and keeps the state a
//! rollback must carry — a counter, a timer, a listener, `math.random` draws
//! — and a `Mover` turning on its own. Every template ships physics, and
//! rollback carries none in this phase, so the tests make their own game.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");

const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// Player N reads `zigame.input.player(N)`, moves on x by `Horizontal` and
/// jumps on `jump`; the state it keeps lands in the Transform so the digest
/// sees it.
pub const player_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.count = 0
    \\  self.state.fired = 0
    \\  self.state.hits = 0
    \\  self.state.vy = 0
    \\  zigame.every(0.25, function() self.state.fired = self.state.fired + 1 end)
    \\  zigame.on("hit", function(event) self.state.hits = self.state.hits + 1 end)
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local position = self:get("Transform").position
    \\  position.x = position.x + input.axis("Horizontal") * 3 * dt
    \\  if input.action("right") then position.x = position.x + 2 * dt end
    \\  if input.action("left") then position.x = position.x - 2 * dt end
    \\  if input.pressed("jump") and position.y <= 0 then self.state.vy = 5 end
    \\  if input.action("fire") and self.state.count % 10 == 0 then zigame.emit("hit") end
    \\  self.state.vy = self.state.vy - 9.8 * dt
    \\  position.y = math.max(0, position.y + self.state.vy * dt)
    \\  if position.y == 0 then self.state.vy = 0 end
    \\  self.state.count = self.state.count + 1
    \\  position.z = self.state.slot * 4 + math.random() * 0.01 + self.state.fired * 0.001 + self.state.hits * 0.1
    \\  self:set("Transform", { position = position })
    \\end
;

pub const Created = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn deinit(self: *Created) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Make the project in a temp directory: two player entities (slots 1 and
/// 2) and a spinning block, saved into the default scene.
pub fn create() !Created {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "netgame" });
    errdefer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "netgame", .{ .git = false });
    project.deinit();
    try writeFile(root, "scripts/player.lua", player_script);
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    _ = try session.ops().spawn(.{ .name = "One", .components_json = "{\"Transform\":{\"position\":[-2,0,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"},\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"}}" });
    _ = try session.ops().spawn(.{ .name = "Two", .components_json = "{\"Transform\":{\"position\":[2,0,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"red\"},\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/player.lua\"}}" });
    _ = try session.ops().spawn(.{ .name = "Block", .components_json = "{\"Transform\":{\"position\":[0,3,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"},\"Mover\":{\"mode\":\"rotate\",\"degrees_per_second\":45}}" });
    try session.ops().saveScene(session.project.defaultScenePath());
    return .{ .tmp = tmp, .root = root };
}

/// Give the project a lockstep tick rate (`project.json` → `net.tick_rate`).
pub fn setTickRate(created: *const Created, rate: u32) !void {
    const path = try std.fs.path.join(allocator, &.{ created.root, "project.json" });
    defer allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    var net: std.json.ObjectMap = .empty;
    try net.put(parsed.arena.allocator(), "tick_rate", .{ .integer = rate });
    try parsed.value.object.put(parsed.arena.allocator(), "net", .{ .object = net });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(parsed.value, .{ .whitespace = .indent_2 }, &out.writer);
    try writeFile(created.root, "project.json", out.written());
}

pub fn writeFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}
