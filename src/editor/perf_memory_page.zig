//! **"What holds the memory?"**, a page of the performance panel
//! (docs/TESTING.md → "What holds the memory?"): the report `get_perf` and
//! `zigame perf --memory` give, of the game as it is. The verdict, then what
//! takes the most and the next step, then everything by kind and by file with
//! what grew since the first look. A row's button selects its entity.
//!
//! One look when the page is opened, and one for each press of a button. A
//! look goes over everything the scripts keep, which takes as long as a
//! garbage collection: a page that looked by itself would be the stutter
//! somebody opened the panel for.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const page_rows = @import("perf_page_rows.zig");
const api = @import("../ops/api.zig");
const memory_report = @import("../harness/memory_report.zig");
const memory_words = @import("../harness/memory_report_words.zig");
const plain = @import("../harness/frame_report_words.zig").plain;
const ago = @import("../harness/frame_history_words.zig").ago;
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;
const Column = page_rows.Column;
const Report = memory_report.Report;
const wordOptions = page_rows.wordOptions;

pub const verdict_tag = "perf.memory.verdict";
/// What to do about the first thing in the list.
pub const next_tag = "perf.memory.next";
/// What it is compared with.
pub const since_tag = "perf.memory.since";
pub const look_tag = "perf.memory.look";
pub const from_here_tag = "perf.memory.from_here";

/// Things told in words: the rest is in the tables.
const most_findings = 3;
/// Rows by file, and rows of what no file is behind.
const most_rows = 8;

const name_tags = numbered("perf.memory.name.");
const select_tags = numbered("perf.memory.select.");

fn numbered(comptime prefix: []const u8) [most_findings][]const u8 {
    var tags: [most_findings][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
    return tags;
}

/// The tags of thing `index`: its name, and the button that selects its entity.
pub fn nameTag(index: usize) []const u8 {
    return name_tags[index];
}

pub fn selectTag(index: usize) []const u8 {
    return select_tags[index];
}

const row_height: f32 = 16;
/// "1024 MB", in the panel's small digits.
const number_width: f32 = 58;

pub const MemoryPage = struct {
    report: ?api.MemoryReport = null,
    /// What the next picture asks for: opened, the page looks once.
    wanted: Wanted = .look,

    const Wanted = enum { nothing, look, from_here };

    /// Let go of what it has. Opened again, it looks again.
    pub fn deinit(self: *MemoryPage) void {
        if (self.report) |*report| report.deinit();
        self.* = .{};
    }

    /// Once a picture, before the page is drawn: the look somebody wants.
    pub fn refresh(self: *MemoryPage, session: *Session) void {
        if (self.wanted == .nothing) return;
        const from_here = self.wanted == .from_here;
        self.wanted = .nothing;
        const fresh = session.ops().memoryReport(session.allocator, .{ .from_here = from_here }) catch |err| {
            // Said in the log by the op; the page keeps what it has.
            std.debug.assert(err != error.InvalidField); // it asked for nothing
            return;
        };
        if (self.report) |*old| old.deinit();
        self.report = fresh;
    }

    /// Draw the page into `column`. The entity whose button was pressed, or
    /// null.
    pub fn draw(self: *MemoryPage, column: *Column) ?api.Entity {
        const report = if (self.report) |*held| &held.report else return null;
        return self.drawReport(column, report) catch null;
    }

    fn drawReport(self: *MemoryPage, column: *Column, report: *const Report) error{OutOfMemory}!?api.Entity {
        const theme = ds.tokens.current;
        const arena = dvui.currentWindow().arena();
        column.words(@src(), report.verdict, wordOptions(if (report.over) theme.destructive else if (report.grows) theme.warning else chrome.onGlass(.secondary), verdict_tag, 0));

        var selected: ?api.Entity = null;
        const findings = report.findings[0..@min(report.findings.len, most_findings)];
        for (findings, 0..) |*finding, index| {
            {
                var box = layout.snappedRow(@src(), index);
                defer box.deinit();
                const row: page_rows.NameRow = .{
                    .name = finding.name,
                    .tag = nameTag(index),
                    .value = try sizeText(arena, finding.room.total()),
                    .select_tag = if (finding.entity == null) null else selectTag(index),
                    .buttons_beside = page_rows.anySelects(findings),
                };
                if (row.draw()) selected = finding.entity;
                column.words(@src(), plain(arena, finding.what), wordOptions(chrome.onGlass(.muted), null, 0));
            }
            // The first is what to begin with; the others are there to compare.
            if (index == 0) column.words(@src(), plain(arena, finding.next), wordOptions(chrome.onGlass(.primary), next_tag, 1));
        }

        self.drawButtons(column);
        const compared = report.seconds > 0;
        const since = if (compared) try std.fmt.allocPrint(arena, "Compared with {s}.", .{try ago(arena, report.seconds)}) else "Look again in a while: what grew since now is then told.";
        column.words(@src(), since, wordOptions(chrome.onGlass(.muted), since_tag, 1));

        try drawTable(arena, column, 0, .{ "by kind", "GPU", "RAM" }, report.kinds, compared, .both);
        try drawTable(arena, column, 1, .{ "by file", "", "holds" }, report.files, compared, .total);
        try drawTable(arena, column, 2, .{ "no file behind it", "", "holds" }, report.others, compared, .total);
        return selected;
    }

    fn drawButtons(self: *MemoryPage, column: *Column) void {
        const height = layout.snap(layout.control_height);
        // The first has an edge of its own, which stands where the words do.
        var row = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
            .padding = page_rows.sides(),
        });
        defer row.deinit();
        column.drew(row.data());
        // One group of buttons, not a label and a value under the title's.
        var group = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_2xs) }, .{ .expand = .vertical });
        defer group.deinit();
        const Choice = struct { label: []const u8, tag: []const u8, wanted: Wanted, tip: []const u8 };
        for ([_]Choice{
            .{ .label = "Look again", .tag = look_tag, .wanted = .look, .tip = "What is held now, and what grew since the first look" },
            .{ .label = "Compare from now", .tag = from_here_tag, .wanted = .from_here, .tip = "Forget the looks before: what grew is told from now on" },
        }, 0..) |choice, index| {
            var cell = layout.snappedCell(@src(), index);
            defer cell.deinit();
            const rect = cell.data().borderRectScale().r;
            if (layout.button(@src(), choice.label, if (choice.wanted == .look) .outlined else .ghost).tag(choice.tag).draw()) self.wanted = choice.wanted;
            ds.tooltip(@src(), rect).text(choice.tip).draw();
        }
    }
};

