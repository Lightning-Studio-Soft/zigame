//! **Pretend lanes**: a `Source` with no workers behind it, for `zigame ui
//! dump --pane views` and the views' tests. Its rows say what the person would
//! see; asked for a picture, it writes a frame into the ring the way a worker
//! does, so everything from the ring on is the real path. It also remembers
//! what it was asked (pictures, cameras, actions) for a test to read.
const std = @import("std");
const dvui = @import("dvui");
const api = @import("../ops/api.zig");
const picture_ring = @import("../lanes/picture_ring.zig");
const lane_mod = @import("../lanes/lane.zig");
const source_mod = @import("lane_views_source.zig");
const grid = @import("lane_views_grid.zig");
const lane_colour = @import("lane_colour.zig");
const lane_views = @import("lane_views.zig");
const merge_demo = @import("merge_sheet_demo.zig");

const Allocator = std.mem.Allocator;
const Row = source_mod.Row;
const Source = source_mod.Source;

/// A lane as the demo starts it.
pub const Lane = struct {
    name: []const u8,
    worker: grid.Worker = .running,
    last_tool: []const u8 = "",
    last_call_age: ?i64 = null,
    changed: u32 = 0,
    checkpoint_at: i64 = 0,
    ended: []const u8 = "",
};

/// `zigame ui dump --pane views`: three lanes, one at work, one done, one
/// waiting.
pub const ui_dump_lanes = [_]Lane{
    .{ .name = "fox-ai", .last_tool = "set_component", .last_call_age = 2, .changed = 3 },
    .{ .name = "fox-flee", .last_tool = "run_tests", .last_call_age = 40, .changed = 4 },
    .{ .name = "fox-pack", .last_tool = "edit_script", .last_call_age = 15, .changed = 1 },
};

/// The pictures of the grid with one, two and four lanes take the first N of
/// these (`lane_views_tests.zig`).
pub const picture_lanes = ui_dump_lanes ++ [_]Lane{
    .{ .name = "fox-den", .last_tool = "", .changed = 0 },
};

/// One `merge_lane` call the demo was sent: `merge_sheet_demo.describe`'s words.
pub const MergeCall = struct { name: source_mod.Name, plan: bool, what: source_mod.Text(240) = .{} };

/// One request the demo was sent.
pub const PictureCall = struct {
    name: source_mod.Name,
    width: u32,
    height: u32,
    interval_ms: u32,
};

