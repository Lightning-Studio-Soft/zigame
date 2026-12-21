//! The `zigame` subcommands for `zigame ui dump|lint|shots`: the editor's own layout measured
//! headless, and the lint baseline ratchet. Split out of `commands.zig`, whose `execute` dispatches
//! here; each command opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const ui_dump = @import("../editor/ui_dump.zig");
const ui_lint = @import("../editor/ui_lint.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const openLoaded = command_session.openLoaded;

/// `zigame asset <dir> add|ls|rm` — the terminal's door onto the asset ops
/// (docs/ASSETS.md). `add` opens the project's default scene first, because an
/// import that places something has to place it in a world.
// ─── The UI dump and lint (docs/TESTING.md → "The UI dump and lint") ────────
//
// One frame of the real editor, drawn headless over the project, measured
// rather than photographed. The same three doors as everything else: this
// command, the harness (`Harness.dumpUi` / `lintUi`) and `/ui-dump` in the
// chat. There is deliberately no MCP tool: the agent that needs this is the one
// working on zigame's own editor from a terminal, not the one inside it.

/// `zigame ui`.
pub fn runUi(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const action = invocation.ui_action.?;
    const ui_state: ui_dump.Run.State = switch (invocation.ui_state) {
        .rest => .rest,
        .hover => .hover,
    };
    // `dump` and `lint` answer about ONE frame, so an unsaid pane or scale is
    // the obvious one. `shots` is for looking at the whole editor, so an
    // unsaid one is EVERY pane at every scale.
    // A `--baseline` run is a GATE, not a look: it answers "is the editor's own
    // layout clean", which is a question about every pane at every scale.
    const whole_editor = action == .shots or (action == .lint and invocation.baseline != null);
    const panes: []const ui_dump.Pane = if (invocation.pane) |chosen|
        &.{paneOf(chosen)}
    else if (whole_editor)
        &.{ .shell, .chat, .preview, .drawer, .welcome, .tour }
    else
        &.{.shell};
    // Each run is a display scale with an interface size on top.
    // A whole-editor run measures what the ratchet does:
    // every display scale at 100 %, then `ui_dump.sized_runs`.
    const asked_percent: u16 = if (invocation.ui_scale) |factor| @intFromFloat(@round(factor * 100)) else 100;
    var run_list: [ui_dump.scales.len + ui_dump.sized_runs.len]ui_dump.SizedRun = undefined;
    var run_count: usize = 0;
    if (invocation.scale != null or invocation.ui_scale != null or !whole_editor) {
        run_list[0] = .{ .scale = invocation.scale orelse 1, .ui_scale_percent = asked_percent };
        run_count = 1;
    } else {
        for (ui_dump.scales) |scale| {
            run_list[run_count] = .{ .scale = scale, .ui_scale_percent = 100 };
            run_count += 1;
        }
        for (ui_dump.sized_runs) |sized| {
            run_list[run_count] = sized;
            run_count += 1;
        }
    }
    const runs = run_list[0..run_count];
    const theme: @import("../editor/appearance.zig").Theme = switch (invocation.ui_theme) {
        .standard => .standard,
        .high_contrast => .high_contrast,
    };

    // The baseline is read once, whole; each pane's slice is parsed out of it.
    const baseline_document: ?[]const u8 = if (invocation.baseline) |path| blk: {
        const document = std.Io.Dir.cwd().readFileAlloc(init.io, path, init.arena.allocator(), .limited(4 << 20)) catch |err| {
            try out.print("zigame: cannot read the baseline {s}: {s}\n", .{ path, @errorName(err) });
            return exit_failure;
        };
        break :blk document;
    } else null;
    var unbaselined: usize = 0;
    var excused: usize = 0;

    for (panes) |pane| {
        for (runs) |sized| {
            const scale = sized.scale;
            var pane_run = ui_dump.Run.openWith(init.gpa, session, pane, .{
                .scale = scale,
                .ui_scale_percent = sized.ui_scale_percent,
                .theme = theme,
                .state = ui_state,
                .live_preview = invocation.ui_live,
            }) catch |err| {
                try out.print("zigame: no headless GPU for the UI dump ({s})\n", .{@errorName(err)});
                return exit_failure;
            };
            defer pane_run.deinit();

            switch (action) {
                .dump => {
                    var dump = try pane_run.capture(init.gpa);
                    defer dump.deinit();
                    try ui_dump.write(&dump, out, switch (invocation.format) {
                        .tree => .tree,
                        .json => .json,
                    });
                    return exit_ok;
                },
                .lint => {
                    var dump = try pane_run.capture(init.gpa);
                    defer dump.deinit();
                    var findings = try dump.lint(init.gpa, .{});
                    defer findings.deinit();
                    if (baseline_document) |document| {
                        const counted = try reportAgainstBaseline(init.gpa, &findings, dump.frame, pane, scale, sized.ui_scale_percent, document, out);
                        unbaselined += counted.unbaselined;
                        excused += counted.excused;
                        continue;
                    }
                    if (invocation.json) {
                        try ui_lint.writeReportJson(&findings, dump.frame, out);
                        try out.writeByte('\n');
                    } else {
                        try ui_lint.writeReport(&findings, dump.frame, out);
                    }
                    return if (findings.items.len == 0) exit_ok else exit_failure;
                },
                .shots => {
                    var name_buffer: [64]u8 = undefined;
                    const key = ui_dump.keyForSized(&name_buffer, pane, scale, sized.ui_scale_percent);
                    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{
                        invocation.out orelse ".zigame/ui",
                        key,
                    });
                    var image = try pane_run.shot(init.gpa);
                    defer image.deinit(init.gpa);
                    try ui_dump.writeShot(init.gpa, image, path);
                    try out.print("{s}  ({d}x{d} physical)\n", .{ path, image.width, image.height });
                },
            }
        }
    }
    if (baseline_document != null) {
        try out.print("\n{d} finding{s} outside the baseline; {d} the baseline excuses.\n", .{
            unbaselined,
            if (unbaselined == 1) "" else "s",
            excused,
        });
        return if (unbaselined == 0) exit_ok else exit_failure;
    }
    return exit_ok;
}

