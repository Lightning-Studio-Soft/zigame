//! The motion vectors held to an account kept beside them. Boxes start and stop,
//! come and go, hang on each other, change what their ids belong to; the world is
//! put back as it was, and somebody asks for pictures: any of it between two frames
//! of a window. A ray through a pixel says which box is there and where that very
//! spot of it was on the last frame, and the pixel's vector has to say the same: a
//! box that was not on that frame has none (docs/RENDERING.md → "Motion vectors").
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const velocity_tests = @import("velocity_render_tests.zig");
const support = @import("render_test_support.zig");
const fixtures = @import("../assets/fixtures.zig");
const Entity = @import("../ecs/world.zig").Entity;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const Vec = math.Vec;
const Mat = math.Mat;

const aspect = @as(f32, @floatFromInt(kept_tests.width)) / @as(f32, @floatFromInt(kept_tests.height));

const Thing = struct {
    /// Never given twice, whatever the world does with its ids.
    name: u32,
    entity: Entity,
    /// How it moves a frame, for `steps` more of them.
    step: Vec = @splat(0),
    steps: u8 = 0,
};

/// What happens between two frames.
const Event = enum {
    go,
    jump,
    make,
    destroy,
    /// One is gone, and another has its id before the next frame.
    replace,
    hide_or_show,
    see_through,
    hang_or_let_go,
    look_elsewhere,
    picture,
    /// The world is kept as it is, or put back as it was kept.
    roll_back,

    /// By how often.
    const all = [_]Event{ .go, .go, .go, .go, .jump, .make, .destroy, .replace, .replace, .hide_or_show, .see_through, .hang_or_let_go, .look_elsewhere, .picture, .roll_back, .roll_back };
};

/// A box as a ray from the eye finds it: the eye, the middle of the picture and
/// its right and upper edge, from the box's own side.
const Box = struct {
    name: u32,
    now: Mat,
    before: ?Mat,
    eye: Vec,
    ahead: Vec,
    right: Vec,
    up: Vec,

    fn isWhereItWas(self: *const Box) bool {
        return std.mem.eql(u8, std.mem.asBytes(&self.now), std.mem.asBytes(&(self.before orelse return false)));
    }
};

/// Where a ray meets a box: which one, on which face, and the spot of it.
const Hit = struct {
    box: usize,
    face: usize,
    spot: Vec,
    away: f32,

    fn isBeside(self: Hit, other: Hit) bool {
        return self.box == other.box and self.face == other.face;
    }
};

/// The first of `boxes` that a ray through `place` on the picture meets.
fn cast(boxes: []const Box, place: [2]f32) ?Hit {
    const across: Vec = @splat(place[0] * 2 - 1);
    const above: Vec = @splat(1 - place[1] * 2);
    var nearest: ?Hit = null;
    for (boxes, 0..) |*box, index| {
        const along = box.ahead + box.right * across + box.up * above;
        const lanes: [4]f32 = along;
        const eye: [4]f32 = box.eye;
        var enters: f32 = 0;
        var leaves: f32 = std.math.inf(f32);
        var face: usize = 0;
        for (eye[0..3], lanes[0..3], 0..) |from, way, axis| {
            const low = (-0.5 - from) / way;
            const high = (0.5 - from) / way;
            if (@min(low, high) > enters) {
                enters = @min(low, high);
                face = axis * 2 + @intFromBool(low < high);
            }
            leaves = @min(leaves, @max(low, high));
        }
        if (enters <= 0 or enters > leaves) continue;
        if (nearest) |hit| if (hit.away <= enters) continue;
        var spot = box.eye + along * @as(Vec, @splat(enters));
        spot[3] = 1;
        nearest = .{ .box = index, .face = face, .spot = spot, .away = enters };
    }
    return nearest;
}

/// What a pixel's vector is, by the ray through it.
const Verdict = enum {
    /// Another box or face shows in the pixel: which one it has is anybody's guess.
    unclear,
    /// It has none, and nothing there moved by itself.
    still,
    /// It has none, and the box was not on the last frame.
    new,
    /// It says where the spot was.
    followed,
    /// The box moved, and it has none.
    lost,
    /// The box was not on the last frame, or there is no box, and it has one.
    made_up,
    /// It says something else.
    wrong,

    fn isBad(self: Verdict) bool {
        return self == .lost or self == .made_up or self == .wrong;
    }
};

const Counts = std.EnumArray(Verdict, usize);