pub const Demo = struct {
    allocator: Allocator,
    io: std.Io,
    rows: std.ArrayList(Row) = .empty,
    /// The folder each lane's copy lives in: `<folders>/<name>`.
    folders: []u8,
    main_checkpoint_at: i64 = 0,
    /// The frames' publish time: 0 frames that never look stale (a picture
    /// that must not change between runs), null now.
    stamp: ?u64 = 0,
    /// Every picture request, in order.
    pictures: std.ArrayList(PictureCall) = .empty,
    /// The last pose each camera call carried, and how many there were.
    camera_calls: u32 = 0,
    last_camera: ?api.CameraPose = null,
    last_camera_lane: source_mod.Name = .{},
    /// The last action, on which lane, and what to answer it with.
    last_action: ?source_mod.Action = null,
    last_action_lane: source_mod.Name = .{},
    refuse: ?[]const u8 = null,
    /// Each `merge_lane` call (`plan` first, then the merge), and how many of
    /// `merge_sheet_demo`'s two conflicts the plan finds.
    merge_calls: [8]MergeCall = undefined,
    merge_count: usize = 0,
    merge_conflicts: usize = 0,
    /// The answer the sheet has not taken yet, and its lane; `merge_hold`
    /// keeps it back (a merge still running), and `merging` names the lane
    /// then for a merge (not a plan).
    merge_answer: ?api.Error!api.MergeLaneAnswer = null,
    merge_lane: source_mod.Name = .{},
    merge_planning: bool = false,
    merge_hold: bool = false,
    refreshes: u32 = 0,
    /// Each lane's ring, made at the size it was last asked for.
    writers: std.StringHashMapUnmanaged(Ring) = .empty,
    /// Pixels for the frames written.
    scratch: std.ArrayList(u8) = .empty,
    /// Set when `destroy` ran (a test's own copy of the flag).
    destroyed: ?*bool = null,
    /// A person's door to the lanes, for editing in a view (a test hands in a
    /// lane played in its own process: `lane_views_edit_tests.PretendLane`).
    lane_workers: ?api.LaneWorkers = null,

    const Ring = struct {
        writer: picture_ring.Writer,
        width: u32,
        height: u32,
        colour: [3]u8,
    };

    pub fn create(allocator: Allocator, io: std.Io, folders: []const u8, lanes: []const Lane) Allocator.Error!*Demo {
        const self = try allocator.create(Demo);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .folders = try allocator.dupe(u8, folders) };
        errdefer self.rows.deinit(allocator);
        for (lanes) |lane| try self.add(lane);
        return self;
    }

    pub fn source(self: *Demo) Source {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Another lane, at the end.
    pub fn add(self: *Demo, lane: Lane) Allocator.Error!void {
        var row: Row = .{
            .name = .of(lane.name),
            // Coloured as `lane.make` colours a lane: in the order they come.
            .colour = self.nextColour(),
            .worker = lane.worker,
            .last_tool = .of(lane.last_tool),
            .last_call_age = lane.last_call_age,
            .changed = lane.changed,
            .checkpoint_at = lane.checkpoint_at,
            .ended = .of(lane.ended),
        };
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        row.folder.set(std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ self.folders, std.fs.path.sep, lane.name }) catch lane.name);
        try self.rows.append(self.allocator, row);
    }

    /// The colour the next lane takes (`lane.pickColour`'s rule).
    fn nextColour(self: *const Demo) u8 {
        var worn: [lane_mod.colour_count]u32 = @splat(0);
        for (self.rows.items) |row| worn[row.colour % lane_mod.colour_count] += 1;
        return lane_mod.leastWorn(worn);
    }

    /// Lane `name`'s colour; its name's when it is not a row.
    fn colourOf(self: *Demo, name: []const u8) dvui.Color {
        const row = self.rowNamed(name) orelse return lane_colour.of(name);
        return lane_colour.at(row.colour);
    }

    /// Take lane `name` away (as `lane_rm` would).
    pub fn remove(self: *Demo, name: []const u8) void {
        for (self.rows.items, 0..) |*row, index| {
            if (!row.name.eql(name)) continue;
            _ = self.rows.orderedRemove(index);
            break;
        }
        self.closeRing(name);
    }

    pub fn rowNamed(self: *Demo, name: []const u8) ?*Row {
        for (self.rows.items) |*item| if (item.name.eql(name)) return item;
        return null;
    }

    /// The last picture request for `name`.
    pub fn lastPicture(self: *const Demo, name: []const u8) ?PictureCall {
        var index = self.pictures.items.len;
        while (index > 0) {
            index -= 1;
            if (self.pictures.items[index].name.eql(name)) return self.pictures.items[index];
        }
        return null;
    }

    /// Write lane `name`'s next frame, as its worker would; false when it has
    /// not been asked for a picture.
    pub fn publish(self: *Demo, name: []const u8, stamp: ?u64) bool {
        const ring = self.writers.getPtr(name) orelse return false;
        const bytes = @as(usize, ring.width) * ring.height * 4;
        self.scratch.resize(self.allocator, bytes) catch return false;
        paint(self.scratch.items, ring.width, ring.height, ring.colour);
        _ = ring.writer.publishStamped(self.io, self.scratch.items, 1000, stamp) catch return false;
        return true;
    }

    fn closeRing(self: *Demo, name: []const u8) void {
        const entry = self.writers.fetchRemove(name) orelse return;
        var ring = entry.value;
        ring.writer.close(self.io);
        self.allocator.free(entry.key);
    }

    const vtable: Source.VTable = .{
        .rows = rowsFn,
        .main_checkpoint_at = mainCheckpointFn,
        .picture = pictureFn,
        .camera = cameraFn,
        .act = actFn,
        .merge_start = mergeStartFn,
        .merge_take = mergeTakeFn,
        .merging = mergingFn,
        .refresh = refreshFn,
        .destroy = destroyFn,
        .workers = workersFn,
    };

    fn from(ctx: *anyopaque) *Demo {
        return @ptrCast(@alignCast(ctx));
    }

    fn workersFn(ctx: *anyopaque) ?api.LaneWorkers {
        return from(ctx).lane_workers;
    }

    fn rowsFn(ctx: *anyopaque, allocator: Allocator, out: *std.ArrayList(Row)) Allocator.Error!void {
        const self = from(ctx);
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, self.rows.items);
    }

    fn mainCheckpointFn(ctx: *anyopaque) i64 {
        return from(ctx).main_checkpoint_at;
    }

    fn pictureFn(ctx: *anyopaque, name: []const u8, request: source_mod.Picture) bool {
        const self = from(ctx);
        self.pictures.append(self.allocator, .{
            .name = .of(name),
            .width = request.width,
            .height = request.height,
            .interval_ms = request.interval_ms,
        }) catch return false;
        self.closeRing(name);
        if (request.width == 0 or request.height == 0) return true;
        const writer = picture_ring.Writer.create(self.io, request.ring_path, request.width, request.height) catch return false;
        const key = self.allocator.dupe(u8, name) catch {
            var dropped = writer;
            dropped.close(self.io);
            return false;
        };
        const rgb = self.colourOf(name);
        self.writers.put(self.allocator, key, .{
            .writer = writer,
            .width = request.width,
            .height = request.height,
            .colour = .{ rgb.r, rgb.g, rgb.b },
        }) catch {
            self.allocator.free(key);
            var dropped = writer;
            dropped.close(self.io);
            return false;
        };
        // A worker draws its first frame at once.
        _ = self.publish(name, self.stamp);
        return true;
    }

    fn cameraFn(ctx: *anyopaque, name: []const u8, pose: ?api.CameraPose) bool {
        const self = from(ctx);
        self.camera_calls += 1;
        self.last_camera = pose;
        self.last_camera_lane = .of(name);
        return true;
    }

    fn actFn(ctx: *anyopaque, name: []const u8, action: source_mod.Action, buffer: []u8) ?[]const u8 {
        const self = from(ctx);
        self.last_action = action;
        self.last_action_lane = .of(name);
        if (self.refuse) |text| {
            const length = @min(text.len, buffer.len);
            @memcpy(buffer[0..length], text[0..length]);
            return buffer[0..length];
        }
        if (self.rowNamed(name)) |found| switch (action) {
            .start => found.worker = .running,
            .stop => found.worker = .stopped,
            .remove => self.remove(name),
        };
        return null;
    }

    /// Answered at once from `merge_sheet_demo` (held while `merge_hold`).
    fn mergeStartFn(ctx: *anyopaque, request: api.MergeLaneRequest) bool {
        const self = from(ctx);
        if (self.merge_answer != null) return false;
        if (self.merge_count < self.merge_calls.len) {
            var call: MergeCall = .{ .name = .of(request.name), .plan = request.plan };
            var buffer: [240]u8 = undefined;
            call.what.set(merge_demo.describe(&buffer, request));
            self.merge_calls[self.merge_count] = call;
            self.merge_count += 1;
        }
        self.merge_answer = merge_demo.answer(self.allocator, request.name, request, self.merge_conflicts, self.refuse) catch error.OutOfMemory;
        self.merge_lane = .of(request.name);
        self.merge_planning = request.plan;
        return true;
    }

    fn mergeTakeFn(ctx: *anyopaque) ?api.Error!api.MergeLaneAnswer {
        const self = from(ctx);
        if (self.merge_hold) return null;
        const answer = self.merge_answer orelse return null;
        self.merge_answer = null;
        return answer;
    }

    fn mergingFn(ctx: *anyopaque) ?[]const u8 {
        const self = from(ctx);
        if (self.merge_answer == null or self.merge_planning) return null;
        return self.merge_lane.slice();
    }

    fn refreshFn(ctx: *anyopaque) void {
        from(ctx).refreshes += 1;
    }

    fn destroyFn(ctx: *anyopaque) void {
        const self = from(ctx);
        var entries = self.writers.iterator();
        while (entries.next()) |entry| {
            entry.value_ptr.writer.close(self.io);
            self.allocator.free(entry.key_ptr.*);
        }
        self.writers.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.pictures.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        if (self.merge_answer) |held| {
            if (held) |answer| answer.deinit() else |_| {}
        }
        self.allocator.free(self.folders);
        if (self.destroyed) |flag| flag.* = true;
        self.allocator.destroy(self);
    }
};

