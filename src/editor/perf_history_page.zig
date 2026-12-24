//! **The last ten minutes**, a page of the performance panel (docs/TESTING.md →
//! "The last ten minutes"): a bar for each two seconds, as high as its slowest
//! frame, the ones the game stuttered in marked; and under them the frames
//! that stood out, the game's own first and the worst before the others, with
//! what happened in each in a few words. A bar or a row opens its frame: what
//! it took, on what, and what to do about it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const page_rows = @import("perf_page_rows.zig");
const perf_overlay = @import("perf_overlay.zig");
const perf = @import("../harness/perf.zig");
const frame_history = @import("../harness/frame_history.zig");
const frame_report = @import("../harness/frame_report.zig");
const history_words = @import("../harness/frame_history_words.zig");
const plain = @import("../harness/frame_report_words.zig").plain;
const frame_history_ops = @import("../ops/frame_history_ops.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;
const Column = page_rows.Column;
const History = frame_history.History;
const wordOptions = page_rows.wordOptions;

pub const verdict_tag = "perf.history.verdict";
pub const graph_tag = "perf.history.graph";
/// The budget, in words, over the graph.
pub const budget_tag = "perf.history.budget";
/// What the opened frame took, and what was in it; and what to do about it.
pub const opened_tag = "perf.history.opened";
pub const next_tag = "perf.history.next";

/// How many there are beyond the rows.
pub const more_tag = "perf.history.more";

/// Rows of hitches: the worst.
pub const most_rows = 5;
const row_tags = tagsOf("perf.history.row.{d}");
const when_tags = tagsOf("perf.history.row.{d}.when");
const cause_tags = tagsOf("perf.history.row.{d}.cause");

fn tagsOf(comptime format: []const u8) [most_rows][]const u8 {
    var made: [most_rows][]const u8 = undefined;
    for (&made, 0..) |*tag, index| tag.* = std.fmt.comptimePrint(format, .{index});
    return made;
}

pub fn rowTag(index: usize) []const u8 {
    return row_tags[index];
}

/// How long ago its frame was.
pub fn whenTag(index: usize) []const u8 {
    return when_tags[index];
}

/// What was behind it.
pub fn causeTag(index: usize) []const u8 {
    return cause_tags[index];
}

/// What "3861.4 ms" and "10 min ago" take, so that the rows line up. A longer
/// one has the room it needs.
const ms_width: f32 = 66;
const when_width: f32 = 62;

/// The line that says how many more there are.
const more_height: f32 = 20;
const system_height: f32 = 16;
/// Of an opened frame, the parts of the engine with a line of their own: this
/// many, and each this much of it. What the others took is told in one.
const most_systems = 3;
const worth_a_line = 0.05;

const graph_height: f32 = 72;
/// The graph is a minute wide at first, and grows to all ten.
const fewest_columns = 30;
/// A bar this many budgets high fills the graph. The rows have the numbers.
const top_budgets = 3;
/// A bar is a pixel or two wide: a press takes the slowest one this near it.
const reach: f32 = 4;

pub const HistoryPage = struct {
    /// The opened frame's place in the history. Null: none is.
    opened: ?u64 = null,
    /// Its row, drawn the frame before: as tall as its words need.
    open_row: ?dvui.Id = null,

    pub fn draw(self: *HistoryPage, column: *Column, session: *const Session) void {
        const history = session.frame_history orelse return say(column, "No frames are kept here.", null, 0);
        if (history.total == 0) return say(column, "Press Play: the last ten minutes are kept, and what happened in the frames that took long.", verdict_tag, 0);
        self.drawWith(column, session, history) catch say(column, "Out of memory.", null, 0);
    }

    fn drawWith(self: *HistoryPage, column: *Column, session: *const Session, history: *const History) error{OutOfMemory}!void {
        const theme = ds.tokens.current;
        const arena = dvui.currentWindow().arena();
        const budget_ms = session.perf.budget_ms;
        const hitches = try frame_history_ops.tell(arena, history);
        const seen = frame_report.seenHitches(&hitches, budget_ms);
        column.words(
            @src(),
            if (seen.worst) |worst| try history_words.stutters(arena, &hitches, seen.times, worst) else try history_words.smooth(arena, &hitches, &seen, budget_ms),
            wordOptions(if (seen.worst == null and hitches.usual_ms <= budget_ms) chrome.onGlass(.secondary) else theme.destructive, verdict_tag, 0),
        );
        if (self.drawBars(column, history, budget_ms)) |place| self.open(place);
        if (self.opened) |place| {
            if (try frame_history_ops.reportOf(arena, history, place, budget_ms)) |found| {
                try drawOpened(arena, column, &found, self.leastRows(hitches.list.len));
            } else self.opened = null;
        }
        if (hitches.list.len != 0) try self.drawRows(arena, column, try frame_history_ops.worst(arena, history), hitches.list);
    }

    /// What the rows take at the least while a frame is open: its own, which
    /// says all of what happened, and the line that counts the others.
    fn leastRows(self: *const HistoryPage, count: usize) f32 {
        const id = self.open_row orelse return layout.snap(layout.control_height);
        const own = dvui.minSizeGet(id) orelse dvui.Size{};
        return own.h + if (count > 1) layout.snap(more_height) else 0;
    }

    /// As many rows as there is room for under the rest of the page, and how
    /// many more there are.
    fn drawRows(self: *HistoryPage, arena: Allocator, column: *Column, all: []const *const frame_history.Hitch, told: []const frame_report.Hitch) error{OutOfMemory}!void {
        const open_at: ?usize = for (all, 0..) |hitch, index| {
            if (self.opened == hitch.place) break index;
        } else null;
        const height = layout.snap(layout.control_height);
        const open_height = if (open_at == null) height else if (self.open_row) |id| (dvui.minSizeGet(id) orelse dvui.Size{}).h else height;
        const shown = rowsIn(column.left() - @max(0, open_height - height), all.len, height, layout.snap(more_height));
        self.open_row = null;
        var pressed: ?u64 = null;
        var rows = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer rows.deinit();
        for (0..shown) |slot| {
            // The opened one is always among them: it is what closes it.
            const index = if (slot + 1 == shown) @max(slot, open_at orelse 0) else slot;
            const row: Row = .{ .slot = slot, .hitch = all[index], .told = &told[index], .is_open = index == open_at };
            const drawn = try row.draw(arena, column, index);
            if (row.is_open) self.open_row = drawn.id;
            if (drawn.pressed) pressed = all[index].place;
        }
        if (all.len > shown) try drawMore(arena, column, all.len - shown);
        if (pressed) |place| self.open(place);
    }

    /// The same frame again closes it.
    fn open(self: *HistoryPage, place: u64) void {
        self.opened = if (self.opened == place) null else place;
    }

    /// The bars, the newest at the right. The place of the frame that was
    /// pressed, or null.
    fn drawBars(self: *const HistoryPage, column: *Column, history: *const History, budget_ms: f64) ?u64 {
        const theme = ds.tokens.current;
        var graph = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snap(graph_height) },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(graph_height) },
            .margin = page_rows.sides(),
            .name = "PerfHistoryGraph",
            .tag = graph_tag,
        });
        defer graph.deinit();
        column.drew(graph.data());
        const scale = dvui.windowNaturalScale();
        const well = graph.data().contentRectScale().r;
        well.fill(dvui.CornerRect.Physical.round(@round(theme.radius_sm * scale)), .{ .color = .{ .color = theme.surface_0 } });
        const clicked = dvui.clicked(graph.data(), .{ .hover_cursor = .hand });
        if (well.w <= 0 or well.h <= 0) return null;

        var kept: usize = 0;
        while (kept < frame_history.kept_columns and history.columnAt(frame_history.kept_columns - 1 - kept) != null) kept += 1;
        const shown = std.math.clamp(kept, fewest_columns, frame_history.kept_columns);
        const width = well.w / @as(f32, @floatFromInt(shown));
        const gap: f32 = if (width >= 3) 1 else 0;
        const top_ms = @max(budget_ms * top_budgets, 0.001);
        const pointer = dvui.currentWindow().mouse_pt.x;
        var pressed: ?*const frame_history.Column = null;
        for (0..kept) |back| {
            const moment = history.columnAt(frame_history.kept_columns - 1 - back).?;
            const slot: f32 = @floatFromInt(shown - 1 - back);
            const left = @round(well.x + slot * width);
            const right = @max(left + 1, @round(well.x + (slot + 1) * width) - gap);
            const height = @max(1, @round(@as(f32, @floatCast(@min(moment.worstMs() / top_ms, 1))) * well.h));
            const is_open = if (self.opened) |place| place / frame_history.column_frames == moment.place / frame_history.column_frames else false;
            const color = if (is_open) theme.accent else if (moment.hitch) theme.destructive else chrome.onGlass(.muted);
            const bar: dvui.Rect.Physical = .{ .x = left, .y = well.y + well.h - height, .w = right - left, .h = height };
            bar.fill(.square, .{ .color = .{ .color = color } });
            if (clicked and pointer >= left - reach * scale and pointer <= right + reach * scale) {
                if (pressed == null or moment.worst > pressed.?.worst) pressed = moment;
            }
        }
        // The budget line, and how much of it is one.
        const thickness = @max(1, @round(ds.hairline(scale) * scale));
        const line: dvui.Rect.Physical = .{ .x = well.x, .y = @round(well.y + well.h * (1 - 1.0 / @as(f32, top_budgets)) - thickness / 2), .w = well.w, .h = thickness };
        line.fill(.square, .{ .color = .{ .color = chrome.onGlass(.weak) } });
        // At the left, for the bars come in at the right; and on a ground of
        // its own, for ten minutes of them fill the graph.
        var buffer: [32]u8 = undefined;
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "budget {d:.1} ms", .{budget_ms}) catch "budget", .{}, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = chrome.onGlass(.muted) },
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.paddingXY(layout.snap(theme.space_2xs), layout.snap(theme.space_3xs)),
            .margin = dvui.Rect.all(0),
            .gravity_x = 0,
            .gravity_y = 0,
            .tag = budget_tag,
        });
        return if (pressed) |moment| moment.place else null;
    }
};

