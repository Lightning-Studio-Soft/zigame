//! **The light that has bounced as a picture of its own** (docs/RENDERING.md → "Bounced light"),
//! smaller than the scene's (`Room.of`). To ask the light probes costs more than all else a pixel
//! does, so they are asked once for every texel, before the scene is drawn, and the lit shaders take
//! the light from the picture (`shaders/pbr.wgsl`, `probe_light_here`).
//! In the same submit as the scene, right before its main pass, but for the rays that find the light of what is
//! far away where they are too many for one (`far_parts.zig`):
//!
//! 1. **The depth** of all that is solid (`light_depth.zig`) and the way it faces, drawn once more
//!    without a surface.
//! 2. **The light** (`cs_probe_picture`): what the probes have for what each texel shows, and
//!    where and which way its surface is; and how much of it what is close by keeps away, which that
//!    depth says (`shaders/light_contact.wgsl`), for the probes stand a step apart.
//! 3. **Evenly along that surface** (`cs_probe_gather`, `cs_probe_show`), less that shade, and into
//!    the probes' texture, whose slot is the only one lit shaders have.
//! 4. **The light in the air before it** (`cs_probe_air`), in cells across the picture and away from
//!    the camera, for what isn't in that depth: glass and the like (`probe_in_air`). Only for a
//!    picture that shows something of the kind.
//! 5. **What toon surfaces ask** (`cs_probe_toon`): how much of each lamp's light gets round to them,
//!    for one pixel of sixteen and the nearest other surface beside it. Only for a picture that shows one.
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const blocking_io = @import("../util/blocking_io.zig");
const compute = @import("compute.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const far_parts = @import("far_parts.zig");
const forward = @import("forward_pipeline.zig");
const light_depth = @import("light_depth.zig");
const light_keep = @import("light_keep.zig");
const light_leaps = @import("light_leaps.zig");
const light_probes = @import("light_probes.zig");
const math = @import("../math/vec.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_contact = @import("shadow_contact.zig");
const together = @import("together.zig");
const trace_pass = @import("trace_pass.zig");

const EnvUniforms = env_uniforms.EnvUniforms;
const label = trace_pass.text;

/// The texels' format, which the probes' texture has as well.
pub const format = wgpu.WGPUTextureFormat_RGBA16Float;
/// What a texel tells the ones around it, two halves in each number (`ProbeTexel`).
const packed_format = wgpu.WGPUTextureFormat_RGBA32Uint;
/// What the probes say: that, the light in a narrow cone, and what another normal gets. The last two
/// have the same of what is thinner than a texel below their own.
const part_formats = [_]wgpu.WGPUTextureFormat{ packed_format, format, format };
const part_count = part_formats.len;
/// What one that asks had until then (`probe_made_had` in light_keep.wgsl).
const had_format = wgpu.WGPUTextureFormat_R32Uint;
const tests_format = wgpu.WGPUTextureFormat_RG32Uint;

pub const source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++
    @embedFile("../shaders/contact_view.wgsl") ++ @embedFile("../shaders/light_far_view.wgsl") ++ @embedFile("../shaders/light_faces.wgsl") ++ @embedFile("../shaders/light_contact.wgsl") ++ @embedFile("../shaders/light_movers.wgsl") ++ @embedFile("../shaders/light_picture.wgsl") ++ @embedFile("../shaders/light_keep.wgsl");

/// What finds the light of what is far away (light_far.wgsl): the probes' rays, and the scene they meet.
const far_source = light_probes.shader ++ @embedFile("../shaders/contact_view.wgsl") ++ @embedFile("../shaders/light_far_view.wgsl") ++ @embedFile("../shaders/light_far.wgsl");

/// The passes after the depth. `airs` runs first, and only for what has the light in the air. `keeps` gives each texel
/// what the picture before had for it, and puts the others on two lists: `asks` asks for most of them, and `few` for
/// those with something narrow and those that `asks` couldn't tell. There are as many as `groups` has counted.
pub const Step = enum {
    coarse,
    keeps,
    asks,
    groups,
    few,
    far_test,
    far_pick,
    far_groups,
    far,
    far_gather,
    far_again,
    far_show,
    gathers,
    shows,
    show_few,
    airs,
    /// `asks` and `few` for probes that stand a metre apart (`Asks.apart`).
    asks_apart,
    few_apart,
    /// What toon surfaces ask, for a picture that shows one.
    toons,

    /// Whether it is one of those for what is far away.
    fn isFar(self: Step) bool {
        return switch (self) {
            .far_test, .far_pick, .far_groups, .far, .far_gather, .far_again, .far_show => true,
            else => false,
        };
    }
};
const step_count = std.enums.values(Step).len;
/// So many of them are for what is far away: those that some drivers do without (`findsFar`).
pub const far_count = count: {
    var count = 0;
    for (std.enums.values(Step)) |step| count += @intFromBool(step.isFar());
    break :count count;
};

/// How many pixels of a picture one texel of its light is wide and high at least.
const finest_step = 2;
/// And of how many texels, across and down, there is one of what toon surfaces ask, which goes softly from place to place.
const toon_step = 2;
/// In a picture so large that the light leaves little room for that, it is one of so many pixels, across and down, at most.
const toon_widest = 64;

/// A list has room for so many texels: a pass over it starts 65535 groups in a row at most, of 64 texels each (`PROBE_FEW_GROUP`),
/// and what rays find the light for takes 128 MiB with a few more, the most that one binding holds.
pub const most_listed = 65_535 * 64;

/// Cells of the light in the air (`PROBE_AIR_CELLS`), four texels each, as they lie in a texture.
const air_steps = 32;
const air_sides = [2]u32{ 64 * 8, 36 * 4 * 4 };
/// How many metres away the nearest are.
const air_begins = 0.25;

/// Seconds until it is known whether something shelters a place far away, and until that has the light there is by now, and
/// where one has just leapt (light_leaps.zig), and where nothing changes. A small lamp panel is met by few rays, and what they find
/// has to last.
const far_seconds = 0.4;
const far_light_seconds = [3]f32{ 2.0, 0.4, 8.0 };
/// What a new picture counts for beside those before it, at least and at most.
const far_least = [2]f32{ 1.0 / 1024.0, 0.25 };
/// The rays of a texel at most and how often one looks around itself, in a window and in a still picture. That has nothing
/// before it but the time, and no other one after it: all of its texels look, not one of four.
const far_rays = [2]u32{ 8, far_parts.of_texel };
const far_looks = [2]u32{ 1, 8 };
/// How often a still picture sends them again, an even number: from one of the two textures into the other and back.
const far_again = 8;

/// `ProbeFarPart` in light_far_view.wgsl.
const FarPart = extern struct { which: u32, parts: u32, most: u32, in_steps: u32 = 0 };

/// `ProbeFarView` in light_far_view.wgsl.
const FarView = extern struct {
    before: shadow_contact.Frame,
    moved: [4]f32,
    now: [4]u32,
    ages: [4]f32,
    leaps: [light_leaps.most][4]f32,
    stirs: [light_leaps.most][4]f32,
};

/// Where the picture of the light is, below row `top` of the probes' texture.
pub const Room = struct {
    top: u32,
    width: u32,
    height: u32,
    step: u32,
    /// How many pixels wide and high a texel of what toon surfaces ask is; 0 where there is no room for them.
    toon: u32 = 0,

    /// For a picture `width` x `height`: `coarse` pixels to a side of a texel at 1920 x 1080, fewer
    /// in a smaller one, where a pixel shows more, and more in a larger one, but `coarsest` at most. It
    /// has to fit into a texture `longest` high and wide, and all of its texels on a list
    /// (`most_listed`): of the largest ones a texel may be of more.
    pub fn of(top: u32, width: u32, height: u32, coarse: u32, coarsest: u32, longest: u32) Room {
        const as_large = @sqrt(@as(f32, @floatFromInt(width)) * @as(f32, @floatFromInt(height)) / (1920 * 1080));
        const wanted: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(coarse)) * as_large));
        var room = Room{ .top = top, .width = width, .height = height, .step = @max(@min(wanted, coarsest), finest_step) };
        while (room.sides()[0] > longest or top + room.sides()[1] > longest or @as(u64, room.texels()[0]) * room.texels()[1] > most_listed) room.step += 1;
        // What toon surfaces ask gets by with the room that this leaves: no picture's light is coarser for it.
        room.toon = room.step * toon_step;
        while (room.toon <= toon_widest) : (room.toon += 1) {
            const both = room.sidesWithToon();
            if (both[0] <= longest and top + both[1] <= longest) return room;
        }
        room.toon = 0;
        return room;
    }

    /// What it takes with the light in the air, which is below it.
    pub fn sides(self: Room) [2]u32 {
        const own = self.parts();
        return .{ @max(own[0], air_sides[0]), own[1] + air_sides[1] };
    }

    /// What its parts take together, two beside each other and three below: the last two are of what
    /// is thinner than a texel.
    fn parts(self: Room) [2]u32 {
        const own = self.texels();
        return .{ own[0] * 2, own[1] * 3 };
    }

    /// How large the picture is.
    pub fn texels(self: Room) [2]u32 {
        return .{ std.math.divCeil(u32, self.width, self.step) catch unreachable, std.math.divCeil(u32, self.height, self.step) catch unreachable };
    }

    /// Where the light in the air is for the shaders (`EnvUniforms.probe_air`), as far away as
    /// `farthest` metres; or with `between`, where all rays go one way, from and to there.
    pub fn airTold(self: Room, farthest: f32, between: ?[2]f32) [4]f32 {
        const row: f32 = @floatFromInt(self.airTop());
        const steps: f32 = air_steps - 1;
        if (between) |ends| return .{ row, ends[0], (ends[1] - ends[0]) / steps, 1 };
        return .{ row, air_begins, @log2(farthest / air_begins) / steps, 0 };
    }

    fn airTop(self: Room) u32 {
        return self.top + self.parts()[1];
    }

    /// `sides`, with what toon surfaces ask (`cs_probe_toon`) below the light in the air.
    pub fn sidesWithToon(self: Room) [2]u32 {
        const own = self.sides();
        const toon = self.toonSides();
        return .{ @max(own[0], toon[0]), own[1] + toon[1] };
    }

    /// Its four parts beside each other, as wide together as the two parts of the picture above, and below them those of the second surfaces.
    fn toonSides(self: Room) [2]u32 {
        const one = self.toonTexels();
        return .{ one[0] * 4, one[1] * 2 };
    }

    fn toonTexels(self: Room) [2]u32 {
        if (self.toon == 0) return .{ 0, 0 };
        return .{ std.math.divCeil(u32, self.width, self.toon) catch unreachable, std.math.divCeil(u32, self.height, self.toon) catch unreachable };
    }

    fn toonTop(self: Room) u32 {
        return self.top + self.sides()[1];
    }

    /// Where that is for the shaders (`EnvUniforms.probe_toon`): the row, 0 for none, and how many pixels a texel is of.
    pub fn toonTold(self: Room) [2]f32 {
        if (self.toon == 0) return .{ 0, 0 };
        return .{ @floatFromInt(self.toonTop()), @floatFromInt(self.toon) };
    }

    /// The same for the shaders (`EnvUniforms.probe_picture`).
    pub fn told(self: Room) [4]f32 {
        return .{ @floatFromInt(self.top), @floatFromInt(self.width), @floatFromInt(self.height), @floatFromInt(self.step) };
    }
};

