//! **Pipelines made beside the frame** (docs/RENDERING.md → "Spikes").
//!
//! The pipelines of surfaces with depth, detail or wear, of lit decals, and of
//! what a decal or a reflection has to know of a surface are made as something
//! first asks for them, and where the driver has none of them kept one takes up
//! to half a second. A live window hands them to worker threads and draws on
//! without: a surface as if it had none of that, a lit decal not at all. Any
//! other picture makes them, or waits for the ones being made, before it draws.
//!
//! A worker gets an `Order` with all it reads in it, so the renderer may move in
//! memory meanwhile. The frame's own thread takes over what is done, at its
//! start alone (`begin`): what one frame asks for is there in the next at the
//! earliest.
const std = @import("std");
const wgpu = @import("wgpu");
const loading = @import("../assets/loader.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const surface_pass = @import("post_reflection_surface.zig");
const surface_pipeline = @import("surface_pipeline.zig");

/// All that one pipeline is made from. The file of its kind makes it.
pub const Recipe = union(enum) {
    surface: surface_pipeline.Recipe,
    pass: surface_pass.Recipe,
    decal: decal_pipeline.Recipe,

    fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        return switch (self.*) {
            inline else => |*recipe| recipe.make(),
        };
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

    fn run(job: *loading.Job, _: std.Io) void {
        const self: *Order = @fieldParentPtr("job", job);
        pipeline_share.ordered = true;
        defer pipeline_share.ordered = false;
        self.pipeline = self.recipe.make();
    }
};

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
            const order: *Order = @fieldParentPtr("job", job);
            order.done = true;
        }
    }

    /// The pipeline of `slot`, which `recipe` makes, or null: not yet.
    pub fn get(self: *Builder, slot: *Slot, recipe: Recipe) ?wgpu.WGPURenderPipeline {
        if (slot.pipeline) |there| return there;
        const order = slot.order orelse self.send(slot, recipe) orelse {
            slot.pipeline = recipe.make();
            return slot.pipeline;
        };
        if (!order.done) {
            if (self.beside) {
                self.lacked += 1;
                return null;
            }
            self.wait(order);
        }
        slot.* = .{ .pipeline = order.pipeline };
        _ = self.orders.swapRemove(std.mem.indexOfScalar(*Order, self.orders.items, order).?);
        self.allocator.?.destroy(order);
        return slot.pipeline;
    }

    /// Whether something the frames go without is being made.
    pub fn busy(self: *const Builder) bool {
        if (!self.beside) return false;
        for (self.orders.items) |order| if (!order.done) return true;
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

    /// Wait for all that is being made. What no worker has begun is made here,
    /// the last first: they take the first.
    pub fn finish(self: *Builder) void {
        var left = self.orders.items.len;
        while (left > 0) {
            left -= 1;
            const order = self.orders.items[left];
            if (!order.done) self.wait(order);
        }
    }

    fn wait(self: *Builder, order: *Order) void {
        const workers = self.workers.?;
        const waited: pipeline_share.Wait = .begin();
        defer waited.end();
        workers.claim(&order.job, workers.io);
        order.done = true;
        self.waited_for += 1;
    }

    /// Have a worker make it, or null: it is to be made here.
    fn send(self: *Builder, slot: *Slot, recipe: Recipe) ?*Order {
        if (comptime !loading.available) return null;
        if (!self.beside) return null;
        const allocator = self.allocator.?;
        const workers = self.workers orelse workers: {
            const cores = std.Thread.getCpuCount() catch 1;
            self.workers = loading.Loader.createWith(allocator, loading.workersFor(cores)) catch {
                self.alone = true;
                self.beside = false;
                return null;
            };
            break :workers self.workers.?;
        };
        const order = allocator.create(Order) catch return null;
        order.* = .{ .recipe = recipe };
        self.orders.append(allocator, order) catch {
            allocator.destroy(order);
            return null;
        };
        slot.order = order;
        workers.submit(&order.job);
        return order;
    }
};
