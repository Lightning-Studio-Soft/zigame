//! **What each draw needs of its textures** (docs/ASSETS.md → "Streamed
//! textures"): from where its mesh stands and how closely that packs its
//! pictures, the first mip level a pixel of the frame can read. Split out of
//! `world_renderer.zig`; every function takes the `WorldRenderer` it draws with.
//!
//! - It costs nothing while every texture is whole (`Stream.asking`).
//! - A draw that is kept from frame to frame asks by turns, and in between when
//!   what it needs can be more than it said (`askInTurn`).
//! - A draw the camera does not see asks too, for what it would need where it
//!   stands, and covers nothing: there is room for it or there is not.
//! - A picture that waits for its levels, one somebody asks for or a side of a
//!   probe, says what it shows for itself: the window goes on with what its own
//!   draws said.
//! - What cannot say how near its pictures are needs every level of them: a
//!   custom shader, a mesh nobody measured, a particle.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const texture_mod = @import("../assets/texture.zig");
const texture_need = @import("../assets/texture_need.zig");
const culling = @import("culling.zig");
const forward = @import("forward_pipeline.zig");
const gpu_errors = @import("gpu_errors.zig");
const texture_stream = @import("texture_stream.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
const world_surface = @import("world_surface.zig");
const kept_draws = @import("kept_draws.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

const MaterialMaps = texture_mod.MaterialMaps;
const WorldRenderer = world_renderer.WorldRenderer;

/// How much larger than at rest a skinned mesh's box is taken: a pose reaches
/// out of it.
const pose_reach = 1.5;

/// In how many frames each kept draw is asked once: fewer than what it said is
/// remembered for (`texture_stream.patience`).
const turns = 13;
/// A draw the eye is nearer to than this many times the way it goes in a round
/// is asked in every frame. Any other needs a fifth of a level more, at most, by
/// the time its turn comes.
const close = 8;
/// So does every draw where each frame shows things this much larger than the
/// one before.
const swells = 1.01;
/// An eye that is further than this, in metres, from where the last one was, or
/// whose pixels are that many times larger or smaller, sees another picture:
/// every kept draw is asked at once.
const jump = 8;
const zoom = 1.5;

comptime {
    std.debug.assert(turns < texture_stream.patience);
}

/// The map each of `MaterialMaps.slots` holds, null for one read at its
/// largest level whatever the distance (a toon ramp, a face's shadow). A
/// surface's heights are in the ramp's place and its detail is in the face
/// shadow's, both laid out as its colour is.
const slot_maps = [MaterialMaps.slot_count]?gltf.Map{ .base_color, .metallic_roughness, .normal, .emissive, null, null, .occlusion };
const detail_slot = 5;

/// What a draw needs of its maps, but for where it stands.
pub const Need = struct {
    /// How many pictures a unit of the mesh shows, by its first UV layout as the
    /// material tiles it and by its second. 0: nobody knows, so all of them.
    first: f32 = 0,
    second: f32 = 0,
    /// How often the detail lies in one of them.
    detail: f32 = 1,
    /// `first` is by the metre, however large the mesh stands.
    in_metres: bool = false,
    /// Its maps are laid larger far off (`Look.far_step`).
    far: bool = false,
    /// It has a surface of its own, whose heights and detail are where a toon
    /// ramp and a face's shadow would be.
    surfaced: bool = false,
    /// The maps that lie by the second layout.
    second_uv: gltf.MapSet = .empty,

    pub fn of(mesh: *const forward.MeshBuffer, material: *const world_materials.ResolvedMaterial) Need {
        const surface = &material.surface;
        // A shader of the game's own reads them as it likes.
        const known = material.custom == null;
        const tiled = tiling(material.params.uv_scale);
        return .{
            .first = if (!known) 0 else if (surface.mapping == .mesh) mesh.uv_density[0] * tiled else tiled,
            .second = if (known) mesh.uv_density[1] else 0,
            .detail = surface.detail_scale,
            .in_metres = surface.mapping != .mesh,
            .far = surface.far_step > 0,
            .surfaced = !surface.parts().eql(.empty),
            .second_uv = material.maps.second_uv,
        };
    }
};

/// The box a draw is asked in that can leave its mesh's, null when nobody
/// measured that either.
pub fn boxOf(mesh: *const forward.MeshBuffer) ?culling.Box {
    return widened(mesh.rest_box orelse return null);
}

/// How far the asking of the kept draws is (`askInTurn`).
pub const Turns = struct {
    /// The first row the next frame asks.
    next: usize = 0,
    /// Every row was asked since the last round was over.
    whole: bool = false,
    /// The last frame that drew from the table asked.
    begun: bool = false,
    /// This one asks every row.
    all: bool = false,
    /// When a frame of the window last asked (`Stream.frame`).
    last: u32 = 0,
    /// From where, and `readPixel` of its view.
    eye: [3]f32 = @splat(std.math.inf(f32)),
    pixel: f32 = 0,
    /// The entities whose rows were made or moved since rows were last asked.
    touched: std.ArrayList(Entity) = .empty,

    /// How much a pixel takes of a picture a metre ahead: less than it covers
    /// where textures are read sharper, so a scene drawn at half its size asks
    /// for what the whole one asked for (docs/RENDERING.md → "Render scale").
    fn readPixel(view: *const texture_need.View) f32 {
        return view.pixel * @exp2(view.bias);
    }

    /// What was heard is of rows there are no more.
    fn reset(self: *Turns) void {
        const touched = self.touched;
        self.* = .{ .touched = touched };
        self.touched.clearRetainingCapacity();
    }

    /// How near the eye of `view` a row is asked in every frame; null when the
    /// picture is another than the last one. One of a few frames ago that comes
    /// back is another too: what moved since has not said what it shows there.
    fn reachIn(self: *Turns, view: *const texture_need.View) ?f32 {
        var squared: f32 = 0;
        for (self.eye, view.eye) |was, is| squared += (was - is) * (was - is);
        const way = @sqrt(squared);
        const before = self.pixel;
        const pixel = readPixel(view);
        self.eye = view.eye;
        self.pixel = pixel;
        if (!(way <= jump and pixel <= before * zoom and before <= pixel * zoom)) return null;
        return if (before > pixel * swells) std.math.inf(f32) else way * turns * close;
    }
};

/// The camera of the frame about to be collected: `size` is what its scene is
/// drawn at, `bias` how many levels sharper or softer it reads its textures.
pub fn beginTextures(self: *WorldRenderer, view_proj: math.Mat, eye: math.Vec, size: *const FrameSize, bias: f32) void {
    self.texture_view = .of(view_proj, .{ eye[0], eye[1], eye[2] }, size.width, size.height, bias);
    if (self.assets.stream) |stream| stream.begin();
    self.assets.watchRoom();
}

/// Whether the frame has to be collected again, because it is one that waits
/// for its textures and something it drew with has changed: a picture that is
/// read back has the levels it shows, and a host that loads as it goes has
/// everything from the first frame on. A picture that cannot have them is none:
/// it fails (after a lost device, where it is read back).
pub fn texturesChanged(self: *WorldRenderer) error{TextureUploadDropped}!bool {
    if (self.assets.ranOut()) return true;
    const stream = self.assets.stream orelse return false;
    if (!waitsForLevels(self, stream)) return false;
    const began = self.work.begin(true);
    const changed = self.assets.settleStreamed(!self.readback);
    // With nothing to bring, asking is a part of the picture.
    if (changed) self.work.end(.loading, began);
    const now = self.assets.stream orelse return changed;
    if (now.dropped and self.readback and !gpu_errors.deviceLost()) return error.TextureUploadDropped;
    if (changed) now.begin();
    return changed;
}

/// Ask for the levels `mesh` shows of `material`'s maps where `model` puts it.
/// `bounds` is its box, null when it can leave it.
pub fn askTextures(self: *WorldRenderer, mesh: *const forward.MeshBuffer, material: *const world_materials.ResolvedMaterial, model: math.Mat, bounds: ?culling.Box, in_view: bool) void {
    const stream = self.assets.stream orelse return;
    if (!stream.asking) return;
    askWhole(material.surface.mask, in_view, texture_stream.Streamed.ask);
    if (!isStreamed(&material.maps)) return;
    const need = Need.of(mesh, material);
    askFor(&self.texture_view, &material.maps, &need, bounds orelse boxOf(mesh), model, in_view, texture_stream.Streamed.ask);
}

/// The same for many copies of `mesh`, as `seen` has them all.
pub fn askCopies(self: *WorldRenderer, mesh: *const forward.MeshBuffer, material: *const world_materials.ResolvedMaterial, seen: texture_need.Sight) void {
    const stream = self.assets.stream orelse return;
    if (!stream.asking or !isStreamed(&material.maps)) return;
    const need = Need.of(mesh, material);
    askSeen(&self.texture_view, &material.maps, &need, seen, seen.cover > 0, texture_stream.Streamed.ask);
}

/// Whether any of `maps` has levels that come and go.
pub fn isStreamed(maps: *const MaterialMaps) bool {
    for (maps.slots()) |slot| if (slot) |map| if (map.stream != null) return true;
    return false;
}

/// Ask for every level of `map`, which is read at its largest one whatever the
/// distance.
fn askWhole(map: ?*const texture_mod.Texture, in_view: bool, comptime ask: fn (*texture_stream.Streamed, f32, f32) void) void {
    const record = (map orelse return).stream orelse return;
    ask(record, 0, unknownCover(in_view));
}

/// What a draw covers when nobody can say how much that is.
fn unknownCover(in_view: bool) f32 {
    return if (in_view) texture_stream.unknown_cover else 0;
}

fn askFor(view: *const texture_need.View, maps: *const MaterialMaps, need: *const Need, box: ?culling.Box, model: math.Mat, in_view: bool, comptime ask: fn (*texture_stream.Streamed, f32, f32) void) void {
    const seen: texture_need.Sight = if (box) |there| texture_need.sightOf(view, there, model, in_view) else .{ .pixel = 0, .cover = unknownCover(in_view) };
    askSeen(view, maps, need, seen, in_view, ask);
}

fn askSeen(view: *const texture_need.View, maps: *const MaterialMaps, need: *const Need, seen: texture_need.Sight, in_view: bool, comptime ask: fn (*texture_stream.Streamed, f32, f32) void) void {
    for (maps.slots(), slot_maps, 0..) |slot, map, index| {
        const record = (slot orelse continue).stream orelse continue;
        const read_as = map orelse if (need.surfaced) .base_color else {
            askWhole(slot, in_view, ask);
            continue;
        };
        const second = need.second_uv.contains(read_as);
        const density = if (second) need.second else if (need.in_metres) need.first * seen.wider else need.first;
        const often = if (index == detail_slot) need.detail else 1;
        const level = seen.levelOf(density * often, record.size_log, view.bias);
        ask(record, if (second or index == detail_slot or !need.far) level else world_surface.farLevel(level, record.size_log, view), seen.cover);
    }
}

/// Whether the frame's picture is not drawn before it has the levels it shows.
/// A 3D model on a screen is, over a window that goes on while it loads: it is
/// drawn again for them (`Stream.awaited`).
fn waitsForLevels(self: *const WorldRenderer, stream: *const texture_stream.Stream) bool {
    if (self.borrows and self.assets.loading == .background) return false;
    return self.readback or (self.assets.loading == .synchronous and stream.fresh);
}

/// Whether the picture is not the window's own: one that somebody asks for, or a
/// side of a probe.
fn isAside(self: *const WorldRenderer) bool {
    return self.readback or self.capturing;
}

/// Whether the kept draws say which levels they need in this frame
/// (`askInTurn`): null when not, else round the eye the ball in which they do so
/// in every one.
pub fn beginTurn(self: *WorldRenderer) ?culling.Sphere {
    const state = &self.kept.turns;
    const stream = self.assets.stream orelse {
        state.reset();
        return null;
    };
    if (!stream.asking) {
        state.reset();
        return null;
    }
    const waits = waitsForLevels(self, stream);
    if (self.capturing and !waits) {
        // The picture's own rows ask for this one too (`askRow`), once they do.
        if (!state.begun) stream.complete = false;
        return null;
    }
    // What the window's draws said holds over a few pictures somebody asks for,
    // and not over a film.
    if (self.readback and stream.frame -% state.last > turns) state.reset();
    const reach = if (isAside(self)) null else state.reachIn(&self.texture_view);
    // What the kept draws of whoever lent them asked for stays theirs.
    if (!state.begun and !self.borrows) stream.turn(.never);
    state.all = waits or !state.begun or reach == null;
    if (!isAside(self)) {
        state.begun = true;
        state.last = stream.frame;
    }
    return .{ .center = self.texture_view.eye, .radius = if (state.all) 0 else reach.? };
}

/// Have the kept draws say which levels they need, once `look` has said which of
/// them are seen: every one of them, for a picture that waits for its levels and
/// for one the last frames say nothing of; or those whose turn it is, and those
/// that were made or moved. One that comes into the picture or has other
/// pictures (`askUnsaid`), or that the eye is moving past (`askAgain`), is asked
/// as it is picked.
pub fn askInTurn(self: *WorldRenderer) void {
    const stream = self.assets.stream orelse return;
    const state = &self.kept.turns;
    const table = &self.kept.table;
    const total = table.rows.len;
    const rows = table.rows.slice();
    if (isAside(self)) {
        // The window hears in its next frame of what moved until then.
        for (rows.items(.flags), 0..) |flags, row| if (flags.used) askHere(self, @intCast(row), texture_stream.Streamed.ask);
        return;
    }
    defer state.touched.clearRetainingCapacity();
    if (state.all) {
        stream.turn(if (state.whole) .next else .again);
        askRows(self, 0, total);
        state.whole = true;
        state.next = 0;
        return;
    }
    for (state.touched.items) |entity| {
        var row = table.states.items[entity].first;
        while (row != kept_draws.none) : (row = rows.items(.next)[row]) {
            const flags = &rows.items(.flags)[row];
            // What it said before it moved out of sight is asked anew once it is seen.
            if (!rows.items(.seen)[row].drawn) flags.sighted = false else if (flags.sighted) self.askAgain(row);
        }
    }
    const end = @min(state.next + total / turns + 1, total);
    askRows(self, state.next, end);
    state.next = end;
    if (end < total) return;
    stream.turn(.next);
    state.whole = false;
    state.next = 0;
}

/// There are other kept draws now: what those before them asked for is over.
pub fn forgetTurns(self: *WorldRenderer) void {
    if (!self.kept.turns.begun) return;
    self.kept.turns.reset();
    if (self.assets.stream) |stream| stream.turn(.never);
}

fn askRows(self: *WorldRenderer, first: usize, end: usize) void {
    const rows = self.kept.table.rows.slice();
    for (rows.items(.flags)[first..end], first..) |flags, row| if (flags.used) askRow(self, @intCast(row));
}

/// Ask for what the row at `row` shows, where it is in this frame: it counts
/// until its next turn.
fn askRow(self: *WorldRenderer, row: u32) void {
    const rows = self.kept.table.rows.slice();
    const drawn = rows.items(.seen)[row].drawn;
    rows.items(.flags)[row].sighted = drawn;
    rows.items(.spoke)[row] = drawn;
    askHere(self, row, texture_stream.Streamed.askKept);
}

/// Ask for what the row at `row` shows and has not said: it came into the
/// picture, or there are other pictures on it. That counts until its next turn
/// too, unless it has said since its last one how much it covers. Then it speaks
/// for this frame alone, and does so in each until its turn, as a draw does that
/// is not kept: what has another picture in every frame would else count for
/// what it covers as many times as a round has frames.
pub fn askUnsaid(self: *WorldRenderer, row: u32) void {
    if (self.kept.table.rows.items(.spoke)[row]) askHere(self, row, texture_stream.Streamed.ask) else askRow(self, row);
}

/// What the row at `row` shows in this frame. A probe that captures every frame
/// sees it too, from where it is and whichever way.
fn askHere(self: *const WorldRenderer, row: u32, comptime ask: fn (*texture_stream.Streamed, f32, f32) void) void {
    askFrom(self, &self.texture_view, row, self.kept.table.rows.items(.seen)[row].drawn, ask);
    var probes = self.shownCaptures().valueIterator();
    while (probes.next()) |capture| if (capture.sees) |*view| askFrom(self, view, row, false, ask);
}

/// Ask once more for a row that may show more than when its turn was. What it
/// covers it has said.
pub fn askAgain(self: *WorldRenderer, row: u32) void {
    askFrom(self, &self.texture_view, row, true, texture_stream.Streamed.askLevel);
}

fn askFrom(self: *const WorldRenderer, view: *const texture_need.View, row: u32, in_view: bool, comptime ask: fn (*texture_stream.Streamed, f32, f32) void) void {
    const table = &self.kept.table;
    const rows = table.rows.slice();
    const pictures = &table.batches.items[rows.items(.batch)[row]].pictures;
    if (!pictures.streamed) return;
    askWhole(pictures.mask, in_view, ask);
    const making = &rows.items(.making)[row];
    askFor(view, &pictures.maps, &making.need, making.bounds orelse pictures.box, rows.items(.instance)[row].modelMatrix(), in_view, ask);
}

/// How many times more of a picture a tiled surface shows a metre.
fn tiling(scale: [2]f32) f32 {
    return @sqrt(@abs(scale[0] * scale[1]));
}

fn widened(box: culling.Box) culling.Box {
    const middle = box.center();
    var out = box;
    for (&out.min, &out.max, middle) |*low, *high, at| {
        low.* = at + (low.* - at) * pose_reach;
        high.* = at + (high.* - at) * pose_reach;
    }
    return out;
}

test {
    _ = @import("texture_stream_render_tests.zig");
    _ = @import("kept_textures_render_tests.zig");
}
