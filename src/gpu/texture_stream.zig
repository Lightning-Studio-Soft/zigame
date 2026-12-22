//! **Textures streamed within a budget** (docs/ASSETS.md → "Streamed
//! textures"): a texture starts with its small levels, the larger ones follow
//! when something is near enough to show them, and go when their room is wanted.
//!
//! - WebGPU has no texture whose levels come and go. One that changes is a new
//!   texture that takes the old one's place between two frames: the levels both
//!   have are copied on the GPU, the finer ones uploaded before that, a slice at
//!   a time. The `Texture` the cache handed out stays where it is and only the
//!   handles in it change; `gone` names the views nothing may bind any more.
//! - The levels are read on threads of the stream's own, from the files
//!   `assets/texture_cook.zig` kept, and what they were read into is given back
//!   there too. `assets/texture_plan.zig` says which.
//! - Every draw says what it needs of a texture (`Streamed.ask`). A finer level
//!   counts at once; a coarser one waits `patience` frames, so that two views
//!   drawn in turn do not undo each other.
//! - A picture that is read back waits for its levels (`settle`).
//!
//! Presentation only: no tick reads what is loaded.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const blocking_io = @import("../util/blocking_io.zig");
const cooked = @import("../assets/cooked.zig");
const decode = @import("../assets/decode.zig");
const level_file = @import("../assets/level_file.zig");
const loader_mod = @import("../assets/loader.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const texture_mod = @import("../assets/texture.zig");
const texture_plan = @import("../assets/texture_plan.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const Allocator = std.mem.Allocator;
const Texture = texture_mod.Texture;

/// A build without threads has nowhere to read: its textures are whole.
pub const available = loader_mod.available;

/// How much graphics memory a project's textures may take.
pub const Rules = struct {
    budget: u64,
    /// Off, every texture is whole, whatever it takes.
    on: bool = true,

    /// `project.json`'s `rendering.textures`; null is what holds without one.
    pub fn of(settings: ?rendering_settings.Textures) Rules {
        const textures = settings orelse rendering_settings.Textures{};
        return .{ .budget = @as(u64, textures.budget_mb) << 20, .on = textures.streaming };
    }
};

/// What one frame may upload. It uploads a slice whatever this says.
pub const Allowance = struct {
    bytes: u64 = 32 * 1024 * 1024,
    nanoseconds: ?u64 = 2 * std.time.ns_per_ms,

    const unlimited = Allowance{ .bytes = std.math.maxInt(u64), .nanoseconds = null };
};

/// Frames a texture keeps the level it was last asked for.
pub const patience = 16;
/// How much of the screen is taken to show a texture whose user cannot say.
pub const unknown_cover = 0.02;
/// Bytes of a level uploaded in one go.
const slice_bytes = 4 * 1024 * 1024;
/// Memory from here on is given back by a worker: for the system that is as much
/// work as an upload of it.
const spent_bytes = 1024 * 1024;
/// A texture that has less than this many pixels a side gets them first, and
/// the rest once every other one has too.
const first_step = 1024;
/// Reads under way or waiting to be uploaded, at most, and what of that may be
/// levels that are not blurred yet: the rest is for what gets blurred.
const most_flying = 8;
const most_flying_bytes = 96 * 1024 * 1024;
const most_early = most_flying / 2;
const most_early_bytes = most_flying_bytes / 2;
const readers = 2;
/// Pictures loaded again at a time for the levels no file has.
const most_renewing = 2;

pub const Numbers = struct {
    /// How many textures are streamed, and what they take.
    textures: usize = 0,
    held: u64 = 0,
    /// What every other texture takes.
    fixed: u64 = 0,
    budget: u64 = 0,
    /// What the levels take that the draws ask for, those behind the camera
    /// too, and how much of what the screen shows has no room.
    wanted: u64 = 0,
    short: u64 = 0,
    /// Textures that show the screen less than it asks for, for now.
    blurred: usize = 0,
    /// What is on its way.
    loading: usize = 0,
    loading_bytes: u64 = 0,
    /// Since the start.
    raised: u64 = 0,
    lowered: u64 = 0,
    uploaded: u64 = 0,
};

/// One texture the stream keeps.
pub const Streamed = struct {
    stream: *Stream,
    /// Where it is bound from; null until it stands somewhere (`standAt`).
    texture: ?*Texture = null,
    /// log2 of the side of a square as large as the picture.
    size_log: f32,
    /// The finest level asked for since the last frame, which may be a fraction,
    /// and by how much of the screen.
    asked: f32 = none,
    noted: bool = false,
    asked_cover: f32 = 0,
    /// Whether the last frame's screen shows it.
    shown: bool = false,
    /// Frames since `Item.need` was last asked for.
    eased: u8 = 0,
    index: usize,
    raise: ?*Raise = null,
    /// Its file is spoiled: it stays as it is.
    stuck: bool = false,
    /// It is in no file (nobody made its levels yet): for more of them the
    /// picture is loaded again. `rest` is its sizes alone then.
    loose: bool = false,
    /// It is being loaded again.
    renewing: bool = false,
    rest: level_file.Rest,
    /// Whose it is, as the cache names it.
    key: []u8,

    const none = std.math.inf(f32);

    /// A draw needs levels from `level` on, which may be a fraction or under 0,
    /// and fills `cover` of the screen.
    pub fn ask(self: *Streamed, level: f32, cover: f32) void {
        // What is no number asks for all of it.
        self.asked = @min(self.asked, if (level > 0) level else 0);
        self.asked_cover += cover;
        self.noted = true;
    }

    /// The texture is at `texture` from now on.
    pub fn standAt(self: *Streamed, texture: *Texture) void {
        self.texture = texture;
    }

    /// The level there is room for it to start at.
    pub fn planned(self: *const Streamed) u8 {
        return self.stream.first.items[self.index];
    }

    /// The texture is about to go.
    pub fn forget(self: *Streamed) void {
        const stream = self.stream;
        if (self.raise) |raise| stream.abandon(raise);
        const at = self.index;
        _ = stream.records.swapRemove(at);
        _ = stream.items.swapRemove(at);
        _ = stream.first.swapRemove(at);
        _ = stream.places.swapRemove(at);
        if (at < stream.records.items.len) stream.records.items[at].index = at;
        stream.stale = true;
        stream.allocator.free(self.key);
        stream.allocator.destroy(self);
    }
};

/// Larger levels on their way: read by a worker, then uploaded, then with a
/// worker again, for the memory.
const Raise = struct {
    node: loader_mod.Job = .{ .run = run },
    allocator: Allocator,
    /// Null when nobody waits for it any more.
    record: ?*Streamed,
    reader: decode.Reader,
    /// The project's root, with its separator (owned).
    root: []u8,
    rest: level_file.Rest,
    /// Levels `to` up to `from`, the one it starts at now.
    to: u8,
    from: u8,
    bytes: u64,
    chain: ?mip_chain.Chain = null,
    /// What it is uploaded to, and how far that is.
    target: ?Handles = null,
    level: usize = 0,
    row: usize = 0,
    /// Nothing is left to do with it but to give back what it was read into.
    spent: bool = false,

    /// The node is the first field, so the struct's own alignment holds for it.
    fn of(node: *loader_mod.Job) *Raise {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn run(node: *loader_mod.Job, io: std.Io) void {
        const self = of(node);
        if (self.spent) return self.giveBack();
        const source = decode.Source{ .io = io, .reader = self.reader, .allocator = self.allocator, .prepare = .{ .read_only = true } };
        self.chain = texture_cook.readLevels(.{ .source = source, .root = self.root }, self.allocator, &self.rest, self.to, self.from, &.{});
    }

    fn giveBack(self: *Raise) void {
        if (self.chain) |*chain| chain.deinit(self.allocator);
        self.chain = null;
    }

    fn destroy(self: *Raise) void {
        if (self.target) |target| target.release();
        self.giveBack();
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }
};

const Handles = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,

    fn release(self: Handles) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
    }
};

/// A texture to load again: because the file it is in is not what was kept, or
/// (null) because it is in none and is to have more levels.
pub const Again = struct { key: []u8, spoiled: ?cooked.Key };

/// A texture the stream is to keep.
pub const Arrival = struct {
    key: []const u8,
    /// What was uploaded, from level `skipped` on.
    chain: *const mip_chain.Chain,
    /// The one it takes the place of: what was asked of that is asked of it.
    before: ?*const Streamed = null,
};

/// A texture ready to take another's place once the copies are submitted.
const Change = struct { record: *Streamed, to: u8, target: Handles, raise: ?*Raise };

pub const Stream = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    loader: ?*loader_mod.Loader = null,
    rules: Rules = .of(null),
    allowance: Allowance = .{},
    reader: decode.Reader = .disk,
    /// The project's root, with its separator (owned).
    root: []u8 = &.{},
    /// The longest side the graphics card takes.
    most_side: u32,

    /// One of each a texture, at the same index.
    records: std.ArrayList(*Streamed) = .empty,
    items: std.ArrayList(texture_plan.Item) = .empty,
    first: std.ArrayList(u8) = .empty,
    places: std.ArrayList(texture_plan.Place) = .empty,

    /// Every raise not finished, and those of them that are read, in the order
    /// they are uploaded.
    flying: std.ArrayList(*Raise) = .empty,
    flying_bytes: u64 = 0,
    uploads: std.ArrayList(*Raise) = .empty,
    changes: std.ArrayList(Change) = .empty,
    encoder: wgpu.WGPUCommandEncoder = null,

    /// Whether the plan is older than what it was made from.
    stale: bool = true,
    frame: u32 = 0,
    fixed: u64 = 0,
    sum: texture_plan.Sum = .{ .whole = true },
    /// Whether the draws are to say what they need: not while every texture is
    /// whole, when it would make no difference.
    asking: bool = false,
    /// Whether every draw of the frame being collected was asked.
    complete: bool = false,
    /// Whether a texture came that `settle` has not seen.
    fresh: bool = false,
    /// How many frames in a row were.
    known: u8 = 0,
    /// The views let go since the cache last looked, or `gone_unknown` for any
    /// of them; it empties this.
    gone: std.AutoHashMapUnmanaged(usize, void) = .empty,
    gone_unknown: bool = false,
    /// The textures to load again; the cache takes them.
    again: std.ArrayList(Again) = .empty,
    raised: u64 = 0,
    lowered: u64 = 0,
    uploaded: u64 = 0,

    /// On the heap: every texture holds its address.
    pub fn create(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) error{OutOfMemory}!*Stream {
        const self = try allocator.create(Stream);
        var limits = std.mem.zeroes(wgpu.WGPULimits);
        _ = wgpu.wgpuDeviceGetLimits(device, &limits);
        self.* = .{ .allocator = allocator, .device = device, .queue = queue, .most_side = if (limits.maxTextureDimension2D > 0) limits.maxTextureDimension2D else 8192 };
        return self;
    }

    /// Every texture is gone by now.
    pub fn destroy(self: *Stream) void {
        std.debug.assert(self.records.items.len == 0);
        if (self.loader) |loader| {
            loader.stop();
            // One that is not spent is in `flying`.
            while (loader.takeQueued() orelse loader.takeDone()) |node| if (Raise.of(node).spent) Raise.of(node).destroy();
            loader.destroy();
        }
        for (self.flying.items) |raise| raise.destroy();
        for (self.again.items) |entry| self.allocator.free(entry.key);
        inline for (.{ "records", "items", "first", "places", "flying", "uploads", "changes", "gone", "again" }) |name| @field(self, name).deinit(self.allocator);
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// Where the files are (absolute, no separator at its end).
    pub fn setRoot(self: *Stream, root: []const u8) error{OutOfMemory}!void {
        if (self.root.len == root.len + 1 and std.mem.eql(u8, self.root[0..root.len], root)) return;
        const copy = try std.mem.concat(self.allocator, u8, &.{ root, "/" });
        self.allocator.free(self.root);
        self.root = copy;
    }

    /// Keep a texture that was just uploaded. The caller puts the answer in it
    /// and tells it where that stands. Null: there is nothing to stream of it.
    pub fn adopt(self: *Stream, arrival: Arrival) error{OutOfMemory}!?*Streamed {
        const chain = arrival.chain;
        const top = chain.skipped;
        const rest = chain.rest orelse level_file.Rest{ .key = @splat(0), .table = .sizesOf(chain) };
        const table = &rest.table;
        var item = texture_plan.Item{ .bytes = @splat(0), .last = table.lastFirst(), .held = top, .need = top };
        if (item.last == 0) return null;
        while (item.finest < item.last and table.sideAt(item.finest) > self.most_side) item.finest += 1;
        for (item.bytes[0 .. item.last + 1], 0..) |*bytes, level| bytes.* = @intCast(table.bytesFrom(level));
        // Until a draw asks, it is taken to need what it brings.
        if (top < item.last) item.cover = unknown_cover;
        inline for (.{ "records", "items", "first", "places" }) |name| try @field(self, name).ensureUnusedCapacity(self.allocator, 1);
        const record = try self.allocator.create(Streamed);
        errdefer self.allocator.destroy(record);
        const pixels = @as(f32, @floatFromInt(table.width)) * @as(f32, @floatFromInt(table.height));
        record.* = .{
            .stream = self,
            .size_log = @log2(pixels) * 0.5,
            .index = self.records.items.len,
            .loose = chain.rest == null,
            .rest = rest,
            .key = try self.allocator.dupe(u8, arrival.key),
        };
        if (arrival.before) |before| if (before.size_log == record.size_log) {
            const old = &self.items.items[before.index];
            item.need = @min(old.need, item.last);
            item.next = old.next;
            item.cover = old.cover;
            item.idle = old.idle;
            record.eased = before.eased;
            record.shown = before.shown;
        };
        self.records.appendAssumeCapacity(record);
        self.items.appendAssumeCapacity(item);
        self.first.appendAssumeCapacity(top);
        self.places.appendAssumeCapacity(undefined);
        self.stale = true;
        self.asking = true;
        self.fresh = true;
        return record;
    }

    /// The draws of a frame are about to be collected.
    pub fn begin(self: *Stream) void {
        self.complete = self.asking;
    }

    /// Once a frame, before anything is bound: take what was read, upload a
    /// few milliseconds of it, plan with what the last frame asked for, let go
    /// and ask for more. `fixed` is what every other texture takes.
    pub fn pump(self: *Stream, fixed: u64) void {
        self.frame +%= 1;
        self.takeRead();
        self.upload(self.allowance);
        if (self.complete) {
            self.complete = false;
            self.takeNeeds();
            self.known +|= 1;
        } else self.known = 0;
        self.replan(fixed, false);
        self.asking = !self.sum.whole or self.wanting();
        if (!self.asking) return;
        // Until now everything was whole, and nobody was asked: what may go is
        // known once every view was drawn.
        if (!self.sum.whole and self.known < 2) return;
        self.lower();
        while (self.flying.items.len < most_flying and self.flying_bytes < most_flying_bytes) {
            const index = self.nextUp(false) orelse break;
            const early = !self.sum.whole and !texture_plan.blurred(&self.items.items[index]);
            if (early and (self.flying.items.len >= most_early or self.flying_bytes >= most_early_bytes)) break;
            if (!self.start(index, self.stepOf(index))) break;
        }
        self.renew();
    }

    /// Whether a texture has fewer levels than the plan gives it.
    fn wanting(self: *const Stream) bool {
        if (self.flying.items.len > 0) return true;
        for (self.records.items, 0..) |record, index| {
            const held = record.texture orelse continue;
            if (!record.stuck and self.first.items[index] < held.top) return true;
        }
        return false;
    }

    /// Have every level the draws of this frame asked for, however long it
    /// takes; with `all`, every level the plan has room for. True when the
    /// frame has to be collected again: a texture changed, or some of its
    /// draws were not asked.
    pub fn settle(self: *Stream, fixed: u64, all: bool) bool {
        const before = self.raised + self.lowered;
        const complete = self.complete;
        self.complete = false;
        if (complete) self.takeNeeds();
        self.replan(fixed, true);
        if (!complete and !(all and self.sum.whole)) {
            self.asking = !self.sum.whole or self.wanting();
            return self.asking;
        }
        self.fresh = false;
        self.lower();
        while (true) {
            var missing = false;
            var bytes: u64 = 0;
            for (self.records.items, 0..) |record, index| {
                const held = record.texture orelse continue;
                const planned = self.first.items[index];
                const wanted = if (all) planned else @max(planned, self.items.items[index].need);
                if (record.stuck or wanted >= held.top) continue;
                if (record.loose) {
                    self.loadAgain(index);
                    continue;
                }
                if (record.raise == null) {
                    // A few hundred megabytes at a time go through this machine's own memory.
                    if (bytes > 4 * most_flying_bytes) {
                        missing = true;
                        continue;
                    }
                    if (!self.start(index, wanted)) {
                        record.stuck = true;
                        continue;
                    }
                    if (record.raise) |raise| bytes += raise.bytes;
                }
                missing = true;
            }
            if (!missing) break;
            if (self.loader) |loader| {
                for (self.flying.items) |raise| loader.claim(&raise.node, blocking_io.io());
            }
            self.takeEvery();
            self.upload(.unlimited);
        }
        return self.raised + self.lowered != before;
    }

    pub fn numbers(self: *const Stream) Numbers {
        var out = Numbers{
            .textures = self.records.items.len,
            .fixed = self.fixed,
            .budget = self.rules.budget,
            .wanted = self.sum.wanted,
            .loading = self.flying.items.len,
            .loading_bytes = self.flying_bytes,
            .raised = self.raised,
            .lowered = self.lowered,
            .uploaded = self.uploaded,
        };
        for (self.records.items, self.items.items, 0..) |record, *item, index| {
            const held = record.texture orelse continue;
            out.held += held.byteCount();
            if (record.renewing) out.loading += 1;
            if (!record.shown) continue;
            const need = @max(item.need, item.finest);
            if (held.top > need) out.blurred += 1;
            const planned = self.first.items[index];
            if (planned > need) out.short += item.bytes[need] - item.bytes[planned];
        }
        return out;
    }

    // ─── What is needed ───────────────────────────────────────────────────

    fn takeNeeds(self: *Stream) void {
        for (self.records.items, self.items.items) |record, *item| {
            const asked: u8 = @intFromFloat(@min(record.asked, @as(f32, @floatFromInt(item.last))));
            const next: f32 = if (record.asked_cover > 0) record.asked - @as(f32, @floatFromInt(asked)) else 1;
            // Two views in turn: neither forgets what the other shows.
            item.cover = @max(@min(record.asked_cover, 1), item.cover * 0.9);
            if (asked < item.need or (asked > item.need and record.eased + 1 >= patience)) {
                item.need = asked;
                item.next = next;
                record.eased = 0;
                self.stale = true;
            } else {
                item.next = @min(if (asked == item.need) next else 1, item.next + 1.0 / @as(f32, patience));
                record.eased = if (asked == item.need) 0 else record.eased + 1;
            }
            record.shown = record.asked_cover > 0;
            item.idle = if (record.noted) 0 else item.idle +| 1;
            record.asked = Streamed.none;
            record.asked_cover = 0;
            record.noted = false;
        }
    }

    fn replan(self: *Stream, fixed: u64, now: bool) void {
        // Who covers how much of the screen decides, and what will soon be asked
        // for: that changes always.
        const due = now or self.stale or fixed != self.fixed or (!self.sum.whole and self.frame % 8 == 0);
        if (!due) return;
        self.stale = false;
        self.fixed = fixed;
        self.sum = texture_plan.plan(self.items.items, self.room(), self.first.items, self.places.items);
    }

    /// What the streamed textures may take: a little is left for the moment a
    /// texture is there twice.
    fn room(self: *const Stream) u64 {
        if (!self.rules.on) return std.math.maxInt(u64);
        const apart = @min(self.rules.budget / 16, 64 * 1024 * 1024);
        return self.rules.budget -| apart -| self.fixed;
    }

    /// Set what the textures may take. True when that is another amount.
    pub fn setRules(self: *Stream, rules: Rules) void {
        if (std.meta.eql(rules, self.rules)) return;
        self.rules = rules;
        self.stale = true;
    }

    /// The texture that gains most from more levels, or null when each has its
    /// own: of those in a file, or of those (`loose`) in none.
    fn nextUp(self: *const Stream, loose: bool) ?usize {
        var best: ?usize = null;
        var most: f32 = 0;
        for (self.records.items, self.items.items, 0..) |record, *item, index| {
            if (record.loose != loose or record.raise != null or record.renewing or record.stuck or record.texture == null) continue;
            const to = if (loose) self.first.items[index] else self.stepOf(index);
            if (to >= item.held) continue;
            const urgency = texture_plan.urgency(item, to);
            if (best != null and urgency <= most) continue;
            best = index;
            most = urgency;
        }
        return best;
    }

    /// How far a texture is raised next: a blurred one gets something fast.
    fn stepOf(self: *const Stream, index: usize) u8 {
        const planned = self.first.items[index];
        const step = self.records.items[index].rest.table.firstWithin(first_step);
        return if (step > planned and step < self.items.items[index].held) step else planned;
    }

    /// The next of the textures in no file is loaded again for its levels, a
    /// few at a time: each decodes a picture.
    fn renew(self: *Stream) void {
        var coming: usize = 0;
        for (self.records.items) |record| coming += @intFromBool(record.renewing);
        while (coming < most_renewing) : (coming += 1) self.loadAgain(self.nextUp(true) orelse return);
    }

    fn loadAgain(self: *Stream, index: usize) void {
        const record = self.records.items[index];
        const key = self.allocator.dupe(u8, record.key) catch return;
        self.again.append(self.allocator, .{ .key = key, .spoiled = null }) catch return self.allocator.free(key);
        record.renewing = true;
        self.items.items[index].held = self.first.items[index];
    }

    // ─── More levels ──────────────────────────────────────────────────────

    /// Ask for the levels of the texture at `index` from `to` on.
    fn start(self: *Stream, index: usize, to: u8) bool {
        const record = self.records.items[index];
        const item = &self.items.items[index];
        const held = record.texture.?;
        std.debug.assert(record.raise == null and to < held.top);
        const root = self.allocator.dupe(u8, self.root) catch return false;
        const raise = self.allocator.create(Raise) catch {
            self.allocator.free(root);
            return false;
        };
        raise.* = .{
            .allocator = self.allocator,
            .record = record,
            .reader = self.reader,
            .root = root,
            .rest = record.rest,
            .to = to,
            .from = held.top,
            .bytes = record.rest.table.bytesFrom(to) - record.rest.table.bytesFrom(held.top),
        };
        self.flying.append(self.allocator, raise) catch {
            raise.destroy();
            return false;
        };
        self.flying_bytes += raise.bytes;
        record.raise = raise;
        item.held = to;
        if (self.loader == null) self.loader = loader_mod.Loader.createWith(self.allocator, readers) catch null;
        if (self.loader) |loader| {
            loader.submit(&raise.node);
        } else {
            raise.node.run(&raise.node, blocking_io.io());
            self.arrived(raise);
        }
        return true;
    }

    fn takeRead(self: *Stream) void {
        const loader = self.loader orelse return;
        while (loader.takeDone()) |node| self.arrived(Raise.of(node));
    }

    /// Every raise was claimed: it is in no list of the loader's.
    fn takeEvery(self: *Stream) void {
        var at: usize = 0;
        while (at < self.flying.items.len) {
            const raise = self.flying.items[at];
            const waiting = std.mem.indexOfScalar(*Raise, self.uploads.items, raise) != null;
            if (!waiting) self.arrived(raise);
            // One that came to nothing is out of the list.
            if (at < self.flying.items.len and self.flying.items[at] == raise) at += 1;
        }
    }

    fn arrived(self: *Stream, raise: *Raise) void {
        if (raise.spent) return raise.destroy();
        const record = raise.record orelse return self.end(raise);
        if (raise.chain == null) {
            record.stuck = true;
            if (self.allocator.dupe(u8, record.key)) |key| {
                self.again.append(self.allocator, .{ .key = key, .spoiled = record.rest.key }) catch self.allocator.free(key);
            } else |_| {}
            return self.end(raise);
        }
        self.uploads.append(self.allocator, raise) catch self.end(raise);
    }

    /// Nobody waits for `raise` now.
    fn abandon(self: *Stream, raise: *Raise) void {
        if (std.mem.indexOfScalar(*Raise, self.uploads.items, raise)) |at| {
            _ = self.uploads.orderedRemove(at);
            return self.end(raise);
        }
        self.part(raise);
        const loader = self.loader orelse return;
        if (loader.cancel(&raise.node)) self.end(raise);
    }

    /// The raise and its texture have nothing to do with each other now.
    fn part(self: *Stream, raise: *Raise) void {
        const record = raise.record orelse return;
        record.raise = null;
        if (record.texture) |held| self.items.items[record.index].held = held.top;
        raise.record = null;
        self.stale = true;
    }

    fn end(self: *Stream, raise: *Raise) void {
        self.part(raise);
        self.flying_bytes -= raise.bytes;
        _ = self.flying.swapRemove(std.mem.indexOfScalar(*Raise, self.flying.items, raise).?);
        const loader = self.loader orelse return raise.destroy();
        if (raise.chain == null or raise.bytes < spent_bytes) return raise.destroy();
        if (raise.target) |target| target.release();
        raise.target = null;
        raise.spent = true;
        loader.submit(&raise.node);
        loader.hurry(&raise.node);
    }

    fn upload(self: *Stream, allowance: Allowance) void {
        var left = Left.of(allowance);
        while (self.uploads.items.len > 0) {
            const raise = self.uploads.items[0];
            if (self.unwanted(raise)) {
                _ = self.uploads.orderedRemove(0);
                self.end(raise);
                continue;
            }
            if (!self.write(raise, &left)) break;
            const change = Change{ .record = raise.record.?, .to = raise.to, .target = raise.target.?, .raise = raise };
            self.changes.append(self.allocator, change) catch break;
            _ = self.uploads.orderedRemove(0);
            self.copyInto(&change);
        }
        self.finish();
    }

    /// The plan may have changed while it was read: then the levels it has no
    /// room for are dropped, or all of it.
    fn unwanted(self: *Stream, raise: *Raise) bool {
        if (raise.target != null) return false;
        const index = raise.record.?.index;
        const planned = self.first.items[index];
        if (planned >= raise.from) return true;
        if (planned > raise.to) {
            raise.chain.?.drop(raise.allocator, planned - raise.to);
            raise.to = planned;
            self.items.items[index].held = planned;
        }
        return false;
    }

    /// Upload what `left` allows of it. True once all of it is there.
    fn write(self: *Stream, raise: *Raise, left: *Left) bool {
        const chain = &raise.chain.?;
        const target = raise.target orelse blk: {
            const made = self.empty(raise.record.?, raise.to);
            raise.target = made;
            break :blk made;
        };
        while (raise.level < chain.built) {
            const level = chain.slots[raise.level];
            const rows = chain.coding.rows(level.height);
            const row_bytes = chain.coding.rowBytes(level.width);
            const slice = @max(1, slice_bytes / row_bytes);
            while (raise.row < rows) {
                if (!left.any()) return false;
                const end_row = @min(rows, raise.row + slice);
                texture_mod.writeRows(self.queue, target.texture, 0, @intCast(raise.level), level.width, raise.row, end_row, level.rgba, chain.coding);
                left.take((end_row - raise.row) * row_bytes);
                self.uploaded += (end_row - raise.row) * row_bytes;
                raise.row = end_row;
            }
            raise.level += 1;
            raise.row = 0;
        }
        return true;
    }

    // ─── Fewer levels ─────────────────────────────────────────────────────

    /// Let go of what the plan has no room for.
    fn lower(self: *Stream) void {
        var bytes: u64 = 0;
        for (self.items.items, self.first.items, 0..) |*item, to, index| {
            if (to <= item.held) continue;
            const record = self.records.items[index];
            const held = record.texture orelse continue;
            if (record.raise) |raise| {
                // One half uploaded is finished first, one that is still of
                // some use is cut to it when it comes.
                if (raise.target != null or to < held.top) continue;
                self.abandon(raise);
            }
            if (to <= held.top) continue;
            const change = Change{ .record = record, .to = to, .target = self.empty(record, to), .raise = null };
            self.changes.append(self.allocator, change) catch {
                change.target.release();
                break;
            };
            self.copyInto(&change);
            bytes += item.bytes[to];
            // The old ones go as these come.
            if (bytes > slice_bytes * 8) {
                self.finish();
                bytes = 0;
            }
        }
        self.finish();
    }

    // ─── Changing places ──────────────────────────────────────────────────

    /// A texture like `record`'s that starts at `to`, with nothing in it.
    fn empty(self: *Stream, record: *const Streamed, to: u8) Handles {
        const table = &record.rest.table;
        const size = table.sizeAt(to);
        const texture = texture_mod.createTexture(self.device, size.width, size.height, table.count - to, record.texture.?.space, table.coding);
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    /// Copy the levels the old texture and the new one both have.
    fn copyInto(self: *Stream, change: *const Change) void {
        if (self.encoder == null) self.encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = .{ .data = "texture levels", .length = 14 } });
        const table = &change.record.rest.table;
        const held = change.record.texture.?;
        for (@max(held.top, change.to)..table.count) |level| {
            const size = table.sizeAt(level);
            texture_mod.copyLevel(self.encoder, held.texture, @intCast(level - held.top), change.target.texture, @intCast(level - change.to), size.width, size.height, table.coding);
        }
    }

    /// Submit the copies, and put each new texture in its old one's place.
    fn finish(self: *Stream) void {
        const encoder = self.encoder;
        if (encoder == null) return;
        self.encoder = null;
        // Work that was dropped leaves the new ones without their small levels.
        const there = submit.submitEncoderChecked(self.queue, encoder, "texture levels");
        for (self.changes.items) |change| {
            const item = &self.items.items[change.record.index];
            if (there) {
                const held = change.record.texture.?;
                self.gone.put(self.allocator, @intFromPtr(held.view), {}) catch {
                    self.gone_unknown = true;
                };
                (Handles{ .texture = held.texture, .view = held.view }).release();
                if (change.to < held.top) self.raised += 1 else self.lowered += 1;
                held.texture = change.target.texture;
                held.view = change.target.view;
                held.top = change.to;
                item.held = change.to;
            } else if (change.raise == null) change.target.release();
            if (change.raise) |raise| {
                if (there) raise.target = null;
                self.end(raise);
            }
        }
        self.changes.clearRetainingCapacity();
    }
};

/// What is left of an `Allowance`.
const Left = struct {
    bytes: u64,
    until: ?i128,
    begun: bool = false,

    fn of(allowance: Allowance) Left {
        const nanoseconds = allowance.nanoseconds orelse return .{ .bytes = allowance.bytes, .until = null };
        return .{ .bytes = allowance.bytes, .until = now() + nanoseconds };
    }

    fn now() i128 {
        return std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds;
    }

    fn any(self: *Left) bool {
        if (!self.begun) return true;
        if (self.bytes == 0) return false;
        const until = self.until orelse return true;
        return now() < until;
    }

    fn take(self: *Left, bytes: u64) void {
        self.begun = true;
        self.bytes -|= bytes;
    }
};

test {
    _ = @import("texture_stream_tests.zig");
}