/// How one pane's findings sat against the baseline.
const BaselineCount = struct { unbaselined: usize, excused: usize };

/// Print one pane's findings split in two: the ones this repository owns (which
/// fail the run) and the ones the baseline already knows about, which are
/// **somebody else's file to fix** — in this repository, the design system's,
/// which arrives by a package hash rather than by an edit here. Grouping them by
/// file and saying so is what makes the second list actionable instead of noise.
fn reportAgainstBaseline(
    gpa: std.mem.Allocator,
    findings: *const ui_lint.Findings,
    frame: ui_lint.Frame,
    pane: ui_dump.Pane,
    scale: f32,
    ui_scale_percent: u16,
    document: []const u8,
    out: *Writer,
) !BaselineCount {
    var key_buffer: [64]u8 = undefined;
    const key = ui_dump.keyForSized(&key_buffer, pane, scale, ui_scale_percent);
    const parsed = try ui_lint.parseBaseline(gpa, document, key);
    defer if (parsed) |entries| ui_lint.freeBaseline(gpa, entries);
    const baseline: []const ui_lint.BaselineEntry = if (parsed) |entries| entries else &.{};

    // A finding is excused when its CLASS (rule + file + line + widget) is in
    // the baseline, and only as many times as the baseline says.
    const seen = try gpa.alloc(u32, baseline.len);
    defer gpa.free(seen);
    @memset(seen, 0);

    var counted: BaselineCount = .{ .unbaselined = 0, .excused = 0 };
    for (findings.items) |finding| {
        const entry: ui_lint.BaselineEntry = .{
            .rule = @tagName(finding.rule),
            .file = finding.src_file,
            .line = finding.src_line,
            .widget = finding.widget,
            .count = 1,
        };
        var excused = false;
        for (baseline, seen) |known, *used| {
            if (!known.sameClass(entry) or used.* >= known.count) continue;
            used.* += 1;
            excused = true;
            break;
        }
        if (excused) {
            counted.excused += 1;
            continue;
        }
        counted.unbaselined += 1;
        try out.print("{s}:{d}: {s}: {s}: {s} {s}\n", .{
            finding.src_file,
            finding.src_line,
            finding.severity.text(),
            @tagName(finding.rule),
            finding.widget,
            finding.message,
        });
    }
    if (counted.excused > 0) {
        try out.print("  not in this repo ({d}, the baseline's):\n", .{counted.excused});
        @memset(seen, 0);
        for (findings.items) |finding| {
            const entry: ui_lint.BaselineEntry = .{
                .rule = @tagName(finding.rule),
                .file = finding.src_file,
                .line = finding.src_line,
                .widget = finding.widget,
                .count = 1,
            };
            for (baseline, seen) |known, *used| {
                if (!known.sameClass(entry) or used.* >= known.count) continue;
                used.* += 1;
                try out.print("  {s}:{d}: {s}: {s} {s}\n", .{
                    finding.src_file,
                    finding.src_line,
                    @tagName(finding.rule),
                    finding.widget,
                    finding.message,
                });
                break;
            }
        }
    }
    try out.print("{s}: {d} finding{s} over {d} widgets, {d} outside the baseline\n", .{
        key,
        findings.items.len,
        if (findings.items.len == 1) "" else "s",
        frame.widgets.len,
        counted.unbaselined,
    });
    return counted;
}

/// The CLI's pane enum onto the dump's (`cli/args.zig` may not import the
/// editor; `editor/ui_dump_tests.zig` asserts the two lists stay identical).
fn paneOf(pane: args_mod.UiPane) ui_dump.Pane {
    return switch (pane) {
        .shell => .shell,
        .chat => .chat,
        .preview => .preview,
        .drawer => .drawer,
        .welcome => .welcome,
        .tour => .tour,
        .views => .views,
        .graph => .graph,
    };
}
