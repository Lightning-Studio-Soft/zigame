//! **Beams, lightning and the bands blades leave, on the screen**
//! (docs/EFFECTS.md -> "Beams", "Ribbons"): lines across a strip, made on the
//! processor each frame (`effects/parts.zig`), and one draw for all of them.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_behind = @import("effects_behind.zig");
const effects_draw = @import("effects_draw.zig");
const math = @import("../math/vec.zig");
const pipeline_share = @import("pipeline_share.zig");

const Allocator = std.mem.Allocator;
const Growing = buffers.Growing;

pub const shader_source = effects_draw.veil_source ++ @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_depth.wgsl") ++ @embedFile("../shaders/effects_soft.wgsl") ++ @embedFile("../shaders/effects_pixel.wgsl") ++ effects_draw.through_source ++ @embedFile("../shaders/effects_strip.wgsl");

/// `Line` of effects_strip.wgsl: one line across a strip.
pub const Line = extern struct {
    left: [3]f32,
    soft: f32 = 0,
    right: [3]f32,
    along: f32,
    color: [4]f32,
    picture: u32,
    /// `rod`, `adds`, `beyond`.
    kind: u32 = 0,
    /// How far into a round end of its strip it is: 0 not yet, 1 where the
    /// light ends.
    past: f32 = 0,
    /// How much it bends what is behind it, for one of those that do.
    distort: f32 = 0,

    /// It turns to the camera, as a beam does, and stands for something round
    /// (`ball_before` in effects_soft.wgsl).
    pub const rod: u32 = 1;
    /// It only adds light.
    pub const adds: u32 = 2;
    /// It lies off the end of its strip: the nearest place of that is the
    /// middle of the line it makes a piece with.
    pub const beyond: u32 = 4;
    /// Its picture is a line of light, about the same all along: how finely it
    /// is read goes by its width alone, however short the strip is seen.
    pub const even: u32 = 8;

    fn middle(self: *const Line) math.Vec {
        return math.splat3(0.5) * (lanesOf(self.left) + lanesOf(self.right));
    }

    fn half(self: *const Line) f32 {
        return 0.5 * math.length3(lanesOf(self.left) - lanesOf(self.right))[0];
    }
};

fn lanesOf(place: [3]f32) math.Vec {
    return math.vec3(place[0], place[1], place[2]);
}

