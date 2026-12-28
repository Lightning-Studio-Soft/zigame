//! **Cells of the air that nobody sees** (docs/RENDERING.md → "Air that light shines through"; `air_seen.zig`): they
//! take one point of the sun's map, and no picture shows it. A window that spares them runs beside one that spares
//! none, and every picture of the one is the other's, byte for byte: whatever moved, came or went since the frame
//! before, and wherever the camera looked from then.
const std = @import("std");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const crowd = @import("../crowd/crowd.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const reads = @import("air_reads_render_tests.zig");
const shafts = @import("air_shafts_render_tests.zig");

const allocator = std.testing.allocator;
const Place = shafts.Place;
const Apart = shafts.Apart;

/// The hall with a wall across half of it, and light through gaps on both sides of that.
fn hall() !Place {
    var place = try Place.hall();
    errdefer place.deinit();
    _ = try place.box(.{ 11, 4, -2 }, .{ 10, 8, 0.3 });
    return place;
}

/// The same room twice: one window spares the cells nobody sees, the other none.
const Both = struct {
    spares: Place,
    whole: Place,
    /// The worst of all frames so far.
    worst: Apart = .{},
    same: u32 = 0,
    frames: u32 = 0,

    fn init(room: *const fn () anyerror!Place) !Both {
        var spares = try room();
        errdefer spares.deinit();
        var whole = try room();
        whole.renderer.air = .{ .air = .init(whole.device.device, whole.device.queue) };
        whole.renderer.air.?.air.spares = false;
        return .{ .spares = spares, .whole = whole };
    }

    fn deinit(self: *Both) void {
        self.spares.deinit();
        self.whole.deinit();
    }

    fn places(self: *Both) [2]*Place {
        return .{ &self.spares, &self.whole };
    }

    /// One more frame of both, held against each other.
    fn next(self: *Both) !void {
        for (self.places()) |place| try place.frame();
        const one = try self.spares.shown();
        defer allocator.free(one);
        const other = try self.whole.shown();
        defer allocator.free(other);
        self.frames += 1;
        self.same += @intFromBool(std.mem.eql(u8, one, other));
        self.worst = self.worst.with(.of(one, other));
    }

    /// Whether all of them were the same.
    fn held(self: *const Both, what: []const u8) bool {
        std.debug.print("{s}: {d} of {d} frames byte for byte; ", .{ what, self.same, self.frames });
        self.worst.print("cells spared against all of them");
        return self.same == self.frames;
    }
};

test "a wall that goes from one frame to the next shows no cell that was spared" {
    var both = try Both.init(hall);
    defer both.deinit();
    var walls: [2]Entity = undefined;
    for (both.places(), &walls) |place, *wall| wall.* = try place.box(.{ 8, 4, 1 }, .{ 15.9, 8, 0.2 });
    for (0..2) |_| try both.next();
    // Moved out of the hall, back again, and taken out of the world.
    for (both.places(), walls) |place, wall| place.move(wall, .{ 0, 200, 0 });
    for (0..2) |_| try both.next();
    for (both.places(), walls) |place, wall| place.move(wall, .{ 0, -200, 0 });
    for (0..2) |_| try both.next();
    for (both.places(), walls) |place, wall| place.world.destroyEntity(wall);
    for (0..2) |_| try both.next();
    try std.testing.expect(both.held("a wall that is gone"));
}

/// The hall with two rows of pillars before its far end.
fn rows() !Place {
    var place = try Place.hall();
    errdefer place.deinit();
    for (0..10) |index| {
        _ = try place.box(.{ 15.4 - 1.2 * @as(f32, @floatFromInt(index)), 4, 5 }, .{ 0.7, 8, 0.4 });
        _ = try place.box(.{ 15.7 - 1.35 * @as(f32, @floatFromInt(index)), 4, 2 }, .{ 0.8, 8, 0.4 });
    }
    return place;
}

const Eye = [2][3]f32;

/// Through a door of a metre at four metres a second and 60 frames: its frame goes by right beside the camera.
fn throughDoor(t: f32) Eye {
    const z = 6.4 - t * 4.0 / 60.0;
    return .{ .{ 8.45, 1.7, z }, .{ 6.2, 2.4, z - 12 } };
}

/// Round somebody between pillars, by 120 degrees a second at 60 frames.
fn round(t: f32) Eye {
    const angle = math.toRadians(21 + 2 * t);
    return .{ .{ 9.5 + 3.4 * @sin(angle), 1.9, 2.6 + 3.4 * @cos(angle) }, .{ 9.5, 1.5, 2.6 } };
}

/// Along the pillars at six metres a second and 30 frames, half a metre and a metre before them.
fn along(comptime near: f32) fn (f32) Eye {
    return struct {
        fn at(t: f32) Eye {
            const x = 12.9 - 0.2 * t;
            return .{ .{ x, 1.7, 5.6 + near }, .{ x - 3.5, 2.4, near - 6.5 } };
        }
    }.at;
}

/// Past two rows of pillars at four metres a second and 30 frames: the near ones part from the far ones, and what
/// stood behind both is seen between them.
fn pastTwoRows(t: f32) Eye {
    const x = 11.5 - 4.0 / 30.0 * t;
    return .{ .{ x, 1.7, 8 }, .{ x, 1.7, -10 } };
}

/// To the far end of the hall and half round, back, and round on the spot.
fn jumps(t: f32) Eye {
    const all = [_]Eye{
        .{ .{ 13, 2, 8 }, .{ 2, 3.4, -12 } }, .{ .{ 14, 1.5, -18 }, .{ 1, 3, 4 } },
        .{ .{ 10, 2, 0 }, .{ 11, 2, -2 } },   .{ .{ 10, 2, 0 }, .{ 0, 2.5, -5 } },
    };
    return all[@as(usize, @intFromFloat(t)) % all.len];
}

test "a camera that goes on, past an edge or anywhere, sees no cell that was spared" {
    const Way = struct { name: []const u8, eye: *const fn (f32) Eye, room: enum { door, pillars, rows } = .pillars, far_apart: bool = false, far: f32 = 400 };
    var held: u32 = 0;
    const ways = [_]Way{
        .{ .name = "through a door", .eye = throughDoor, .room = .door },
        .{ .name = "round somebody beside a pillar", .eye = round },
        .{ .name = "half a metre beside pillars", .eye = along(0.5) },
        .{ .name = "a metre beside pillars", .eye = along(1) },
        .{ .name = "past two rows of pillars", .eye = pastTwoRows, .room = .rows },
        .{ .name = "jumps", .eye = jumps },
        // A lens that draws a thing as large far away as near by.
        .{ .name = "from far above, without perspective", .eye = along(1), .far_apart = true },
        // The hall's end is cut away, and the fog before the sky there goes on for longer than the camera sees.
        .{ .name = "with a far plane nearer than the fog's end", .eye = along(1), .far = 14 },
    };
    for (ways) |way| {
        var both = try Both.init(if (way.room == .rows) rows else Place.hall);
        defer both.deinit();
        for (both.places()) |place| {
            if (way.far_apart) place.view.mode = .orthographic;
            place.view.far = way.far;
            switch (way.room) {
                .door => {
                    _ = try place.box(.{ 4.05, 4, 6 }, .{ 7.9, 8, 0.2 });
                    _ = try place.box(.{ 12.95, 4, 6 }, .{ 7.9, 8, 0.2 });
                    _ = try place.box(.{ 8.5, 5.1, 6 }, .{ 1.2, 6, 0.2 });
                },
                .pillars => for (0..6) |index| {
                    _ = try place.box(.{ 12.2 - 1.8 * @as(f32, @floatFromInt(index)), 4, 5.35 }, .{ 0.7, 8, 0.5 });
                },
                .rows => {},
            }
        }
        for (0..8) |frame| {
            const eye = way.eye(@floatFromInt(frame));
            for (both.places()) |place| place.look(eye[0], eye[1]);
            try both.next();
        }
        held += @intFromBool(both.held(way.name));
    }
    try std.testing.expectEqual(ways.len, held);
}

/// People of a crowd, 44 cm wide, that go by before the camera in a file.
const File = struct {
    crowds: crowd.Crowds,
    entity: Entity = undefined,

    const stands = [3]f32{ 9.5, 1.7, 6.5 };
    const looks_to = [3]f32{ 4, 2.3, -9 };

    fn init() File {
        var crowds = crowd.Crowds.init(allocator, std.testing.io);
        crowds.threads = 1;
        return .{ .crowds = crowds };
    }

    fn sim(self: *File) *crowd.Simulation {
        return &self.crowds.instanceOf(self.entity).?.sim;
    }

    /// `far` metres before the camera and `side` to the right.
    fn ahead(far: f32, side: f32) [2]f32 {
        const x = looks_to[0] - stands[0];
        const z = looks_to[2] - stands[2];
        const long = std.math.hypot(x, z);
        return .{ stands[0] + (x * far - z * side) / long, stands[2] + (z * far + x * side) / long };
    }

    /// They are `far` metres before the camera, and go to the right at `speed` metres a second, or to the left with -1
    /// for `side`.
    fn set(self: *File, place: *Place, far: f32, speed: f32, side: f32) !void {
        self.entity = try place.world.createNamedEntity("File");
        var settings = components.Crowd{ .capacity = 16, .region_size = 100, .speed = speed, .separation = 0, .radius = 0.22, .unit_height = 1.75 };
        @memcpy(settings.material[0 .. "black".len + 1], "black\x00");
        settings.material_len = "black".len;
        try place.world.setComponent(self.entity, Transform, Transform.ident.translate(math.vec3(stands[0], 0, stands[2])));
        try place.world.setComponent(self.entity, components.Crowd, settings);
        try self.crowds.sync(&place.world);
        for (0..6) |index| {
            const at = ahead(far, side * (1.3 * @as(f32, @floatFromInt(index)) - 3.9));
            try std.testing.expectEqual(1, self.sim().spawn(1, .{ at[0], 0, at[1] }, 0));
        }
        try std.testing.expect(self.crowds.setManualTarget(self.entity, ahead(far, side * 45)));
    }
};

/// Both look as the camera of a `File` does.
fn beforePeople(both: *Both) void {
    for (both.places()) |place| {
        place.look(File.stands, File.looks_to);
        place.view.fov_y = math.toRadians(50.0);
    }
}

test "people of two crowds that go by each other show no cell that was spared" {
    // How far each file is, how fast it goes, and the pictures of a second.
    const Way = struct { far: [2]f32, speed: [2]f32, rate: f32 };
    var held: u32 = 0;
    const ways = [_]Way{
        .{ .far = .{ 2, 3 }, .speed = .{ 1.5, 1.5 }, .rate = 30 },
        .{ .far = .{ 2.5, 4 }, .speed = .{ 4, 4 }, .rate = 30 },
        .{ .far = .{ 2.5, 4 }, .speed = .{ 1.5, 4 }, .rate = 60 },
        .{ .far = .{ 5, 8 }, .speed = .{ 1, 0.4 }, .rate = 60 },
    };
    for (ways) |way| {
        var both = try Both.init(Place.hall);
        defer both.deinit();
        beforePeople(&both);
        var files: [2][2]File = @splat(@splat(.init()));
        defer for (&files) |*pair| for (pair) |*file| file.crowds.deinit();
        for (both.places(), &files) |place, *pair| for (pair, way.far, way.speed, [_]f32{ 1, -1 }) |*file, far, speed, side| {
            try file.set(place, far, speed, side);
        };
        for (0..14) |_| {
            for (both.places(), &files) |place, *pair| for (pair) |*file| try file.crowds.tick(&place.world, 1 / way.rate);
            try both.next();
        }
        var name: [80]u8 = undefined;
        held += @intFromBool(both.held(try std.fmt.bufPrint(&name, "two files at {d} and {d} m, {d} and {d} m/s", .{ way.far[0], way.far[1], way.speed[0], way.speed[1] })));
    }
    try std.testing.expectEqual(ways.len, held);
}

test "what a spared cell showed is not remembered when a lamp reaches it" {
    // A cell near a lamp shows what the frame before kept as well. The camera goes on past two rows of pillars while
    // the lamp is switched on, and stands still from there.
    var both = try Both.init(rows);
    defer both.deinit();
    for (0..18) |frame| {
        const eye = pastTwoRows(@floatFromInt(@min(frame, 6)));
        for (both.places()) |place| {
            place.look(eye[0], eye[1]);
            if (frame != 4) continue;
            const lamp = try place.world.createNamedEntity("Lamp");
            try place.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(9, 3, -4)));
            try place.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 0.5, .range = 30, .cast_shadows = false });
        }
        try both.next();
        // Until the lamp is on, nothing is remembered.
        if (frame == 3) try std.testing.expectEqual(both.frames, both.same);
    }
    _ = both.held("a lamp goes on");
    try std.testing.expect(both.worst.worst < 2);
}

