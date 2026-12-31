//! **The pictures of the 3D models on a game's screens** (docs/UI.md -> "A 3D model on a
//! screen"). Each one stands on a little stage of its own (`model_stage.zig`), is drawn from
//! there into a picture with nothing behind it, and is painted from that where its widget
//! is (`Node.picture`).
//!
//! - **Nothing is made before the first one is in sight**, neither the renderer that draws
//!   them nor a texture: a game without one has the frame it always had.
//! - **A picture is drawn again when it would look different**, at most `most_a_frame` of
//!   them a frame and those that have none yet first. One that stands still costs what an
//!   `Image` does.
//! - **The models are the game's**: its renderer lends what it has loaded for as long as
//!   these are drawn, so what stands in the game as well is loaded once.
//! - **No window waits for one**: it is drawn with what there is of its textures and its
//!   pipelines, and again until it has all that it shows. On Direct3D 12, where a driver
//!   takes seconds for one pipeline, there may be none that it could be drawn with yet:
//!   there the window waits for that one alone (`lit_ahead.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const animation = @import("../animation/animation.zig");
const asset_cache = @import("../assets/cache.zig");
const gpu_errors = @import("gpu_errors.zig");
const layout = @import("../ui/layout.zig");
const model_layout = @import("../ui/model_layout.zig");
const model_stage = @import("model_stage.zig");
const passes = @import("passes.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_renderer = @import("world_renderer.zig");
const SolidAlpha = @import("solid_alpha.zig").SolidAlpha;
const World = @import("../ecs/world.zig").World;

const log = @import("../util/log.zig").scoped(.screens);

const Allocator = std.mem.Allocator;
const ColorTarget = world_renderer.ColorTarget;
const Entity = sparse_set.Entity;
const Look = model_layout.Look;
const Node = layout.Node;
const WorldRenderer = world_renderer.WorldRenderer;
const null_entity = sparse_set.null_entity;

/// The most pictures there are at once. Two widgets that show the same share one.
pub const max_pictures = 128;
/// The most that are drawn in one frame of a window. A picture that is taken has them all.
pub const most_a_frame = 6;
/// Frames one is kept while its widget is out of sight.
const kept_frames = 120;
/// The longest side of one. Up to half of it, it is drawn twice as fine as it is painted.
const longest_side = 2048;
/// What all that draws them is told as where the passes of a frame are timed.
pub const pass_name = "screen_models";

/// The game a screen is over: where its models come from, and who is in it.
pub const Game = struct {
    world: *const World,
    /// What draws it, which lends the models it has loaded. Without one they are loaded
    /// from `root`, for the screens alone.
    renderer: ?*WorldRenderer = null,
    root: []const u8 = "",
    /// Its clips, to have in a hand what is held in it.
    clips: ?*animation.Library = null,
};

/// All that makes a picture of the same look another one.
const Shown = struct {
    width: u32 = 0,
    height: u32 = 0,
    turn: f32 = 0,
    seconds: f64 = 0,
    /// Another number when a model has been loaded, or loaded again.
    models: u32 = 0,
    /// Another number whenever something happens in the game, for somebody who is in it; 0
    /// for a file.
    game: u64 = 0,
};

pub const Picture = struct {
    /// Which look it is of.
    key: u64,
    stage: model_stage.Stage,
    /// Whether something stands on it.
    is_standing: bool = false,
    /// Who of the game that is, to look there first next time.
    who: Entity = null_entity,
    target: ?ColorTarget = null,
    /// Whether there is something to see in it.
    is_drawn: bool = false,
    /// What it was last asked to be, what it is, and whether anybody tried.
    shown: Shown = .{},
    was: Shown = .{},
    is_tried: bool = false,
    /// Whether it was drawn without something: what is still to come, as a finer level of a
    /// texture or a pipeline, or what the graphics card refused a part of.
    is_short: bool = false,
    /// Of the frame that is being drawn: its nodes' own.
    look: ?*const Look = null,
    seen_at: u64 = 0,
    drawn_at: u64 = 0,

    fn isStale(self: *const Picture) bool {
        if (!self.is_tried or self.is_short) return true;
        var was = self.was;
        if (self.stage.isStill()) was.seconds = self.shown.seconds;
        return !std.meta.eql(was, self.shown);
    }
};

pub const ModelViews = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    slots: [max_pictures]?*Picture = @splat(null),
    /// How many of these are taken.
    held: usize = 0,
    /// What draws them, made for the first one, and who lends it their models.
    small: ?*WorldRenderer = null,
    solid: ?SolidAlpha = null,
    lender: ?*const WorldRenderer = null,
    /// The lender's models when `small` last read a shader of the project's.
    shaders_of: u32 = 0,
    scratch: std.heap.ArenaAllocator,
    /// Frames so far, and pictures drawn in them.
    clock: u64 = 0,
    drawn: u64 = 0,
    has_told_full: bool = false,

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) ModelViews {
        return .{ .allocator = allocator, .device = device, .queue = queue, .scratch = .init(allocator) };
    }

    pub fn deinit(self: *ModelViews) void {
        for (&self.slots) |*slot| self.release(slot);
        self.dropRenderer();
        self.scratch.deinit();
        self.* = undefined;
    }

    /// Give every model among `nodes` that is in sight in a `width × height` frame its
    /// picture, and draw the ones that have to be.
    pub fn prepare(self: *ModelViews, game: Game, nodes: []Node, width: u32, height: u32) void {
        self.clock += 1;
        if (self.small != null and self.lender != game.renderer) self.beginAnew();
        const models = if (game.renderer orelse self.small) |loaded| loaded.assets.generation else 0;
        var is_any = false;
        for (nodes) |*node| {
            if (node.kind != .model) continue;
            node.picture = 0;
            const look = node.model orelse continue;
            if (look.name().len == 0 or !isInSight(node, width, height)) continue;
            const slot = self.slotFor(keyOf(look), shownOf(node, look, game, models)) orelse {
                if (!self.has_told_full) log.warn("more than {d} different 3D models are in sight on the screens: the others are not drawn", .{max_pictures});
                self.has_told_full = true;
                continue;
            };
            self.slots[slot].?.look = look;
            node.picture = @intCast(slot + 1);
            is_any = true;
        }
        if (is_any) {
            self.drawStale(game);
            for (nodes) |*node| {
                if (node.picture != 0 and !self.slots[node.picture - 1].?.is_drawn) node.picture = 0;
            }
        }
        self.forget();
    }

    /// The picture a node was given by the last `prepare`.
    pub fn at(self: *const ModelViews, picture: u32) ?*const ColorTarget {
        if (picture == 0 or picture > max_pictures) return null;
        const held = self.slots[picture - 1] orelse return null;
        return if (held.target) |*target| target else null;
    }

    /// Another number whenever `picture` has been drawn again.
    pub fn drawnAt(self: *const ModelViews, picture: u32) u64 {
        if (picture == 0 or picture > max_pictures) return 0;
        return if (self.slots[picture - 1]) |held| held.drawn_at else 0;
    }

    /// The slot for a look that is to be `shown` like that: another widget's of this frame
    /// that shows the very same, else one that had the look before, else a new one. Null
    /// when all of them are in sight.
    fn slotFor(self: *ModelViews, key: u64, shown: Shown) ?usize {
        var free: ?usize = null;
        var mine: ?usize = null;
        var oldest: ?usize = null;
        for (&self.slots, 0..) |*slot, index| {
            const picture = slot.* orelse {
                if (free == null) free = index;
                continue;
            };
            const is_taken = picture.seen_at == self.clock;
            if (picture.key == key) {
                const is_same = std.meta.eql(if (is_taken) picture.shown else picture.was, shown);
                if (is_taken and is_same) return index;
                if (!is_taken and (mine == null or is_same)) mine = index;
            } else if (!is_taken and (oldest == null or picture.seen_at < self.slots[oldest.?].?.seen_at)) oldest = index;
        }
        const chosen = mine orelse free orelse oldest orelse return null;
        if (mine == null) {
            self.release(&self.slots[chosen]);
            const made = self.allocator.create(Picture) catch return null;
            made.* = .{ .key = key, .stage = .init(self.allocator) };
            self.slots[chosen] = made;
            self.held += 1;
        }
        const picture = self.slots[chosen].?;
        picture.shown = shown;
        picture.seen_at = self.clock;
        return chosen;
    }

    /// Draw those that would look different by now.
    fn drawStale(self: *ModelViews, game: Game) void {
        var stale: [max_pictures]u8 = undefined;
        var count: usize = 0;
        for (self.slots, 0..) |slot, index| {
            const picture = slot orelse continue;
            if (picture.seen_at != self.clock or !picture.isStale()) continue;
            stale[count] = @intCast(index);
            count += 1;
        }
        if (count == 0) return;
        const small = self.rendererFor(game) orelse return;
        std.mem.sortUnstable(u8, stale[0..count], self, isSooner);
        if (game.renderer) |owner| std.mem.swap(asset_cache.AssetCache, &small.assets, &owner.assets);
        defer if (game.renderer) |owner| std.mem.swap(asset_cache.AssetCache, &small.assets, &owner.assets);
        // What they take of the card is theirs, and not the scene's.
        passes.beginWithin(pass_name);
        defer passes.endWithin();
        var left: usize = if (game.renderer) |owner| (if (owner.readback) count else most_a_frame) else count;
        for (stale[0..count]) |index| {
            if (left == 0) break;
            if (self.draw(self.slots[index].?, game, small)) left -= 1;
        }
    }

    /// Those nobody has seen yet, then those that have waited longest.
    fn isSooner(self: *ModelViews, left: u8, right: u8) bool {
        const first = self.slots[left].?;
        const second = self.slots[right].?;
        if (first.is_drawn != second.is_drawn) return !first.is_drawn;
        if (first.drawn_at != second.drawn_at) return first.drawn_at < second.drawn_at;
        return left < right;
    }

    /// Whether it was drawn: not while its model is on its way, and then it stays what it was;
    /// nor when there is no such model, and then it is nothing.
    fn draw(self: *ModelViews, picture: *Picture, game: Game, small: *WorldRenderer) bool {
        defer _ = self.scratch.reset(.retain_capacity);
        const look = picture.look orelse return false;
        const shown = picture.shown;
        const models = small.assets.generation;
        // Without the memory for it, it is tried again in the next frame.
        const put = self.stand(picture, look, game, small) catch .loading;
        if (put == .loading) return false;
        picture.is_tried = true;
        picture.was = shown;
        picture.was.models = models;
        picture.is_standing = put == .ready;
        picture.is_drawn = false;
        picture.is_short = false;
        if (put == .nothing) return false;

        if (picture.target) |*target| {
            if (target.width != shown.width or target.height != shown.height) {
                target.deinit();
                picture.target = null;
            }
        }
        if (picture.target == null) picture.target = ColorTarget.create(self.device, shown.width, shown.height) catch |err| {
            log.err("no picture for the 3D model \"{s}\": {s}", .{ look.name(), @errorName(err) });
            return false;
        };
        const target = &picture.target.?;
        const wide: f32 = @floatFromInt(shown.width);
        const high: f32 = @floatFromInt(shown.height);
        picture.stage.turn(shown.turn, shown.seconds, game.clips);
        var seen_from = picture.stage.camera(look, wide / high);
        const before = lackedBy(small);
        const dropped = gpu_errors.droppedSubmits();
        small.renderWithSettings(&picture.stage.world, seen_from.camera(), target, @floatCast(shown.seconds), .{}) catch |err| {
            log.err("the 3D model \"{s}\" was not drawn: {s}", .{ look.name(), @errorName(err) });
            return false;
        };
        self.solid.?.run(target.view, small.pipeline.depth_view);
        // One that something is missing from is drawn again, and one the graphics card refused a part of.
        picture.is_short = !std.meta.eql(before, lackedBy(small)) or gpu_errors.droppedSubmits() != dropped;
        picture.is_drawn = true;
        picture.drawn_at = self.clock;
        self.drawn += 1;
        return true;
    }

    /// Have on its stage what it is to show.
    fn stand(self: *ModelViews, picture: *Picture, look: *const Look, game: Game, small: *WorldRenderer) error{OutOfMemory}!model_stage.Put {
        const scratch = self.scratch.allocator();
        const models: model_stage.Models = .{ .ctx = &small.assets, .findFn = findModel };
        const is_new = !picture.is_standing or picture.was.models != small.assets.generation;
        if (look.entity.len == 0) return if (is_new) picture.stage.putModel(scratch, models, look) else .ready;
        picture.who = findNamed(game.world, look.entity, picture.who) orelse return .nothing;
        return picture.stage.putEntity(scratch, models, game.world, picture.who, look, is_new);
    }

    /// Somebody else lends the models from now on: what is shown is made of theirs.
    fn beginAnew(self: *ModelViews) void {
        self.dropRenderer();
        for (self.slots) |slot| if (slot) |picture| {
            picture.is_standing = false;
            picture.is_tried = false;
        };
    }

    /// What draws them. It reads the project's own shaders again when one of its files has
    /// changed.
    fn rendererFor(self: *ModelViews, game: Game) ?*WorldRenderer {
        if (self.small == null) {
            const made = self.allocator.create(WorldRenderer) catch return null;
            made.* = .init(self.allocator, self.device, self.queue);
            made.pipeline.config.clear_color = .{ 0, 0, 0, 0 };
            made.hide_sky = true;
            made.readback = true;
            self.small = made;
            self.solid = .init(self.device, self.queue);
            self.lender = game.renderer;
        }
        const small = self.small.?;
        small.borrows = game.renderer != null;
        if (game.renderer) |owner| {
            small.instance = owner.instance;
            if (small.custom_pipelines.count() != 0 and self.shaders_of != owner.assets.generation) small.setAssetRoot(owner.assets.root);
            self.shaders_of = owner.assets.generation;
        } else if (!std.mem.eql(u8, small.assets.root, game.root)) small.setAssetRoot(game.root);
        return small;
    }

    /// How often a draw of `small` went without a pipeline and without a level of a texture:
    /// other numbers after a picture are that it did.
    fn lackedBy(small: *const WorldRenderer) [2]u64 {
        return .{ small.pipeline.builder.lacked, if (small.assets.stream) |stream| stream.awaited else 0 };
    }

    fn dropRenderer(self: *ModelViews) void {
        if (self.solid) |*solid| solid.deinit();
        self.solid = null;
        const small = self.small orelse return;
        small.deinit();
        self.allocator.destroy(small);
        self.small = null;
    }

    /// Let go of what has been out of sight for long enough.
    fn forget(self: *ModelViews) void {
        if (self.held == 0) return;
        for (&self.slots) |*slot| {
            const picture = slot.* orelse continue;
            picture.look = null;
            if (self.clock - picture.seen_at > kept_frames) self.release(slot);
        }
    }

    fn release(self: *ModelViews, slot: *?*Picture) void {
        const picture = slot.* orelse return;
        if (picture.target) |*target| target.deinit();
        picture.stage.deinit();
        self.allocator.destroy(picture);
        slot.* = null;
        self.held -= 1;
    }
};