const Field = struct {
    pair: *kept_tests.Pair,
    random: std.Random,
    things: std.ArrayList(Thing) = .empty,
    names: u32 = 0,
    /// The ids handed out since the last frame.
    given: std.ArrayList(Entity) = .empty,
    /// Where the window's last frame had each thing, by its name, and its camera.
    last: std.AutoHashMapUnmanaged(u32, Mat) = .empty,
    last_camera: Mat = math.identity(),
    saved: ?WorldSnapshot = null,
    saved_things: std.ArrayList(Thing) = .empty,
    /// What happened to whom before which frame.
    events: std.ArrayList(struct { frame: usize, name: u32, event: Event }) = .empty,
    frame: usize = 0,
    told: usize = 0,

    fn init(way: kept_tests.Way, random: std.Random) !Field {
        var field = Field{ .pair = try kept_tests.Pair.create(way), .random = random };
        errdefer field.deinit();
        const pair = field.pair;
        const box = try fixtures.cubeGlb(allocator);
        defer allocator.free(box);
        try pair.write("assets/box.glb", box);
        pair.settings.resolution = .{};
        pair.view = .lookingAt(.{ 0, 2.5, 9, 1 }, .{ 0, 0.5, 0, 1 });
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try pair.world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        for (0..24) |_| try field.make();
        return field;
    }

    fn deinit(self: *Field) void {
        self.things.deinit(allocator);
        self.given.deinit(allocator);
        self.last.deinit(allocator);
        if (self.saved) |*saved| saved.deinit(allocator);
        self.saved_things.deinit(allocator);
        self.events.deinit(allocator);
        self.pair.destroy();
    }

    /// Between -`most` and `most`.
    fn within(self: *Field, most: f32) f32 {
        return (self.random.float(f32) * 2 - 1) * most;
    }

    fn somewhere(self: *Field) Vec {
        return .{ self.within(4.5), 1 + self.within(1.5), -1.5 + self.within(3.5), 0 };
    }

    fn make(self: *Field) !void {
        const turn = math.quatFromNormAxisAngle(math.normalize3(math.vec3(self.within(1), self.within(1), 1)), self.within(3));
        const entity = try self.pair.mesh(if (self.random.boolean()) "cube" else "assets/box.glb", if (self.random.boolean()) "blue" else "orange", .{
            .position = self.somewhere(),
            .rotation = turn,
            .scale = math.splat3(1 + self.within(0.4)),
        });
        self.names += 1;
        try self.things.append(allocator, .{ .name = self.names, .entity = entity });
        try self.given.append(allocator, entity);
    }

    fn happen(self: *Field, event: Event) !void {
        const world = &self.pair.world;
        const row = self.random.uintLessThan(usize, self.things.items.len);
        const thing = &self.things.items[row];
        const entity = thing.entity;
        try self.events.append(allocator, .{ .frame = self.frame + 1, .name = thing.name, .event = event });
        switch (event) {
            .go => {
                thing.step = .{ self.within(0.15), self.within(0.05), self.within(0.1), 0 };
                thing.steps = 1 + self.random.uintLessThan(u8, 5);
            },
            .jump => world.getComponentMut(entity, Transform).?.position = self.somewhere(),
            .make => if (self.things.items.len < 32) try self.make(),
            .destroy => if (self.things.items.len > 16) {
                world.destroyEntity(entity);
                _ = self.things.swapRemove(row);
            },
            .replace => {
                world.destroyEntity(entity);
                _ = self.things.swapRemove(row);
                try self.make();
                try std.testing.expectEqual(entity, self.things.items[self.things.items.len - 1].entity);
            },
            .hide_or_show => {
                const mesh = world.getComponentMut(entity, components.MeshRenderer).?;
                mesh.visible = !mesh.visible;
            },
            .see_through => if (world.getComponent(entity, components.MaterialComponent) != null)
                world.removeComponent(entity, components.MaterialComponent)
            else
                try world.setComponent(entity, components.MaterialComponent, .{ .alpha = 0.4 }),
            .hang_or_let_go => {
                const above = self.things.items[self.random.uintLessThan(usize, self.things.items.len)].entity;
                const holds = if (world.getChildren(entity)) |children| children.len > 0 else false;
                if (world.getParent(entity) != null) {
                    world.clearParent(entity);
                } else if (above != entity and !holds and world.getParent(above) == null) {
                    try world.setParent(entity, above);
                }
            },
            .look_elsewhere => self.pair.view = .lookingAt(.{ self.within(2), 2.5 + self.within(1), 9 + self.within(1), 1 }, .{ self.within(1), 0.5, 0, 1 }),
            .picture => {
                var from = self.pair.view;
                if (self.random.boolean()) from.forward = -from.forward;
                allocator.free(try headless.renderToPixelsWithSettings(allocator, self.pair.kept(), self.pair.device.instance, world, from.camera(), 96, 72, self.pair.time, null, self.pair.settings));
            },
            .roll_back => if (self.saved) |*saved| {
                try saved.restore(world);
                std.mem.swap(std.ArrayList(Thing), &self.things, &self.saved_things);
                // Back on an id that another one had meanwhile, it is a new one.
                for (self.things.items) |*back| if (std.mem.findScalar(Entity, self.given.items, back.entity) != null) {
                    self.names += 1;
                    back.name = self.names;
                };
                saved.deinit(allocator);
                self.saved = null;
            } else {
                self.saved = try WorldSnapshot.capture(allocator, world);
                self.saved_things.clearRetainingCapacity();
                try self.saved_things.appendSlice(allocator, self.things.items);
            },
        }
    }

    fn goOn(self: *Field) void {
        for (self.things.items) |*thing| {
            if (thing.steps == 0) continue;
            thing.steps -= 1;
            self.pair.world.getComponentMut(thing.entity, Transform).?.position += thing.step;
        }
    }

    fn placeOf(self: *const Field, entity: Entity) Mat {
        const world = &self.pair.world;
        const own = world.getComponent(entity, Transform).?.toMat4();
        return if (world.getParent(entity)) |above| math.mul(own, self.placeOf(above)) else own;
    }

    /// The window's next frame, held to a ray through every fourth pixel of it, other
    /// ones than the last.
    fn show(self: *Field, counts: *Counts) !void {
        const pair = self.pair;
        const renderer = pair.kept();
        self.frame += 1;
        pair.time += 1.0 / 60.0;
        try renderer.renderWithSettings(&pair.world, pair.view.camera(), &pair.targets[0], pair.time, pair.settings);
        const vectors = try velocity_tests.readVectors(renderer, pair.device);
        defer allocator.free(vectors);

        const ahead = math.normalize3(pair.view.forward);
        const right = math.normalize3(math.cross3(ahead, pair.view.up));
        const half = @tan(pair.view.fov_y / 2);
        var eye = pair.view.pos;
        eye[3] = 1;
        const camera = math.mul(pair.view.viewMatrix(), pair.view.projectionMatrix(aspect));
        var now: std.AutoHashMapUnmanaged(u32, Mat) = .empty;
        errdefer now.deinit(allocator);
        var boxes: std.ArrayList(Box) = .empty;
        defer boxes.deinit(allocator);
        for (self.things.items) |thing| {
            if (!pair.world.getComponent(thing.entity, components.MeshRenderer).?.visible) continue;
            const place = self.placeOf(thing.entity);
            try now.put(allocator, thing.name, place);
            // One sees through it to what is behind, and that is what has the vector.
            if (pair.world.getComponent(thing.entity, components.MaterialComponent) != null) continue;
            const inside = zm.inverse(place);
            try boxes.append(allocator, .{
                .name = thing.name,
                .now = place,
                .before = self.last.get(thing.name),
                .eye = math.mul(eye, inside),
                .ahead = math.mul(ahead, inside),
                .right = math.mul(right * @as(Vec, @splat(half * aspect)), inside),
                .up = math.mul(math.cross3(right, ahead) * @as(Vec, @splat(half)), inside),
            });
        }
        const wide = renderer.pipeline.width;
        const size = [2]f32{ @floatFromInt(wide), @floatFromInt(renderer.pipeline.height) };
        for (0..renderer.pipeline.height) |row| for (0..wide) |column| {
            if ((row * 2 + column + self.frame) % 4 != 0) continue;
            // A frame on which nothing moved draws no vectors at all.
            const vector = if (vectors.len > 0) vectors[row * wide + column] else [2]f32{ 1000, 1000 };
            const pixel = [2]f32{ @floatFromInt(column), @floatFromInt(row) };
            const verdict = self.judge(boxes.items, camera, pixel, size, vector);
            counts.getPtr(verdict).* += 1;
            if (verdict.isBad()) self.tell(boxes.items, pixel, size, vector, verdict);
        };
        self.last.deinit(allocator);
        self.last = now;
        self.last_camera = camera;
        self.given.clearRetainingCapacity();
    }

    fn judge(self: *const Field, boxes: []const Box, camera: Mat, pixel: [2]f32, size: [2]f32, vector: [2]f32) Verdict {
        const has_one = velocity_tests.isOwn(vector);
        const seen = cast(boxes, middleOf(pixel, size, .{ 0, 0 }));
        const box: ?*const Box = if (seen) |hit| &boxes[hit.box] else null;
        const before: ?Mat = if (box) |shown| shown.before else null;
        if (!has_one) {
            if (box == null or box.?.isWhereItWas()) return .still;
            if (before == null) return .new;
        }
        // Where the spots around it were: the frame's own shift is half a pixel at most.
        var low: [2]f32 = @splat(1000);
        var high: [2]f32 = @splat(-1000);
        for ([_][2]f32{ .{ -0.55, -0.55 }, .{ 0.55, -0.55 }, .{ -0.55, 0.55 }, .{ 0.55, 0.55 } }) |off| {
            const hit = cast(boxes, middleOf(pixel, size, off)) orelse {
                if (seen != null) return .unclear;
                continue;
            };
            if (seen == null or !hit.isBeside(seen.?)) return .unclear;
            const is = velocity_tests.onPicture(camera, math.mul(hit.spot, box.?.now));
            const was = velocity_tests.onPicture(self.last_camera, math.mul(hit.spot, before orelse continue));
            for (is, was, &low, &high) |here, there, *least, *most| {
                least.* = @min(least.*, here - there);
                most.* = @max(most.*, here - there);
            }
        }
        const verdict: Verdict = if (!has_one) .lost else if (before == null) .made_up else for (vector, low, high, size) |found, least, most, side| {
            // A twentieth of a pixel, and what a number of the format rounds off.
            const slack = 0.05 / side + @max(@abs(least), @abs(most)) / 900 + 1e-5;
            if (found < least - slack or found > most + slack) break .wrong;
        } else .followed;
        if (!verdict.isBad()) return verdict;
        // A corner may show between those rays.
        for (0..17) |down| for (0..17) |across| {
            const off = [2]f32{ (@as(f32, @floatFromInt(across)) / 16 - 0.5) * 1.1, (@as(f32, @floatFromInt(down)) / 16 - 0.5) * 1.1 };
            const hit = cast(boxes, middleOf(pixel, size, off));
            if ((hit == null) != (seen == null)) return .unclear;
            if (hit != null and !hit.?.isBeside(seen.?)) return .unclear;
        };
        return verdict;
    }

    fn middleOf(pixel: [2]f32, size: [2]f32, off: [2]f32) [2]f32 {
        return .{ (pixel[0] + 0.5 + off[0]) / size[0], (pixel[1] + 0.5 + off[1]) / size[1] };
    }

    /// The first few of them, with what happened to the box lately.
    fn tell(self: *Field, boxes: []const Box, pixel: [2]f32, size: [2]f32, vector: [2]f32, verdict: Verdict) void {
        self.told += 1;
        if (self.told > 6) return;
        const name = if (cast(boxes, middleOf(pixel, size, .{ 0, 0 }))) |hit| boxes[hit.box].name else 0;
        std.debug.print("\n[a ray through the pixels, {t}] frame {d}, pixel {d},{d}, box {d}: the vector {d:.4},{d:.4} is {t}", .{ self.pair.way, self.frame, pixel[0], pixel[1], name, vector[0], vector[1], verdict });
        for (self.events.items) |event| {
            if (event.frame + 3 < self.frame or (event.name != name and event.event != .roll_back and event.event != .picture)) continue;
            std.debug.print(", {t} before frame {d}", .{ event.event, event.frame });
        }
        std.debug.print("\n", .{});
    }
};

