//! What the tests of navigation in a real `Session` share: a project of its own
//! in a scratch folder, and a level of boxes and people written as its scene.
const std = @import("std");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const walker_mod = @import("../nav/walker.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = world_mod.Entity;
const testing = std.testing;
const allocator = std.testing.allocator;

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    pub fn init(scene: []const u8, threads: u32) !Fixture {
        return initWith(scene, threads, "");
    }

    /// `manifest` replaces the project's own when it is not empty.
    pub fn initWith(scene: []const u8, threads: u32, manifest: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/scenes/main.json", .data = scene });
        if (manifest.len > 0) try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/project.json", .data = manifest });
        const session = try Session.open(allocator, testing.io, root);
        errdefer session.deinit();
        session.crowds.threads = threads;
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    pub fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn named(self: *Fixture, name: []const u8) Entity {
        return self.session.findEntityByName(name).?;
    }

    pub fn at(self: *Fixture, name: []const u8) [3]f32 {
        const position = self.session.world.getComponent(self.named(name), @import("../math/transform.zig").Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }

    pub fn walker(self: *Fixture, name: []const u8) *walker_mod.Walker {
        return self.session.nav.agents.walkerOf(self.named(name)).?;
    }

    /// Print where everybody is and what they are about.
    pub fn tell(self: *Fixture) void {
        for (self.session.nav.agents.walkers.items) |*own| {
            const name = self.session.world.getName(own.entity) orelse "";
            const place = own.place;
            std.debug.print("{s} is {s} ({s}) at {d:.2} {d:.2} {d:.2}, {d:.2} m left\n", .{ name, @tagName(own.state), @tagName(own.holdup), place[0], place[1], place[2], own.left });
        }
    }

    /// Tick until `name` has arrived, and answer the seconds it took.
    pub fn arrive(self: *Fixture, name: []const u8, most: f32) !f32 {
        var ticks: u32 = 0;
        const last: u32 = @intFromFloat(most * 60);
        while (ticks < last) : (ticks += 1) {
            self.session.tick(1.0 / 60.0);
            if (self.session.nav.agents.walkerOf(self.named(name))) |own| if (own.state == .arrived) return @as(f32, @floatFromInt(ticks)) / 60;
        }
        const own = self.walker(name);
        const place = self.at(name);
        std.debug.print("{s} is {s} ({s}) at {d:.2} {d:.2} {d:.2}, {d:.2} m left\n", .{ name, @tagName(own.state), @tagName(own.holdup), place[0], place[1], place[2], own.left });
        return error.NeverArrived;
    }
};

/// A scene of boxes and people, written as its file.
pub const Level = struct {
    text: std.Io.Writer.Allocating = .init(allocator),
    count: u32 = 0,

    pub fn begin(self: *Level, name: []const u8, place: [3]f32) !*std.Io.Writer {
        const writer = &self.text.writer;
        try writer.writeAll(if (self.count == 0) "{\"zigame_scene\":1,\"entities\":[\n" else "}},\n");
        try writer.print("{{\"id\":{d},\"name\":\"{s}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d},{d},{d}]}}", .{ self.count, name, place[0], place[1], place[2] });
        self.count += 1;
        return writer;
    }

    /// A box from corner to corner; `more` is written after its components.
    pub fn box(self: *Level, name: []const u8, low: [3]f32, high: [3]f32, motion: []const u8, more: []const u8) !void {
        const writer = try self.begin(name, .{ (low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2 });
        try writer.print(",\"RigidBody\":{{\"motion\":\"{s}\"}},\"Collider\":{{\"size\":[{d},{d},{d}]}}{s}", .{ motion, (high[0] - low[0]) / 2, (high[1] - low[1]) / 2, (high[2] - low[2]) / 2, more });
    }

    pub fn block(self: *Level, low: [3]f32, high: [3]f32) !void {
        try self.box("Block", low, high, "static", "");
    }

    /// Somebody with a body who stands at `place`; `told` are fields of its `NavAgent`.
    pub fn person(self: *Level, name: []const u8, place: [3]f32, told: []const u8) !void {
        const writer = try self.begin(name, .{ place[0], place[1] + 0.95, place[2] });
        try writer.print(",\"CharacterBody\":{{}},\"NavAgent\":{{{s}}}", .{told});
    }

    /// Open it, and leave it standing still.
    pub fn open(self: *Level, threads: u32) !Fixture {
        return self.openWith(threads, "");
    }

    /// `manifest` replaces the project's own when it is not empty.
    pub fn openWith(self: *Level, threads: u32, manifest: []const u8) !Fixture {
        try self.text.writer.writeAll("}}\n]}\n");
        defer self.text.deinit();
        return .initWith(self.text.written(), threads, manifest);
    }

    pub fn play(self: *Level, threads: u32) !Fixture {
        var fixture = try self.open(threads);
        errdefer fixture.deinit();
        try fixture.session.ops().setPlayState(.playing);
        return fixture;
    }
};

/// A `Terrain` on the height map that `writeHills` writes.
pub const hills = ",\"Terrain\":{\"size\":64,\"height\":8,\"heightmap\":\"assets/hills.r16\"}";

/// Waves of land 64 m a side, written as the height map `assets/hills.r16`.
pub fn writeHills(fixture: *Fixture) !void {
    const side = 65;
    var samples: [side * side * 2]u8 = undefined;
    for (0..side * side) |index| {
        const column: f32 = @floatFromInt(index % side);
        const row: f32 = @floatFromInt(index / side);
        std.mem.writeInt(u16, samples[index * 2 ..][0..2], @intFromFloat((0.5 + 0.15 * @sin(column * 0.3) * @cos(row * 0.25)) * 65535), .little);
    }
    try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/hills.r16", .data = &samples });
}
