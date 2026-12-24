//! **The right pane's lane views**: while
//! lanes exist the pane is the main view and one view per lane, main first, in
//! a grid (`lane_views_grid.zig`); with none it is exactly the single picture
//! it always was, drawn by the same code.
//!
//! A lane's view shows its worker's pictures: the editor tells each worker the
//! size of its cell and how often (`Source.picture`, the size and rate door in
//! `lanes/workers.zig`), reads the newest whole frame from the shared ring each
//! frame without waiting (`lane_views_feed.zig`) and uploads it as a texture.
//! A stale picture says how old it is; a stopped or crashed worker's view says
//! so and offers to start it again.
//!
//! Each view's label row: the lane's colour and name, its state (working,
//! waiting for you, done, failed, idle), the tool its worker was last handed
//! and how many files it changed, maximise, and `⋯` (Play this copy, Compare
//! with main, Merge…: `merge_lane`'s plan, then the merge, Stop, Remove).
//!
//! Focus and maximise: a click focuses a view; `Alt+0` the main one, `Alt+1…9`
//! a lane's, `Ctrl+Tab` the next; maximise by the icon, a double click on the
//! label or `Ctrl+Enter`; `Esc` back to the grid. Each lane's view has its own
//! camera — drag to orbit, middle-drag to pan, the wheel to zoom — sent to its
//! worker as a pose (`Source.camera`).
//!
//! Editing in the focused lane's view (`lane_views_edit.zig`): a click selects
//! in that copy and its outline and handles are drawn over its picture, the
//! drawer follows it, a drag of the handles moves things there, and `Ctrl+Z`
//! undoes there; each edit is on that lane's trail for its agent.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const api = @import("../ops/api.zig");
const math = @import("../math/vec.zig");
const preview_scene = @import("preview_scene.zig");
const shortcuts = @import("shortcuts.zig");
const picture_ring = @import("../lanes/picture_ring.zig");
const fitText = @import("chat_mentions.zig").fitText;
pub const grid = @import("lane_views_grid.zig");
pub const source_mod = @import("lane_views_source.zig");
pub const feed_mod = @import("lane_views_feed.zig");
pub const play = @import("lane_views_play.zig");
pub const lane_colour = @import("lane_colour.zig");
pub const edit_mod = @import("lane_views_edit.zig");

const Allocator = std.mem.Allocator;
const FlyCamera = preview_scene.FlyCamera;
const Vec = math.Vec;
pub const Source = source_mod.Source;
pub const Row = source_mod.Row;
const log = @import("../util/log.zig").scoped(.lanes);

// ─── Names a test presses things by (docs/TESTING.md) ──

/// Every view carries tags (`max_views` of them).
pub const max_tagged = max_views;

fn tagList(comptime prefix: []const u8) [max_tagged][]const u8 {
    @setEvalBranchQuota(200_000);
    var names: [max_tagged][]const u8 = undefined;
    for (&names, 0..) |*name, index| name.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
    return names;
}

/// The whole grid (`zigame ui dump --pane views` keeps this subtree).
pub const grid_tag = "lane-views";
pub const cell_tags = tagList("lane-view-");
pub const label_tags = tagList("lane-label-");
pub const picture_tags = tagList("lane-picture-");
pub const maximise_tags = tagList("lane-maximise-");
pub const menu_tags = tagList("lane-menu-");
pub const start_tags = tagList("lane-start-");
pub const pick_tags = tagList("lane-play-pick-");
/// The search over Play's list, and its clear button.
pub const pick_search_tag = "lane-play-search";
pub const pick_search_clear_tag = "lane-play-search-clear";
pub const menu_play_tag = "lane-menu-play";
pub const menu_compare_tag = "lane-menu-compare";
pub const menu_stop_tag = "lane-menu-stop";
pub const menu_remove_tag = "lane-menu-remove";
pub const menu_merge_tag = "lane-menu-merge";
pub const menu_ask_tag = "lane-menu-ask";
/// The "Merging into main…" pill on a view whose lane is being merged.
pub const merging_tags = tagList("lane-merging-");
/// The stale picture's age pill.
pub const age_tags = tagList("lane-age-");

fn tagAt(comptime list: [max_tagged][]const u8, index: usize) []const u8 {
    return list[@min(index, max_tagged - 1)];
}

// ─── Numbers ───────────────────────────────────────────────────────────────

/// How long a view's size must hold before its worker is told: dragging the
/// split resizes every cell every frame, and a worker makes its ring again
/// for each size it is told.
pub const resize_debounce_seconds: f64 = 0.12;
/// Two presses on a label this close together are a double click.
pub const double_click_seconds: f64 = 0.4;
/// The label row above each picture: a chip and a little air (logical).
pub fn labelHeight() f32 {
    return layout.control_height + 4;
}
/// Between two cells (logical).
pub fn cellGap() f32 {
    return ds.tokens.current.space_2xs;
}
/// The most views drawn at once.
pub const max_views = 64;
/// How far (physical pixels, summed) a left press in a lane's view may move
/// and still be a click that selects, not an orbit.
pub const click_slop: f32 = 4;

pub const Options = struct {
    /// Where the rings go on a machine without `/dev/shm` — and always with
    /// `rings_here` (a test, the ui dump's demo).
    ring_dir: []const u8,
    rings_here: bool = false,
    /// This editor's process id, in each ring's name: two editors on one
    /// machine never share a ring.
    pid: i64,
    launcher: ?play.Launcher = null,
};

/// One lane's view.
const Lane = struct {
    name: source_mod.Name,
    feed: feed_mod.Feed,
    texture: ?dvui.Texture = null,
    /// Its own camera, started from the main view's.
    camera: FlyCamera,
    /// Moved since its worker was last told.
    camera_dirty: bool = true,
    /// What its worker was last told (a zero width: nothing, or off).
    sent_width: u32 = 0,
    sent_height: u32 = 0,
    sent_interval: u32 = 0,
    /// The size its cell's picture has now, and since when.
    wanted_width: u32 = 0,
    wanted_height: u32 = 0,
    wanted_since: f64 = 0,
    /// Its worker as last read: a worker that comes back is told again.
    worker: grid.Worker = .none,
    /// Its picture's rect this frame (physical); null while not shown.
    picture_rect: ?dvui.Rect.Physical = null,
    drag: enum { none, orbit, pan, gizmo } = .none,
    /// Where a left press began and how far it went: a press that barely
    /// moved is a click, which selects (`lane_views_edit.zig`).
    press_x: f32 = 0,
    press_y: f32 = 0,
    travel: f32 = 0,

    fn deinit(self: *Lane, allocator: Allocator, renderer: ?*dvui.render_backend) void {
        if (self.texture) |texture| if (renderer) |backend| backend.textureDestroy(texture);
        self.feed.deinit(allocator);
    }
};

