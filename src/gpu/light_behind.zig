//! **Light that bounces comes in behind the frames of a live window**
//! (docs/RENDERING.md → "Bounced light"). Its passes, and the form of every
//! surface that reads it, take a slow driver half a minute, and a window that
//! stands still for that long looks broken. So a frame that is to have this light
//! waits for it for a second at most (`ready`), and is drawn without until **all**
//! of it is there: the same picture as with `Environment.bounced_light` off.
//!
//! What it takes, on the workers of `pipeline_builder.zig`:
//! - the passes of the probes and of the light's picture (`Pass`);
//! - the twin of every pipeline that the frames are drawn through without it
//!   (`pipeline_share.Twin`), whatever kind it is. A frame asks for these by
//!   itself once the light is on, and finds them there.
//!
//! Then the probes learn for a while, unseen (`BouncedLight.learnAhead`), and the
//! light comes in over two thirds of a second (`Field.shows`). So does another `Quality`
//! while a game runs: the frames keep the one they have until it is ready.
//!
//! What comes into a scene that has the light has it from its first picture on:
//! a frame waits for a pipeline that nothing foresaw, as it does without.
//! A picture that is read back, a film and a measurement wait for everything.
const std = @import("std");
const wgpu = @import("wgpu");
const components = @import("../components/mod.zig");
const loading = @import("../assets/loader.zig");
const blocking_io = @import("../util/blocking_io.zig");
const bounced_light = @import("bounced_light.zig");
const forward = @import("forward_pipeline.zig");
const light_picture = @import("light_picture.zig");
const lit_ahead = @import("lit_ahead.zig");
const meanwhile = @import("meanwhile.zig");
const pipeline_share = @import("pipeline_share.zig");
const LightProbes = @import("light_probes.zig").LightProbes;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Wanted = components.EnvironmentBouncedLight;

/// Milliseconds the first picture of a scene waits for the light, at most.
pub const patience_ms = 1000;
/// And for the pass that takes longest, which is made alone and first: a driver
/// that has kept it has kept the others, and one that has not needs its processors
/// for the picture without.
const trial_ms = 250;
/// Rounds the probes learn for before anybody sees them, and the pictures they
/// have for it at most.
const hidden_rounds = 32;
const hidden_pictures = 120;
/// Milliseconds after its last frame in which a window counts as one that is looked at. A hidden one draws none, and there
/// the light never comes in.
const looked_at_ms = 10_000;

const Pass = struct {
    job: loading.Job = .{ .run = run },
    coming: *Coming,
    place: usize,

    fn run(job: *loading.Job, _: std.Io) void {
        const self: *Pass = @fieldParentPtr("job", job);
        pipeline_share.ordered = true;
        defer pipeline_share.ordered = false;
        self.coming.make(self.place);
    }
};

const Twin = struct {
    job: loading.Job = .{ .run = run },
    device: wgpu.WGPUDevice,
    twin: *pipeline_share.Twin,

    fn run(job: *loading.Job, _: std.Io) void {
        const self: *Twin = @fieldParentPtr("job", job);
        pipeline_share.ordered = true;
        defer pipeline_share.ordered = false;
        pipeline_share.makeTwin(self.device, self.twin);
    }
};

/// The most twins in hand: as many as there are workers.
const most_twins = loading.max_workers;