/// The light of what turns to the camera goes on past the end of its strip, as
/// far off it as beside its middle: half a disc at each end, that turns to the
/// camera too. Of a strip that points at the camera the nearer end hides the
/// rest, and its disc is a whole one.
pub const Round = struct {
    /// Which ends end in nothing.
    first: bool,
    last: bool,

    /// From how much of the way to a whole disc the strip gives way to it, and
    /// where it has.
    const gives_way = 0.5;
    const given_way = 0.95;

    /// Draw them for the last `count` lines of `strips`, a whole strip as
    /// `look` sees it. Where a disc shows in its place the strip loses its own
    /// light.
    pub fn draw(self: Round, strips: *Strips, count: usize, look: *const effects_draw.Look) error{OutOfMemory}!void {
        if (count < 2) return;
        const lines = strips.line_list.items[strips.line_list.items.len - count ..];
        const ends = [_]Line{ lines[0], lines[count - 1] };
        const steps = [_]?math.Vec{ outward(lines, true, look), outward(lines, false, look) };
        const whole = [_]f32{
            if (self.first) allWithin(&ends[0], lines[1..], look) else 0,
            if (self.last) allWithin(&ends[1], lines[0 .. count - 1], look) else 0,
        };
        if (@max(whole[0], whole[1]) > 0) for (lines) |*line| {
            const left = leftOf(&ends[0], whole[0], line, look) * leftOf(&ends[1], whole[1], line, look);
            line.color[3] *= left;
        };
        for ([_]bool{ self.first, self.last }, 0..) |round, end| {
            const step = steps[end] orelse continue;
            if (!round) continue;
            const shows = leftOf(&ends[1 - end], whole[1 - end], &ends[end], look);
            for ([_]f32{ 1, -1 }, [_]f32{ shows, shows * whole[end] }) |way, share| {
                if (share <= 0) continue;
                const disc = try strips.add(2);
                if (disc.len == 0) return;
                for (disc, [_]f32{ 0, way }) |*line, out| {
                    line.* = ends[end];
                    line.color[3] *= share;
                    line.past = @abs(out);
                    if (out != 0) line.kind |= Line.beyond;
                    const off: [4]f32 = step * math.splat3(out);
                    for (&line.left, &line.right, 0..) |*left, *right, axis| {
                        left.* += off[axis];
                        right.* += off[axis];
                    }
                }
            }
        }
    }

    /// From the end of `lines` to where its light ends, square on the end and
    /// on the way one looks at it. Of a strip that points at the camera the two
    /// ends go opposite ways.
    fn outward(lines: []const Line, first: bool, look: *const effects_draw.Look) ?math.Vec {
        const end = if (first) &lines[0] else &lines[lines.len - 1];
        const next = if (first) &lines[1] else &lines[lines.len - 2];
        const up = math.cross3(lanesOf(end.left) - lanesOf(end.right), sightOf(look, end.middle()));
        const long = math.length3(up)[0];
        if (!(long > 0)) return null;
        const same = math.dot3(up, end.middle() - next.middle())[0];
        const way: f32 = if (same > 0) 1 else if (same < 0) -1 else if (first) -1 else 1;
        return up * math.splat3(way * end.half() / long);
    }

    fn sightOf(look: *const effects_draw.Look, place: math.Vec) math.Vec {
        return if (look.eye[3] > 0.5) place - lanesOf(look.eye[0..3].*) else lanesOf(look.forward[0..3].*);
    }

    /// How much is left of `line`, when `whole` of the whole disc of `end`
    /// shows, 0 to 1.
    fn leftOf(end: *const Line, whole: f32, line: *const Line, look: *const effects_draw.Look) f32 {
        return if (whole <= 0) 1 else 1 - @min(whole, within(end, line, look));
    }

    /// How far the strip's other lines are within the disc of `end`, all of
    /// them: were it only the next one, a trail whose head stands still, with
    /// some points in one place, would have a gap behind it.
    fn allWithin(end: *const Line, others: []const Line, look: *const effects_draw.Look) f32 {
        var least: f32 = 1;
        for (others) |*line| least = @min(least, within(end, line, look));
        return least;
    }

    /// How far `line` is within the disc of `end` on the picture: 0 beside it
    /// or out of it, 1 all in it.
    fn within(end: *const Line, line: *const Line, look: *const effects_draw.Look) f32 {
        const own = seen(end, look) orelse return 0;
        const other = seen(line, look) orelse return 0;
        const smaller = own.half - other.half;
        const apart = std.math.hypot(own.at[0] - other.at[0], own.at[1] - other.at[1]);
        // (The end itself is as much within as may be.)
        if (apart <= 1e-6 * own.half) return if (smaller >= 0) 1 else 0;
        const share = std.math.clamp((smaller / apart - gives_way) / (given_way - gives_way), 0, 1);
        return share * share * (3 - 2 * share);
    }

    /// Where the middle of a line is on the picture, and half its width there,
    /// both in metres one metre off. Null: behind the camera.
    fn seen(line: *const Line, look: *const effects_draw.Look) ?struct { at: [2]f32, half: f32 } {
        const from = line.middle() - lanesOf(look.eye[0..3].*);
        const depth = if (look.eye[3] > 0.5) math.dot3(from, lanesOf(look.forward[0..3].*))[0] else 1;
        if (depth <= look.reach[2]) return null;
        return .{ .at = .{ math.dot3(from, lanesOf(look.right[0..3].*))[0] / depth, math.dot3(from, lanesOf(look.up[0..3].*))[0] / depth }, .half = line.half() / depth };
    }
};

/// A band lies as the blade drew it, so its light ends where that began, and
/// not past it: half its width before the end it begins to be round.
/// `ends`: how round each is by now, 0 to 1.
pub fn roundBand(lines: []Line, ends: [2]f32) void {
    if (lines.len < 2) return;
    for (ends, 0..) |round, end| {
        if (round <= 0) continue;
        const reach = (if (end == 0) &lines[0] else &lines[lines.len - 1]).half();
        if (!(reach > 0)) continue;
        var gone: f32 = 0;
        for (0..lines.len) |number| {
            const line = if (end == 0) &lines[number] else &lines[lines.len - 1 - number];
            if (number > 0) gone += math.length3(line.middle() - (if (end == 0) &lines[number - 1] else &lines[lines.len - number]).middle())[0];
            if (gone >= reach) break;
            line.past = @max(line.past, round * (1 - gone / reach));
        }
    }
}