/// How large the texture with the four coarser depths is (`probe_coarse_texel` in light_contact.wgsl).
fn coarseSides(width: u32, height: u32) [2]u32 {
    const first = [2]u32{ (width + 1) / 2, (height + 1) / 2 };
    const second = [2]u32{ (first[0] + 1) / 2, (first[1] + 1) / 2 };
    const third = (second[0] + 1) / 2;
    return .{ @max(first[0], second[0] + third + (third + 1) / 2), first[1] + second[1] };
}

/// How many texels are on a list from its beginning, and how many from its end (`ProbeFew`).
const few_counts = 2;

/// And with those that the last pass has left, and those that asked plainly (`LightPicture.counted`).
pub const counted_bytes = (few_counts + 2) * @sizeOf(u32);

/// What the list of a picture's texels takes: how many are on it, and room for both surfaces of all of them.
pub fn fewBytes(room: Room) u64 {
    const sides = room.texels();
    return @sizeOf(u32) * (few_counts + 2 * @as(u64, sides[0]) * sides[1]);
}

/// And the list of those that ask plainly.
fn asksBytes(room: Room) u64 {
    const sides = room.texels();
    return @sizeOf(u32) * (few_counts + @as(u64, sides[0]) * sides[1]);
}

/// Those of a pass, and after them those of one part of the rays.
const part_groups = 3 * @sizeOf(u32);
const group_bytes = 2 * part_groups;

/// The list of the texels that rays find the light for (`ProbeFar`). Where only every other one asks, those that wait
/// aren't on it, and few between them are.
pub fn farBytes(room: Room, every_other: bool) u64 {
    return @sizeOf(u32) * (4 + 8 * farPlaces(room, every_other));
}

/// What a texel's rays have found so far.
const sum_bytes = 4 * @sizeOf(f32);

/// How many of them there is room for.
pub fn farPlaces(room: Room, every_other: bool) u64 {
    const sides = room.texels();
    const all = @as(u64, sides[0]) * sides[1];
    return if (every_other) all * 3 / 4 + 1 else all;
}

/// How many of those rays there are for a picture: in a film and in a window, and in one that stands alone.
pub fn farRays(shape: light_probes.Shape) [2]u32 {
    return .{ 16_384, shape.groups * 2048 };
}

/// The most rays that a pass of a still picture sends out, whose texels have `budget` for all of them (`cs_probe_far_groups`): no
/// more, as long as each has one, and fewer where so few texels can't send as many.
pub fn mostFarRays(room: Room, every_other: bool, budget: u32) u64 {
    const places = farPlaces(room, every_other);
    return @max(places, @min(places * far_rays[1], budget));
}

/// How many texels ask, in a row and below each other.
fn asking(room: Room, every_other: bool) [2]u32 {
    const sides = room.texels();
    return .{ if (every_other) (sides[0] + 1) / 2 else sides[0], sides[1] };
}

fn createGroups(device: wgpu.WGPUDevice) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = label("light_picture_groups"), .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Indirect, .size = group_bytes });
}

/// How the texels of a picture ask the probes for their light.
pub const Asks = struct {
    /// Only every other one does, and those between them have the light of the four beside them.
    every_other: bool = false,
    /// On how many ways one looks around itself that has nobody to share with.
    ways: u32 = 8,
    /// The probes stand so far apart that a place under a window's sill asks a little more (`PROBE_APART`).
    apart: bool = false,
};

/// What a frame's picture is made from.
pub const Now = struct {
    view: shadow_contact.ContactPass.View,
    view_proj: math.Mat,
    /// The main pass's.
    draws: []const forward.DrawCommand,
    /// The probes' texture, with room for the picture.
    probes: Texture,
    /// Something is drawn that isn't in the picture, and has the light in the air.
    air: bool,
    /// There is room for what toon surfaces ask, and the picture before this one showed one.
    toon: bool,
    /// How far around it a surface is closed in by what is near, in metres.
    reach: f32,
    room: Room,
    asks: Asks,
    /// The scene that rays meet, as the probes' have it, and the sky behind it.
    rays: wgpu.WGPUBindGroup,
    sky: @import("path_tracer.zig").Sky,
    /// How many of them there are for what is far away, in a film and in a still picture.
    far_rays: [2]u32,
    /// It is the next picture of a window, one that knows of none before it, and one there is time for (`Use`).
    window: bool,
    still: bool,
    waits: bool,
    /// It is one of the drawings of a photo, which go on from each other and from no other picture.
    photo: bool = false,
    /// What the light is of: that of another one is not this one's.
    of: u64,
    /// How far the world's origin has come, and the scene's seconds.
    origin: [3]f64,
    seconds: f32,
    /// Where one of the lights has just become another one, and how far from there (light_leaps.zig).
    leaps: [light_leaps.most][4]f32,
    /// And where light changes bit by bit.
    stirs: [light_leaps.most][4]f32,
    /// What it takes over from the picture before.
    memory: light_keep.Memory = .{},
    /// A reflection probe's faces have textures of their own, or the camera's would change their
    /// size with each of them.
    captured: bool,
};

pub const Texture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
};

/// What a picture is made in; null while the frames have no use for it.
pub const Held = struct {
    room: ?Room = null,
    every_other: bool = false,
    depth: ?Texture = null,
    /// The way each of its pixels faces (`light_depth.faces_format`).
    faces: ?Texture = null,
    /// That depth coarser and coarser, for the shade.
    coarse: ?Texture = null,
    /// What the probes say, and the light of the places around each texel.
    parts: ?[part_count]Texture = null,
    /// What they said in the picture before, and how that one was seen.
    parts_before: ?[part_count]Texture = null,
    /// What those that asked had until then, in this picture and in the one before.
    had: ?[2]Texture = null,
    /// Those are as large as `parts`.
    keeps: bool = false,
    before: ?light_keep.Before = null,
    gathered: ?Texture = null,
    air: ?Texture = null,
    /// What toon surfaces ask.
    toon: ?Texture = null,
    /// The texels with something narrow (`ProbeFew`), and for how many groups of them there is work.
    few: ?wgpu.WGPUBuffer = null,
    few_groups: ?wgpu.WGPUBuffer = null,
    /// The same of those that ask plainly.
    asks: ?wgpu.WGPUBuffer = null,
    asks_groups: ?wgpu.WGPUBuffer = null,
    /// The texels that rays find the light for, the same for those, what a few of them have looked for and what they found.
    far: ?wgpu.WGPUBuffer = null,
    far_groups: ?wgpu.WGPUBuffer = null,
    /// What those rays have found so far, of a picture there is time for.
    far_sums: ?wgpu.WGPUBuffer = null,

    /// The window's, that of a reflection probe's faces, and that of a photo.
    fn whose(photo: bool, captured: bool) usize {
        return if (captured) 1 else if (photo) 2 else 0;
    }

    fn letGo(self: *Held) void {
        for ([_]?wgpu.WGPUBuffer{ self.few, self.few_groups, self.asks, self.asks_groups, self.far, self.far_groups, self.far_sums }) |held| trace_pass.dropBuffer(held);
        for ([_]?Texture{ self.depth, self.faces, self.coarse }) |kept| if (kept) |held| trace_pass.dropTexture(held.texture, held.view);
        for ([_]?[part_count]Texture{ self.parts, self.parts_before }) |both| if (both) |parts| for (parts) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.had) |both| for (both) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.gathered) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.air) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.toon) |held| trace_pass.dropTexture(held.texture, held.view);
        self.* = .{};
    }
};

