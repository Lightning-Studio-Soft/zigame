//! **The gate of falling characters, drawn** (`net/ragdoll_gate_fixture.zig`):
//! what the host sees over what a player on another machine sees, at the same
//! moments of the fall: shot in the shoulder, off the ledge, limp below it, up
//! again. Where they lie the two pictures are the same.
//! `ZIGAME_RAGDOLL_PNG_DIR=<folder>` writes the strip there to look at.
//! Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Driver = @import("../net/driver.zig").Driver;
const gate = @import("../net/ragdoll_gate_fixture.zig");
const Session = @import("../ops/ops.zig").Session;
const Film = @import("../physics/ragdoll_fixture.zig").Film;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const wide: u32 = 400;
const high: u32 = 260;

/// The pictures are taken in these ticks after a machine first sees the person
/// fall; the first one shows them standing before the shot.
const moments = [_]u64{ 8, 20, 40, 266, 305, 350, 400, 450 };
/// The one in which all three lie still, on that machine too: the strider's
/// tail comes to rest last, and is where the host has it 0.4 s after it is told.
const lying = 4;

const Camera = struct {
    device: *headless.HeadlessDevice,
    renderers: [2]world_renderer.WorldRenderer,
    films: [2]Film,
    fell_at: [2]?u64 = @splat(null),
    failed: ?anyerror = null,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Camera = @ptrCast(@alignCast(ctx));
        self.look(slot - 1, tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn look(self: *Camera, machine: usize, tick: u64, session: *Session) !void {
        const person = session.findEntityByName(gate.names[0]) orelse return error.NoSuchCharacter;
        const falls = session.world.getComponent(person, components.Ragdoll).?.state == .limp;
        if (self.fell_at[machine] == null and falls) self.fell_at[machine] = tick;
        const film = &self.films[machine];
        const taken = film.frames.items.len;
        const due = if (taken == 0) tick == 60 else if (self.fell_at[machine]) |fell| taken <= moments.len and tick == fell + moments[taken - 1] else false;
        if (!due) return;
        const target = math.vec3(-0.35, 0.8, 0.6);
        const view = world_renderer.EntityCamera.lookingAt(target + math.vec3(-2.4, 1.8, 6.1), target);
        const pixels = try headless.renderToPixels(allocator, &self.renderers[machine], self.device.instance, &session.world, view.camera(), wide, high, 0, null);
        errdefer allocator.free(pixels);
        try film.add(pixels, wide, high);
    }
};

/// The part of two pictures that is not the same, 0 to 1.
fn difference(one: []const u8, other: []const u8) f32 {
    var differs: u32 = 0;
    for (0..wide * high) |pixel| {
        var by: u32 = 0;
        for (one[pixel * 4 ..][0..3], other[pixel * 4 ..][0..3]) |here, there| by += @abs(@as(i32, here) - @as(i32, there));
        differs += @intFromBool(by > 40);
    }
    return @as(f32, @floatFromInt(differs)) / (wide * high);
}

test "ragdoll, the gate drawn: a player elsewhere sees the shot ones fall and lie where the host does" {
    const device = try headless.sharedDevice();
    var project = try gate.createProject();
    defer project.deinit();
    var camera = Camera{ .device = device, .renderers = undefined, .films = undefined };
    for (&camera.renderers, &camera.films) |*renderer, *film| {
        renderer.* = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        renderer.setAssetRoot(project.root);
        film.* = Film.init();
        film.wide = wide;
        film.high = high;
    }
    defer for (&camera.renderers, &camera.films) |*renderer, *film| {
        renderer.deinit();
        film.deinit();
    };
    var report = try gate.play(project.root, 600, .{ .ctx = &camera, .call = Camera.watch });
    defer report.deinit(allocator);
    if (camera.failed) |err| return err;
    const count = moments.len + 1;
    for (&camera.films) |*film| try std.testing.expectEqual(@as(usize, count), film.frames.items.len);
    const same = difference(camera.films[0].frames.items[lying], camera.films[1].frames.items[lying]);
    const fallen = difference(camera.films[0].frames.items[0], camera.films[0].frames.items[lying]);
    std.debug.print("\n[gate, drawn] lying, {d:.4} of the two machines' pictures is not the same; between standing and lying {d:.4}\n", .{ same, fallen });
    // The host's in the first row, the other player's under them.
    for (camera.films[1].frames.items) |pixels| try camera.films[0].frames.append(allocator, pixels);
    camera.films[1].frames.clearRetainingCapacity();
    try camera.films[0].keepRows("gate_two_machines", count);
    try expect(same < 0.002);
    try expect(fallen > 0.03);
}