test "each of two views goes by what stands before it alone, and so does a picture by itself" {
    var both = try Both.init(hall);
    defer both.deinit();
    const eyes = [_][2][3]f32{ .{ .{ 13, 2, 8 }, .{ 2, 3.4, -12 } }, .{ .{ 4, 2, -4 }, .{ 12, 2, -14 } } };
    // By turns, as an editor with two pictures of a scene draws them, and a mirror before the picture it is in.
    for (0..6) |index| {
        for (both.places()) |place| {
            place.look(eyes[index % 2][0], eyes[index % 2][1]);
            place.renderer.air_view = @intCast(index % 2);
        }
        try both.next();
    }
    try std.testing.expect(both.held("two views by turns"));
    const one = try both.spares.picture(0);
    defer allocator.free(one);
    const other = try both.whole.picture(0);
    defer allocator.free(other);
    try std.testing.expectEqualSlices(u8, other, one);
    for (both.places()) |place| place.renderer.air_view = 0;
}

test "a cell that nobody sees reads no blocks, in a view's first frame as in any other" {
    const shader = try reads.countingShader();
    defer allocator.free(shader);
    var place = try hall();
    defer place.deinit();
    place.renderer.air = .{ .air = .init(place.device.device, place.device.queue) };
    const state = &place.renderer.air.?.air;
    state.light_shader = shader;
    var spared: [2][2]f64 = undefined;
    for (&spared) |*count| {
        try place.frame();
        count.* = try reads.readsOf(&place);
    }
    state.spares = false;
    try place.frame();
    const whole = try reads.readsOf(&place);
    std.debug.print("reads a cell: {d:.2} of the blocks and {d:.2} of the map, {d:.2} and {d:.2} in the first frame, and {d:.2} and {d:.2} with those that nobody sees\n", .{ spared[1][0], spared[1][1], spared[0][0], spared[0][1], whole[0], whole[1] });
    for (spared) |count| try std.testing.expect(count[0] < whole[0] * 0.7 and count[1] <= whole[1]);
    // In a frame that draws no hiders every cell asks: when nothing is to hide, and when nobody knows what is in view.
    state.spares = true;
    place.renderer.hiding.mode = .never;
    try place.frame();
    try std.testing.expectEqual(whole, try reads.readsOf(&place));
    place.renderer.hiding.mode = .auto;
    place.renderer.culling_enabled = false;
    try place.frame();
    try std.testing.expectEqual(whole, try reads.readsOf(&place));
    place.renderer.culling_enabled = true;
    try place.frame();
    try std.testing.expectEqual(spared[1], try reads.readsOf(&place));
}
