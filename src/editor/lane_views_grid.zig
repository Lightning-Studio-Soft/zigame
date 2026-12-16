//! **The right pane's views, as arithmetic**:
//! which views show, where each cell goes, what a lane's state is called and
//! how old a picture or a checkpoint reads. No dvui, no GPU, no clock: every
//! answer here is a function of its arguments, so the tests can say what a
//! grid of four lanes looks like without drawing one (`lane_views.zig` draws).
//!
//! **The grid**: the main view and one view per lane, main first, in reading
//! order; columns = ⌈√views⌉, rows = ⌈views ÷ columns⌉, an empty cell left
//! empty. Below a view's minimum (`min_picture`, logical) the columns that fit
//! are kept and the grid scrolls down. Every edge is a whole physical pixel:
//! the plan is made in physical pixels and the caller converts.
const std = @import("std");

/// A view's picture is never smaller than this, in logical pixels (the design's
/// 240×135, a 16:9 thumbnail a person can still read a scene in).
pub const min_picture_width: f32 = 240;
pub const min_picture_height: f32 = 135;

/// One cell, in physical pixels from the grid's top-left corner. Whole numbers.
pub const Cell = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

/// The grid for `count` views in an area.
pub const Plan = struct {
    count: usize,
    columns: usize,
    rows: usize,
    /// A cell's size, label row included (physical).
    cell_w: f32,
    cell_h: f32,
    gap: f32,
    /// The grid's whole height (physical): more than the area's when it scrolls.
    content_h: f32,
    scrolls: bool,

    /// Cell `index` (reading order), or null past the last view.
    pub fn cell(self: Plan, index: usize) ?Cell {
        if (index >= self.count or self.columns == 0) return null;
        const column = index % self.columns;
        const row = index / self.columns;
        return .{
            .x = @as(f32, @floatFromInt(column)) * (self.cell_w + self.gap),
            .y = @as(f32, @floatFromInt(row)) * (self.cell_h + self.gap),
            .w = self.cell_w,
            .h = self.cell_h,
        };
    }
};

/// What the grid needs to know, all in physical pixels.
pub const Area = struct {
    width: f32,
    height: f32,
    /// Between two cells.
    gap: f32,
    /// A view's label row, above its picture.
    label: f32,
    /// The smallest picture (`min_picture_*` times the scale).
    min_width: f32,
    min_height: f32,
};

/// ⌈√count⌉, at least 1.
pub fn columnsFor(count: usize) usize {
    if (count <= 1) return 1;
    var columns: usize = 1;
    while (columns * columns < count) columns += 1;
    return columns;
}

/// Lay `count` views out in `area`.
pub fn plan(area: Area, count: usize) Plan {
    const views = @max(count, 1);
    const width = @max(@floor(area.width), 1);
    const height = @max(@floor(area.height), 1);
    const gap = @round(area.gap);
    // Columns: the square's, then as many of them as still fit at the
    // minimum width (never fewer than one).
    var columns = columnsFor(views);
    while (columns > 1) {
        const cells_w = (width - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns));
        if (cells_w >= area.min_width) break;
        columns -= 1;
    }
    const rows = (views + columns - 1) / columns;
    const cell_w = @max(@floor((width - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns))), 1);
    const fit_h = @floor((height - gap * @as(f32, @floatFromInt(rows - 1))) / @as(f32, @floatFromInt(rows)));
    const smallest = @round(area.min_height + area.label);
    const cell_h = @max(fit_h, smallest);
    const content_h = cell_h * @as(f32, @floatFromInt(rows)) + gap * @as(f32, @floatFromInt(rows - 1));
    return .{
        .count = views,
        .columns = columns,
        .rows = rows,
        .cell_w = cell_w,
        .cell_h = cell_h,
        .gap = gap,
        .content_h = content_h,
        .scrolls = content_h > height,
    };
}

// ─── Which views show ──────────────────────────────────────────────────────

