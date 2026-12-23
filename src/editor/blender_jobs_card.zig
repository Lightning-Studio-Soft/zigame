//! **The Blender card**: what Blender is making for the agent
//! (`Session.blender_jobs`, `ops/blender_background.zig`). A stage, a render
//! or an export takes seconds to minutes, several run side by side and none
//! holds the frame, so the editor stays live and the card says how it goes:
//!
//! - one job: what runs (the stage's name, "script", "render", "export"), for
//!   how long, on which `.blend`, and where: headless (autoexec off) or in
//!   the connected Blender window;
//! - several: how many work and how many wait their turn, and a row for each
//!   of the first eight.
//!
//! The card goes when the last is done: what each came to is the agent's, on
//! its tools' own cards in the transcript. The exports of what the person
//! saves are not on it. `Session.pump` steps the jobs; this only reads them.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops_mod = @import("../ops/ops.zig");
const blender_background = @import("../ops/blender_background.zig");
const theme_dvui = @import("theme_dvui.zig");

const Session = ops_mod.Session;
const Job = blender_background.Job;

/// The card.
pub const card_tag = "blender-job-card";
/// Rows at most; the rest are counted.
pub const max_rows = blender_background.most_at_once;

pub const BlenderJobsCard = struct {
    /// Nothing while Blender makes nothing for the agent.
    pub fn draw(self: *BlenderJobsCard, session: *Session) void {
        _ = self;
        var working: usize = 0;
        var waiting: usize = 0;
        var only: ?*const Job = null;
        for (session.blender_jobs.list.items) |job| {
            if (!isShown(job)) continue;
            if (job.started == null) waiting += 1 else working += 1;
            only = job;
        }
        if (working + waiting == 0) return;
        const theme = ds.tokens.current;
        // A tagged box around the card: the card builder carries no tag, and a
        // test (or `ui dump`) finds the card by it.
        var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = card_tag, .expand = .horizontal });
        defer frame.deinit();
        var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        if (working + waiting == 1) drawOne(only.?, session.io) else drawSeveral(session, working, waiting);
    }
};

/// Whether `job` is on the card: the agent's, and not stopped.
fn isShown(job: *const Job) bool {
    return job.from == .agent and !job.stopped;
}

/// The step's line: "Running for 12 s" (whole seconds; tenths under ten).
pub fn stepLine(buffer: []u8, seconds: f64) []const u8 {
    if (seconds < 10) return std.fmt.bufPrint(buffer, "Running for {d:.1} s", .{seconds}) catch "Running";
    return std.fmt.bufPrint(buffer, "Running for {d} s", .{@as(u64, @intFromFloat(@floor(seconds)))}) catch "Running";
}

/// "5 at work, 3 waiting for their turn".
pub fn countLine(buffer: []u8, working: usize, waiting: usize) []const u8 {
    if (waiting == 0) return std.fmt.bufPrint(buffer, "{d} at work side by side", .{working}) catch "At work";
    return std.fmt.bufPrint(buffer, "{d} at work, {d} waiting for {s} turn", .{ working, waiting, if (waiting == 1) "its" else "their" }) catch "At work";
}

/// Where it runs, and that the editor is free meanwhile.
pub fn whereLine(window: bool) []const u8 {
    return if (window)
        "In your Blender window if it answers, else headless with autoexec off. The editor stays live."
    else
        "Headless, with autoexec off. The editor stays live.";
}

fn drawOne(job: *const Job, io: std.Io) void {
    const theme = ds.tokens.current;
    var title_buffer: [96]u8 = undefined;
    title(std.fmt.bufPrint(&title_buffer, "Blender · {s}", .{job.what}) catch "Blender");
    var step_buffer: [64]u8 = undefined;
    step(if (job.started == null) "Waiting for its turn" else stepLine(&step_buffer, job.seconds(io)));
    theme_dvui.words(@src(), job.file, quiet(theme.text_secondary));
    theme_dvui.words(@src(), whereLine(job.window), quiet(theme.text_muted));
}

fn drawSeveral(session: *Session, working: usize, waiting: usize) void {
    const theme = ds.tokens.current;
    title("Blender");
    var count_buffer: [96]u8 = undefined;
    step(countLine(&count_buffer, working, waiting));
    var window = false;
    var rows: usize = 0;
    // The files start on one line, after the longest name.
    var widest: f32 = 0;
    for (session.blender_jobs.list.items) |job| {
        if (isShown(job)) widest = @max(widest, nameFont().textSize(job.what).w);
    }
    {
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer list.deinit();
        for (session.blender_jobs.list.items) |job| {
            if (!isShown(job)) continue;
            window = window or job.window;
            rows += 1;
            if (rows <= max_rows) drawRow(job, rows, widest, session.io);
        }
    }
    if (rows > max_rows) {
        var more_buffer: [48]u8 = undefined;
        theme_dvui.words(@src(), std.fmt.bufPrint(&more_buffer, "and {d} more", .{rows - max_rows}) catch "and more", quiet(theme.text_secondary));
    }
    theme_dvui.words(@src(), whereLine(window), quiet(theme.text_muted));
}

/// "rock   art/rock.blend        4.2 s": the time keeps its place, the path gives way.
fn drawRow(job: *const Job, index: usize, name_width: f32, io: std.Io) void {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .id_extra = index });
    defer row.deinit();
    dvui.labelNoFmt(@src(), job.what, .{}, .{ .font = nameFont(), .min_size_content = .width(name_width), .color_text = .{ .color = theme.text_primary }, .padding = dvui.Rect.all(0), .gravity_y = 0.5 });
    var time_buffer: [32]u8 = undefined;
    const seconds = job.seconds(io);
    const time = if (job.started == null)
        "waiting"
    else if (seconds < 10)
        std.fmt.bufPrint(&time_buffer, "{d:.1} s", .{seconds}) catch ""
    else
        std.fmt.bufPrint(&time_buffer, "{d} s", .{@as(u64, @intFromFloat(@floor(seconds)))}) catch "";
    // In a column as wide as "waiting", whatever they say, and flush right: a
    // label's own width is whole pixels only from the next frame on, so a time
    // that grew ("0.7 s" to "0.8 s") lost its end for a frame.
    const font = ds.font(theme.font_size_md);
    const column = @ceil(font.textSize("waiting").w) + 1;
    dvui.labelNoFmt(@src(), time, .{ .align_x = 1 }, .{ .font = font, .min_size_content = .width(column), .color_text = .{ .color = if (job.started == null) theme.text_muted else theme.text_primary }, .padding = dvui.Rect.all(0), .gravity_x = 1, .gravity_y = 0.5 });
    // A path, as long as its folder makes it: cut in a narrow chat.
    theme_dvui.oneLine(@src(), job.file, .{}, .{ .expand = .horizontal, .font = font, .color_text = .{ .color = theme.text_secondary }, .padding = dvui.Rect.all(0), .gravity_y = 0.5 });
}

fn nameFont() dvui.Font {
    return ds.fontMedium(ds.tokens.current.font_size_md);
}

fn title(text: []const u8) void {
    ds.label(@src(), text).style(.title).padding(0).draw();
}

fn step(text: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_primary },
        .expand = .horizontal,
        // Flush with the sentences under it (a label pads itself by default).
        .padding = dvui.Rect.all(0),
    });
}

fn quiet(color: dvui.Color) dvui.Options {
    return .{ .padding = dvui.Rect.all(0), .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = color } };
}

test {
    _ = @import("blender_jobs_card_tests.zig");
}
