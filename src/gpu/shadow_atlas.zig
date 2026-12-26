//! **Shadow maps for up to 64 lamps and spots at once** (docs/RENDERING.md →
//! "More lights with shadows"), without a GPU: which lights have maps, how large
//! each is, where in the atlas it lies, and whose are drawn in a frame.
//!
//! The atlas is the spots' array, sixteen pages of 1024². A page is cut into
//! squares of 1024 down to 64 texels, each at a whole number of its own size. A
//! light's maps are as large as the light is on the screen. When that changes
//! its maps of the new size are drawn beside the old ones, and the shader goes
//! from the one to the other over `fade_frames`.
//!
//! What a frame draws is held to `budget` texels. The lights that waited longest
//! come first; one that waits is looked up as it was drawn last. A light that
//! never was drawn doesn't wait.
const std = @import("std");
const math = @import("../math/vec.zig");
const constants = @import("constants.zig");
const culling = @import("culling.zig");
const shadow = @import("shadow_system.zig");
const shadow_keep = @import("shadow_keep.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const GpuLight = @import("../scene/light/light.zig").GpuLight;

const Mat = math.Mat;
const Vec = math.Vec;

/// The most lights with a shadow at once.
pub const most_lights = 64;
/// Lights the shader can look up: a light past these has no shadow.
pub const most_known = 1024;
pub const pages = 16;
pub const page_side: u32 = constants.SPOT_SHADOW_SIZE;
const least_side: u32 = 64;
/// How much more a light that has its maps counts, or two that matter alike would
/// take them from each other while the eye bobs.
const has_maps: f32 = 1.1;
/// Squares of the least size along a page.
const cells = page_side / least_side;
/// Texels drawn again in a frame, about three maps of the largest size.
pub const budget: u64 = 3 << 20;
/// Frames from one size of a light's maps to the next.
pub const fade_frames = 16;
/// Lights whose size may change in one frame.
const most_resized = 4;

/// Where a map lies.
pub const Place = struct {
    page: u8,
    x: u16,
    y: u16,
    side: u16,

    /// A part of the map in it, as a part of its page.
    pub fn within(self: Place, rect: shadow_keep.Rect) shadow_keep.Rect {
        return .{ .x0 = rect.x0 + self.x, .y0 = rect.y0 + self.y, .x1 = rect.x1 + self.x, .y1 = rect.y1 + self.y };
    }

    /// As the shader reads it: the corner in cells, the page, and the side in
    /// cells. 0 is no map.
    pub fn bits(self: Place) u32 {
        return (@as(u32, self.x) / least_side) | (@as(u32, self.y) / least_side) << 8 | @as(u32, self.page) << 16 | (@as(u32, self.side) / least_side) << 24;
    }
};

/// Which cells of the pages are taken.
pub const Pages = struct {
    taken: [pages][cells]u16 = @splat(@splat(0)),

    /// Pages up to the last one that holds a map.
    pub fn inUse(self: *const Pages) u32 {
        var count: u32 = pages;
        while (count > 0 and std.mem.allEqual(u16, &self.taken[count - 1], 0)) count -= 1;
        return count;
    }

    fn mask(x: u32, side: u32) u16 {
        const wide: u32 = side / least_side;
        return @intCast(((@as(u32, 1) << @intCast(wide)) - 1) << @intCast(x / least_side));
    }

    /// A free square, the first there is.
    pub fn take(self: *Pages, side: u32) ?Place {
        const wide = side / least_side;
        for (&self.taken, 0..) |*rows, page| {
            var y: u32 = 0;
            while (y < cells) : (y += wide) {
                var x: u32 = 0;
                next: while (x < cells) : (x += wide) {
                    const bits = mask(x * least_side, side);
                    for (rows[y..][0..wide]) |row| if (row & bits != 0) continue :next;
                    for (rows[y..][0..wide]) |*row| row.* |= bits;
                    return .{ .page = @intCast(page), .x = @intCast(x * least_side), .y = @intCast(y * least_side), .side = @intCast(side) };
                }
            }
        }
        return null;
    }

    pub fn give(self: *Pages, place: Place) void {
        const bits = mask(place.x, place.side);
        for (self.taken[place.page][place.y / least_side ..][0 .. place.side / least_side]) |*row| row.* &= ~bits;
    }
};

pub const Places = [6]?Place;

/// `Light` in `scene_uniforms.wgsl`'s `ShadowAtlas`, field for field.
pub const GpuEntry = extern struct {
    view_proj: [4][4]f32,
    /// Near, far, the tangent of half its angle, and its radius.
    lens: [4]f32,
    /// Its place when its maps were drawn, and how far the shader is from the
    /// maps before to those of now.
    position_blend: [4]f32,
    /// A row an axis: its map towards + and towards -, then the two before.
    maps: [3][4]u32,
};

pub const GpuAtlas = extern struct {
    /// `.x`: whether there is an atlas at all.
    head: [4]u32 = @splat(0),
    /// By a light's number in the frame, its entry and one, a byte each.
    owners: [most_known]u8 = @splat(0),
    entries: [most_lights]GpuEntry = undefined,
};

/// A light as a frame has it.
pub const Lamp = struct {
    entity: Entity,
    /// Its number among the frame's lights.
    number: u32,
    spot: bool,
    position: [3]f32,
    range: f32,
    radius: f32,
    lens: [4]f32,
    /// One of a spot, six of a lamp.
    matrices: [6]Mat,
    importance: f32,
    /// How large a map of it should be, before it is rounded.
    ideal: f32,

    pub fn faces(self: *const Lamp) usize {
        return if (self.spot) 1 else 6;
    }
};

/// One light's maps from frame to frame.
pub const Slot = struct {
    entity: Entity = 0,
    used: bool = false,
    spot: bool = false,
    side: u32 = 0,
    now: Places = @splat(null),
    before: Places = @splat(null),
    /// Frames since `now` took over from `before`.
    faded: u32 = 0,
    /// Its maps hold a picture.
    drawn: bool = false,
    waited: u32 = 0,
    /// The light as its maps were drawn, and as this frame has it.
    shown: Lamp = undefined,
    wanted: Lamp = undefined,
    maps: [6]shadow_keep.Map = @splat(.{}),
};

pub const Atlas = struct {
    slots: [most_lights]Slot = @splat(.{}),
    pages: Pages = .{},
    /// `WorldRenderer.cull_lights` and `.cull_volumes` of a frame with this many
    /// lights, and the rain's map. A frame has its own eight of each until the atlas takes them over.
    cull_lights: [1 + constants.MAX_SPOT_SHADOWS + constants.MAX_SHADOW_CASTING_LIGHTS + most_lights + 1]culling.ShadowLight = undefined,
    cull_volumes: [constants.MAX_SUN_CASCADES + constants.MAX_SPOT_SHADOWS + most_lights]culling.Frustum = undefined,

    /// Every map's picture is lost; the lights keep their places.
    pub fn forget(self: *Atlas) void {
        for (&self.slots) |*slot| {
            slot.drawn = false;
            for (&slot.maps) |*map| map.forget();
            self.free(&slot.before);
        }
    }

    pub fn free(self: *Atlas, places: *Places) void {
        for (places) |*known| if (known.*) |taken| {
            self.pages.give(taken);
            known.* = null;
        };
    }

    fn leave(self: *Atlas, slot: *Slot) void {
        self.free(&slot.now);
        self.free(&slot.before);
        slot.* = .{};
    }

    /// Give `lamps`, the most important first, their maps.
    pub fn choose(self: *Atlas, lamps: []const Lamp) void {
        const wanted = lamps[0..@min(lamps.len, most_lights)];
        var homes: [most_lights]?usize = @splat(null);
        for (&self.slots, 0..) |*slot, index| {
            if (!slot.used) continue;
            const lamp = for (wanted, 0..) |*lamp, number| {
                if (lamp.entity == slot.entity and lamp.spot == slot.spot) break number;
            } else {
                self.leave(slot);
                continue;
            };
            homes[lamp] = index;
        }
        for (wanted, 0..) |*lamp, number| {
            if (homes[number] != null) continue;
            for (&self.slots, 0..) |*slot, index| if (!slot.used) {
                slot.* = .{ .entity = lamp.entity, .used = true, .spot = lamp.spot };
                homes[number] = index;
                break;
            };
        }
        var sides: [most_lights]u32 = undefined;
        for (wanted, 0..) |*lamp, number| sides[number] = sideFor(lamp.ideal, self.slots[homes[number].?].side, lamp.spot);
        fit(wanted, sides[0..wanted.len]);
        var resized: u32 = 0;
        for (wanted, 0..) |*lamp, number| {
            const slot = &self.slots[homes[number].?];
            slot.wanted = lamp.*;
            if (slot.before[0] != null) {
                slot.faded += 1;
                if (slot.faded >= fade_frames) self.free(&slot.before);
            }
            if (slot.side == sides[number]) continue;
            // One size after another, and few lights at a time.
            if (slot.drawn and (slot.before[0] != null or resized >= most_resized)) continue;
            resized += @intFromBool(slot.drawn);
            self.resize(slot, sides[number]);
        }
    }

    /// New maps of `side` texels for `slot`, or of the next size there is room for.
    fn resize(self: *Atlas, slot: *Slot, side: u32) void {
        const faces: usize = if (slot.spot) 1 else 6;
        var size = side;
        while (true) {
            if (self.takeAll(size, faces)) |places| {
                if (slot.drawn) slot.before = slot.now else self.free(&slot.now);
                slot.now = places;
                slot.side = size;
                slot.faded = 0;
                slot.maps = @splat(.{});
                return;
            }
            // No room beside the old ones: it keeps those, or takes smaller ones.
            if (slot.side > 0) return;
            if (size == least_side) return;
            size /= 2;
        }
    }

    fn takeAll(self: *Atlas, side: u32, faces: usize) ?Places {
        var places: Places = @splat(null);
        for (places[0..faces]) |*known| known.* = self.pages.take(side) orelse {
            self.free(&places);
            return null;
        };
        return places;
    }

    /// The lights have other numbers than when `choose` was asked: a frame's own.
    /// One that is gone, or is another kind of light now, has none.
    pub fn renumber(self: *Atlas, lights: []const GpuLight, entities: []const Entity) void {
        for (&self.slots) |*slot| slot.wanted.number = most_known;
        for (lights, entities, 0..) |light, entity, index| {
            if (index >= most_known) return;
            if (!shadow.castsShadows(light)) continue;
            const kind: u32 = @intFromFloat(light.dir_w);
            const wanted = if (kind == @backingInt(shadow.LightKind.spot)) true else if (kind == @backingInt(shadow.LightKind.point)) false else continue;
            for (&self.slots) |*slot| if (slot.used and slot.entity == entity and slot.spot == wanted) {
                slot.wanted.number = @intCast(index);
                break;
            };
        }
    }

    /// What the shader reads of it.
    pub fn write(self: *const Atlas, out: *GpuAtlas) void {
        out.* = .{ .head = .{ 1, 0, 0, 0 } };
        for (&self.slots, &out.entries, 0..) |*slot, *entry, index| {
            entry.* = std.mem.zeroes(GpuEntry);
            if (!slot.used or !slot.drawn or slot.now[0] == null) continue;
            const lamp = &slot.shown;
            if (slot.wanted.number < most_known) out.owners[slot.wanted.number] = @intCast(index + 1);
            entry.view_proj = @bitCast(lamp.matrices[0]);
            entry.lens = lamp.lens;
            const blend: f32 = if (slot.before[0] == null) 1 else @as(f32, @floatFromInt(slot.faded + 1)) / (fade_frames + 1);
            entry.position_blend = .{ lamp.position[0], lamp.position[1], lamp.position[2], blend };
            for (slot.now, slot.before, 0..) |now, before, face| {
                const row = &entry.maps[face / 2];
                if (now) |known| row[face % 2] = known.bits();
                if (before) |known| row[2 + face % 2] = known.bits();
            }
        }
    }
};

/// The size nearest under `ideal`, or the one it has while that is near enough:
/// a light that hangs between two sizes stays with one.
pub fn sideFor(ideal: f32, has: u32, spot: bool) u32 {
    const most: u32 = if (spot) page_side else constants.POINT_SHADOW_SIZE;
    const held: f32 = @floatFromInt(has);
    if (has > 0 and ideal >= held * 0.8 and ideal < held * 2.5) return has;
    if (!(ideal > least_side)) return least_side;
    var side = least_side;
    while (side < most and @as(f32, @floatFromInt(side * 2)) <= ideal) side *= 2;
    return side;
}

/// Halve maps, the least important light's first, until three quarters of the
/// atlas hold them all: the rest is room to change sizes in.
fn fit(lamps: []const Lamp, sides: []u32) void {
    const room: u64 = @as(u64, pages) * page_side * page_side / 4 * 3;
    var total: u64 = 0;
    for (lamps, sides) |*lamp, side| total += @as(u64, side) * side * lamp.faces();
    while (total > room) {
        var halved = false;
        var index = lamps.len;
        while (index > 0 and total > room) {
            index -= 1;
            // The largest go first, or the last light would pay for all.
            const greatest = std.mem.max(u32, sides);
            if (sides[index] < greatest or sides[index] == least_side) continue;
            const area = @as(u64, sides[index]) * sides[index] * lamps[index].faces();
            sides[index] /= 2;
            total -= area / 4 * 3;
            halved = true;
        }
        if (!halved) return;
    }
}

/// The frame's lamps and spots that ask for a shadow, the most important first.
/// `scale` is how many pixels a metre is wide one metre from the eye, and under a
/// `flat` camera (an orthographic one) at any distance. Those that have their maps
/// in `atlas` count a little more (`has_maps`).
pub fn lampsOf(arena: std.mem.Allocator, lights: []const GpuLight, entities: []const Entity, camera: Vec, view: ?culling.Frustum, scale: f32, flat: bool, atlas: ?*const Atlas) ![]Lamp {
    var lamps: std.ArrayList(Lamp) = .empty;
    for (lights, entities, 0..) |light, entity, number| {
        if (number >= most_known or !shadow.castsShadows(light)) continue;
        const kind: u32 = @intFromFloat(light.dir_w);
        const spot = kind == @backingInt(shadow.LightKind.spot);
        if (!spot and kind != @backingInt(shadow.LightKind.point)) continue;
        const position = math.vec3(light.pos_x, light.pos_y, light.pos_z);
        const range = @max(light.pos_w, 0.2);
        const distance = math.length3(position - camera)[0];
        // A map is twice the range wide at its far end: so many pixels, as if the
        // light stood no nearer than its rim.
        var ideal = 2 * scale * range / @as(f32, if (flat) 1 else @max(distance, range * 0.5));
        var importance = shadow.shadowImportance(light, camera);
        // Out of the picture it lights nothing anybody sees.
        const box = culling.Box{ .min = .{ light.pos_x - range, light.pos_y - range, light.pos_z - range }, .max = .{ light.pos_x + range, light.pos_y + range, light.pos_z + range } };
        if (view) |frustum| if (!frustum.intersects(box)) {
            importance *= 1e-6;
            ideal *= 0.25;
        };
        var lamp = Lamp{
            .entity = entity,
            .number = @intCast(number),
            .spot = spot,
            .position = .{ light.pos_x, light.pos_y, light.pos_z },
            .range = range,
            .radius = 0,
            .lens = undefined,
            .matrices = undefined,
            .importance = if (std.math.isFinite(importance)) importance else 0,
            .ideal = if (std.math.isFinite(ideal)) ideal else 0,
        };
        if (spot) {
            const made = shadow.buildSpotShadow(position, math.vec3(light.dir_x, light.dir_y, light.dir_z), light.param_y, light.pos_w, least_side);
            const radius: f32 = if (std.math.isFinite(light.param_w)) std.math.clamp(light.param_w, 0, 10) else 0;
            lamp.lens = .{ made.near, made.far, made.tan_half_fov, radius };
            lamp.matrices[0] = made.view_proj;
        } else {
            lamp.lens = .{ constants.POINT_SHADOW_NEAR, range, 1, 0 };
            lamp.matrices = shadow.buildPointLightMatrices(position, light.pos_w);
        }
        try lamps.append(arena, lamp);
    }
    if (atlas) |known| for (&known.slots) |*slot| {
        if (!slot.used or !slot.drawn) continue;
        for (lamps.items) |*lamp| if (lamp.entity == slot.entity and lamp.spot == slot.spot) {
            lamp.importance *= has_maps;
            break;
        };
    };
    std.mem.sort(Lamp, lamps.items, {}, struct {
        fn before(_: void, left: Lamp, right: Lamp) bool {
            if (left.importance != right.importance) return left.importance > right.importance;
            return left.entity < right.entity;
        }
    }.before);
    return lamps.items;
}

test {
    _ = @import("shadow_atlas_tests.zig");
}