/// Light that is asked for and not shown yet.
pub const Coming = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    field: *bounced_light.Field,
    /// The passes of its picture, which are the renderer's when it has none of its own.
    picture: light_picture.LightPicture,
    base: forward.PipelineBase,
    passes: [pictures + LightProbes.pipeline_count]Pass = undefined,
    /// How many of them the workers have been given.
    handed: usize = 0,
    twins: [most_twins]?Twin = @splat(null),
    /// Pictures it has learned for.
    learned: u32 = 0,
    /// The one that left before this one, while a worker still has a part of it.
    next: ?*Coming = null,
    /// When it was first asked for (`now`).
    asked_at: i96,

    const pictures = light_picture.LightPicture.pipeline_count;

    /// The longest first: whoever waits for all of them waits for that one.
    const longest = @backingInt(light_picture.Step.far);

    fn create(renderer: *WorldRenderer, wanted: Wanted) !*Coming {
        const self = try renderer.allocator.create(Coming);
        errdefer renderer.allocator.destroy(self);
        const field = try bounced_light.newField(renderer, wanted, .live);
        self.* = .{
            .allocator = renderer.allocator,
            .device = renderer.device,
            .field = field,
            .picture = .init(&renderer.pipeline, field.collector.scene.layout),
            .base = renderer.pipeline.base(),
            .asked_at = now(),
        };
        for (&self.passes, 0..) |*pass, index| pass.* = .{ .coming = self, .place = if (index == 0) longest else if (index <= longest) index - 1 else index };
        // Two of the processors are the frames': one draws, one is the system's.
        const builder = &renderer.pipeline.builder;
        const cores = std.Thread.getCpuCount() catch 1;
        if (builder.workers == null) builder.least = @max(builder.least, @min(loading.max_workers, cores -| 1));
        return self;
    }

    /// When no worker has a part of it.
    fn destroy(self: *Coming) void {
        self.picture.deinit();
        self.field.destroy();
        self.allocator.destroy(self);
    }

    fn make(self: *Coming, place: usize) void {
        if (place < pictures) {
            if (!self.picture.hasPipeline(true, true, self.field.probes.shape.asks.apart, place)) self.picture.makePipeline(self.base, place);
            return;
        }
        self.field.probes.makePipeline(self.field.collector.scene.layout, place - pictures);
    }

    /// Whether the workers have made every pass.
    pub fn hasPasses(self: *const Coming) bool {
        if (self.handed < self.passes.len) return false;
        for (&self.passes) |*pass| if (!pass.job.isIdle()) return false;
        return true;
    }

    /// Whether nothing is missing of what the frames are drawn through.
    fn isWhole(self: *Coming, renderer: *const WorldRenderer) bool {
        return self.hasPasses() and self.inHand() == 0 and !renderer.pipeline.builder.busy() and
            pipeline_share.twinsLeft(self.device, renderer.bounced.behind.since) == 0;
    }

    fn inHand(self: *Coming) usize {
        var count: usize = 0;
        for (self.passes[0..self.handed]) |*pass| count += @intFromBool(!pass.job.isIdle());
        for (&self.twins) |*slot| if (slot.*) |*twin| {
            if (twin.job.isIdle()) slot.* = null else count += 1;
        };
        return count;
    }

    /// Give the workers passes that are missing, until they have `most` parts of it in hand.
    fn handPasses(self: *Coming, renderer: *WorldRenderer, most: usize) void {
        var in_hand = self.inHand();
        while (in_hand < most and self.handed < self.passes.len) : (in_hand += 1) {
            if (!renderer.pipeline.builder.lend(&self.passes[self.handed].job)) return;
            self.handed += 1;
        }
    }

    /// And then the twins of what the frames have asked for.
    fn handTwins(self: *Coming, renderer: *WorldRenderer, most: usize) void {
        var in_hand = self.inHand();
        for (&self.twins) |*slot| {
            if (in_hand >= most) return;
            if (slot.* != null) continue;
            const twin = pipeline_share.nextTwin(self.device, renderer.bounced.behind.since) orelse return;
            slot.* = .{ .device = self.device, .twin = twin };
            if (!renderer.pipeline.builder.lend(&slot.*.?.job)) {
                pipeline_share.dropTwin(twin);
                slot.* = null;
                return;
            }
            in_hand += 1;
        }
    }

    /// Take back what no worker has begun. Whether that is all.
    fn takeBack(self: *Coming, renderer: *WorldRenderer) bool {
        const workers = renderer.pipeline.builder.workers orelse return true;
        for (self.passes[0..self.handed]) |*pass| _ = workers.cancel(&pass.job);
        for (&self.twins) |*slot| if (slot.*) |*twin| if (workers.cancel(&twin.job)) {
            pipeline_share.dropTwin(twin.twin);
            slot.* = null;
        };
        self.handed = self.passes.len;
        return self.inHand() == 0;
    }

    /// Wait for what a worker has in hand.
    fn claim(self: *Coming, renderer: *WorldRenderer) void {
        if (self.takeBack(renderer)) return;
        const workers = renderer.pipeline.builder.workers.?;
        for (&self.passes) |*pass| workers.claim(&pass.job, workers.io);
        for (&self.twins) |*slot| if (slot.*) |*twin| workers.claim(&twin.job, workers.io);
    }
};

/// What a window has of it, in `BouncedLight`.
pub const Behind = struct {
    coming: ?*Coming = null,
    /// Those that nobody waits for any more, while a worker has a part of them.
    leaving: ?*Coming = null,
    /// What the frames show of it now.
    shown: Wanted = .off,
    /// `pipeline_share.now` when the renderer began: what others drew with is not its own.
    since: u64 = 0,
    /// Whether its device's pipelines are kept (`pipeline_share.isKept`), which a host says before its renderer begins.
    kept: bool = false,
    /// Milliseconds a scene's first picture waits for it; null: for as long as it takes,
    /// which is for whoever shows a recording, and for a test.
    patience: ?u32 = patience_ms,
    /// When the window's last frame was drawn (`now`), or before the first one when a picture was first asked for.
    drawn_at: i96 = 0,

    pub fn deinit(self: *Behind, renderer: *WorldRenderer) void {
        self.leave(renderer);
        while (self.leaving) |left| {
            self.leaving = left.next;
            left.claim(renderer);
            left.destroy();
        }
        self.* = .{};
    }

    /// Whether a worker has a part of it in hand, which whoever ends the renderer waits for.
    pub fn isAtWork(self: *const Behind) bool {
        if (self.leaving != null) return true;
        const coming = self.coming orelse return false;
        return coming.inHand() > 0;
    }

    /// Nobody waits for what comes any more.
    fn leave(self: *Behind, renderer: *WorldRenderer) void {
        const coming = self.coming orelse return;
        self.coming = null;
        if (coming.takeBack(renderer)) return coming.destroy();
        coming.next = self.leaving;
        self.leaving = coming;
    }

    fn sweep(self: *Behind) void {
        var link = &self.leaving;
        while (link.*) |left| {
            if (left.inHand() > 0) {
                link = &left.next;
                continue;
            }
            link.* = left.next;
            left.destroy();
        }
    }
};

