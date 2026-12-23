//! **"Why is it slow?"**, a page of the performance panel (docs/TESTING.md →
//! "Why is it slow?"): the report `get_perf` and `zigame perf` give, of the
//! game as it plays. The verdict, then what costs the most and the next step,
//! then the rest, the dearest first. A row's button selects its entity.
//!
//! The report is asked for about once a second, while the page is on the
//! screen and never otherwise. It only looks (`PerfReportRequest.only_look`):
//! the panel has every picture timed already.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const rows = @import("perf_page_rows.zig");
const api = @import("../ops/api.zig");
const frame_report_ops = @import("../ops/frame_report_ops.zig");
const frame_report = @import("../harness/frame_report.zig");
const plain = @import("../harness/frame_report_words.zig").plain;
const Session = @import("../ops/ops.zig").Session;

pub const verdict_tag = "perf.why.verdict";
/// What to do about the first thing in the list.
pub const next_tag = "perf.why.next";

/// The tags of row `index`: its name, and the button that selects its entity.
pub fn nameTag(index: usize) []const u8 {
    return name_tags[index];
}

pub fn selectTag(index: usize) []const u8 {
    return select_tags[index];
}

const name_tags = numbered("perf.why.name.");
const select_tags = numbered("perf.why.select.");

fn numbered(comptime prefix: []const u8) [frame_report.max_findings][]const u8 {
    var tags: [frame_report.max_findings][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
    return tags;
}

/// Pictures the pane draws between two reports, and while something in the
/// one it has is still being measured.
const refresh_pictures = 60;
const waiting_pictures = 8;

pub const WhyPage = struct {
    report: ?api.PerfReport = null,
    /// Pictures drawn since it was asked for, and how many it is good for.
    age: u32 = 0,
    good_for: u32 = 0,

    pub fn deinit(self: *WhyPage) void {
        if (self.report) |*report| report.deinit();
        self.report = null;
    }

    /// Once a picture, before the page is drawn: a new report when the one it
    /// has is old.
    pub fn refresh(self: *WhyPage, session: *Session) void {
        self.age += 1;
        if (self.report != null and self.age < self.good_for) return;
        self.age = 0;
        const fresh = session.ops().perfReport(session.allocator, .{ .only_look = true }) catch |err| {
            // Said in the log by the op; the page keeps what it has.
            self.good_for = refresh_pictures;
            std.debug.assert(err != error.InvalidField); // it asked for nothing
            return;
        };
        self.deinit();
        self.report = fresh;
        const waits = fresh.report.gpu_ms == null or lookForLine(session, &fresh.report);
        self.good_for = if (waits) waiting_pictures else refresh_pictures;
    }

    /// Draw the page into `column`. The entity whose button was pressed, or
    /// null.
    pub fn draw(self: *const WhyPage, column: *rows.Column) ?api.Entity {
        const theme = ds.tokens.current;
        const report = if (self.report) |*held| &held.report else return null;
        const arena = dvui.currentWindow().arena();
        const first = report.culprit();
        column.words(@src(), if (first == null) "Press Play: the page says what a frame's time goes to." else report.verdict, rows.wordOptions(
            if (report.slow()) theme.destructive else chrome.onGlass(.secondary),
            verdict_tag,
            0,
        ));
        var selected: ?api.Entity = null;
        for (report.findings, 0..) |*finding, index| {
            {
                var row = layout.snappedRow(@src(), index);
                defer row.deinit();
                if (drawName(report.findings, index)) selected = finding.entity;
                column.words(@src(), plain(arena, finding.what), rows.wordOptions(chrome.onGlass(.muted), null, index));
            }
            // What to do is worth reading for what comes first; the rest is there to compare.
            if (index == 0) {
                column.words(@src(), plain(arena, report.next()), rows.wordOptions(chrome.onGlass(if (report.slow()) .primary else .muted), next_tag, 0));
            }
        }
        return selected;
    }
};

/// Have the line of the script that leads looked for, when nobody knows it:
/// without it the page names the file alone. True: it is on its way.
fn lookForLine(session: *Session, report: *const frame_report.Report) bool {
    if (session.play_state != .playing) return false;
    return frame_report_ops.findItsLine(session, report) catch false;
}

/// A row: its name, its milliseconds, and the button that selects its entity.
fn drawName(findings: []const frame_report.Finding, index: usize) bool {
    const finding = &findings[index];
    var buffer: [24]u8 = undefined;
    const row: rows.NameRow = .{
        .name = finding.name,
        .tag = nameTag(index),
        .value = if (finding.ms > 0) std.fmt.bufPrint(&buffer, "{d:.2} ms", .{finding.ms}) catch "" else "",
        .select_tag = if (finding.entity == null) null else selectTag(index),
        .buttons_beside = rows.anySelects(findings),
    };
    return row.draw();
}

test {
    _ = @import("perf_why_page_tests.zig");
}
