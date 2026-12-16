//! **The ratchet: today's layout findings, and they may only get fewer.**
//!
//! Every pane of the real editor is drawn headless over a sandbox project at
//! scale 1.0 and 1.75, linted, and the finding CLASSES (rule + source file and
//! line + widget, with a count) are compared against `tests/ui/lint-baseline.json`.
//!
//!  - a class that is not in the baseline, or is there fewer times: **the test
//!    fails** and prints the exact lines to add. Something got worse.
//!  - a class in the baseline the run no longer produces: **the test fails**
//!    and prints the exact lines to delete. Something was fixed, and the
//!    baseline must record that it was, or it can be broken again for free.
//!
//! So the file only ever shrinks, and "Green" is
//! finished when it is empty.
//!
//! Re-seeding it, after a deliberate change: run the suite with
//! `ZIGAME_UI_BASELINE=write` and the measurement is written to the file
//! instead of compared. That is a two-second operation and a reviewable diff;
//! doing it without reading the diff is how a ratchet becomes a rubber stamp.
const std = @import("std");
const build_ui_paths = @import("ui_paths");

/// Where `tests/ui/` is, whatever the process's working directory: the build
/// hands the test binary the baseline file's path (a build option may name a
/// file, never a directory) and this is its folder.
const fixture_dir = std.fs.path.dirname(build_ui_paths.baseline_file).?;
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Pane = ui_dump.Pane;
const BaselineEntry = ui_lint.BaselineEntry;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The template every pane is measured over: the same one the Phase 7 gate
/// drives, so a finding here is a finding a person would see.
const template = "sandbox3d";

/// One pane at one scale.
const Row = struct {
    pane: Pane,
    scale: f32,
    key: []const u8,
    widgets: usize,
    findings: usize,
    counts: [ui_lint.rule_count]u32,
    entries: []BaselineEntry,
};

/// The measurement, made once for the whole test binary. It outlives
/// `std.testing.allocator`, so it owns its bytes from the page allocator (a
/// process-lifetime table built on a test allocator is a leak report on
/// whichever test happens to run last).
const Measurement = struct {
    arena: std.heap.ArenaAllocator,
    rows: []Row,
};

var measurement: ?Measurement = null;
var measurement_failed = false;

fn measure() !*const Measurement {
    if (measurement) |*done| return done;
    if (measurement_failed) return error.SkipZigTest;

    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    errdefer arena.deinit();
    const kept = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    // Git ON, though nothing here commits: without a `.git` of its own the
    // project is INSIDE this repository, `history` refuses to read it, and the
    // chat pane draws no checkpoint strip â a different layout from the one a
    // person has, and a different one from what `zigame ui lint` prints.
    var project = try Project.createWithOptions(allocator, root, template, "UiLint", .{ .git = true });
    project.deinit();

    // Every display scale at 100 %, then the interface sizes Phase 16 added
    // on top of a display (`ui_dump.sized_runs`): a bigger interface is a
    // smaller logical window, and every pane still has to lay out in it.
    var runs: [ui_dump.scales.len + ui_dump.sized_runs.len]ui_dump.SizedRun = undefined;
    for (ui_dump.scales, 0..) |scale, index| runs[index] = .{ .scale = scale, .ui_scale_percent = 100 };
    for (ui_dump.sized_runs, 0..) |sized, index| runs[ui_dump.scales.len + index] = sized;

    var rows: std.ArrayList(Row) = .empty;
    for (std.meta.tags(Pane)) |pane| {
        for (runs) |sized| {
            const scale = sized.scale;
            const session = try Session.open(allocator, blocking_io.io(), root);
            defer session.deinit();
            try session.loadDefaultScene();

            var run = ui_dump.Run.openWith(allocator, session, pane, .{ .scale = scale, .ui_scale_percent = sized.ui_scale_percent }) catch |err| {
                if (err == error.SkipZigTest) {
                    measurement_failed = true;
                    arena.deinit();
                    return error.SkipZigTest;
                }
                return err;
            };
            defer run.deinit();

            var dump = try run.capture(allocator);
            defer dump.deinit();
            var findings = try dump.lint(allocator, .{});
            defer findings.deinit();
            const measured = try ui_lint.summarise(allocator, &findings);
            defer allocator.free(measured);

            const entries = try kept.alloc(BaselineEntry, measured.len);
            for (measured, entries) |source, *target| {
                target.* = .{
                    .rule = try kept.dupe(u8, source.rule),
                    .file = try kept.dupe(u8, source.file),
                    .line = source.line,
                    .widget = try kept.dupe(u8, source.widget),
                    .count = source.count,
                };
            }
            var key_buffer: [64]u8 = undefined;
            try rows.append(kept, .{
                .pane = pane,
                .scale = scale,
                .key = try kept.dupe(u8, ui_dump.keyForSized(&key_buffer, pane, scale, sized.ui_scale_percent)),
                .widgets = dump.frame.widgets.len,
                .findings = findings.items.len,
                .counts = findings.counts(),
                .entries = entries,
            });
        }
    }

    measurement = .{ .arena = arena, .rows = try rows.toOwnedSlice(kept) };
    return &measurement.?;
}