pub const LaneViews = struct {
    allocator: Allocator,
    io: std.Io,
    source: Source,
    ring_dir: []u8,
    rings_here: bool,
    pid: i64,
    launcher: ?play.Launcher,
    /// The rows as last read, and one view per row in the same order.
    rows: std.ArrayList(Row) = .empty,
    lanes: std.ArrayList(Lane) = .empty,
    /// Scratch for the next read.
    next_rows: std.ArrayList(Row) = .empty,
    /// The focused view: 0 the main one, N the Nth lane.
    focus: usize = 0,
    mode: grid.Mode = .grid,
    /// The view whose `⋯` menu is open, and where its chip is (logical, window).
    menu_view: ?usize = null,
    menu_anchor: dvui.Rect = .{},
    /// The lane `⋯` Merge into main… was pressed on, for the pane to open
    /// the merge sheet on (`takeMergeAsk`).
    merge_asked: source_mod.Name = .{},
    merge_asked_fresh: bool = false,
    /// The copy Play opens (a view index), and whether its list is open.
    play_pick: usize = 0,
    play_menu_open: bool = false,
    play_search: search_field.Search = .{},
    play_anchor: dvui.Rect = .{},
    /// What a refused action said, for the status strip to show once.
    notice: source_mod.Text(200) = .{},
    notice_fresh: bool = false,
    /// The lane `⋯` → Ask about this copy picked, for the chat's composer.
    ask_about: source_mod.Text(64) = .{},
    ask_fresh: bool = false,
    /// The main copy's last checkpoint (Unix seconds; 0 unknown).
    main_checkpoint_at: i64 = 0,
    /// The chat's word for each lane (`mark`): waiting for you, done, failed.
    marks: std.StringHashMapUnmanaged(grid.Mark) = .empty,
    now: f64 = 0,
    /// The whole grid's rect (physical) and each shown cell's, last frame.
    grid_rect: ?dvui.Rect.Physical = null,
    cell_rects: [max_views]dvui.Rect.Physical = undefined,
    cell_views: [max_views]usize = undefined,
    cell_count: usize = 0,
    /// A double click on a label: the view and the time of the first press.
    label_press_view: usize = 0,
    label_press_at: f64 = -10,
    shown_buffer: [max_views]usize = undefined,
    /// **Editing in the focused lane's view** (`lane_views_edit.zig`): the
    /// editor's copy of that lane's world, opened when a lane's view takes
    /// the focus and closed when it leaves. Null on main, and with a source
    /// that has no person's door.
    edit: ?*edit_mod.LaneEdit = null,

    pub fn create(allocator: Allocator, io: std.Io, source: Source, options: Options) Allocator.Error!*LaneViews {
        const self = try allocator.create(LaneViews);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .source = source,
            .ring_dir = try allocator.dupe(u8, options.ring_dir),
            .rings_here = options.rings_here,
            .pid = options.pid,
            .launcher = options.launcher,
        };
        return self;
    }

    /// Every worker told to stop drawing, every ring deleted, every texture
    /// freed, then the source.
    pub fn destroy(self: *LaneViews, renderer: ?*dvui.render_backend) void {
        self.closeEdit();
        for (self.lanes.items) |*lane| self.dropLane(lane, renderer);
        self.lanes.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.next_rows.deinit(self.allocator);
        var keys = self.marks.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.marks.deinit(self.allocator);
        self.source.destroy();
        self.allocator.free(self.ring_dir);
        self.allocator.destroy(self);
    }

    fn dropLane(self: *LaneViews, lane: *Lane, renderer: ?*dvui.render_backend) void {
        if (lane.sent_width != 0) _ = self.source.picture(lane.name.slice(), .{});
        std.Io.Dir.deleteFileAbsolute(self.io, lane.feed.path) catch {};
        lane.deinit(self.allocator, renderer);
    }

    /// Whether the grid is drawn: there is a lane.
    pub fn active(self: *const LaneViews) bool {
        return self.lanes.items.len > 0;
    }

    /// Views there are, the main one included.
    pub fn viewCount(self: *const LaneViews) usize {
        return @min(self.lanes.items.len + 1, max_views);
    }

    /// The views shown, in order.
    pub fn shown(self: *LaneViews) []const usize {
        return grid.shown(self.mode, self.viewCount(), &self.shown_buffer);
    }

    /// Whether the main view is drawn this frame.
    pub fn mainShown(self: *LaneViews) bool {
        for (self.shown()) |view| if (view == 0) return true;
        return false;
    }

    /// A lane's row by view index (1…).
    pub fn rowOf(self: *const LaneViews, view: usize) ?*const Row {
        if (view == 0 or view > self.rows.items.len) return null;
        return &self.rows.items[view - 1];
    }

    /// **The chat's door** (claudelanes): what a lane's agent is doing as the
    /// chat knows it — waiting for the person, done, failed — which the
    /// worker's own state cannot say. `.none` clears it.
    pub fn mark(self: *LaneViews, name: []const u8, value: grid.Mark) void {
        if (value == .none) {
            if (self.marks.fetchRemove(name)) |entry| self.allocator.free(entry.key);
            return;
        }
        const entry = self.marks.getOrPut(self.allocator, name) catch return;
        if (!entry.found_existing) {
            entry.key_ptr.* = self.allocator.dupe(u8, name) catch {
                _ = self.marks.remove(name);
                return;
            };
        }
        entry.value_ptr.* = value;
    }

    /// A lane's state as its label says it.
    pub fn stateOf(self: *const LaneViews, row: *const Row) grid.State {
        return grid.stateOf(self.marks.get(row.name.slice()) orelse .none, row.worker, row.last_call_age);
    }

    // ─── Editing in the focused lane's view (`lane_views_edit.zig`) ────────

    /// The focused lane's copy, once it holds that lane's world: what the
    /// drawer, a click and the handles edit. Null on main.
    pub fn editing(self: *LaneViews) ?*edit_mod.LaneEdit {
        const edit = self.edit orelse return null;
        const row = self.rowOf(self.focus) orelse return null;
        if (!row.name.eql(edit.name.slice())) return null;
        return if (edit.ready) edit else null;
    }

    /// The focused lane's picture this frame (physical), when it is shown.
    pub fn focusedPicture(self: *const LaneViews) ?dvui.Rect.Physical {
        if (self.focus == 0 or self.focus > self.lanes.items.len) return null;
        return self.lanes.items[self.focus - 1].picture_rect;
    }

    /// Once a frame: the focused lane's copy opened (its worker running and
    /// a person's door to it), any other closed, and the open one ticked.
    fn followEdit(self: *LaneViews, now: f64) void {
        const row = self.rowOf(self.focus);
        const wanted = if (row) |focused| focused.worker == .running and !focused.missing else false;
        if (self.edit) |edit| {
            if (!wanted or !row.?.name.eql(edit.name.slice())) self.closeEdit();
        }
        if (wanted and self.edit == null) self.openEdit(row.?);
        if (self.edit) |edit| {
            edit.tick(now);
            if (edit.takeNotice()) |text| {
                self.notice.set(text);
                self.notice_fresh = true;
            }
        }
    }

    fn openEdit(self: *LaneViews, row: *const Row) void {
        const workers = self.source.laneWorkers() orelse return;
        const ring = self.ringPath(row.name.slice()) catch return;
        defer self.allocator.free(ring);
        const scene_file = std.fmt.allocPrint(self.allocator, "{s}.world.json", .{ring}) catch return;
        defer self.allocator.free(scene_file);
        self.edit = edit_mod.LaneEdit.open(self.allocator, self.io, workers, row.name.slice(), row.folder.slice(), scene_file) catch |err| {
            log.warn("lane '{s}': its view cannot edit ({s})", .{ row.name.slice(), @errorName(err) });
            return;
        };
    }

    fn closeEdit(self: *LaneViews) void {
        const edit = self.edit orelse return;
        edit.close();
        self.edit = null;
    }

    // ─── Once a frame (the settle pass) ────────────────────────────────────

    /// Read the lanes, follow them (a new lane gets a view whose camera starts
    /// at `seed`, a gone one's ring is deleted), take each ring's newest frame
    /// into its texture, and tell each worker its size, rate and camera.
    pub fn sync(self: *LaneViews, renderer: ?*dvui.render_backend, now: f64, seed: FlyCamera) void {
        self.now = now;
        self.source.rows(self.allocator, &self.next_rows) catch return;
        self.main_checkpoint_at = self.source.mainCheckpointAt();
        self.follow(renderer, seed) catch |err| log.warn("lane views: {s}", .{@errorName(err)});
        self.followEdit(now);
        const shown_views = self.shown();
        for (self.lanes.items, 0..) |*lane, index| {
            const view = index + 1;
            const row = &self.rows.items[index];
            // A worker that started (again) has a fresh ring and no camera.
            if (row.worker == .running and lane.worker != .running) {
                lane.sent_width = 0;
                lane.sent_height = 0;
                lane.sent_interval = 0;
                lane.camera_dirty = true;
            }
            lane.worker = row.worker;
            if (lane.feed.poll(self.io, self.allocator)) self.upload(lane, renderer);
            const visible = std.mem.indexOfScalar(usize, shown_views, view) != null;
            if (!visible) lane.picture_rect = null;
            self.tellPicture(lane, view, row.worker == .running);
            if (lane.camera_dirty and row.worker == .running) {
                if (self.source.camera(lane.name.slice(), poseOf(&lane.camera))) lane.camera_dirty = false;
            }
        }
    }

    /// The new rows in, views made and dropped to match, the focus kept on
    /// the same lane by name.
    fn follow(self: *LaneViews, renderer: ?*dvui.render_backend, seed: FlyCamera) !void {
        // The same lanes in the same order (most frames): only the rows change,
        // and every view stays where it is.
        if (self.sameLanes()) {
            std.mem.swap(std.ArrayList(Row), &self.rows, &self.next_rows);
            self.rows.shrinkRetainingCapacity(self.lanes.items.len);
            return;
        }
        var focused_name: source_mod.Name = .{};
        if (self.rowOf(self.focus)) |row| focused_name = row.name;
        var mode_name: source_mod.Name = .{};
        const mode_view: usize = switch (self.mode) {
            .grid => 0,
            .maximised, .compare => |view| view,
        };
        if (self.rowOf(mode_view)) |row| mode_name = row.name;
        var pick_name: source_mod.Name = .{};
        if (self.rowOf(self.play_pick)) |row| pick_name = row.name;

        var next: std.ArrayList(Lane) = .empty;
        errdefer next.deinit(self.allocator);
        try next.ensureTotalCapacity(self.allocator, self.next_rows.items.len);
        for (self.next_rows.items) |*row| {
            if (next.items.len + 1 >= max_views) break;
            if (self.takeLane(row.name.slice())) |lane| {
                next.appendAssumeCapacity(lane);
                continue;
            }
            const path = try self.ringPath(row.name.slice());
            defer self.allocator.free(path);
            // The fallback folder may not be there yet (`/dev/shm` always is).
            if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
            var feed = try feed_mod.Feed.init(self.allocator, path);
            errdefer feed.deinit(self.allocator);
            next.appendAssumeCapacity(.{ .name = row.name, .feed = feed, .camera = seed });
        }
        for (self.lanes.items) |*gone| self.dropLane(gone, renderer);
        self.lanes.deinit(self.allocator);
        self.lanes = next;
        std.mem.swap(std.ArrayList(Row), &self.rows, &self.next_rows);
        self.rows.shrinkRetainingCapacity(self.lanes.items.len);

        self.focus = if (focused_name.len > 0) self.viewNamed(focused_name.slice()) orelse 0 else 0;
        switch (self.mode) {
            .grid => {},
            .maximised => |view| if (view > 0) {
                self.mode = if (self.viewNamed(mode_name.slice())) |found| .{ .maximised = found } else .grid;
            },
            .compare => self.mode = if (self.viewNamed(mode_name.slice())) |found| .{ .compare = found } else .grid,
        }
        self.play_pick = if (pick_name.len > 0) self.viewNamed(pick_name.slice()) orelse self.focus else 0;
        if (self.menu_view) |view| if (view >= self.viewCount()) {
            self.menu_view = null;
        };
    }

    fn sameLanes(self: *const LaneViews) bool {
        const kept = @min(self.next_rows.items.len, max_views - 1);
        if (kept != self.lanes.items.len) return false;
        for (self.lanes.items, self.next_rows.items[0..kept]) |*lane, *row| {
            if (!lane.name.eql(row.name.slice())) return false;
        }
        return true;
    }

    /// Take the view named `name` out of the current list (swapped with a
    /// dead entry the caller drops: none).
    fn takeLane(self: *LaneViews, name: []const u8) ?Lane {
        for (self.lanes.items, 0..) |*lane, index| {
            if (!lane.name.eql(name)) continue;
            return self.lanes.orderedRemove(index);
        }
        return null;
    }

    fn viewNamed(self: *const LaneViews, name: []const u8) ?usize {
        for (self.rows.items, 0..) |*row, index| {
            if (row.name.eql(name)) return index + 1;
        }
        return null;
    }

    fn ringPath(self: *const LaneViews, name: []const u8) ![]u8 {
        if (self.rings_here) {
            const file = try std.fmt.allocPrint(self.allocator, "zigame-lane-{d}-{s}.ring", .{ self.pid, name });
            defer self.allocator.free(file);
            return std.fs.path.join(self.allocator, &.{ self.ring_dir, file });
        }
        return picture_ring.defaultPath(self.allocator, self.io, self.ring_dir, name, self.pid);
    }

    fn upload(self: *LaneViews, lane: *Lane, renderer: ?*dvui.render_backend) void {
        _ = self;
        const backend = renderer orelse return;
        const pixels = lane.feed.pixels.items;
        if (pixels.len == 0) return;
        if (lane.texture) |texture| {
            if (texture.width == lane.feed.width and texture.height == lane.feed.height) {
                backend.textureUpdate(texture, pixels.ptr) catch {};
                lane.feed.fresh = false;
                return;
            }
            backend.textureDestroy(texture);
            lane.texture = null;
        }
        lane.texture = backend.textureCreate(pixels.ptr, .{ .width = lane.feed.width, .height = lane.feed.height, .interpolation = .linear }) catch null;
        lane.feed.fresh = false;
    }

    /// Tell a lane's worker the size its picture has and how often, once the
    /// size has held still; off while its view is not shown.
    fn tellPicture(self: *LaneViews, lane: *Lane, view: usize, running: bool) void {
        if (!running) return;
        const rect = lane.picture_rect orelse {
            if (lane.sent_width != 0) {
                if (self.source.picture(lane.name.slice(), .{})) {
                    lane.sent_width = 0;
                    lane.sent_height = 0;
                    lane.sent_interval = 0;
                }
            }
            return;
        };
        const width: u32 = @intFromFloat(@max(1, @round(rect.w)));
        const height: u32 = @intFromFloat(@max(1, @round(rect.h)));
        if (width != lane.wanted_width or height != lane.wanted_height) {
            lane.wanted_width = width;
            lane.wanted_height = height;
            lane.wanted_since = self.now;
        }
        const interval = grid.intervalFor(view == self.focus);
        const same_size = width == lane.sent_width and height == lane.sent_height;
        if (same_size and interval == lane.sent_interval) return;
        // A first picture goes at once; a new size waits until it holds.
        const settled = self.now - lane.wanted_since >= resize_debounce_seconds;
        if (lane.sent_width != 0 and !same_size and !settled) return;
        if (width < 8 or height < 8) return;
        if (self.source.picture(lane.name.slice(), .{
            .ring_path = lane.feed.path,
            .width = width,
            .height = height,
            .interval_ms = interval,
        })) {
            lane.sent_width = width;
            lane.sent_height = height;
            lane.sent_interval = interval;
            // Its worker makes the ring again, counting from 1 again.
            lane.feed.sequence = 0;
        }
    }

    // ─── Focus, maximise, compare ──────────────────────────────────────────

    /// Focus a view (and Play's pick follows). While one view has the pane,
    /// the newly focused one takes it; while comparing, a lane is compared.
    pub fn focusView(self: *LaneViews, view: usize) void {
        if (view >= self.viewCount()) return;
        self.focus = view;
        self.play_pick = view;
        switch (self.mode) {
            .grid => {},
            .maximised => self.mode = .{ .maximised = view },
            .compare => if (view > 0) {
                self.mode = .{ .compare = view };
            },
        }
    }

    /// **Focus lane `name`'s view** (a chat group's View link); false when
    /// it has none.
    pub fn focusLane(self: *LaneViews, name: []const u8) bool {
        const view = self.viewNamed(name) orelse return false;
        self.focusView(view);
        return true;
    }

    /// The lane `⋯` → Ask about this copy picked, once (the chat puts its
    /// name in the composer).
    pub fn takeAskAbout(self: *LaneViews) ?[]const u8 {
        if (!self.ask_fresh) return null;
        self.ask_fresh = false;
        return self.ask_about.slice();
    }

    /// The next view (`Ctrl+Tab`), or the one before.
    pub fn cycle(self: *LaneViews, forward: bool) void {
        const count = self.viewCount();
        if (count < 2) return;
        const next = if (forward) (self.focus + 1) % count else (self.focus + count - 1) % count;
        self.focusView(next);
    }

    /// Maximise a view, or put the grid back when it already has the pane.
    pub fn toggleMaximise(self: *LaneViews, view: usize) void {
        if (view >= self.viewCount()) return;
        self.focus = view;
        self.play_pick = view;
        self.mode = switch (self.mode) {
            .maximised => .grid,
            else => .{ .maximised = view },
        };
    }

    /// The main view and lane `view`'s side by side.
    pub fn compare(self: *LaneViews, view: usize) void {
        if (view == 0 or view >= self.viewCount()) return;
        self.focus = view;
        self.mode = .{ .compare = view };
    }

    /// A menu of a view's bar, or its list of speeds, is open.
    pub fn menuOpen(self: *const LaneViews) bool {
        return self.play_menu_open or self.menu_view != null;
    }

    /// `Esc`: the open list, then the open menu, then the grid back. True when
    /// it took the key.
    pub fn escape(self: *LaneViews) bool {
        if (self.play_menu_open) {
            // The words of a search go before the list they were typed over.
            if (!self.play_search.clear()) self.play_menu_open = false;
            return true;
        }
        if (self.menu_view != null) {
            self.menu_view = null;
            return true;
        }
        if (self.mode != .grid) {
            self.mode = .grid;
            return true;
        }
        return false;
    }

    // ─── Keys ──────────────────────────────────────────────────────────────

    /// **The views' keys**, taken before the main picture's: `Alt+0…9`,
    /// `Ctrl+Tab`, `Ctrl+Shift+Tab`, `Ctrl+Enter` while the pointer is over
    /// any view (or the main picture has the keyboard), and `Esc` when the
    /// main picture would not take it (the pointer over a lane's view, or the
    /// main view hidden). Never while a text field has the keyboard.
    pub fn handleKeys(self: *LaneViews, data: *dvui.WidgetData, main_owns: bool, text_active: bool) void {
        if (text_active) return;
        const over = self.pointerOverGrid();
        if (!over and !main_owns) return;
        const main_takes_escape = main_owns and self.mainShown();
        for (dvui.events()) |*event| {
            if (event.evt != .key or event.handled) continue;
            const key = event.evt.key;
            if (key.action != .down) continue;
            if (key.code == .escape) {
                if (!main_takes_escape and self.escape()) event.handle(@src(), data);
                continue;
            }
            const action = shortcuts.lookup(key.code, key.mod) orelse continue;
            if (!self.runKey(action, key.code)) continue;
            event.handle(@src(), data);
        }
    }

    /// One of the views' rows; false for any other action.
    pub fn runKey(self: *LaneViews, action: shortcuts.Action, code: dvui.enums.Key) bool {
        switch (action) {
            .view_main => self.focusView(0),
            .view_lane => self.focusView(shortcuts.digitSlot(code) orelse return false),
            .view_next => self.cycle(true),
            .view_previous => self.cycle(false),
            .view_maximise => self.toggleMaximise(self.focus),
            else => return self.editKey(action),
        }
        return true;
    }

    /// The focused lane's own editing keys (`lane_views_edit.zig`): Undo and
    /// Redo of its checkpoints, Delete and Duplicate (run by the drawer, as on
    /// main: `PreviewPane.drawLaneEdit`), and the handles' modes. False on main.
    fn editKey(self: *LaneViews, action: shortcuts.Action) bool {
        if (self.focus == 0) return false;
        const edit = self.editing() orelse return false;
        switch (action) {
            .undo => edit.history(false),
            .redo => edit.history(true),
            .delete => edit.asked = .delete,
            .duplicate => edit.asked = .duplicate,
            .gizmo_translate => edit.gizmo.mode = .translate,
            .gizmo_rotate => edit.gizmo.mode = .rotate,
            .gizmo_scale => edit.gizmo.mode = .scale,
            .gizmo_none => edit.gizmo.mode = .none,
            else => return false,
        }
        return true;
    }

    fn pointerOverGrid(self: *const LaneViews) bool {
        const rect = self.grid_rect orelse return false;
        return rect.contains(dvui.currentWindow().mouse_pt);
    }

    // ─── Drawing ───────────────────────────────────────────────────────────

    /// The grid being drawn: open each shown view's cell with `cell`, draw
    /// into it, `deinit` it, then `end`.
    pub const Grid = struct {
        views: *LaneViews,
        plan: grid.Plan,
        shown: []const usize,
        /// Physical pixels per logical one inside the grid.
        scale: f32,
        outer: *dvui.BoxWidget,
        scroll: ?*dvui.ScrollAreaWidget,
        body: *dvui.BoxWidget,

        /// Open view `shown[slot]`'s cell: a vertical box at its place, its
        /// label row drawn. The caller draws the picture into it and deinits it.
        pub fn cell(self: *Grid, slot: usize) *dvui.BoxWidget {
            const view = self.shown[slot];
            const place = self.plan.cell(slot) orelse grid.Cell{ .x = 0, .y = 0, .w = 0, .h = 0 };
            const focused = view == self.views.focus and self.shown.len > 1;
            const theme = ds.tokens.current;
            const ring = ds.hairline(self.scale) * 2;
            const box = dvui.box(@src(), .{ .dir = .vertical }, .{
                .rect = .{ .x = place.x / self.scale, .y = place.y / self.scale, .w = place.w / self.scale, .h = place.h / self.scale },
                .id_extra = view,
                // The ring is always there, so focusing a view moves no edge.
                .border = dvui.Rect.all(ring),
                .color_border = .{ .color = if (focused) theme.accent else theme.surface_0 },
                .corners = dvui.CornerRect.round(theme.preview_radius),
                .tag = tagAt(cell_tags, view),
            });
            const views = self.views;
            if (views.cell_count < max_views) {
                views.cell_rects[views.cell_count] = box.data().borderRectScale().r;
                views.cell_views[views.cell_count] = view;
                views.cell_count += 1;
            }
            views.drawLabel(view);
            return box;
        }
    };

    /// Open the grid in the current parent (the pane's picture area).
    pub fn begin(self: *LaneViews) Grid {
        self.cell_count = 0;
        const shown_views = self.shown();
        // The area: everything the parent has left (its content rect).
        const outer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .tag = grid_tag });
        const area = outer.data().contentRectScale();
        const scale = area.s;
        const plan = grid.plan(.{
            .width = area.r.w,
            .height = area.r.h,
            .gap = layout.snapAt(cellGap(), scale) * scale,
            .label = layout.snapAt(labelHeight(), scale) * scale,
            .min_width = grid.min_picture_width * scale,
            .min_height = grid.min_picture_height * scale,
        }, shown_views.len);
        self.grid_rect = area.r;
        // Taller than the area: the grid scrolls down (the cells keep their
        // minimum, the columns that fit are kept), and the scrolled body is
        // as tall as the plan. Otherwise the body fills the area and asks for
        // no height: the area is the frame before's, so a minimum from it
        // held a window that shrank (or the first frame's guess) and pushed
        // the status strip below out of the window.
        var scroll: ?*dvui.ScrollAreaWidget = null;
        if (plan.scrolls) scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .expand = .both });
        const body = if (plan.scrolls) dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = plan.content_h / scale },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = plan.content_h / scale },
        }) else dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        return .{ .views = self, .plan = plan, .shown = shown_views, .scale = scale, .outer = outer, .scroll = scroll, .body = body };
    }

    /// Close the grid; a press on a view focuses it.
    pub fn end(self: *LaneViews, drawn: *Grid) void {
        drawn.body.deinit();
        if (drawn.scroll) |scroll| scroll.deinit();
        drawn.outer.deinit();
        for (dvui.events()) |*event| {
            if (event.evt != .mouse or event.evt.mouse.action != .press) continue;
            // A press on a menu floating over a view is the menu's.
            if (event.evt.mouse.floating_win != dvui.subwindowCurrentId()) continue;
            for (self.cell_rects[0..self.cell_count], self.cell_views[0..self.cell_count]) |rect, view| {
                if (!rect.contains(event.evt.mouse.p)) continue;
                if (view != self.focus) {
                    self.focus = view;
                    self.play_pick = view;
                }
            }
        }
    }

    /// A view's label row: colour, name, state, tool, files, maximise, `⋯`.
    fn drawLabel(self: *LaneViews, view: usize) void {
        const theme = ds.tokens.current;
        const scale = dvui.windowNaturalScale();
        const height = layout.snapAt(labelHeight(), scale);
        const gap = layout.snapAt(theme.space_sm, scale);
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
            .padding = ds.paddingXY(layout.snapAt(theme.space_xs, scale), 0),
            .id_extra = view,
            .tag = tagAt(label_tags, view),
        });
        defer row.deinit();
        const lane_row = self.rowOf(view);
        const name = if (lane_row) |lane| lane.name.slice() else "main";
        const colour = if (lane_row) |lane| lane_colour.at(lane.colour) else theme.text_secondary;

        // The icons first, at the right end: they keep their place in the
        // narrowest cell, and the words get what is left.
        {
            var icons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snapAt(theme.space_2xs, scale) }, .{
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = .{},
                .id_extra = view,
            });
            defer icons.deinit();
            const maximised = self.mode == .maximised;
            const maximise_tag = tagAt(maximise_tags, view);
            if (ds.chip(@src(), "lane_maximise", if (maximised) ds.icons.minimize else ds.icons.maximize)
                .idExtra(view)
                .tag(maximise_tag)
                .draw())
            {
                self.toggleMaximise(view);
            }
            self.labelTooltip(@src(), row, maximise_tag, if (maximised) "Back to the grid (Esc)" else "Maximise (" ++ shortcuts.primary_name ++ "+Enter)");
            if (lane_row != null) {
                const chip_tag = tagAt(menu_tags, view);
                if (ds.chip(@src(), "lane_menu", ds.icons.ellipsis)
                    .state(if (self.menu_view == view) .active else .rest)
                    .idExtra(view)
                    .tag(chip_tag)
                    .draw())
                {
                    self.menu_view = if (self.menu_view == view) null else view;
                    self.play_menu_open = false;
                }
                if (self.menu_view == view) {
                    if (dvui.tagGet(chip_tag)) |tagged| self.menu_anchor = dvui.windowRectScale().rectFromPhysical(tagged.rect);
                } else self.labelTooltip(@src(), row, chip_tag, "Play, compare, stop, remove");
            }
        }

        // The colour: a dot that also stands in the chat beside the lane's turns.
        const dot = layout.snapAt(8, scale);
        {
            var mark_box = dvui.box(@src(), .{}, .{
                .min_size_content = .{ .w = dot, .h = dot },
                .max_size_content = .{ .w = dot, .h = dot },
                .background = true,
                .color_fill = .{ .color = colour },
                .corners = dvui.CornerRect.round(dot / 2),
                .gravity_y = 0.5,
                .id_extra = view,
            });
            mark_box.deinit();
        }
        // The room left after the icons and the dot (`child_rect`, the box's
        // space not yet given), in order: the name, the state, then the tool
        // and the files, each cut to fit or left out.
        var name_buffer: [72]u8 = undefined;
        const name_font = ds.fontSemibold(theme.font_size_md);
        const shown_name = fitText(name_font, name, row.child_rect.w, &name_buffer);
        dvui.labelNoFmt(@src(), shown_name, .{}, .{
            .font = name_font,
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
            .padding = .{},
            .id_extra = view,
        });
        const lane = lane_row orelse return self.labelPress(row, view);
        const state = self.stateOf(lane);
        const pill_font = ds.fontMedium(theme.font_size_sm);
        const pill_width = pill_font.textSize(state.word()).w + 2 * ds.pillMetrics(scale).padding_x;
        if (pill_width <= row.child_rect.w) {
            ds.pill(@src(), state.word())
                .tone(switch (state) {
                    .working, .waiting => .accent,
                    .failed => .danger,
                    .done, .idle => .neutral,
                })
                .idExtra(view)
                .gravityY(0.5)
                .draw();
        }
        var text_buffer: [160]u8 = undefined;
        const doing = doingText(&text_buffer, lane);
        const text_font = ds.font(theme.font_size_sm);
        var fit_buffer: [168]u8 = undefined;
        const shown_doing = fitText(text_font, doing, row.child_rect.w, &fit_buffer);
        if (shown_doing.len > 0) {
            dvui.labelNoFmt(@src(), shown_doing, .{}, .{
                .font = text_font,
                .color_text = .{ .color = theme.text_secondary },
                .gravity_y = 0.5,
                .padding = .{},
                .id_extra = view,
            });
        }
        self.labelPress(row, view);
    }

    /// What the label icon tagged `icon` does, while the pointer is on it:
    /// under the label row, ending where its view ends. A chip's own tooltip
    /// starts at the chip, so from here it ran over the next view's label.
    fn labelTooltip(self: *const LaneViews, src: std.builtin.SourceLocation, row: *dvui.BoxWidget, icon: []const u8, words: []const u8) void {
        const tagged = dvui.tagGet(icon) orelse return;
        if (!tagged.rect.contains(dvui.currentWindow().mouse_pt)) return;
        const theme = ds.tokens.current;
        const scale = row.data().borderRectScale();
        const cell = self.cell_rects[self.cell_count - 1];
        // The bubble's own width (`ds.Tooltip`): a tooltip opens at its
        // trigger's left edge, so a trigger this wide ends where the view does.
        const bubble = ds.font(theme.font_size_sm).textSize(words).w + 2 * (theme.space_sm + theme.border_width);
        const width = @min(cell.w, @ceil(bubble * scale.s));
        ds.tooltip(src, .{
            .x = cell.x + cell.w - width,
            .y = scale.r.y,
            .w = width,
            .h = scale.r.h,
        }).text(words).draw();
    }

    /// A press on the label focuses its view; a second one soon after
    /// maximises it (or puts the grid back).
    fn labelPress(self: *LaneViews, row: *dvui.BoxWidget, view: usize) void {
        const rect = row.data().borderRectScale().r;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            const mouse = event.evt.mouse;
            if (mouse.action != .press or mouse.button != .left) continue;
            if (!dvui.eventMatch(event, .{ .id = row.data().id, .r = rect })) continue;
            event.handle(@src(), row.data());
            if (self.label_press_view == view and self.now - self.label_press_at <= double_click_seconds) {
                self.label_press_at = -10;
                self.toggleMaximise(view);
            } else {
                self.label_press_view = view;
                self.label_press_at = self.now;
                self.focusView(view);
            }
        }
    }

    /// Lane `view`'s picture, in the cell `cell` opened.
    pub fn drawLane(self: *LaneViews, view: usize, settle_pass: bool) void {
        const index = view - 1;
        if (index >= self.lanes.items.len) return;
        const lane = &self.lanes.items[index];
        const row = &self.rows.items[index];
        const theme = ds.tokens.current;
        var frame = ds.previewFrame(@src()).inset(0).tag(tagAt(picture_tags, view)).draw();
        const rect = frame.picture.data().rectScale().r;
        lane.picture_rect = rect;
        switch (row.worker) {
            .running => if (lane.texture) |texture| {
                var stack = dvui.overlay(@src(), .{ .expand = .both, .id_extra = view });
                _ = dvui.image(@src(), .{ .source = .{ .texture = texture } }, .{
                    .expand = .both,
                    .min_size_content = .{ .w = 0, .h = 0 },
                    .corners = frame.corners(),
                    .id_extra = view,
                });
                // The focused lane's selection and handles, over its picture.
                if (view == self.focus) if (self.editing()) |edit| edit.drawOver(self.editView(lane, rect), rect);
                if (lane.feed.ageMs(picture_ring.now(self.io))) |age_ms| {
                    if (grid.isStale(age_ms, lane.sent_interval)) {
                        var age_buffer: [32]u8 = undefined;
                        var pill_buffer: [48]u8 = undefined;
                        const age = grid.ageText(&age_buffer, @divFloor(age_ms, 1000));
                        const text = std.fmt.bufPrint(&pill_buffer, "{s} old", .{age}) catch age;
                        // The corner a game's own words are in least often.
                        var corner = dvui.box(@src(), .{}, .{
                            .gravity_x = 1,
                            .gravity_y = 1,
                            .margin = dvui.Rect.all(layout.snap(theme.space_sm)),
                            .id_extra = view,
                        });
                        ds.pill(@src(), text).tone(.neutral).idExtra(view).tag(tagAt(age_tags, view)).draw();
                        corner.deinit();
                    }
                }
                // While git merges this lane into main (off the frame).
                if (self.source.merging()) |merging| if (std.mem.eql(u8, merging, row.name.slice())) {
                    var corner = dvui.box(@src(), .{}, .{
                        .gravity_x = 0,
                        .gravity_y = 1,
                        .margin = dvui.Rect.all(layout.snap(theme.space_sm)),
                        .id_extra = view,
                    });
                    ds.pill(@src(), "Merging into main…").tone(.accent).icon("lane_merging", ds.icons.git_merge).idExtra(view).tag(tagAt(merging_tags, view)).draw();
                    corner.deinit();
                };
                stack.deinit();
            } else {
                self.centredMessage(view, "Waiting for its first picture…", null, false);
            },
            .starting => self.centredMessage(view, "Starting its worker…", null, false),
            .none => self.centredMessage(view, "No worker is drawing this copy.", null, true),
            .stopped => self.centredMessage(view, "Its worker is stopped.", if (row.ended.len > 0) row.ended.slice() else null, true),
            .crashed => self.centredMessage(view, "Its worker stopped unexpectedly.", if (row.ended.len > 0) row.ended.slice() else null, true),
        }
        // Before the frame closes: its picture is what the camera captures to.
        if (settle_pass and row.worker == .running) self.cameraInput(lane, view, frame.picture.data(), rect);
        frame.deinit();
    }

    /// What a view with no picture says, and the button that starts its worker.
    fn centredMessage(self: *LaneViews, view: usize, text: []const u8, detail: ?[]const u8, offer_start: bool) void {
        const theme = ds.tokens.current;
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_xs) }, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .id_extra = view,
        });
        defer column.deinit();
        dvui.labelNoFmt(@src(), text, .{}, .{
            .color_text = .{ .color = theme.text_secondary },
            .gravity_x = 0.5,
            .id_extra = view,
        });
        if (detail) |line| {
            dvui.labelNoFmt(@src(), line, .{ .ellipsize = true }, .{
                .font = ds.font(theme.font_size_sm),
                .color_text = .{ .color = theme.text_secondary },
                .gravity_x = 0.5,
                .id_extra = view,
            });
        }
        if (offer_start) {
            if (layout.button(@src(), "Start again", .outlined)
                .icon("lane_start", ds.icons.rotate_ccw)
                .iconFirst()
                .gravityX(0.5)
                .idExtra(view)
                .tag(tagAt(start_tags, view))
                .draw())
            {
                self.act(view, .start);
            }
        }
    }

    /// A lane view's own camera: a drag orbits, a middle-drag pans, the wheel
    /// zooms. Each move is sent to its worker as a pose (`sync`).
    fn cameraInput(self: *LaneViews, lane: *Lane, view: usize, data: *dvui.WidgetData, rect: dvui.Rect.Physical) void {
        // Editing (`lane_views_edit.zig`): only in the focused lane's view,
        // once its copy holds the lane's world.
        const edit = if (view == self.focus) self.editing() else null;
        for (dvui.events()) |*event| {
            if (edit) |copy| if (event.evt == .key and !event.handled and lane.drag == .gizmo) {
                // Esc during a drag puts everything back.
                const key = event.evt.key;
                if (key.action == .down and key.code == .escape) {
                    copy.cancel();
                    lane.drag = .none;
                    dvui.captureMouse(null, event.num);
                    event.handle(@src(), data);
                }
            };
            if (event.evt != .mouse) continue;
            // Its own picture only: not under a menu floating over it, and
            // every move while it holds the mouse.
            if (!dvui.eventMatch(event, .{ .id = data.id, .r = rect })) continue;
            const mouse = event.evt.mouse;
            const x = mouse.p.x - rect.x;
            const y = mouse.p.y - rect.y;
            switch (mouse.action) {
                .press => {
                    self.focusView(view);
                    lane.drag = switch (mouse.button) {
                        .middle => .pan,
                        .left, .right => .orbit,
                        else => .none,
                    };
                    lane.press_x = x;
                    lane.press_y = y;
                    lane.travel = if (mouse.button == .left and edit != null) 0 else std.math.inf(f32);
                    if (mouse.button == .left) if (edit) |copy| {
                        if (copy.press(self.editView(lane, rect), x, y)) lane.drag = .gizmo;
                    };
                    if (lane.drag != .none) {
                        dvui.captureMouse(data, event.num);
                        event.handle(@src(), data);
                    }
                },
                .release => if (lane.drag != .none) {
                    switch (lane.drag) {
                        .gizmo => if (edit) |copy| copy.release(self.now),
                        // A left press that barely moved is a click: it selects.
                        .orbit => if (edit) |copy| if (lane.travel <= click_slop) {
                            copy.click(self.editView(lane, rect), lane.press_x, lane.press_y, mouse.mod, self.now);
                        },
                        else => {},
                    }
                    lane.drag = .none;
                    dvui.captureMouse(null, event.num);
                    event.handle(@src(), data);
                },
                .motion => |delta| switch (lane.drag) {
                    .none => if (edit) |copy| copy.hover(self.editView(lane, rect), x, y),
                    .gizmo => {
                        if (edit) |copy| copy.dragTo(self.editView(lane, rect), x, y, shortcuts.primaryHeld(mouse.mod));
                        event.handle(@src(), data);
                    },
                    .orbit => {
                        lane.travel += @abs(delta.x) + @abs(delta.y);
                        // Not yet: a click wobbles a pixel or two.
                        if (lane.travel <= click_slop) {
                            event.handle(@src(), data);
                            continue;
                        }
                        lane.camera.orbit(delta.x, delta.y, pivotOf(&lane.camera));
                        lane.camera_dirty = true;
                        event.handle(@src(), data);
                    },
                    .pan => {
                        lane.camera.panScreen(delta.x, delta.y, worldPerPixel(&lane.camera, rect.h));
                        lane.camera_dirty = true;
                        event.handle(@src(), data);
                    },
                },
                .wheel_y => |ticks| {
                    zoom(&lane.camera, ticks / dvui.scroll_speed);
                    lane.camera_dirty = true;
                    event.handle(@src(), data);
                },
                else => {},
            }
        }
        if (lane.drag != .none) dvui.captureMouseMaintain(.{ .id = data.id, .rect = rect, .subwindow_id = dvui.subwindowCurrentId() });
    }

    /// What the focused lane's picture is drawn with, for a click and the
    /// handles: its own camera's pose, as its worker draws it.
    fn editView(self: *const LaneViews, lane: *const Lane, rect: dvui.Rect.Physical) @import("gizmo.zig").View {
        _ = self;
        return edit_mod.viewOf(poseOf(&lane.camera), rect.w, rect.h, dvui.windowNaturalScale());
    }

    /// The `⋯` menu of the view it was opened on, and Play's list: floating,
    /// over every view. Draw after the grid.
    pub fn drawMenus(self: *LaneViews, trusted: bool) void {
        // Each fades in (docs/EDITOR.md → "Motion"); a pick closes it on the click.
        if (self.menu_view) |view| {
            const fade = motion.fadeIn("lane_menu", .menu);
            defer fade.restore();
            self.drawLaneMenu(view, trusted);
        }
        if (self.play_menu_open) {
            const fade = motion.fadeIn("lane_play_menu", .menu);
            defer fade.restore();
            self.drawPlayMenu();
        }
    }

    fn drawLaneMenu(self: *LaneViews, view: usize, trusted: bool) void {
        const row = self.rowOf(view) orelse {
            self.menu_view = null;
            return;
        };
        const theme = ds.tokens.current;
        const scale = dvui.windowNaturalScale();
        // Six rows.
        const rows: f32 = 6;
        const padding = layout.snapAt(theme.space_2xs, scale);
        const gap = layout.snapAt(theme.space_2xs, scale);
        const width: f32 = 240;
        const height = rows * layout.control_height + (rows - 1) * gap + 2 * padding + 2 * ds.hairline(scale);
        const left = @max(0, self.menu_anchor.x + self.menu_anchor.w - width);
        var sheet = ds.glass(@src())
            .rect(.{ .x = layout.snapAt(left, scale), .y = layout.snapAt(self.menu_anchor.y + self.menu_anchor.h + gap, scale), .w = width, .h = height })
            .solid(true)
            .gap(gap)
            .padding(padding)
            .radius(theme.radius_md)
            .draw();
        defer sheet.deinit();
        if (menuRow(@src(), "Play this copy", "lane_menu_play", ds.icons.play, menu_play_tag)) {
            self.menu_view = null;
            self.playView(view, row.folder.slice(), trusted);
            return;
        }
        if (menuRow(@src(), "Compare with main", "lane_menu_compare", ds.icons.columns_2, menu_compare_tag)) {
            self.menu_view = null;
            self.compare(view);
            return;
        }
        // The merge sheet (`merge_sheet.zig`), which the pane opens; while
        // this lane merges, the row says so and does nothing.
        const merging = if (self.source.merging()) |lane| std.mem.eql(u8, lane, row.name.slice()) else false;
        if (layout.button(@src(), if (merging) "Merging into main…" else "Merge into main…", .ghost)
            .icon("lane_menu_merge", ds.icons.git_merge)
            .iconFirst()
            .expand(.horizontal)
            .gravityX(0)
            .tag(menu_merge_tag)
            .disabled(merging)
            .draw() and !merging)
        {
            self.menu_view = null;
            self.merge_asked = row.name;
            self.merge_asked_fresh = true;
            return;
        }
        if (menuRow(@src(), "Stop its worker", "lane_menu_stop", ds.icons.square, menu_stop_tag)) {
            self.menu_view = null;
            self.act(view, .stop);
            return;
        }
        if (menuRow(@src(), "Remove (keeps its work)", "lane_menu_remove", ds.icons.trash_2, menu_remove_tag)) {
            self.menu_view = null;
            self.act(view, .remove);
            return;
        }
        // The chat's composer gets the lane's name (`chat_subagents.joinViews`).
        if (menuRow(@src(), "Ask about this copy", "lane_menu_ask", ds.icons.message_circle_question_mark, menu_ask_tag)) {
            self.menu_view = null;
            self.ask_about.set(row.name.slice());
            self.ask_fresh = true;
        }
    }

    fn menuRow(src: std.builtin.SourceLocation, text: []const u8, comptime name: [:0]const u8, icon: []const u8, tag: []const u8) bool {
        return layout.button(src, text, .ghost)
            .icon(name, icon)
            .iconFirst()
            .expand(.horizontal)
            .gravityX(0)
            .tag(tag)
            .draw();
    }

    /// Run a menu's op on lane `view`; a refusal goes to the status strip.
    fn act(self: *LaneViews, view: usize, action: source_mod.Action) void {
        const row = self.rowOf(view) orelse return;
        var name = row.name;
        var buffer: [200]u8 = undefined;
        if (self.source.act(name.slice(), action, &buffer)) |refused| self.setNotice(refused);
        self.source.refresh();
    }

    fn setNotice(self: *LaneViews, text: []const u8) void {
        self.notice.set(text);
        self.notice_fresh = true;
    }

    /// What a refused action or a failed launch said, once.
    pub fn takeNotice(self: *LaneViews) ?[]const u8 {
        if (!self.notice_fresh) return null;
        self.notice_fresh = false;
        return self.notice.slice();
    }

    /// The lane `⋯` Merge into main… was pressed on, once.
    pub fn takeMergeAsk(self: *LaneViews) ?[]const u8 {
        if (!self.merge_asked_fresh) return null;
        self.merge_asked_fresh = false;
        return self.merge_asked.slice();
    }

    /// **The lane the tool bar's Merge chip merges**: the copy Play's list
    /// picked, else the focused view's, else the first; null with no lanes.
    pub fn mergeTarget(self: *const LaneViews) ?[]const u8 {
        for ([_]usize{ self.play_pick, self.focus, 1 }) |view| {
            if (view == 0) continue;
            if (self.rowOf(view)) |row| return row.name.slice();
        }
        return null;
    }

    // ─── Play ──────────────────────────────────────────────────────────────

    /// Open the copy Play's list has picked in its own window.
    pub fn playPicked(self: *LaneViews, main_folder: []const u8, trusted: bool) void {
        const view = if (self.play_pick < self.viewCount()) self.play_pick else 0;
        const folder = if (self.rowOf(view)) |row| row.folder.slice() else main_folder;
        self.playView(view, folder, trusted);
    }

    fn playView(self: *LaneViews, view: usize, folder: []const u8, trusted: bool) void {
        _ = view;
        const launcher = self.launcher orelse {
            self.setNotice("This editor cannot open a window for a copy.");
            return;
        };
        var buffer: [200]u8 = undefined;
        if (launcher.open(folder, trusted, &buffer)) |refused| self.setNotice(refused);
    }

    /// The picked copy's name ("main" for the main one).
    pub fn pickName(self: *const LaneViews, buffer: []u8) []const u8 {
        const name = if (self.rowOf(self.play_pick)) |row| row.name.slice() else "main";
        const length = @min(name.len, buffer.len);
        @memcpy(buffer[0..length], name[0..length]);
        return buffer[0..length];
    }

    /// One entry of Play's list: `name · 4 min` (since its last checkpoint).
    pub fn pickText(self: *const LaneViews, buffer: []u8, view: usize, unix_now: i64) []const u8 {
        const name = self.nameOf(view);
        const at = if (self.rowOf(view)) |row| row.checkpoint_at else self.main_checkpoint_at;
        if (at <= 0) return std.fmt.bufPrint(buffer, "{s}", .{name}) catch name;
        var age_buffer: [32]u8 = undefined;
        const age = grid.ageText(&age_buffer, @max(0, unix_now - at));
        return std.fmt.bufPrint(buffer, "{s} · {s}", .{ name, age }) catch name;
    }

    fn drawPlayMenu(self: *LaneViews) void {
        const theme = ds.tokens.current;
        const scale = dvui.windowNaturalScale();
        const count = self.viewCount();
        const rows = search_field.rowsShown(self.copiesLike(self.play_search.text()));
        const padding = layout.snapAt(theme.space_2xs, scale);
        const gap = layout.snapAt(theme.space_2xs, scale);
        const searched = list_find.needed(count);
        const width = @max(self.play_anchor.w, if (searched) @as(f32, 260) else 200);
        const top = layout.snapAt(self.play_anchor.y + self.play_anchor.h + gap, scale);
        const over = if (searched) search_field.height() + gap else 0;
        const wanted = over + rows * layout.control_height + (rows - 1) * gap + 2 * padding + 2 * ds.hairline(scale);
        // No lower than the window: more copies than there is room for scroll.
        const height = @min(wanted, @max(over + 3 * layout.control_height, layout.snapDown(dvui.windowRect().h - top - gap)));
        var sheet = ds.glass(@src())
            .rect(.{ .x = layout.snapAt(self.play_anchor.x, scale), .y = top, .w = width, .h = height })
            .solid(true)
            .gap(gap)
            .padding(padding)
            .radius(theme.radius_md)
            .draw();
        defer sheet.deinit();
        // A field's keys never reach `handleKeys`.
        if (dvui.focusedSubwindowId() == dvui.subwindowCurrentId() and self.play_search.escaped()) {
            self.play_menu_open = false;
            return;
        }
        self.play_search.draw(@src(), count, .{ .tag = pick_search_tag, .clear_tag = pick_search_clear_tag, .placeholder = "Search the copies" });
        const query = self.play_search.text();
        const left = self.copiesLike(query);
        const taken = self.play_search.settle(left);
        if (left == 0) search_field.nothing(@src(), "copy", query);
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        const column = dvui.box(@src(), .{ .dir = .vertical, .gap = gap }, .{ .expand = .horizontal });
        defer column.deinit();
        const unix_now = std.Io.Timestamp.now(self.io, .real).toSeconds();
        var position: usize = 0;
        for (0..count) |view| {
            if (!list_find.matches(query, .{ .name = self.nameOf(view) })) continue;
            defer position += 1;
            const strip = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = view, .expand = .horizontal });
            defer strip.deinit();
            self.play_search.mark(position, strip.data());
            var text_buffer: [96]u8 = undefined;
            const text = self.pickText(&text_buffer, view, unix_now);
            const clicked = layout.button(@src(), text, if (view == self.play_pick) .accent_ghost else .ghost)
                .expand(.horizontal)
                .gravityX(0)
                .idExtra(view)
                .tag(tagAt(pick_tags, view))
                .draw();
            if (clicked or taken == position) {
                self.play_pick = view;
                self.play_menu_open = false;
            }
        }
    }

    /// How many of Play's list the words find.
    fn copiesLike(self: *const LaneViews, query: []const u8) usize {
        var found: usize = 0;
        for (0..self.viewCount()) |view| found += @intFromBool(list_find.matches(query, .{ .name = self.nameOf(view) }));
        return found;
    }

    /// What Play's list calls a view.
    fn nameOf(self: *const LaneViews, view: usize) []const u8 {
        return if (self.rowOf(view)) |row| row.name.slice() else "main";
    }
};