fn tellAll(way: kept_tests.Way, counts: *const Counts) void {
    std.debug.print("\n[a ray through the pixels, {t}]", .{way});
    for (std.enums.values(Verdict)) |verdict| std.debug.print(" {d} {t}", .{ counts.get(verdict), verdict });
    std.debug.print("\n", .{});
}

test "motion vectors say of every pixel where the box in it was, whatever happened since the last frame" {
    for (kept_tests.Way.layouts) |way| {
        var prng = std.Random.DefaultPrng.init(3);
        const random = prng.random();
        var field = try Field.init(way, random);
        defer field.deinit();
        var counts = Counts.initFill(0);
        for (0..80) |_| {
            for (0..random.uintAtMost(usize, 5)) |_| try field.happen(Event.all[random.uintLessThan(usize, Event.all.len)]);
            field.goOn();
            try field.show(&counts);
        }
        errdefer tellAll(way, &counts);
        if (support.printMode()) tellAll(way, &counts);
        try std.testing.expect(counts.get(.followed) > 2500 and counts.get(.new) > 800);
        // Where two boxes meet in the middle of a pixel, one can have the other's.
        try std.testing.expect((counts.get(.lost) + counts.get(.made_up) + counts.get(.wrong)) * 2000 <= counts.get(.followed) + counts.get(.new));
    }
}