/// Whether `renderer` draws a window whose frames go on without the light: one that loads
/// beside them, on a device whose pipelines are kept.
fn follows(renderer: *const WorldRenderer) bool {
    if (comptime !lit_ahead.possible) return false;
    if (renderer.assets.loading != .background or renderer.measured or renderer.readback or renderer.path_traced != null) return false;
    return !renderer.pipeline.builder.alone and renderer.bounced.behind.kept;
}

/// What the picture that `renderer` draws next shows of the light that a scene asks for.
pub fn shownOf(renderer: *const WorldRenderer, wanted: Wanted) Wanted {
    // A photo with a window's light has what that shows, and so has a picture that waits for no more.
    if (wanted != .off and (renderer.bounced.use == .photo or renderer.bounced.as_window)) return renderer.bounced.behind.shown;
    return if (wanted != .off and follows(renderer)) renderer.bounced.behind.shown else wanted;
}

/// A frame begins that `wanted` is asked of: what it shows. Not a reflection probe's own.
pub fn begin(renderer: *WorldRenderer, wanted: Wanted) !Wanted {
    const self = &renderer.bounced.behind;
    if (comptime !lit_ahead.possible) return wanted;
    defer renderer.pipeline.ahead.waits = self.coming != null;
    self.sweep();
    if (!follows(renderer)) {
        if (renderer.bounced.use == .live) {
            self.leave(renderer);
            self.shown = wanted;
        }
        return wanted;
    }
    if (wanted == .off) {
        self.leave(renderer);
        self.shown = .off;
        return .off;
    }
    if (self.shown == wanted) {
        self.leave(renderer);
        return wanted;
    }
    const coming = try ensure(renderer, wanted) orelse {
        // It was shown a moment ago: all of it is there still.
        renderer.bounced.live.?.beginAt(renderer.frame_time);
        self.shown = wanted;
        return wanted;
    };
    const learned = coming.learned >= hidden_pictures or (coming.learned > 0 and coming.field.probes.hasLearned(@min(hidden_rounds, renderer.bounced.rounds)));
    if (learned and coming.isWhole(renderer)) {
        take(renderer, coming, self.shown == .off);
        self.shown = wanted;
    }
    return self.shown;
}

/// The one that comes, made if there is none; null where the light has all it needs.
fn ensure(renderer: *WorldRenderer, wanted: Wanted) !?*Coming {
    const self = &renderer.bounced.behind;
    if (self.coming) |coming| {
        if (coming.field.quality == wanted) return coming;
        self.leave(renderer);
    }
    if (renderer.bounced.live) |field| if (field.quality == wanted and self.shown == .off and field.learned > 0) return null;
    self.coming = try .create(renderer, wanted);
    return self.coming.?;
}

/// From this frame on it is what the window shows; `slowly` where that showed none.
fn take(renderer: *WorldRenderer, coming: *Coming, slowly: bool) void {
    const self = &renderer.bounced;
    // Where it has some of its own they find the rest of theirs kept.
    if (renderer.light_picture == null) renderer.light_picture = coming.picture else coming.picture.deinit();
    const field = coming.field;
    if (slowly) field.beginAt(renderer.frame_time);
    self.replaceLive(&renderer.pipeline, field);
    self.behind.coming = null;
    coming.allocator.destroy(coming);
    // What it asks for now is kept, so a frame that makes it waits for nothing. One that
    // had it made beside itself would show things without for a moment.
    renderer.pipeline.builder.beside = false;
    // What the scene hides is gone over once more, for the pipelines with this light.
    renderer.warmed.whole = false;
}