/// What is known of the light of what is far away, from one picture to the next: how far its places are known, and the
/// light there.
pub const Known = struct {
    /// Of now and of the picture before, `turn` being the one of now.
    kept: [2]?Kept = .{ null, null },
    turn: u1 = 0,
    /// `FarView`, and the same for the rays that a picture alone sends again.
    view: ?wgpu.WGPUBuffer = null,
    view_again: ?wgpu.WGPUBuffer = null,
    pictures: u32 = 0,
    /// This picture has none before it, and there is time to send more rays.
    alone: bool = false,
    before: ?Before = null,
    idle: u32 = 0,

    /// Each as large as its own picture asked: one of another size still knows its places.
    /// `made` is what its rays have found, for those around each of them.
    const Kept = struct { sides: [2]u32, known: Texture, lit: Texture, tests: Texture, made: Texture };

    const Before = struct {
        frame: shadow_contact.Frame,
        eye: [3]f32,
        of: u64,
        origin: [3]f64,
        seconds: f32,
    };

    /// So many pictures after its last one it goes.
    const idle_pictures = 300;

    fn whose(now: *const Now) usize {
        if (now.captured) return 2;
        if (now.photo) return 4;
        if (now.window) return 0;
        // A film goes on after a still that is drawn between two of its pictures.
        return if (now.waits and !now.still) 3 else 1;
    }

    /// Whether this picture follows on the one before.
    fn follows(self: *const Known, now: *const Now) bool {
        const before = &(self.before orelse return false);
        return !now.still and !now.captured and before.of == now.of;
    }

    /// How this picture finds the light of what is far away, seen as `frame` says, and what the next one has of it.
    fn next(self: *Known, now: *const Now, frame: *const shadow_contact.Frame) FarView {
        const eye: [3]f32 = frame.rays.eye[0..3].*;
        if (!self.follows(now)) self.before = null;
        // The same picture is the same every time, whatever was drawn before it.
        if (self.before == null) self.pictures = 0;
        self.alone = now.waits and !now.captured and self.before == null;
        const kind = @intFromBool(self.alone);
        var view = FarView{ .before = frame.*, .moved = .{ 0, 0, 0, 1 }, .ages = .{ 1, 1, 1, @floatFromInt(@max(now.memory.pictures, 1)) }, .leaps = @splat(@splat(0)), .stirs = @splat(@splat(0)), .now = .{ self.pictures, far_rays[kind], far_looks[kind], now.far_rays[kind] } };
        if (self.before) |*before| {
            view.before = before.frame;
            for (view.moved[0..3], eye, before.eye, now.origin, before.origin) |*metres, here, there, origin, was| metres.* = @floatCast(@as(f64, here) - there + origin - was);
            // While the scene's time stands, a picture is a sixtieth of a second.
            const between = @abs(now.seconds - before.seconds);
            const passed = if (between == 0) 1.0 / 60.0 else between;
            view.moved[3] = std.math.clamp(passed / far_seconds, far_least[0], far_least[1]);
            for (view.ages[0..3], far_light_seconds) |*share, seconds| share.* = std.math.clamp(passed / seconds, far_least[0], far_least[1]);
            for ([_]*[light_leaps.most][4]f32{ &view.leaps, &view.stirs }, [_]*const [light_leaps.most][4]f32{ &now.leaps, &now.stirs }) |all, places| {
                for (all, places) |*seen, leap| {
                    for (seen[0..3], leap[0..3], eye) |*metres, at, here| metres.* = at - here;
                    seen[3] = leap[3];
                }
            }
        }
        self.before = .{ .frame = frame.*, .eye = eye, .of = now.of, .origin = now.origin, .seconds = now.seconds };
        self.pictures +%= 1;
        self.turn +%= 1;
        return view;
    }

    fn letGo(self: *Known) void {
        for ([_]?wgpu.WGPUBuffer{ self.view, self.view_again }) |held| trace_pass.dropBuffer(held);
        for (&self.kept) |*kept| letGoOf(kept);
        self.* = .{};
    }

    fn letGoOf(kept: *?Kept) void {
        if (kept.*) |held| for ([_]Texture{ held.known, held.lit, held.tests, held.made }) |one| trace_pass.dropTexture(one.texture, one.view);
        kept.* = null;
    }
};

/// Whether rays find the light of what is far away on `adapter`. Windows' software driver runs the pass that sends
/// them out wrongly and may never come to its end (docs/RENDERING.md → "Traps"): there it has what the probes have.
pub fn findsFar(adapter: adapter_class.Adapter) bool {
    return !adapter.isWindowsSoftware();
}

var said = std.atomic.Value(bool).init(false);

/// The same for the adapter that this process draws on, and a line in the log, once, where they don't.
fn findsFarHere() bool {
    if (findsFar(adapter_class.current())) return true;
    if (!said.swap(true, .monotonic)) std.log.warn("Windows draws in software here, without a graphics card's driver: the light of what is far away is less exact", .{});
    return false;
}