/// The tool bar's pick control, and its width (logical, edges included).
pub const play_pick_tag = "preview-tool-play-copy";
pub const play_pick_width: f32 = 136;

/// Where the rings go on a machine without `/dev/shm`, under the project:
/// the cache folder, which git ignores (`project/project.zig`).
pub const fallback_ring_folder = ".zigame/lane-pictures";

/// This process's id, in each ring's name.
pub fn processId() i64 {
    return switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

/// A frame handle that is only a rect: where the sheets centre while a lane's
/// view has the pane and the main picture (whose frame they would hang from)
/// is not drawn. Only its `bounds` is read; it is never `deinit`.
pub fn boundsHandle(bounds: dvui.Rect) ds.PreviewFrameHandle {
    return .{
        .outer = undefined,
        .picture = undefined,
        .corner = ds.tokens.current.preview_radius,
        .scale = dvui.windowNaturalScale(),
        .vignette_alpha = 0,
        .bounds = bounds,
    };
}

/// The label's second half: `set_component · 4 files`.
fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

pub fn doingText(buffer: []u8, row: *const Row) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    if (row.last_tool.len > 0) writer.writeAll(row.last_tool.slice()) catch {};
    if (row.changed > 0) {
        if (row.last_tool.len > 0) writer.writeAll(" · ") catch {};
        writer.print("{d} {s}", .{ row.changed, if (row.changed == 1) "file" else "files" }) catch {};
    }
    if (row.missing) {
        writer.writeAll(if (writer.buffered().len > 0) " · folder missing" else "folder missing") catch {};
    }
    return writer.buffered();
}