/// A new scene that asks for `wanted` is about to be shown, by a host that waits for it: whether
/// its first picture has the light. It has where the driver has kept what that takes.
pub fn ready(renderer: *WorldRenderer, wanted: Wanted, wait: bool) bool {
    const self = &renderer.bounced.behind;
    if (wanted == .off or !follows(renderer)) return true;
    if (self.shown == wanted) return true;
    defer renderer.pipeline.ahead.waits = self.coming != null;
    // One that comes already was waited for, and is no quicker now.
    const before = self.coming;
    // With no room for it the frame tells.
    const coming = (ensure(renderer, wanted) catch return true) orelse {
        self.shown = wanted;
        return true;
    };
    if (!wait or (coming == before and self.patience != null)) return false;
    const began = now();
    if (self.patience) |all| if (!waitFor(renderer, coming, 1, @min(all, trial_ms), began)) return false;
    if (!waitFor(renderer, coming, loading.max_workers, self.patience, began)) return false;
    take(renderer, coming, false);
    self.shown = wanted;
    return true;
}

/// Whether a picture that is read back beside the window's frames can have the light that its world asks for. It waits for
/// that as a scene's first picture does, a second at most: in the window's thread all of it would hold the window.
pub fn reaches(renderer: *WorldRenderer, wanted: Wanted) bool {
    const self = &renderer.bounced.behind;
    if (wanted == .off or self.shown == wanted or !follows(renderer)) return true;
    const asked = now();
    // A project that has just opened has drawn none yet, and is looked at all the same.
    if (self.drawn_at == 0) self.drawn_at = asked;
    // Nobody sees a hidden window stand still. One where another agent's view has the whole pane does stand still, but no frame of its own would
    // bring the light either.
    if (asked - self.drawn_at > looked_at_ms * std.time.ns_per_ms) return true;
    defer renderer.pipeline.ahead.waits = self.coming != null;
    // With no room for it the picture tells.
    const coming = (ensure(renderer, wanted) catch return true) orelse return true;
    if (coming.isWhole(renderer)) return true;
    // The second is over once for all pictures: what comes for longer is no quicker for being waited for.
    if (asked - coming.asked_at > patience_ms * std.time.ns_per_ms) return false;
    return waitFor(renderer, coming, 1, trial_ms, coming.asked_at) and waitFor(renderer, coming, loading.max_workers, patience_ms, coming.asked_at);
}

/// Whether all of it is there within `patience` of `began`, or with one at a time the first pass.
fn waitFor(renderer: *WorldRenderer, coming: *Coming, most: usize, patience: ?u32, began: i96) bool {
    const waited: pipeline_share.Wait = .begin();
    defer waited.end();
    const builder = &renderer.pipeline.builder;
    while (true) {
        if (most > 1 or coming.handed == 0) coming.handPasses(renderer, most);
        if (most > 1) coming.handTwins(renderer, most);
        if (if (most > 1) coming.isWhole(renderer) else coming.handed > 0 and coming.passes[0].job.isIdle()) return true;
        // No thread was to be had: the frames make what they need themselves.
        if (builder.alone) return false;
        if (patience) |all| if (now() - began > @as(i96, all) * std.time.ns_per_ms) return false;
        if (meanwhile.hook) |answer| answer();
        std.Io.sleep(blocking_io.io(), .fromMilliseconds(1), .awake) catch {};
        builder.begin(renderer.allocator, true);
    }
}

fn now() i96 {
    return std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds;
}

/// A frame of a live window is drawn, and all that it needed is made: the workers go on with
/// what the light lacks.
pub fn end(renderer: *WorldRenderer) void {
    const self = &renderer.bounced.behind;
    if (comptime !lit_ahead.possible) return;
    if (renderer.bounced.use == .live) self.drawn_at = now();
    const coming = self.coming orelse return;
    const builder = &renderer.pipeline.builder;
    if (!renderer.pipeline.watched or !builder.beside or builder.busy()) return;
    // A hard sun's lean pipeline, which no frame waits for, takes no place of the light's.
    const unasked = if (renderer.pipeline.soft_sun or !renderer.pipeline.hasLean()) 0 else builder.ahead;
    const most = lit_ahead.mostAhead(builder.crew()) -| (builder.inHand() -| unasked);
    coming.handPasses(renderer, most);
    coming.handTwins(renderer, most);
}

/// Have made what the light lacks so far, between two frames of a test. The one before is the
/// window's: after a picture that was asked for the workers are given nothing.
pub fn finish(renderer: *WorldRenderer) void {
    const coming = renderer.bounced.behind.coming orelse return;
    const builder = &renderer.pipeline.builder;
    std.debug.assert(builder.beside);
    const workers = builder.workers.?;
    while (coming.handed < coming.passes.len or coming.inHand() > 0 or pipeline_share.twinsLeft(coming.device, renderer.bounced.behind.since) > 0) {
        coming.handPasses(renderer, loading.max_workers);
        coming.handTwins(renderer, loading.max_workers);
        for (&coming.passes) |*pass| workers.claim(&pass.job, workers.io);
        for (&coming.twins) |*slot| if (slot.*) |*twin| workers.claim(&twin.job, workers.io);
    }
}