/// `Smoke` of effects_strip.wgsl: what lies in the picture before they do.
const Smoke = extern struct {
    count: u32 = 0,
    spare: [3]u32 = @splat(0),
    list: [effects_draw.most_smoke]u32 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Line) == 64);
    std.debug.assert(@sizeOf(Smoke) == 16 + 4 * effects_draw.most_smoke);
}

/// The most lines one picture holds; what comes after is left out.
const most_lines = 1 << 16;

pub const Strips = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The scene, for what lies in the air; then its own.
    layouts: [2]wgpu.WGPUBindGroupLayout = @splat(null),
    pipelines: effects_draw.TwoPipelines = .{},
    lines: Growing = .{ .label = "effects lines" },
    pieces: Growing = .{ .label = "effects pieces" },
    smoke: Growing = .{ .label = "effects smoke", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(Smoke) },
    line_list: std.ArrayList(Line) = .empty,
    piece_list: std.ArrayList(u32) = .empty,
    /// The pieces that bend the picture instead of covering it.
    bend_list: std.ArrayList(u32) = .empty,
    /// Where each layer of the picture ends in those two lists.
    ends: [effects_behind.most_layers][2]u32 = undefined,
    layers: usize = 0,

    /// Some of the pieces.
    pub const Pieces = struct { first: u32, count: u32 };

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Strips {
        return .{ .allocator = allocator, .device = device, .queue = queue };
    }

    /// Give back its buffers; the next picture asks for them again.
    pub fn letGo(self: *Strips) void {
        self.lines.deinit();
        self.pieces.deinit();
        self.smoke.deinit();
    }

    pub fn deinit(self: *Strips) void {
        self.letGo();
        self.line_list.deinit(self.allocator);
        self.piece_list.deinit(self.allocator);
        self.bend_list.deinit(self.allocator);
        self.pipelines.deinit();
        for (self.layouts) |layout| if (layout != null) pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// Another picture begins: nothing in it yet.
    pub fn clear(self: *Strips) void {
        self.line_list.clearRetainingCapacity();
        self.piece_list.clearRetainingCapacity();
        self.bend_list.clearRetainingCapacity();
        self.layers = 0;
    }

    /// What was added since the last of these is one layer of the picture.
    pub fn endLayer(self: *Strips) void {
        self.ends[self.layers] = .{ @intCast(self.piece_list.items.len), @intCast(self.bend_list.items.len) };
        self.layers += 1;
    }

    pub fn any(self: *const Strips) bool {
        return self.line_list.items.len > 0;
    }

    /// Room for a strip of `count` lines; the caller fills them.
    pub fn add(self: *Strips, count: usize) error{OutOfMemory}![]Line {
        return self.addTo(&self.piece_list, count);
    }

    /// The same for one that bends what is behind it.
    pub fn addBending(self: *Strips, count: usize) error{OutOfMemory}![]Line {
        return self.addTo(&self.bend_list, count);
    }

    fn addTo(self: *Strips, list: *std.ArrayList(u32), count: usize) error{OutOfMemory}![]Line {
        if (count < 2 or self.line_list.items.len + count > most_lines) return &.{};
        const first = self.line_list.items.len;
        try list.ensureUnusedCapacity(self.allocator, count - 1);
        try self.line_list.resize(self.allocator, first + count);
        for (0..count - 1) |piece| list.appendAssumeCapacity(@intCast(first + piece));
        return self.line_list.items[first..];
    }

    /// The pieces of `layer` that cover.
    fn covering(self: *const Strips, layer: usize) Pieces {
        const first = if (layer > 0) self.ends[layer - 1][0] else 0;
        return .{ .first = first, .count = self.ends[layer][0] - first };
    }

    /// And those that bend: they lie behind all that cover.
    pub fn bending(self: *const Strips, layer: usize) Pieces {
        const first = if (layer > 0) self.ends[layer - 1][1] else 0;
        const behind_all: u32 = @intCast(self.piece_list.items.len);
        return .{ .first = behind_all + first, .count = self.ends[layer][1] - first };
    }

    pub fn prepare(self: *Strips) void {
        if (self.layouts[0] != null) return;
        const vertex = wgpu.WGPUShaderStage_Vertex;
        const fragment = wgpu.WGPUShaderStage_Fragment;
        self.layouts = .{ effects_draw.SceneLight.airLayout(self.device), buffers.layoutOf(self.device, "effects strips", &.{
            buffers.binding(0, vertex | fragment, .uniform),
            buffers.binding(1, vertex, .read),
            buffers.binding(2, vertex, .read),
            buffers.binding(3, vertex | fragment, .depth),
            buffers.binding(4, fragment, .pictures),
            buffers.binding(5, fragment, .pictures),
            buffers.binding(6, fragment, .linear),
            buffers.binding(7, vertex | fragment, .picture),
            buffers.binding(8, fragment, .uniform),
            buffers.binding(9, fragment, .read),
            buffers.binding(10, fragment, .linear),
        }) };
    }

    /// Send them over, before the pass that draws them begins.
    pub fn upload(self: *Strips) void {
        if (!self.any()) return;
        self.prepare();
        _ = self.lines.ensure(self.device, self.line_list.items.len * @sizeOf(Line), null);
        _ = self.pieces.ensure(self.device, (self.piece_list.items.len + self.bend_list.items.len) * 4, null);
        _ = self.smoke.ensure(self.device, 0, null);
        self.lines.write(self.queue, 0, std.mem.sliceAsBytes(self.line_list.items));
        self.pieces.write(self.queue, 0, std.mem.sliceAsBytes(self.piece_list.items));
        self.pieces.write(self.queue, self.piece_list.items.len * 4, std.mem.sliceAsBytes(self.bend_list.items));
    }

    pub fn pipelineFor(self: *Strips, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        self.prepare();
        return self.pipelines.of(self.device, &.{
            .label = "effects strips",
            .source = shader_source,
            .vertex = "vs_strip",
            .fragment = "fs_strip",
            .format = format,
            .layouts = &self.layouts,
        });
    }

    /// Whether there is a piece to draw in `layer`.
    pub fn has(self: *const Strips, layer: usize) bool {
        return self.covering(layer).count > 0;
    }

    /// Draw those of `layer` in `pass`, which draws onto a picture of
    /// `format` of the world that `scene` lights, after the particles that
    /// `drawing` has gathered: smoke of theirs that is before a strip hides it.
    pub fn draw(self: *Strips, pass: wgpu.WGPURenderPassEncoder, format: wgpu.WGPUTextureFormat, scene: *const effects_draw.SceneLight, drawing: *effects_draw.EffectsDraw, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews, layer: u32) void {
        const pieces = self.covering(layer);
        if (pieces.count == 0) return;
        var smoke: Smoke = .{};
        smoke.count = drawing.smokeBefore(.{ .layer = layer }, &smoke.list);
        self.smoke.write(self.queue, 0, std.mem.asBytes(&smoke));
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelineFor(format));
        self.drawPieces(pass, scene, drawing, behind, pictures, pieces);
    }

    /// All of them once more, their pixels counted.
    pub fn countPixels(self: *const Strips, pass: wgpu.WGPURenderPassEncoder, counting: *effects_draw.Counting, scene: *const effects_draw.SceneLight, drawing: *effects_draw.EffectsDraw, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews) void {
        if (self.piece_list.items.len == 0) return;
        counting.use(pass, self.device, &counting.strips, shader_source, "vs_strip", &self.layouts);
        self.drawPieces(pass, scene, drawing, behind, pictures, .{ .first = 0, .count = @intCast(self.piece_list.items.len) });
    }

    fn drawPieces(self: *const Strips, pass: wgpu.WGPURenderPassEncoder, scene: *const effects_draw.SceneLight, drawing: *effects_draw.EffectsDraw, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews, pieces: Pieces) void {
        // (A picture with a beam and no particle has no clouds.)
        _ = drawing.clouds.list.ensure(self.device, 0, null);
        const air = scene.airGroup(self.device, self.layouts[0]);
        defer wgpu.wgpuBindGroupRelease(air);
        const group = buffers.groupOf(self.device, "effects strips", self.layouts[1], &.{
            .{ .buffer = &drawing.look },
            .{ .buffer = &self.lines },
            .{ .buffer = &self.pieces },
            .{ .texture = behind.depth },
            .{ .texture = pictures.small },
            .{ .texture = pictures.large },
            .{ .sampler = pictures.sampler },
            .{ .texture = behind.facing },
            .{ .buffer = &self.smoke },
            .{ .buffer = &drawing.clouds.list },
            .{ .sampler = pictures.slanted },
        }, null);
        defer wgpu.wgpuBindGroupRelease(group);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, air, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 4, pieces.count, 0, pieces.first);
    }
};