fn baselinePath(buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/lint-baseline.json", .{fixture_dir});
}

/// The baseline as it was when this binary was compiled. Embedded rather than
/// read: a build option carries the PATH, which does not change when the file
/// does, so a run cached against the old content would pass a ratchet that no
/// longer holds.
const baseline_document: []const u8 = @embedFile("ui_lint_baseline");

/// Write the measurement as the baseline file (`ZIGAME_UI_BASELINE=write`).
fn writeBaseline(done: *const Measurement) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const writer = &text.writer;
    try writer.writeAll(
        \\{
        \\  "note": "zigame ui lint findings that exist today (docs/TESTING.md -> The UI dump and lint). This file may only SHRINK: a new finding fails src/editor/ui_lint_gate_tests.zig, and a fixed one must be deleted from here in the same commit.",
        \\  "panes": {
        \\
    );
    for (done.rows, 0..) |row, index| {
        try writer.print("    \"{s}\": [\n", .{row.key});
        try ui_lint.writeEntries(row.entries, writer, "      ");
        try writer.print("    ]{s}\n", .{if (index + 1 == done.rows.len) "" else ","});
    }
    try writer.writeAll("  }\n}\n");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try baselinePath(&buffer);
    std.Io.Dir.cwd().createDirPath(blocking_io.io(), fixture_dir) catch {};
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = text.written() });
    std.debug.print("ui lint baseline written to {s}\n", .{path});
}

fn wantsWrite() bool {
    const value = std.c.getenv("ZIGAME_UI_BASELINE") orelse return false;
    return std.mem.eql(u8, std.mem.span(value), "write");
}

test "the lint ratchet: no pane gained a finding at either scale" {
    const done = try measure();
    if (wantsWrite()) {
        try writeBaseline(done);
        return;
    }
    const document = baseline_document;

    var total_added: usize = 0;
    for (done.rows) |row| {
        const parsed = try ui_lint.parseBaseline(allocator, document, row.key);
        defer if (parsed) |entries| ui_lint.freeBaseline(allocator, entries);
        const baseline: []const BaselineEntry = if (parsed) |entries| entries else &.{};
        const drift = try ui_lint.compareBaseline(allocator, row.entries, baseline);
        defer allocator.free(drift.added);
        defer allocator.free(drift.gone);
        if (drift.added.len == 0) continue;
        total_added += drift.added.len;
        std.debug.print("\n{s}: {d} NEW finding class(es). Fix them, or add these to tests/ui/lint-baseline.json under \"{s}\":\n", .{
            row.key,
            drift.added.len,
            row.key,
        });
        try printEntries(drift.added);
    }
    try std.testing.expectEqual(@as(usize, 0), total_added);
}

test "the lint baseline only shrinks: a fixed finding is deleted from it" {
    const done = try measure();
    if (wantsWrite()) return;
    const document = baseline_document;

    var total_gone: usize = 0;
    for (done.rows) |row| {
        const parsed = try ui_lint.parseBaseline(allocator, document, row.key);
        defer if (parsed) |entries| ui_lint.freeBaseline(allocator, entries);
        const baseline: []const BaselineEntry = if (parsed) |entries| entries else &.{};
        const drift = try ui_lint.compareBaseline(allocator, row.entries, baseline);
        defer allocator.free(drift.added);
        defer allocator.free(drift.gone);
        if (drift.gone.len == 0) continue;
        total_gone += drift.gone.len;
        std.debug.print("\n{s}: {d} finding class(es) are FIXED. Delete these lines from tests/ui/lint-baseline.json under \"{s}\" (lower the count where it is not 0):\n", .{
            row.key,
            drift.gone.len,
            row.key,
        });
        try printEntries(drift.gone);
    }
    try std.testing.expectEqual(@as(usize, 0), total_gone);
}

test "the measurement itself: widgets and findings per pane and scale" {
    const done = try measure();
    std.debug.print("\n  pane@scale        widgets  findings  by rule\n", .{});
    for (done.rows) |row| {
        std.debug.print("  {s:<16}  {d:>7}  {d:>8}  ", .{ row.key, row.widgets, row.findings });
        for (std.meta.tags(ui_lint.Rule), row.counts) |rule, count| {
            if (count == 0) continue;
            std.debug.print("{s}={d} ", .{ @tagName(rule), count });
        }
        std.debug.print("\n", .{});
        // A pane that drew nothing measures nothing, and a green lint over an
        // empty frame is the failure mode this catches.
        try expect(row.widgets > 0);
    }
}

fn printEntries(entries: []const BaselineEntry) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try ui_lint.writeEntries(entries, &text.writer, "      ");
    std.debug.print("{s}", .{text.written()});
}