/// Whether any of a widget is seen in a frame of this size.
fn isInSight(node: *const Node, width: u32, height: u32) bool {
    if (!(node.drawn.zoom > 0) or !(node.drawn.seen > 0) or !node.isSeen()) return false;
    if (!(node.rect.w >= 1) or !(node.rect.h >= 1)) return false;
    const rect = node.drawn.of(node.rect);
    return rect.x < @as(f32, @floatFromInt(width)) and rect.y < @as(f32, @floatFromInt(height)) and rect.right() > 0 and rect.bottom() > 0;
}

/// Which look it is: how far it is turned, how big its picture is and what is under way are
/// not part of that.
fn keyOf(look: *const Look) u64 {
    var hasher = std.hash.Wyhash.init(5);
    for ([_][]const u8{ look.model, look.entity, look.clip }) |text| {
        hasher.update(text);
        hasher.update(&.{0});
    }
    hasher.update(std.mem.asBytes(&[_]f32{ look.pitch, look.zoom, look.aim, look.light }));
    return hasher.final();
}

/// What a widget wants to see of its look in this frame. Its box at rest says how big: one
/// on its way is the same picture painted smaller.
fn shownOf(node: *const Node, look: *const Look, game: Game, models: u32) Shown {
    const longest = @max(node.rect.w, node.rect.h);
    const fine: f32 = if (longest * 2 <= longest_side) 2 else @min(1, longest_side / longest);
    return .{
        .width = @max(1, @as(u32, @round(node.rect.w * fine))),
        .height = @max(1, @as(u32, @round(node.rect.h * fine))),
        .turn = look.yaw + node.turned,
        .seconds = node.seconds,
        .models = models,
        .game = if (look.entity.len != 0) game.world.write_revision else 0,
    };
}

/// Somebody of the game by their name, where they were the last time if they still are.
fn findNamed(world: *const World, name: []const u8, before: Entity) ?Entity {
    if (before != null_entity and world.isAlive(before)) {
        if (world.getName(before)) |found| if (std.mem.eql(u8, found, name)) return before;
    }
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        const found = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

/// `model_stage.Models` over the models a renderer has loaded.
fn findModel(ctx: *anyopaque, path: []const u8) model_stage.Models.Found {
    const assets: *asset_cache.AssetCache = @ptrCast(@alignCast(ctx));
    if (assets.mesh(path)) |found| return .{ .ready = &found.model };
    return if (assets.isPending(path)) .loading else .none;
}

test {
    _ = @import("model_views_tests.zig");
}