/// How many of `all` rows go into `room`, with the line that counts the others
/// where they do not all: one at least.
pub fn rowsIn(room: f32, all: usize, row_height: f32, count_height: f32) usize {
    var shown = @min(all, most_rows);
    while (shown > 1) : (shown -= 1) {
        const rows = @as(f32, @floatFromInt(shown)) * row_height;
        if (rows + (if (shown == all) 0 else count_height) <= room + 0.01) break;
    }
    return shown;
}

/// The opened frame: what it took and what was in it, what to do, and its time
/// system by system: as many of them as the words leave room for over the
/// `below` that the rows take.
fn drawOpened(arena: Allocator, column: *Column, found: *const frame_report.Report, below: f32) error{OutOfMemory}!void {
    const first = found.culprit() orelse return column.words(@src(), found.verdict, wordOptions(chrome.onGlass(.primary), opened_tag, 0));
    const told = try std.fmt.allocPrint(arena, "{s} {s}", .{ found.verdict, plain(arena, first.what) });
    column.words(@src(), told, wordOptions(chrome.onGlass(.secondary), opened_tag, 1));
    if (found.slow()) column.words(@src(), plain(arena, first.next), wordOptions(chrome.onGlass(.primary), next_tag, 2));

    const lines = (column.left() - below - page_rows.paragraphGap()) / layout.snap(system_height);
    // One line is the rest's.
    const most = std.math.clamp(@floor(lines + 0.01) - 1, 1, most_systems);
    var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer box.deinit();
    var rest_ms: f64 = 0;
    // The dearest first.
    for (found.systems, 0..) |*row, index| {
        const ms = row.ms orelse 0;
        if (index == 0 or (@as(f32, @floatFromInt(index)) < most and ms >= found.cpu_ms * worth_a_line)) {
            try drawSystem(arena, column, index, perf.System.parse(row.name), row.name, ms);
        } else rest_ms += ms;
    }
    if (rest_ms >= 0.005) try drawSystem(arena, column, most_systems, null, "the rest", rest_ms);
}