// ─── A view's camera ───────────────────────────────────────────────────────

/// The pose a worker is told, from a view's camera (as `PreviewPane.editorPose`).
pub fn poseOf(camera: *const FlyCamera) api.CameraPose {
    const position = camera.position();
    const forward = camera.forward();
    const up = camera.up();
    return .{
        .position = .{ position[0], position[1], position[2] },
        .forward = .{ forward[0], forward[1], forward[2] },
        .up = .{ up[0], up[1], up[2] },
        .orthographic = camera.mode == .orthographic,
        .ortho_size = camera.ortho_size,
    };
}

/// What a view orbits about: the point of its line of sight nearest the
/// world's origin, at least two metres out — a view has no selection of its own.
pub fn pivotOf(camera: *const FlyCamera) Vec {
    const forward = camera.forward();
    const along = @max(-math.dot3(camera.pos, forward)[0], 2.0);
    return camera.pos + forward * math.splat3(along);
}

/// How far one pixel of a picture `height` pixels tall moves the view at
/// its pivot.
pub fn worldPerPixel(camera: *const FlyCamera, height: f32) f32 {
    const pixels = @max(height, 1);
    return switch (camera.mode) {
        .orthographic => 2 * camera.ortho_size / pixels,
        .perspective => blk: {
            const distance = math.length3(pivotOf(camera) - camera.pos)[0];
            break :blk 2 * distance * @tan(camera.fov_y / 2) / pixels;
        },
    };
}

/// The wheel: toward the pivot in perspective, a zoom about it in 2D.
pub fn zoom(camera: *FlyCamera, steps: f32) void {
    switch (camera.mode) {
        .orthographic => camera.zoomAt(pivotOf(camera), steps),
        .perspective => camera.dollyAlong(camera.forward(), steps),
    }
}

test {
    _ = @import("lane_views_grid.zig");
    _ = @import("lane_views_tests.zig");
    _ = @import("lane_views_edit.zig");
    _ = @import("../lanes/worker_lines_tests.zig");
}