/// Rows under a heading: a name and its bytes, the largest first, and what
/// grew when there is something to compare with. Nothing without rows.
fn drawTable(arena: Allocator, column: *Column, id_extra: usize, heading: [3][]const u8, rows: []const memory_report.Row, compared: bool, sides: enum { both, total }) error{OutOfMemory}!void {
    if (rows.len == 0) return;
    var table = dvui.box(@src(), .{ .dir = .vertical }, .{ .id_extra = id_extra, .expand = .horizontal });
    defer table.deinit();
    drawLine(null, 0, chrome.onGlass(.weak), heading[0], .{ heading[1], heading[2], if (compared) "grew" else "" }, "");
    // By kind there are few, and each is asked for.
    const shown = if (sides == .both) rows else rows[0..@min(rows.len, most_rows)];
    for (shown, 1..) |*row, index| {
        const grew = if (compared) try std.fmt.allocPrint(arena, "{f}", .{memory_words.change(row.grew)}) else "";
        const bytes = switch (sides) {
            .both => .{ try sizeText(arena, row.room.card), try sizeText(arena, row.ram()) },
            .total => .{ "", try sizeText(arena, row.total()) },
        };
        const all = if (row.note.len == 0) row.name else try std.fmt.allocPrint(arena, "{s}: {s}", .{ row.name, plain(arena, row.note) });
        drawLine(column, index, chrome.onGlass(.secondary), row.name, .{ bytes[0], bytes[1], grew }, if (sides == .both) "" else all);
    }
    if (rows.len == shown.len) return;
    var rest: u64 = 0;
    for (rows[shown.len..]) |*row| rest +|= row.room.total();
    drawLine(column, shown.len + 1, chrome.onGlass(.muted), try std.fmt.allocPrint(arena, "and {d} more", .{rows.len - shown.len}), .{ "", try sizeText(arena, rest), "" }, "");
}

/// One line of a table. `column`: null for its heading. `told`: all there is to
/// say of it, under the pointer.
fn drawLine(column: ?*Column, index: usize, color: dvui.Color, name: []const u8, numbers: [3][]const u8, told: []const u8) void {
    const theme = ds.tokens.current;
    const height = layout.snap(row_height);
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .padding = page_rows.sides(),
    });
    defer line.deinit();
    if (column) |page| page.drew(line.data());
    const rect = line.data().borderRectScale().r;
    const width = layout.snap(number_width);
    // From the right: the numbers, the last one first, and the name what is left.
    for (0..numbers.len) |from_the_right| {
        const place = numbers.len - 1 - from_the_right;
        const number = numbers[place];
        if (number.len == 0) continue;
        dvui.labelNoFmt(@src(), number, .{ .align_x = 1 }, .{
            .id_extra = place,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = color },
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .min_size_content = .{ .w = width, .h = 0 },
            .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
            .gravity_x = 1,
            .gravity_y = 0.5,
        });
    }
    // A path is as long as somebody made it; under the pointer it is whole.
    _ = page_rows.oneLineName(@src(), name, "", .{ .font = ds.font(theme.font_size_sm), .color_text = .{ .color = color } });
    if (told.len != 0) ds.tooltip(@src(), rect).text(told).draw();
}

/// As in the report's text: nothing is a dash, and what was not counted a
/// question mark.
fn sizeText(arena: Allocator, bytes: ?u64) error{OutOfMemory}![]const u8 {
    const known = bytes orelse return "?";
    return if (known == 0) "-" else std.fmt.allocPrint(arena, "{f}", .{memory_words.size(known)});
}

test {
    _ = @import("perf_memory_page_tests.zig");
}