fn drawSystem(arena: Allocator, column: *Column, index: usize, system: ?perf.System, name: []const u8, ms: f64) error{OutOfMemory}!void {
    const theme = ds.tokens.current;
    const height = layout.snap(system_height);
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .padding = page_rows.sides(),
    });
    defer line.deinit();
    column.drew(line.data());
    perf_overlay.swatch(if (system) |known| perf_overlay.colorOf(known) else null, index);
    const color = chrome.onGlass(.secondary);
    dvui.labelNoFmt(@src(), name, .{}, .{
        .expand = .horizontal,
        .font = ds.font(theme.font_size_sm),
        .color_text = .{ .color = color },
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .gravity_y = 0.5,
    });
    dvui.labelNoFmt(@src(), try std.fmt.allocPrint(arena, "{d:.2} ms", .{ms}), .{ .align_x = 1 }, .{
        .font = ds.fontMono(theme.font_size_sm),
        .color_text = .{ .color = color },
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .min_size_content = .{ .w = layout.snap(ms_width), .h = 0 },
        .gravity_y = 0.5,
    });
}

/// One hitch: what was behind it, how long ago and how long it took. The opened
/// one says all of what happened, on as many lines as that takes.
const Row = struct {
    slot: usize,
    hitch: *const frame_history.Hitch,
    told: *const frame_report.Hitch,
    is_open: bool,

    const Drawn = struct { pressed: bool, id: dvui.Id };

    fn draw(self: *const Row, arena: Allocator, column: *Column, id_extra: usize) error{OutOfMemory}!Drawn {
        const theme = ds.tokens.current;
        const air = layout.snap(theme.space_2xs);
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .id_extra = id_extra,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) - 2 * air },
            .padding = .{ .x = page_rows.inset(), .y = air, .w = page_rows.inset(), .h = air },
            .background = self.is_open,
            .color_fill = .{ .color = theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .name = "PerfHitch",
            .tag = rowTag(self.slot),
        });
        defer row.deinit();
        column.drew(row.data());
        dvui.tabIndexSet(row.data().id, null, row.data().borderRectScale().r);
        const pressed = dvui.clicked(row.data(), .{ .hover_cursor = .hand });
        // The times first, packed from the right: the words give way, never they.
        dvui.labelNoFmt(@src(), try std.fmt.allocPrint(arena, "{d:.1} ms", .{self.told.ms}), .{ .align_x = 1 }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = chrome.onGlass(.secondary) },
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .min_size_content = .{ .w = layout.snap(ms_width), .h = 0 },
            .gravity_x = 1,
            .gravity_y = 0.5,
        });
        if (self.told.seconds_ago) |seconds| dvui.labelNoFmt(@src(), try history_words.agoShort(arena, seconds), .{ .align_x = 1 }, .{
            .font = ds.font(theme.font_size_sm),
            .color_text = .{ .color = chrome.onGlass(.muted) },
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .min_size_content = .{ .w = layout.snap(when_width), .h = 0 },
            .gravity_x = 1,
            .gravity_y = 0.5,
            .tag = whenTag(self.slot),
        });
        // What the game had no part in is nothing to look into.
        const color = chrome.onGlass(if (self.is_open) .primary else if (self.told.ours) .secondary else .muted);
        var options = wordOptions(color, causeTag(self.slot), 0).override(.{ .expand = .horizontal, .gravity_y = 0.5 });
        options.padding = dvui.Rect.all(0);
        options.margin = dvui.Rect.all(0);
        if (self.is_open) {
            chrome.words(@src(), self.told.cause, options);
        } else {
            // A file's path is as long as somebody made it; opened, it is whole.
            const short = try history_words.causeShort(arena, self.hitch);
            const first = std.mem.indexOfScalar(u8, short, ' ') orelse short.len;
            _ = page_rows.oneLineName(@src(), short[0..first], short[first..], options);
        }
        return .{ .pressed = pressed, .id = row.data().id };
    }
};

fn drawMore(arena: Allocator, column: *Column, count: usize) error{OutOfMemory}!void {
    const height = layout.snap(more_height);
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .padding = page_rows.sides(),
    });
    defer line.deinit();
    column.drew(line.data());
    dvui.labelNoFmt(@src(), try std.fmt.allocPrint(arena, "and {d} more", .{count}), .{}, .{
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = chrome.onGlass(.muted) },
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .gravity_y = 0.5,
        .tag = more_tag,
    });
}

fn say(column: *Column, text: []const u8, tag: ?[]const u8, id_extra: usize) void {
    column.words(@src(), text, wordOptions(chrome.onGlass(.muted), tag, id_extra));
}

test {
    _ = @import("perf_history_page_tests.zig");
}