/// A frame that reads as a scene in the lane's colour: a sky going darker
/// toward a horizon, and a floor in bands below it.
pub fn paint(pixels: []u8, width: u32, height: u32, colour: [3]u8) void {
    const horizon = height * 3 / 5;
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const above = y < horizon;
        const shade: u32 = if (above) 90 + 60 * y / @max(horizon, 1) else if (((y - horizon) / @max(height / 20, 1)) % 2 == 0) 70 else 55;
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const at = (@as(usize, y) * width + x) * 4;
            for (0..3) |channel| pixels[at + channel] = @intCast(@as(u32, colour[channel]) * shade / 255);
            pixels[at + 3] = 255;
        }
    }
}

/// **`zigame ui dump --pane views`**: the views over three pretend lanes, one
/// at work, one done and one waiting for the person, their copies where lanes
/// live. Their frames go where a live editor's do and never age, so a dump
/// and a fixture are the same on every run. The views own the demo.
pub fn uiDumpViews(allocator: Allocator, io: std.Io, project_root: []const u8) !*lane_views.LaneViews {
    return uiDumpViewsWith(allocator, io, project_root, &ui_dump_lanes);
}

/// `uiDumpViews` over any lanes: the pictures of one, two and four.
pub fn uiDumpViewsWith(allocator: Allocator, io: std.Io, project_root: []const u8, lanes: []const Lane) !*lane_views.LaneViews {
    const lanes_folder = try std.fs.path.join(allocator, &.{ project_root, ".claude", "worktrees" });
    defer allocator.free(lanes_folder);
    const demo = try Demo.create(allocator, io, lanes_folder, lanes);
    errdefer demo.source().destroy();
    const ring_dir = try std.fs.path.join(allocator, &.{ project_root, lane_views.fallback_ring_folder });
    defer allocator.free(ring_dir);
    const views = try lane_views.LaneViews.create(allocator, io, demo.source(), .{
        .ring_dir = ring_dir,
        .pid = lane_views.processId(),
    });
    views.mark("fox-flee", .done);
    views.mark("fox-pack", .waiting);
    return views;
}