/// How the pane is split. View 0 is the main copy; view N is the Nth lane.
pub const Mode = union(enum) {
    /// Every view in the grid.
    grid,
    /// One view has the whole pane (its icon, a double click on its label,
    /// `Ctrl+Enter`); `Esc` puts the grid back.
    maximised: usize,
    /// The main view and one lane's side by side (its `⋯` → Compare with main).
    compare: usize,
};

/// The views shown, in order, into `out`; `count` views exist (main included).
/// A maximised or compared view that is gone shows the grid.
pub fn shown(mode: Mode, count: usize, out: []usize) []const usize {
    switch (mode) {
        .maximised => |view| if (view < count and out.len >= 1) {
            out[0] = view;
            return out[0..1];
        },
        .compare => |view| if (view > 0 and view < count and out.len >= 2) {
            out[0] = 0;
            out[1] = view;
            return out[0..2];
        },
        .grid => {},
    }
    const n = @min(count, out.len);
    for (0..n) |index| out[index] = index;
    return out[0..n];
}

// ─── A lane's state ────────────────────────────────────────────────────────

/// What the label says a lane is doing.
pub const State = enum {
    working,
    waiting,
    done,
    failed,
    idle,

    pub fn word(self: State) []const u8 {
        return switch (self) {
            .working => "working",
            .waiting => "waiting for you",
            .done => "done",
            .failed => "failed",
            .idle => "idle",
        };
    }
};

/// What the chat knows about a lane that its worker cannot say: its subagent
/// working (also while it thinks and calls nothing), a card of its waiting
/// for the person, its subagent finished or failed. Set by the chat's
/// subagent groups (`LaneViews.mark`); `none` lets the worker decide.
pub const Mark = enum { none, working, waiting, done, failed };

/// What the worker says (`api.LaneWorkerState`, without importing the ops).
pub const Worker = enum { none, starting, running, stopped, crashed };

/// A call forwarded within this many seconds means the lane is working.
pub const working_seconds: i64 = 8;

pub fn stateOf(mark: Mark, worker: Worker, last_call_age: ?i64) State {
    return switch (mark) {
        .waiting => .waiting,
        .failed => .failed,
        .working => if (worker == .crashed) .failed else .working,
        .done => if (worker == .crashed) .failed else .done,
        .none => switch (worker) {
            .crashed => .failed,
            .starting => .working,
            .running => if (last_call_age) |age| (if (age <= working_seconds) .working else .idle) else .idle,
            .none, .stopped => .idle,
        },
    };
}

// ─── Ages ──────────────────────────────────────────────────────────────────

/// "now", "12 s", "4 min", "3 h", "2 d": how long ago, in the fewest words.
pub fn ageText(buffer: []u8, seconds: i64) []const u8 {
    const s = @max(seconds, 0);
    return (if (s < 1)
        std.fmt.bufPrint(buffer, "now", .{})
    else if (s < 60)
        std.fmt.bufPrint(buffer, "{d} s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buffer, "{d} min", .{@divFloor(s, 60)})
    else if (s < 86400)
        std.fmt.bufPrint(buffer, "{d} h", .{@divFloor(s, 3600)})
    else
        std.fmt.bufPrint(buffer, "{d} d", .{@divFloor(s, 86400)})) catch "";
}

/// **When a picture reads as stale**: it is older than three of its frames
/// and older than a second. A worker held by a long call publishes nothing,
/// and that is what the age on the picture is for; a frame or two late is
/// only the rate.
pub fn isStale(age_ms: i64, interval_ms: u32) bool {
    return age_ms > @max(3 * @as(i64, interval_ms), 1000);
}

/// The picture's rate:
/// the focused view at 30 frames a second, the others at 10.
pub const focused_interval_ms: u32 = 33;
pub const other_interval_ms: u32 = 100;

pub fn intervalFor(focused: bool) u32 {
    return if (focused) focused_interval_ms else other_interval_ms;
}

test {
    _ = @import("lane_views_grid_tests.zig");
}