pub const LightPicture = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// (`findsFar`)
    finds_far: bool,
    /// The camera and the picture (`ContactFrame`).
    camera: wgpu.WGPUBuffer,
    /// Which part of a pass's rays goes out (`FarPart`).
    far_part: wgpu.WGPUBuffer,
    /// In place of `Held.far_sums` where every texel sends its rays in one go.
    far_nothing: wgpu.WGPUBuffer,
    /// The parts of every pass, whatever they take; 0: as `far_parts` has it.
    far_parts_always: u32 = 0,
    /// How much of a pass's rays any one submission of the last picture had at most: two are those of two whole passes.
    far_at_once: f32 = 0,
    /// The same of what is recorded and not submitted yet.
    far_waiting: f32 = 0,
    /// And of the picture before (`light_keep.View`).
    keep_view: wgpu.WGPUBuffer,
    drawer: light_depth.LightDepth,
    /// Group 0 of the pass that asks the probes, and of those after it, and group 1 of each.
    probes_layout: wgpu.WGPUBindGroupLayout,
    told_layout: wgpu.WGPUBindGroupLayout,
    keeps_layout: wgpu.WGPUBindGroupLayout,
    asks_layout: wgpu.WGPUBindGroupLayout,
    groups_layout: wgpu.WGPUBindGroupLayout,
    few_layout: wgpu.WGPUBindGroupLayout,
    gathers_layout: wgpu.WGPUBindGroupLayout,
    shows_layout: wgpu.WGPUBindGroupLayout,
    show_few_layout: wgpu.WGPUBindGroupLayout,
    airs_layout: wgpu.WGPUBindGroupLayout,
    toons_layout: wgpu.WGPUBindGroupLayout,
    coarse_layout: wgpu.WGPUBindGroupLayout,
    sky_layout: wgpu.WGPUBindGroupLayout,
    far_test_layout: wgpu.WGPUBindGroupLayout,
    far_pick_layout: wgpu.WGPUBindGroupLayout,
    far_groups_layout: wgpu.WGPUBindGroupLayout,
    far_layout: wgpu.WGPUBindGroupLayout,
    far_gather_layout: wgpu.WGPUBindGroupLayout,
    far_show_layout: wgpu.WGPUBindGroupLayout,
    /// Of the scene that rays meet (`trace_scene.TraceScene.layout`).
    rays_layout: wgpu.WGPUBindGroupLayout,
    /// Null until `ensure`.
    pipelines: std.EnumArray(Step, ?wgpu.WGPUComputePipeline) = .initFill(null),
    /// The camera's, and that of a reflection probe's faces (`Now.captured`).
    held: [3]Held = @splat(.{}),
    /// What is known of what is far away: by the window's pictures, by a still's, by a reflection probe's faces, by a film's, and
    /// by a photo's. One that is drawn in between leaves those of the others as they are.
    known: [5]Known = @splat(.{}),
    /// Which of them the last picture was of.
    whose: usize = 0,
    now: ?Now = null,
    /// How this frame's picture is seen.
    frame: shadow_contact.Frame = undefined,
    /// For a test, `counted_bytes` large: how many a pass has left for the next one. After the asking those that have
    /// nobody to share with, and those that ask on (`few_counts`), then the last pass's, and those that asked plainly.
    counted: ?wgpu.WGPUBuffer = null,

    pub fn init(pipeline: *const forward.ForwardPipeline, rays_layout: wgpu.WGPUBindGroupLayout) LightPicture {
        const device = pipeline.device;
        const flat = wgpu.WGPUTextureViewDimension_2D;
        const probes_layout = trace_pass.bindGroupLayout(device, "light_picture_probes", &.{
            compute.uniformBufferEntry(8),
            trace_pass.textureEntry(11, flat, wgpu.WGPUTextureSampleType_Float),
            trace_pass.samplerEntry(12),
        });
        const told_layout = trace_pass.bindGroupLayout(device, "light_picture_told", &.{compute.uniformBufferEntry(8)});
        const keep_view = compute.uniformBufferEntry(41);
        var keeps: [15 + part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        var asks: [8 + part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        asks[0..4].* = .{
            trace_pass.textureEntry(0, flat, wgpu.WGPUTextureSampleType_Depth),
            compute.uniformBufferEntry(1),
            trace_pass.textureEntry(2, flat, wgpu.WGPUTextureSampleType_Uint),
            trace_pass.textureEntry(3, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
        };
        const camera = compute.uniformBufferEntry(1);
        var reads: [part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        for (asks[4..][0..part_count], &reads, part_formats, 0..) |*made, *read, own, part| {
            made.* = trace_pass.storageTextureEntry(@intCast(4 + part), flat, own);
            read.* = trace_pass.textureEntry(@intCast(8 + part), flat, if (own == packed_format) wgpu.WGPUTextureSampleType_Uint else wgpu.WGPUTextureSampleType_UnfilterableFloat);
        }
        asks[4 + part_count] = compute.storageBufferEntry(17, false);
        asks[5 + part_count] = keep_view;
        asks[6 + part_count] = compute.storageBufferEntry(18, true);
        // What those that ask had until then: `probe_shows`.
        const had_read = trace_pass.textureEntry(42, flat, wgpu.WGPUTextureSampleType_Uint);
        asks[7 + part_count] = had_read;
        const asks_layout = trace_pass.bindGroupLayout(device, "light_picture_asks", &asks);
        keeps[0 .. 6 + part_count].* = asks[0 .. 6 + part_count].*;
        for (keeps[6 + part_count ..][0..part_count], part_formats, 0..) |*was, own, part| {
            was.* = trace_pass.textureEntry(@intCast(34 + part), flat, if (own == packed_format) wgpu.WGPUTextureSampleType_Uint else wgpu.WGPUTextureSampleType_UnfilterableFloat);
        }
        keeps[6 + 2 * part_count ..].* = .{ trace_pass.storageTextureEntry(39, flat, had_format), trace_pass.textureEntry(40, flat, wgpu.WGPUTextureSampleType_Uint), compute.storageBufferEntry(37, false), compute.uniformBufferEntry(25), trace_pass.textureEntry(26, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat), trace_pass.textureEntry(32, flat, wgpu.WGPUTextureSampleType_Uint) };
        const keeps_layout = trace_pass.bindGroupLayout(device, "light_picture_keeps", &keeps);
        asks[4 + part_count] = asks[6 + part_count];
        asks[6 + part_count] = had_read;
        const few_layout = trace_pass.bindGroupLayout(device, "light_picture_few", asks[0 .. 7 + part_count]);
        const gathers_layout = trace_pass.bindGroupLayout(device, "light_picture_gathers", &.{ camera, reads[0], trace_pass.storageTextureEntry(13, flat, packed_format) });
        var shows = [_]wgpu.WGPUBindGroupLayoutEntry{camera} ++ reads ++ [_]wgpu.WGPUBindGroupLayoutEntry{
            trace_pass.textureEntry(12, flat, wgpu.WGPUTextureSampleType_Uint),
            trace_pass.storageTextureEntry(14, flat, format),
            compute.storageBufferEntry(17, false),
        };
        const shows_layout = trace_pass.bindGroupLayout(device, "light_picture_shows", &shows);
        shows[shows.len - 1] = compute.storageBufferEntry(18, true);
        const show_few_layout = trace_pass.bindGroupLayout(device, "light_picture_show_few", &shows);
        return .{
            .device = device,
            .queue = pipeline.queue,
            .finds_far = findsFarHere(),
            .camera = compute.createUniformBuffer(device, "light_picture", std.mem.asBytes(&std.mem.zeroes(shadow_contact.Frame))),
            .far_part = compute.createUniformBuffer(device, "light_far_part", std.mem.asBytes(&FarPart{ .which = 0, .parts = 1, .most = 1 })),
            .far_nothing = compute.createStorageBuffer(device, "light_far_nothing", sum_bytes),
            .keep_view = compute.createUniformBuffer(device, "light_keep", std.mem.asBytes(&std.mem.zeroes(light_keep.View))),
            .drawer = .init(pipeline),
            .probes_layout = probes_layout,
            .told_layout = told_layout,
            .keeps_layout = keeps_layout,
            .asks_layout = asks_layout,
            .groups_layout = trace_pass.bindGroupLayout(device, "light_picture_groups", &.{ compute.storageBufferEntry(18, true), compute.storageBufferEntry(19, false) }),
            .few_layout = few_layout,
            .gathers_layout = gathers_layout,
            .shows_layout = shows_layout,
            .show_few_layout = show_few_layout,
            .rays_layout = rays_layout,
            .sky_layout = trace_pass.bindGroupLayout(device, "light_far_sky", &.{
                compute.uniformBufferEntry(0),
                compute.uniformBufferEntry(8),
                trace_pass.textureEntry(9, flat, wgpu.WGPUTextureSampleType_Float),
                trace_pass.textureEntry(11, flat, wgpu.WGPUTextureSampleType_Float),
                trace_pass.samplerEntry(12),
            }),
            .far_test_layout = trace_pass.bindGroupLayout(device, "light_far_test", &.{
                compute.uniformBufferEntry(2),
                trace_pass.textureEntry(4, flat, wgpu.WGPUTextureSampleType_Uint),
                trace_pass.storageTextureEntry(5, flat, tests_format),
                compute.uniformBufferEntry(6),
            }),
            .far_pick_layout = trace_pass.bindGroupLayout(device, "light_far_pick", &.{
                camera,
                reads[0],
                reads[1],
                reads[2],
                compute.storageBufferEntry(20, false),
                trace_pass.textureEntry(23, flat, wgpu.WGPUTextureSampleType_Uint),
                trace_pass.storageTextureEntry(24, flat, format),
                compute.uniformBufferEntry(25),
                trace_pass.textureEntry(26, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.storageTextureEntry(27, flat, format),
                trace_pass.textureEntry(28, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.storageTextureEntry(29, flat, format),
                trace_pass.textureEntry(32, flat, wgpu.WGPUTextureSampleType_Uint),
                trace_pass.textureEntry(38, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
            }),
            .far_groups_layout = trace_pass.bindGroupLayout(device, "light_far_groups", &.{ compute.storageBufferEntry(20, false), compute.storageBufferEntry(19, false), compute.uniformBufferEntry(25), compute.uniformBufferEntry(33) }),
            .far_layout = trace_pass.bindGroupLayout(device, "light_far", &.{ compute.storageBufferEntry(0, true), trace_pass.storageTextureEntry(1, flat, format), compute.uniformBufferEntry(2), trace_pass.textureEntry(3, flat, wgpu.WGPUTextureSampleType_Depth), compute.uniformBufferEntry(6), compute.uniformBufferEntry(7), compute.storageBufferEntry(8, false) }),
            .far_gather_layout = trace_pass.bindGroupLayout(device, "light_far_gather", &.{
                camera,
                compute.storageBufferEntry(21, true),
                trace_pass.textureEntry(22, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.textureEntry(23, flat, wgpu.WGPUTextureSampleType_Uint),
                compute.uniformBufferEntry(25),
                trace_pass.textureEntry(26, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.textureEntry(28, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.storageTextureEntry(29, flat, format),
                trace_pass.textureEntry(30, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.textureEntry(32, flat, wgpu.WGPUTextureSampleType_Uint),
            }),
            .far_show_layout = trace_pass.bindGroupLayout(device, "light_far_show", &.{
                camera,
                asks[4],
                asks[5],
                compute.storageBufferEntry(21, true),
                trace_pass.textureEntry(23, flat, wgpu.WGPUTextureSampleType_Uint),
                trace_pass.textureEntry(30, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                trace_pass.textureEntry(31, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
                had_read,
            }),
            .coarse_layout = trace_pass.bindGroupLayout(device, "light_coarse", &.{ asks[0], camera, trace_pass.storageTextureEntry(16, flat, wgpu.WGPUTextureFormat_R32Float) }),
            .airs_layout = trace_pass.bindGroupLayout(device, "light_picture_airs", &.{ asks[0], camera, trace_pass.storageTextureEntry(15, flat, format) }),
            .toons_layout = trace_pass.bindGroupLayout(device, "light_picture_toons", &.{ asks[0], camera, asks[2], trace_pass.storageTextureEntry(42, flat, format) }),
        };
    }

    pub fn deinit(self: *LightPicture) void {
        self.letGo();
        for ([_]wgpu.WGPUBuffer{ self.camera, self.far_part, self.far_nothing, self.keep_view }) |held| trace_pass.dropBuffer(held);
        self.drawer.deinit();
        for (self.pipelines.values) |held| if (held) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        for ([_]wgpu.WGPUBindGroupLayout{ self.probes_layout, self.told_layout, self.keeps_layout, self.asks_layout, self.groups_layout, self.few_layout, self.gathers_layout, self.shows_layout, self.show_few_layout, self.airs_layout, self.toons_layout, self.coarse_layout, self.sky_layout, self.far_test_layout, self.far_pick_layout, self.far_groups_layout, self.far_layout, self.far_gather_layout, self.far_show_layout }) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// How many pipelines it is made through, its depth's among them.
    pub const pipeline_count = step_count + light_depth.LightDepth.pipeline_count;

    /// Whether the one at `place` is there, or none is asked for: a picture without the light
    /// in the air (`air`) does without what makes that, one that shows nothing `toon` without what such surfaces ask, one without rays for what is far
    /// away (`finds_far`) without theirs, and one asks its probes as far apart as they stand (`Asks.apart`).
    pub fn hasPipeline(self: *const LightPicture, air: bool, toon: bool, apart: bool, place: usize) bool {
        if (place >= step_count) return self.drawer.pipelines[place - step_count] != null;
        const step: Step = @fromBackingInt(@intCast(place));
        return self.pipelines.get(step) != null or (step == .airs and !air) or (step == .toons and !toon) or (step.isFar() and !self.finds_far) or switch (step) {
            .asks, .few => apart,
            .asks_apart, .few_apart => !apart,
            else => false,
        };
    }

    /// What asks for every texel: with the plain looks alone (`PROBE_PLAIN`), as the light is made, or with all of them at
    /// once, which finds the same and takes longer.
    pub fn askPipeline(self: *const LightPicture, plain: bool, apart: bool) wgpu.WGPUComputePipeline {
        return self.askPipelineOf(source, plain, apart);
    }

    /// The same of another text than `source`, for a test.
    pub fn askPipelineOf(self: *const LightPicture, text: []const u8, plain: bool, apart: bool) wgpu.WGPUComputePipeline {
        const constants = [_]trace_pass.Constant{ .{ .name = "PROBE_LIT", .value = 1 }, .{ .name = "PROBE_PICTURE", .value = 1 }, .{ .name = "PROBE_PLAIN", .value = @floatFromInt(@intFromBool(plain)) }, .{ .name = "PROBE_APART", .value = @floatFromInt(@intFromBool(apart)) }, self.farRaysAnswer() };
        return trace_pass.pipeline(self.device, "light_picture", text, "cs_probe_asks", &.{ self.probes_layout, self.asks_layout }, &constants);
    }

    /// Whether what asks the probes may leave the light past the last of them to rays. Where none go out the sky would have it, in a closed hall as well.
    fn farRaysAnswer(self: *const LightPicture) trace_pass.Constant {
        return .{ .name = "PROBE_FAR_RAYS", .value = @floatFromInt(@intFromBool(self.finds_far)) };
    }

    /// Make the one at `place`, on whatever thread.
    pub fn makePipeline(self: *LightPicture, base: forward.PipelineBase, place: usize) void {
        if (place >= step_count) return self.drawer.make(base, place - step_count);
        const step: Step = @fromBackingInt(@intCast(place));
        const lit = trace_pass.Constant{ .name = "PROBE_LIT", .value = 1 };
        self.pipelines.set(step, switch (step) {
            .keeps => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_picture", &.{ self.told_layout, self.keeps_layout }, &.{}),
            .asks, .asks_apart => self.askPipeline(true, step == .asks_apart),
            .groups => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_few_groups", &.{ self.told_layout, self.groups_layout }, &.{}),
            .few, .few_apart => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_few", &.{ self.probes_layout, self.few_layout }, &.{ lit, .{ .name = "PROBE_PICTURE", .value = 1 }, .{ .name = "PROBE_APART", .value = @floatFromInt(@intFromBool(step == .few_apart)) }, self.farRaysAnswer() }),
            .far_test => trace_pass.pipeline(self.device, "light_far", far_source, "cs_probe_far_test", &.{ self.sky_layout, self.rays_layout, self.far_test_layout }, &.{}),
            .far_pick => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_far_pick", &.{ self.told_layout, self.far_pick_layout }, &.{}),
            .far_groups => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_far_groups", &.{ self.told_layout, self.far_groups_layout }, &.{}),
            .far => trace_pass.pipeline(self.device, "light_far", far_source, "cs_probe_far", &.{ self.sky_layout, self.rays_layout, self.far_layout }, &.{lit}),
            .far_gather => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_far_gather", &.{ self.told_layout, self.far_gather_layout }, &.{}),
            .far_again => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_far_again", &.{ self.told_layout, self.far_groups_layout }, &.{}),
            .far_show => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_far_show", &.{ self.told_layout, self.far_show_layout }, &.{}),
            .coarse => trace_pass.pipeline(self.device, "light_coarse", source, "cs_probe_coarse", &.{ self.told_layout, self.coarse_layout }, &.{}),
            .gathers => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_gather", &.{ self.told_layout, self.gathers_layout }, &.{}),
            .shows => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_show", &.{ self.told_layout, self.shows_layout }, &.{}),
            .show_few => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_show_few", &.{ self.told_layout, self.show_few_layout }, &.{}),
            .airs => trace_pass.pipeline(self.device, "light_air", source, "cs_probe_air", &.{ self.probes_layout, self.airs_layout }, &.{lit}),
            .toons => trace_pass.pipeline(self.device, "light_toon", source, "cs_probe_toon", &.{ self.probes_layout, self.toons_layout }, &.{lit}),
        });
    }

    /// Have those there that a picture needs, where nobody had them made before
    /// (`bounced_light.warmUp`).
    pub fn ensurePipelines(self: *LightPicture, scene: *const forward.ForwardPipeline, air: bool, toon: bool, apart: bool) void {
        const Work = struct {
            picture: *LightPicture,
            base: forward.PipelineBase,
            air: bool,
            toon: bool,
            apart: bool,

            pub fn has(work: @This(), place: usize) bool {
                return work.picture.hasPipeline(work.air, work.toon, work.apart, place);
            }

            pub fn make(work: @This(), place: usize) void {
                work.picture.makePipeline(work.base, place);
            }
        };
        together.ensure(pipeline_count, Work{ .picture = self, .base = scene.base(), .air = air, .toon = toon, .apart = apart });
    }

    /// A photo is taken: what it was made in is as large as the photo.
    pub fn endPhoto(self: *LightPicture) void {
        self.held[Held.whose(true, false)].letGo();
        self.known[4].letGo();
    }

    /// Give the pictures' memory back: the frame has no use for them.
    pub fn letGo(self: *LightPicture) void {
        for (&self.held) |*held| held.letGo();
        for (&self.known) |*known| known.letGo();
    }

    fn createTexture(self: *const LightPicture, name: []const u8, sides: [2]u32, of: wgpu.WGPUTextureFormat, usage: wgpu.WGPUTextureUsage) !Texture {
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = label(name),
            .usage = usage | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
            .format = of,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.OutOfMemory;
        errdefer trace_pass.dropTexture(texture, null);
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory };
    }

    /// Room for a frame's picture, which `record` then makes. Nothing may fail after it.
    pub fn prepare(self: *LightPicture, scene: *const forward.ForwardPipeline, now: Now) !void {
        self.now = null;
        self.ensurePipelines(scene, now.air, now.toon, now.asks.apart);
        const room = now.room;
        const held = &self.held[Held.whose(now.photo, now.captured)];
        const keeping = now.memory.pictures > 1;
        if (!std.meta.eql(held.room, room) or held.every_other != now.asks.every_other) {
            held.letGo();
            errdefer held.letGo();
            held.depth = try self.createTexture("light_depth", .{ room.width, room.height }, wgpu.WGPUTextureFormat_Depth32Float, wgpu.WGPUTextureUsage_RenderAttachment);
            held.faces = try self.createTexture("light_faces", .{ room.width, room.height }, light_depth.faces_format, wgpu.WGPUTextureUsage_RenderAttachment);
            held.coarse = try self.createTexture("light_coarse", coarseSides(room.width, room.height), wgpu.WGPUTextureFormat_R32Float, wgpu.WGPUTextureUsage_StorageBinding);
            held.gathered = try self.createTexture("light_picture", room.texels(), packed_format, wgpu.WGPUTextureUsage_StorageBinding);
            held.few = compute.createStorageBuffer(self.device, "light_picture_few", fewBytes(room)) orelse return error.OutOfMemory;
            held.few_groups = createGroups(self.device) orelse return error.OutOfMemory;
            held.asks = compute.createStorageBuffer(self.device, "light_picture_list", asksBytes(room)) orelse return error.OutOfMemory;
            held.asks_groups = createGroups(self.device) orelse return error.OutOfMemory;
            held.far = compute.createStorageBuffer(self.device, "light_far", farBytes(room, now.asks.every_other)) orelse return error.OutOfMemory;
            held.far_groups = createGroups(self.device) orelse return error.OutOfMemory;
            held.parts = try self.createParts(room);
            held.room = room;
            held.every_other = now.asks.every_other;
        }
        if (now.waits and !now.captured and held.far_sums == null) held.far_sums = compute.createStorageBuffer(self.device, "light_far", sum_bytes * farPlaces(room, now.asks.every_other)) orelse return error.OutOfMemory;
        // A picture that keeps nothing has one of a single texel before it, which the shader never asks.
        if (held.parts_before != null and keeping and !held.keeps) {
            for (held.parts_before.? ++ held.had.?) |part| trace_pass.dropTexture(part.texture, part.view);
            held.parts_before = null;
            held.had = null;
        }
        if (held.parts_before == null) {
            const had = try self.createHad(if (keeping) room.texels() else .{ 1, 1 });
            errdefer for (had) |one| trace_pass.dropTexture(one.texture, one.view);
            held.parts_before = try self.createParts(if (keeping) room else .{ .top = 0, .width = 1, .height = 1, .step = 1 });
            held.had = had;
            held.keeps = keeping;
        }
        if (now.air and held.air == null) held.air = try self.createTexture("light_air", air_sides, format, wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopySrc);
        if (now.toon and held.toon == null) held.toon = try self.createTexture("light_toon", room.toonSides(), format, wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopySrc);
        self.drawer.prepare(now.view_proj);
        var frame = shadow_contact.Frame.of(&now.view, room.width, room.height);
        frame.depths[2] = @floatFromInt(room.step);
        frame.depths[3] = now.reach;
        frame.screen[2..4].* = .{ @floatFromInt(@intFromBool(now.asks.every_other)), @floatFromInt(now.asks.ways) };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.camera, 0, &frame, @sizeOf(shadow_contact.Frame));
        const zeros: [4]u32 = @splat(0);
        wgpu.wgpuQueueWriteBuffer(self.queue, held.far.?, 0, &zeros, 16);
        const known = try self.knownOf(&now);
        // ⚠ Where what is far away begins anew, as in a world that takes another's place and looks the same, every texel asks. Taken over from
        // a picture that knew it, three in four had its light and the fourth the first few rays.
        const goes_on = known.follows(&now);
        var looks = known.next(&now, &frame);
        wgpu.wgpuQueueWriteBuffer(self.queue, known.view.?, 0, &looks, @sizeOf(FarView));
        if (known.alone) {
            looks.moved = .{ 0, 0, 0, 1.0 / 4096.0 };
            looks.ages[0..3].* = @splat(1.0 / 4096.0);
            wgpu.wgpuQueueWriteBuffer(self.queue, known.view_again.?, 0, &looks, @sizeOf(FarView));
        }
        const view = light_keep.viewOf(if (held.before) |*before| (if (goes_on) before else null) else null, &frame, now.memory);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.keep_view, 0, &view, @sizeOf(light_keep.View));
        self.frame = frame;
        self.now = now;
    }

    fn createHad(self: *const LightPicture, sides: [2]u32) ![2]Texture {
        const one = try self.createTexture("light_had", sides, had_format, wgpu.WGPUTextureUsage_StorageBinding);
        errdefer trace_pass.dropTexture(one.texture, one.view);
        return .{ one, try self.createTexture("light_had", sides, had_format, wgpu.WGPUTextureUsage_StorageBinding) };
    }

    fn createParts(self: *const LightPicture, room: Room) ![part_count]Texture {
        const sides = room.texels();
        var parts: [part_count]Texture = undefined;
        var made: usize = 0;
        errdefer for (parts[0..made]) |part| trace_pass.dropTexture(part.texture, part.view);
        while (made < part_count) : (made += 1) {
            parts[made] = try self.createTexture("light_picture", .{ sides[0], if (made == 0) sides[1] else sides[1] * 2 }, part_formats[made], wgpu.WGPUTextureUsage_StorageBinding);
        }
        return parts;
    }

    /// Work of the last picture never reached the card: the next one knows of none before it.
    pub fn lost(self: *LightPicture) void {
        self.known[self.whose].before = null;
    }

    /// With room for this picture. Those that nobody asks for any more go.
    fn knownOf(self: *LightPicture, now: *const Now) !*Known {
        if (!now.captured) for (&self.known) |*other| {
            other.idle += 1;
            if (other.idle > Known.idle_pictures) other.letGo();
        };
        self.whose = Known.whose(now);
        const known = &self.known[self.whose];
        known.idle = 0;
        errdefer known.letGo();
        const sides = asking(now.room, now.asks.every_other);
        // `next` has not been: the turn is still that of the picture before.
        const follows = known.follows(now);
        for (&known.kept, 0..) |*kept, at| {
            if (kept.*) |*held| if ((follows and at == known.turn) or std.meta.eql(held.sides, sides)) continue;
            Known.letGoOf(kept);
            var made: [4]Texture = undefined;
            var count: usize = 0;
            errdefer for (made[0..count]) |one| trace_pass.dropTexture(one.texture, one.view);
            for (&made, [_]wgpu.WGPUTextureFormat{ format, format, tests_format, format }) |*one, of| {
                one.* = try self.createTexture("light_far", sides, of, wgpu.WGPUTextureUsage_StorageBinding);
                count += 1;
            }
            kept.* = .{ .sides = sides, .known = made[0], .lit = made[1], .tests = made[2], .made = made[3] };
        }
        for ([_]*?wgpu.WGPUBuffer{ &known.view, &known.view_again }) |view| {
            if (view.* == null) view.* = compute.createUniformBuffer(self.device, "light_far", std.mem.asBytes(&std.mem.zeroes(FarView)));
        }
        return known;
    }

    /// `ForwardPipeline.light_step`.
    pub fn record(context: *anyopaque, frame: *forward.Submitting, pipeline: *const forward.ForwardPipeline) void {
        const self: *LightPicture = @ptrCast(@alignCast(context));
        const now = self.now orelse return;
        const encoder = frame.encoder;
        self.now = null;
        const held = &self.held[Held.whose(now.photo, now.captured)];
        self.drawer.record(encoder, held.depth.?.view, held.faces.?.view, pipeline, now.draws);

        const probes = trace_pass.bindGroup(self.device, "light_picture_probes", self.probes_layout, &.{
            trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(EnvUniforms)),
            trace_pass.viewEntry(11, now.probes.view),
            trace_pass.samplerBinding(12, pipeline.env_sampler),
        });
        defer wgpu.wgpuBindGroupRelease(probes);
        const where = trace_pass.bindGroup(self.device, "light_picture_told", self.told_layout, &.{trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(EnvUniforms))});
        defer wgpu.wgpuBindGroupRelease(where);
        const camera = trace_pass.bufferEntry(1, self.camera, 0, @sizeOf(shadow_contact.Frame));
        var kept: [15 + part_count]wgpu.WGPUBindGroupEntry = undefined;
        var asked: [8 + part_count]wgpu.WGPUBindGroupEntry = undefined;
        asked[0..4].* = .{ trace_pass.viewEntry(0, held.depth.?.view), camera, trace_pass.viewEntry(2, held.faces.?.view), trace_pass.viewEntry(3, held.coarse.?.view) };
        var reads: [part_count]wgpu.WGPUBindGroupEntry = undefined;
        for (held.parts.?, asked[4..][0..part_count], &reads, 0..) |own, *made, *read, part| {
            made.* = trace_pass.viewEntry(@intCast(4 + part), own.view);
            read.* = trace_pass.viewEntry(@intCast(8 + part), own.view);
        }
        const gathered = held.gathered.?.view;
        const few_bytes = fewBytes(now.room);
        const asks_bytes = asksBytes(now.room);
        asked[4 + part_count] = trace_pass.bufferEntry(17, held.few.?, 0, few_bytes);
        asked[5 + part_count] = trace_pass.bufferEntry(41, self.keep_view, 0, @sizeOf(light_keep.View));
        asked[6 + part_count] = trace_pass.bufferEntry(18, held.asks.?, 0, asks_bytes);
        asked[7 + part_count] = trace_pass.viewEntry(42, held.had.?[0].view);
        const asks = trace_pass.bindGroup(self.device, "light_picture_asks", self.asks_layout, &asked);
        defer wgpu.wgpuBindGroupRelease(asks);
        const asks_groups = trace_pass.bindGroup(self.device, "light_picture_groups", self.groups_layout, &.{ asked[6 + part_count], trace_pass.bufferEntry(19, held.asks_groups.?, 0, group_bytes) });
        defer wgpu.wgpuBindGroupRelease(asks_groups);
        kept[0 .. 6 + part_count].* = asked[0 .. 6 + part_count].*;
        for (held.parts_before.?, kept[6 + part_count ..][0..part_count], 0..) |was, *entry, part| entry.* = trace_pass.viewEntry(@intCast(34 + part), was.view);
        const far = &self.known[Known.whose(&now)];
        const far_before = &far.kept[far.turn +% 1].?;
        kept[6 + 2 * part_count ..].* = .{ trace_pass.viewEntry(39, held.had.?[0].view), trace_pass.viewEntry(40, held.had.?[1].view), trace_pass.bufferEntry(37, held.asks.?, 0, asks_bytes), trace_pass.bufferEntry(25, far.view.?, 0, @sizeOf(FarView)), trace_pass.viewEntry(26, far_before.known.view), trace_pass.viewEntry(32, far_before.tests.view) };
        const keeps = trace_pass.bindGroup(self.device, "light_picture_keeps", self.keeps_layout, &kept);
        defer wgpu.wgpuBindGroupRelease(keeps);
        asked[4 + part_count] = trace_pass.bufferEntry(18, held.few.?, 0, few_bytes);
        asked[6 + part_count] = asked[7 + part_count];
        const few = trace_pass.bindGroup(self.device, "light_picture_few", self.few_layout, asked[0 .. 7 + part_count]);
        defer wgpu.wgpuBindGroupRelease(few);
        const groups = trace_pass.bindGroup(self.device, "light_picture_groups", self.groups_layout, &.{ asked[4 + part_count], trace_pass.bufferEntry(19, held.few_groups.?, 0, group_bytes) });
        defer wgpu.wgpuBindGroupRelease(groups);
        const gathers = trace_pass.bindGroup(self.device, "light_picture_gathers", self.gathers_layout, &.{ camera, reads[0], trace_pass.viewEntry(13, gathered) });
        defer wgpu.wgpuBindGroupRelease(gathers);
        var shown = [_]wgpu.WGPUBindGroupEntry{camera} ++ reads ++ [_]wgpu.WGPUBindGroupEntry{ trace_pass.viewEntry(12, gathered), trace_pass.viewEntry(14, now.probes.view), trace_pass.bufferEntry(17, held.few.?, 0, few_bytes) };
        const shows = trace_pass.bindGroup(self.device, "light_picture_shows", self.shows_layout, &shown);
        defer wgpu.wgpuBindGroupRelease(shows);
        shown[shown.len - 1] = asked[4 + part_count];
        const show_few = trace_pass.bindGroup(self.device, "light_picture_show_few", self.show_few_layout, &shown);
        defer wgpu.wgpuBindGroupRelease(show_few);

        const sides = now.room.texels();
        const asks_for = asking(now.room, now.asks.every_other);
        if (now.air) self.recordAir(encoder, probes, now, held);
        if (now.toon) self.recordToon(encoder, probes, now, held);
        const coarse = trace_pass.bindGroup(self.device, "light_coarse", self.coarse_layout, &.{ trace_pass.viewEntry(0, held.depth.?.view), camera, trace_pass.viewEntry(16, held.coarse.?.view) });
        defer wgpu.wgpuBindGroupRelease(coarse);
        run(encoder, "light_coarse", self.pipelines.get(.coarse).?, .{ where, coarse }, .{ (now.room.width + 1) / 2, (now.room.height + 1) / 2 });
        wgpu.wgpuCommandEncoderClearBuffer(encoder, held.few.?, 0, few_counts * @sizeOf(u32));
        wgpu.wgpuCommandEncoderClearBuffer(encoder, held.asks.?, 0, few_counts * @sizeOf(u32));
        run(encoder, "light_keeps", self.pipelines.get(.keeps).?, .{ where, keeps }, asks_for);
        self.runFew(encoder, "light_asks", if (now.asks.apart) .asks_apart else .asks, .{ where, asks_groups }, .{ probes, asks }, held.asks_groups.?);
        if (self.counted) |into| {
            wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, held.few.?, 0, into, 0, few_counts * @sizeOf(u32));
            wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, held.asks.?, 0, into, (few_counts + 1) * @sizeOf(u32), @sizeOf(u32));
        }
        self.runFew(encoder, "light_few", if (now.asks.apart) .few_apart else .few, .{ where, groups }, .{ probes, few }, held.few_groups.?);
        if (self.finds_far) self.recordFar(frame, now, held, where, camera, reads[0..3].*, .{ asked[4], asked[5] }, asks_for);
        const after = frame.encoder;
        run(after, "light_gathers", self.pipelines.get(.gathers).?, .{ where, gathers }, asks_for);
        wgpu.wgpuCommandEncoderClearBuffer(after, held.few.?, 0, few_counts * @sizeOf(u32));
        run(after, "light_shows", self.pipelines.get(.shows).?, .{ where, shows }, sides);
        if (self.counted) |into| wgpu.wgpuCommandEncoderCopyBufferToBuffer(after, held.few.?, 0, into, few_counts * @sizeOf(u32), @sizeOf(u32));
        self.runFew(after, "light_few_shows", .show_few, .{ where, groups }, .{ where, show_few }, held.few_groups.?);
        held.before = null;
        if (now.memory.pictures > 1) {
            std.mem.swap([part_count]Texture, &held.parts.?, &held.parts_before.?);
            std.mem.swap(Texture, &held.had.?[0], &held.had.?[1]);
            held.before = .{ .frame = self.frame, .of = now.memory.of, .origin = now.memory.origin };
        }
    }

    /// One of the passes, for the texels that the one before it has put on the list.
    fn runFew(self: *const LightPicture, encoder: wgpu.WGPUCommandEncoder, name: []const u8, step: Step, counts: [2]wgpu.WGPUBindGroup, bound: [2]wgpu.WGPUBindGroup, groups: wgpu.WGPUBuffer) void {
        const pass = trace_pass.begin(encoder, name);
        for ([_]Step{ .groups, step }, [_][2]wgpu.WGPUBindGroup{ counts, bound }) |now, given| {
            wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipelines.get(now).?);
            for (given, 0..) |group, index| wgpu.wgpuComputePassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
            if (now == .groups) wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 1, 1, 1) else wgpu.wgpuComputePassEncoderDispatchWorkgroupsIndirect(pass, groups, 0);
        }
        trace_pass.end(pass);
    }

    /// The light of what is far away: what needs more than the probes have, and what rays find for it.
    fn recordFar(self: *LightPicture, frame: *forward.Submitting, now: Now, held: *const Held, where: wgpu.WGPUBindGroup, camera: wgpu.WGPUBindGroupEntry, raw: [3]wgpu.WGPUBindGroupEntry, made: [2]wgpu.WGPUBindGroupEntry, asks_for: [2]u32) void {
        const device = self.device;
        const list = held.far.?;
        const bytes = farBytes(now.room, now.asks.every_other);
        const sky = trace_pass.bindGroup(device, "light_far_sky", self.sky_layout, &.{
            trace_pass.bufferEntry(0, now.sky.scene, 0, @sizeOf(@import("gpu_types.zig").SceneUniforms)),
            trace_pass.bufferEntry(8, now.sky.environment, 0, @sizeOf(EnvUniforms)),
            trace_pass.viewEntry(9, now.sky.specular),
            trace_pass.viewEntry(11, now.probes.view),
            trace_pass.samplerBinding(12, now.sky.sampler),
        });
        defer wgpu.wgpuBindGroupRelease(sky);
        const looks = trace_pass.bufferEntry(2, self.camera, 0, @sizeOf(shadow_contact.Frame));
        const of = &self.known[Known.whose(&now)];
        const view = of.view.?;
        const by_now = of.turn;
        const known = [2]Texture{ of.kept[0].?.known, of.kept[1].?.known };
        const lit = [2]Texture{ of.kept[0].?.lit, of.kept[1].?.lit };
        const before = by_now +% 1;
        const light = of.kept[by_now].?.made.view;
        const told = trace_pass.bufferEntry(25, view, 0, @sizeOf(FarView));
        const tests = trace_pass.viewEntry(23, of.kept[by_now].?.tests.view);
        const tests_before = trace_pass.viewEntry(32, of.kept[before].?.tests.view);
        const testing = trace_pass.bindGroup(device, "light_far_test", self.far_test_layout, &.{ looks, trace_pass.viewEntry(4, held.parts.?[0].view), trace_pass.viewEntry(5, of.kept[by_now].?.tests.view), trace_pass.bufferEntry(6, view, 0, @sizeOf(FarView)) });
        defer wgpu.wgpuBindGroupRelease(testing);
        const picking = trace_pass.bindGroup(device, "light_far_pick", self.far_pick_layout, &.{ camera, raw[0], raw[1], raw[2], trace_pass.bufferEntry(20, list, 0, bytes), tests, trace_pass.viewEntry(24, light), told, trace_pass.viewEntry(26, known[before].view), trace_pass.viewEntry(27, known[by_now].view), trace_pass.viewEntry(28, lit[before].view), trace_pass.viewEntry(29, lit[by_now].view), tests_before, trace_pass.viewEntry(38, of.kept[before].?.made.view) });
        defer wgpu.wgpuBindGroupRelease(picking);
        const counting = trace_pass.bindGroup(device, "light_far_groups", self.far_groups_layout, &.{ trace_pass.bufferEntry(20, list, 0, bytes), trace_pass.bufferEntry(19, held.far_groups.?, 0, group_bytes), told, trace_pass.bufferEntry(33, self.far_part, 0, @sizeOf(FarPart)) });
        defer wgpu.wgpuBindGroupRelease(counting);
        const finding = trace_pass.bindGroup(device, "light_far", self.far_layout, &.{ trace_pass.bufferEntry(0, list, 0, bytes), trace_pass.viewEntry(1, light), looks, trace_pass.viewEntry(3, held.depth.?.view), trace_pass.bufferEntry(6, view, 0, @sizeOf(FarView)), trace_pass.bufferEntry(7, self.far_part, 0, @sizeOf(FarPart)), if (of.alone) trace_pass.bufferEntry(8, held.far_sums.?, 0, sum_bytes * farPlaces(now.room, now.asks.every_other)) else trace_pass.bufferEntry(8, self.far_nothing, 0, sum_bytes) });
        defer wgpu.wgpuBindGroupRelease(finding);
        const gathering = trace_pass.bindGroup(device, "light_far_gather", self.far_gather_layout, &.{ camera, trace_pass.bufferEntry(21, list, 0, bytes), trace_pass.viewEntry(22, light), tests, told, trace_pass.viewEntry(26, known[before].view), trace_pass.viewEntry(28, lit[before].view), trace_pass.viewEntry(29, lit[by_now].view), trace_pass.viewEntry(30, known[by_now].view), tests_before });
        defer wgpu.wgpuBindGroupRelease(gathering);
        const told_again = trace_pass.bufferEntry(25, of.view_again.?, 0, @sizeOf(FarView));
        var again: [2]wgpu.WGPUBindGroup = undefined;
        for (&again, 0..) |*made_again, from| made_again.* = trace_pass.bindGroup(device, "light_far_gather", self.far_gather_layout, &.{ camera, trace_pass.bufferEntry(21, list, 0, bytes), trace_pass.viewEntry(22, light), tests, told_again, trace_pass.viewEntry(26, known[by_now].view), trace_pass.viewEntry(28, lit[from].view), trace_pass.viewEntry(29, lit[1 - from].view), trace_pass.viewEntry(30, known[by_now].view), trace_pass.viewEntry(32, of.kept[by_now].?.tests.view) });
        defer for (again) |group| wgpu.wgpuBindGroupRelease(group);
        const showing = trace_pass.bindGroup(device, "light_far_show", self.far_show_layout, &.{ camera, made[0], made[1], trace_pass.bufferEntry(21, list, 0, bytes), tests, trace_pass.viewEntry(30, known[by_now].view), trace_pass.viewEntry(31, lit[by_now].view), trace_pass.viewEntry(42, held.had.?[0].view) });
        defer wgpu.wgpuBindGroupRelease(showing);
        const sides = now.room.texels();
        const count = Turn{ .step = .far_groups, .name = "light_far_pick", .groups = &.{ where, counting }, .over = .{ .texels = .{ 1, 1 } } };
        const send = Turn{ .step = .far, .name = "light_far", .groups = &.{ sky, now.rays, finding }, .over = .part };
        self.runFar(frame.encoder, held, &.{ .step = .far_test, .name = "light_far_test", .groups = &.{ sky, now.rays, testing }, .over = .{ .texels = asks_for } });
        self.runFar(frame.encoder, held, &.{ .step = .far_pick, .name = "light_far_pick", .groups = &.{ where, picking }, .over = .{ .texels = sides } });
        const rays = mostFarRays(now.room, now.asks.every_other, now.far_rays[1]);
        const always = self.far_parts_always;
        var cut = if (of.alone) (if (always > 0) far_parts.into(rays, always) else far_parts.first(rays)) else if (always > 0) far_parts.Cut{ .parts = always, .most = 1 } else far_parts.ofWindow(farPlaces(now.room, now.asks.every_other));
        const tries = of.alone and always == 0;
        self.far_at_once = 0;
        self.far_waiting = 0;
        const took = self.sendFar(frame, held, cut, &count, &send, of.alone, tries);
        if (tries) cut = far_parts.after(rays, cut, took);
        self.runFar(frame.encoder, held, &.{ .step = .far_gather, .name = "light_far_gather", .groups = &.{ where, gathering }, .over = .listed });
        if (of.alone) for (0..far_again) |time| {
            const from = (by_now +% @as(u1, @intCast(time % 2)));
            _ = self.sendFar(frame, held, cut, &.{ .step = .far_again, .name = "light_far_pick", .groups = &.{ where, counting }, .over = .{ .texels = .{ 1, 1 } } }, &send, true, false);
            self.runFar(frame.encoder, held, &.{ .step = .far_gather, .name = "light_far_gather", .groups = &.{ where, again[from] }, .over = .listed });
        };
        self.runFar(frame.encoder, held, &.{ .step = .far_show, .name = "light_far_show", .groups = &.{ where, showing }, .over = .listed });
    }

    /// Send a pass's rays, once `count` has said how many groups of texels each part has. Every part is in a submission
    /// of its own (`far_parts`), and the last one in that of what follows. In `steps` each texel sends some of its rays in each of them.
    /// With `tries` the first few are waited for one by one: how long the shortest took.
    fn sendFar(self: *LightPicture, frame: *forward.Submitting, held: *const Held, cut: far_parts.Cut, count: *const Turn, send: *const Turn, steps: bool, tries: bool) u64 {
        var shortest: u64 = std.math.maxInt(u64);
        if (tries) self.finish(frame);
        for (0..cut.parts) |which| {
            // What a buffer is given holds for all of the submission after it.
            if (self.far_waiting > 0) self.submitFar(frame);
            wgpu.wgpuQueueWriteBuffer(self.queue, self.far_part, 0, &FarPart{ .which = @intCast(which), .parts = cut.parts, .most = cut.most, .in_steps = @intFromBool(steps) }, @sizeOf(FarPart));
            if (which == 0) self.runFar(frame.encoder, held, count);
            self.runFar(frame.encoder, held, send);
            self.far_waiting += 1 / @as(f32, @floatFromInt(cut.parts));
            self.far_at_once = @max(self.far_at_once, self.far_waiting);
            if (!tries or which >= far_parts.tried) continue;
            const began = std.Io.Timestamp.now(blocking_io.io(), .awake);
            self.finish(frame);
            // What the driver didn't get took no time.
            if (frame.arrived) shortest = @min(shortest, @as(u64, @intCast(@max(began.untilNow(blocking_io.io(), .awake).toNanoseconds(), 0))));
        }
        return shortest;
    }

    fn submitFar(self: *LightPicture, frame: *forward.Submitting) void {
        frame.cut(self.device, self.queue);
        self.far_waiting = 0;
    }

    /// Submit what is recorded, and wait until the graphics card has done it.
    fn finish(self: *LightPicture, frame: *forward.Submitting) void {
        self.submitFar(frame);
        if (frame.arrived) _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
    }

    /// One of those passes: over so many texels, over all on the list, or over those of a part of the rays.
    const Turn = struct {
        step: Step,
        name: []const u8,
        groups: []const wgpu.WGPUBindGroup,
        over: union(enum) { texels: [2]u32, listed, part },
    };

    fn runFar(self: *const LightPicture, encoder: wgpu.WGPUCommandEncoder, held: *const Held, turn: *const Turn) void {
        const pass = trace_pass.begin(encoder, turn.name);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipelines.get(turn.step).?);
        for (turn.groups, 0..) |group, index| wgpu.wgpuComputePassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
        switch (turn.over) {
            .texels => |of| wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (of[0] + 7) / 8, (of[1] + 7) / 8, 1),
            .listed => wgpu.wgpuComputePassEncoderDispatchWorkgroupsIndirect(pass, held.far_groups.?, 0),
            .part => wgpu.wgpuComputePassEncoderDispatchWorkgroupsIndirect(pass, held.far_groups.?, part_groups),
        }
        trace_pass.end(pass);
    }

    /// What toon surfaces ask, and below the light in the air with it.
    fn recordToon(self: *LightPicture, encoder: wgpu.WGPUCommandEncoder, probes: wgpu.WGPUBindGroup, now: Now, held: *const Held) void {
        const toon = held.toon.?;
        const toons = trace_pass.bindGroup(self.device, "light_picture_toons", self.toons_layout, &.{
            trace_pass.viewEntry(0, held.depth.?.view),
            trace_pass.bufferEntry(1, self.camera, 0, @sizeOf(shadow_contact.Frame)),
            trace_pass.viewEntry(2, held.faces.?.view),
            trace_pass.viewEntry(42, toon.view),
        });
        defer wgpu.wgpuBindGroupRelease(toons);
        const sides = now.room.toonSides();
        run(encoder, "light_toon", self.pipelines.get(.toons).?, .{ probes, toons }, now.room.toonTexels());
        wgpu.wgpuCommandEncoderCopyTextureToTexture(
            encoder,
            &.{ .texture = toon.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .texture = now.probes.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = now.room.toonTop(), .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
        );
    }

    /// The light in the air, and below the picture with it.
    fn recordAir(self: *LightPicture, encoder: wgpu.WGPUCommandEncoder, probes: wgpu.WGPUBindGroup, now: Now, held: *const Held) void {
        const air = held.air.?;
        const airs = trace_pass.bindGroup(self.device, "light_picture_airs", self.airs_layout, &.{
            trace_pass.viewEntry(0, held.depth.?.view),
            trace_pass.bufferEntry(1, self.camera, 0, @sizeOf(shadow_contact.Frame)),
            trace_pass.viewEntry(15, air.view),
        });
        defer wgpu.wgpuBindGroupRelease(airs);
        run(encoder, "light_air", self.pipelines.get(.airs).?, .{ probes, airs }, .{ air_sides[0], air_sides[1] / 4 });
        wgpu.wgpuCommandEncoderCopyTextureToTexture(
            encoder,
            &.{ .texture = air.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .texture = now.probes.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = now.room.airTop(), .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .width = air_sides[0], .height = air_sides[1], .depthOrArrayLayers = 1 },
        );
    }

    /// One of the passes, for every texel.
    fn run(encoder: wgpu.WGPUCommandEncoder, name: []const u8, pipeline: wgpu.WGPUComputePipeline, groups: [2]wgpu.WGPUBindGroup, sides: [2]u32) void {
        const pass = trace_pass.begin(encoder, name);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
        for (groups, 0..) |group, index| wgpu.wgpuComputePassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (sides[0] + 7) / 8, (sides[1] + 7) / 8, 1);
        trace_pass.end(pass);
    }
};

test {
    _ = @import("together.zig");
    _ = @import("light_picture_tests.zig");
    _ = @import("light_keep.zig");
    _ = @import("light_contact_render_tests.zig");
}
