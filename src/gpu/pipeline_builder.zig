//! **Pipelines made beside the frame** (docs/RENDERING.md → "Spikes").
//!
//! The pipelines of surfaces with depth, detail or wear, of lit decals, and of
//! what a decal or a reflection has to know of a surface are made as something
//! first asks for them, and where the driver has none of them kept one takes up
//! to half a second. A live window hands them to worker threads and draws on
//! without: a surface as if it had none of that, a lit decal not at all. Any
//! other picture makes them, or waits for the ones being made, before it draws.
//!
//! The plain lit pipelines are among the orders where the driver compiles slowly
//! (`lit_ahead.zig`): those no frame has asked for, so nothing here waits for
//! them but `waitAhead`.
//!
//! There too all that asks for a soft sun is ordered here once the sun turns soft in
//! play, and what was made for a hard one draws until it is there (`behind`).
//!
//! A worker gets an `Order` with all it reads in it, so the renderer may move in
//! memory meanwhile. The frame's own thread takes over what is done, at its
//! start alone (`begin`): what one frame asks for is there in the next at the
//! earliest.
const std = @import("std");
const wgpu = @import("wgpu");
const loading = @import("../assets/loader.zig");
const crowd_draw = @import("crowd_draw.zig");
const custom_ahead = @import("custom_ahead.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const height_ground = @import("height_ground.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const LitVariant = @import("forward_pipeline.zig").LitVariant;
const lit_ahead = @import("lit_ahead.zig");
const meanwhile = @import("meanwhile.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_contact = @import("shadow_contact.zig");
const surface_pass = @import("post_reflection_surface.zig");
const surface_pipeline = @import("surface_pipeline.zig");

/// All that one pipeline is made from. The file of its kind makes it.
pub const Recipe = union(enum) {
    surface: surface_pipeline.Recipe,
    pass: surface_pass.Recipe,
    decal: decal_pipeline.Recipe,
    layered: layered_pipeline.Recipe,
    ground: height_ground.Recipe,
    crowd: crowd_draw.Recipe,
    contact: shadow_contact.Recipe,
    custom: custom_ahead.Recipe,
    fur: @import("fur_pipeline.zig").Recipe,
    fur_velocity: @import("velocity_pass.zig").FurRecipe,
    water: @import("water_pipeline.zig").Recipe,
    /// Of `lit_ahead.zig`: no frame has asked for it.
    lit: lit_ahead.Recipe,

    fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        return switch (self.*) {
            inline else => |*recipe| recipe.make(),
        };
    }

    /// Give back what it alone holds: a copy of a game's file.
    fn deinit(self: *const Recipe) void {
        if (self.* == .custom) self.custom.deinit();
    }
};

/// The place of one pipeline: nobody asked for it yet, it is being made, or it
/// is there.
pub const Slot = struct {
    pipeline: wgpu.WGPURenderPipeline = null,
    order: ?*Order = null,

    pub fn release(self: *Slot) void {
        if (self.pipeline) |made| pipeline_share.releaseRenderPipeline(made);
        self.* = .{};
    }
};

const Order = struct {
    job: loading.Job = .{ .run = run },
    recipe: Recipe,
    pipeline: wgpu.WGPURenderPipeline = null,
    /// It is made, and the frame's own thread knows.
    done: bool = false,
    /// No frame needs it yet (`Builder.later`).
    later: bool = false,
    /// The workers have it. One that is for later is kept back until they have
    /// little to do (`Builder.handOut`).
    handed: bool = false,
    /// It was for later, and then a frame showed it: that one waits for it.
    put_off: bool = false,
    /// Its slot is gone (`Builder.drop`).
    unwanted: bool = false,
    /// Frames draw with what was made for the other kind of sun meanwhile (`Builder.behind`).
    stood_for: bool = false,

    /// Whether it is a frame's or a scene's own, and not one of `lit_ahead.zig`.
    fn isAskedFor(self: *const Order) bool {
        return !self.done and self.recipe != .lit;
    }

    /// Whether a frame has asked for it and goes without meanwhile.
    fn isLacked(self: *const Order) bool {
        return self.isAskedFor() and !self.later;
    }

    fn run(job: *loading.Job, _: std.Io) void {
        const self: *Order = @alignCast(@fieldParentPtr("job", job));
        pipeline_share.ordered = true;
        defer pipeline_share.ordered = false;
        self.pipeline = self.recipe.make();
    }
};

/// How many workers there are on a machine with `cores`, but no fewer than `least`.
pub fn crewOf(cores: usize, least: usize) usize {
    return @max(least, loading.workersFor(cores));
}

pub const Builder = struct {
    /// What is not there is made beside the frame that asks for it.
    beside: bool = false,
    /// No thread is to be had, so everything is made as it is asked for.
    alone: bool = !loading.available,
    workers: ?*loading.Loader = null,
    orders: std.ArrayList(*Order) = .empty,
    /// Whose the workers and the orders are; `begin` says.
    allocator: ?std.mem.Allocator = null,
    /// How often a frame asked for something that was not there yet.
    lacked: u64 = 0,
    /// How many of the pipelines made for an order a frame has waited for.
    waited_for: usize = 0,
    /// How many of the orders no frame has asked for (`sendAhead`).
    ahead: usize = 0,
    /// What is asked for now nothing on the screen needs yet: it is kept back
    /// (`handOut`), and a scene's first frame does not wait for it
    /// (`finishNeeded`).
    later: bool = false,
    /// More is asked for before anything is waited for, so the workers make it
    /// all together (`get`).
    gathers: bool = false,
    /// What a frame asks for now it waits for, foreseen or not, and draws nothing
    /// else in its place.
    insists: bool = false,
    /// The fewest workers there are, however few processors.
    least: usize = 1,

    /// End what is being made. Goes before all a recipe names is released.
    pub fn deinit(self: *Builder) void {
        const allocator = self.allocator orelse return;
        if (self.workers) |workers| {
            workers.stop();
            while (workers.takeQueued()) |_| {}
            while (workers.takeDone()) |_| {}
            workers.destroy();
        }
        for (self.orders.items) |order| {
            if (order.pipeline) |made| pipeline_share.releaseRenderPipeline(made);
            order.recipe.deinit();
            allocator.destroy(order);
        }
        self.orders.deinit(allocator);
        self.* = .{};
    }

    /// A frame begins: of a window that is `live`, or a picture that has to be
    /// whole.
    pub fn begin(self: *Builder, allocator: std.mem.Allocator, live: bool) void {
        self.allocator = allocator;
        self.beside = live and !self.alone;
        const workers = self.workers orelse return;
        while (workers.takeDone()) |job| {
            // Whoever lent one (`lend`) sees that it is idle.
            if (job.run != &Order.run) continue;
            const order: *Order = @alignCast(@fieldParentPtr("job", job));
            order.done = true;
            if (!order.unwanted) continue;
            if (order.pipeline) |made| pipeline_share.releaseRenderPipeline(made);
            self.forget(order);
        }
    }

    /// The pipeline of `slot`, which `recipe` makes, or null: not yet. What was
    /// put off (`later`) is waited for: that shows in no picture.
    pub fn get(self: *Builder, slot: *Slot, recipe: Recipe) ?wgpu.WGPURenderPipeline {
        if (slot.pipeline) |there| return there;
        const order = slot.order orelse self.send(slot, recipe) orelse {
            slot.pipeline = recipe.make();
            recipe.deinit();
            return slot.pipeline;
        };
        if ((order.later or (self.insists and !order.done)) and !self.later) {
            order.later = false;
            order.put_off = true;
            // One that the workers have in hand has begun (`handOut`).
            if (!order.handed) self.hand(order);
        }
        if (!order.done and self.beside and (self.gathers or !order.put_off)) {
            // A picture is whole without what nothing in it needs yet.
            if (!self.later and !order.put_off) self.lacked += 1;
            return null;
        }
        self.require(slot);
        return slot.pipeline;
    }

    /// Have `slot` there: the frame makes what nobody has ordered.
    pub fn now(self: *Builder, slot: *Slot, recipe: Recipe) void {
        if (slot.order != null) return self.require(slot);
        if (slot.pipeline == null) slot.pipeline = recipe.make();
        recipe.deinit();
    }

    /// Let go of what `slot` holds and of what is ordered for it: nobody asks again.
    pub fn drop(self: *Builder, slot: *Slot) void {
        const ordered = slot.order;
        slot.release();
        const order = ordered orelse return;
        // None is left after `deinit`.
        if (std.mem.indexOfScalar(*Order, self.orders.items, order) == null) return;
        if (order.handed and !order.done) {
            order.later = true;
            order.unwanted = true;
            return;
        }
        if (order.pipeline) |made| pipeline_share.releaseRenderPipeline(made);
        self.forget(order);
    }

    /// Have `slot` made behind the frames, which do without it.
    pub fn behind(self: *Builder, slot: *Slot, recipe: Recipe) void {
        const later = self.later;
        defer self.later = later;
        self.later = true;
        _ = self.get(slot, recipe);
        if (slot.order) |order| order.stood_for = true;
    }

    /// Have `slot` made beside the frames, before all else that is kept back, or `at_once`.
    /// Whether it is there: whoever asks goes on without, however long it takes.
    pub fn without(self: *Builder, slot: *Slot, recipe: Recipe, at_once: bool) bool {
        if (slot.pipeline != null) return true;
        const order = slot.order orelse blk: {
            const later = self.later;
            defer self.later = later;
            self.later = true;
            const sent = self.send(slot, recipe) orelse {
                self.now(slot, recipe);
                return true;
            };
            const orders = self.orders.items;
            for (orders, 0..) |other, index| if (!other.handed and !other.stood_for) {
                std.mem.rotate(*Order, orders[index..], orders.len - index - 1);
                break;
            };
            sent.stood_for = true;
            break :blk sent;
        };
        if (at_once and !order.handed) self.hand(order);
        if (!order.done) return false;
        self.require(slot);
        return slot.pipeline != null;
    }

    /// Whether something else stands in for one of those still.
    pub fn standsFor(self: *const Builder) bool {
        for (self.orders.items) |order| if (order.stood_for and !order.done and !order.unwanted) return true;
        return false;
    }

    /// Go on when what was ordered for `slot` is there.
    pub fn require(self: *Builder, slot: *Slot) void {
        const order = slot.order orelse return;
        if (!order.done) self.wait(order);
        slot.* = .{ .pipeline = order.pipeline };
        self.forget(order);
    }

    /// Whether a frame has to wait for something that was put off.
    pub fn owes(self: *const Builder) bool {
        for (self.orders.items) |order| if (order.put_off and !order.done) return true;
        return false;
    }

    fn forget(self: *Builder, order: *Order) void {
        _ = self.orders.swapRemove(std.mem.indexOfScalar(*Order, self.orders.items, order).?);
        order.recipe.deinit();
        self.allocator.?.destroy(order);
    }

    /// How many threads make what is ordered, once there are any.
    pub fn crew(self: *Builder) usize {
        const workers = self.hire() orelse return 0;
        return workers.thread_count;
    }

    /// Have a lit pipeline made that no frame has asked for, or false: there is
    /// no thread for it.
    pub fn sendAhead(self: *Builder, recipe: lit_ahead.Recipe) bool {
        _ = self.submit(.{ .lit = recipe }) orelse return false;
        self.ahead += 1;
        return true;
    }

    /// One of those that is made, or null.
    pub fn takeAhead(self: *Builder) ?struct { variant: LitVariant, pipeline: wgpu.WGPURenderPipeline } {
        if (self.ahead == 0) return null;
        for (self.orders.items) |order| {
            if (!order.done or order.recipe != .lit) continue;
            defer self.forget(order);
            self.ahead -= 1;
            return .{ .variant = order.recipe.lit.variant, .pipeline = order.pipeline };
        }
        return null;
    }

    /// A frame asks for one of those after all, and goes on when it is there.
    pub fn waitAhead(self: *Builder, variant: LitVariant) void {
        for (self.orders.items) |order| {
            if (order.done or order.recipe != .lit or order.recipe.lit.variant != variant) continue;
            return self.wait(order);
        }
    }

    /// Give the workers another's `job`. It is idle again when it has run and a
    /// frame has begun since; false: there is no thread for it.
    pub fn lend(self: *Builder, job: *loading.Job) bool {
        const workers = self.hire() orelse return false;
        workers.submit(job);
        return true;
    }

    /// Whether something the frames go without is being made.
    pub fn busy(self: *const Builder) bool {
        if (!self.beside) return false;
        for (self.orders.items) |order| if (order.isLacked()) return true;
        return false;
    }

    /// Have what the frames before asked for, between two of them: none waits
    /// for it. A run that is measured does in no time what a game takes seconds
    /// for, in which all of it would have been made.
    pub fn catchUp(self: *Builder) void {
        const waited_for = self.waited_for;
        defer self.waited_for = waited_for;
        self.finish();
    }

    /// Wait for all that is ordered, what is kept back included. What no worker
    /// has begun is made here, the last first: they take the first.
    pub fn finish(self: *Builder) void {
        self.handOut(std.math.maxInt(usize));
        var left = self.orders.items.len;
        while (left > 0) {
            left -= 1;
            const order = self.orders.items[left];
            if (order.isAskedFor()) self.wait(order);
        }
    }

    /// `finish` for a scene's first frame, which has flat water in the place of water one sees
    /// into until that is made (`water_ahead.zig`).
    pub fn finishScene(self: *Builder) void {
        self.handOut(std.math.maxInt(usize));
        var left = self.orders.items.len;
        while (left > 0) {
            left -= 1;
            const order = self.orders.items[left];
            if (order.isAskedFor() and order.recipe != .water) self.wait(order);
        }
    }

    /// `finish`, but for what nothing on the screen needs yet.
    pub fn finishNeeded(self: *Builder) void {
        var left = self.orders.items.len;
        while (left > 0) {
            left -= 1;
            const order = self.orders.items[left];
            if (order.isLacked()) self.wait(order);
        }
    }

    /// How much the workers have in hand that no frame has asked for: orders,
    /// and what another lent them (`lend`).
    pub fn inHand(self: *const Builder) usize {
        const workers = self.workers orelse return 0;
        var count = workers.outstanding();
        for (self.orders.items) |order| count -= @intFromBool(order.handed and !order.later and !order.done);
        return count;
    }

    /// Whether some are kept back.
    pub fn keepsBack(self: *const Builder) bool {
        for (self.orders.items) |order| if (!order.handed) return true;
        return false;
    }

    /// Give the workers some of those that are kept back, the first ordered
    /// first, until they have `most` in hand that no frame needs: fewer than
    /// there are workers, so each is begun at once.
    pub fn handOut(self: *Builder, most: usize) void {
        var in_hand = self.inHand();
        for (self.orders.items) |order| {
            if (in_hand >= most) return;
            if (order.handed) continue;
            self.hand(order);
            in_hand += 1;
        }
    }

    fn hand(self: *Builder, order: *Order) void {
        order.handed = true;
        self.workers.?.submit(&order.job);
    }

    fn wait(self: *Builder, order: *Order) void {
        const workers = self.workers.?;
        const waited: pipeline_share.Wait = .begin();
        defer waited.end();
        meanwhile.apart(Taking{ .workers = workers, .order = order });
        order.handed = true;
        order.done = true;
        self.waited_for += 1;
    }

    /// What `wait` waits for.
    const Taking = struct {
        workers: *loading.Loader,
        order: *Order,

        pub fn run(self: Taking) void {
            if (self.order.handed) self.workers.claim(&self.order.job, self.workers.io) else Order.run(&self.order.job, self.workers.io);
        }
    };

    /// Have a worker make it, or null: it is to be made here.
    fn send(self: *Builder, slot: *Slot, recipe: Recipe) ?*Order {
        slot.order = self.submit(recipe);
        return slot.order;
    }

    fn submit(self: *Builder, recipe: Recipe) ?*Order {
        if (self.hire() == null) return null;
        const allocator = self.allocator.?;
        const order = allocator.create(Order) catch return null;
        order.* = .{ .recipe = recipe, .later = self.later or recipe == .lit };
        self.orders.append(allocator, order) catch {
            allocator.destroy(order);
            return null;
        };
        if (!self.later) self.hand(order);
        return order;
    }

    /// The workers, where something may be made beside the frames.
    fn hire(self: *Builder) ?*loading.Loader {
        if (comptime !loading.available) return null;
        if (!self.beside) return null;
        if (self.workers) |workers| return workers;
        const cores = std.Thread.getCpuCount() catch 1;
        self.workers = loading.Loader.createWith(self.allocator.?, crewOf(cores, self.least)) catch {
            self.alone = true;
            self.beside = false;
            return null;
        };
        return self.workers;
    }
};
