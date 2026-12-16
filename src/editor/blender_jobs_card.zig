//! **The Blender card**: one card per
//! Blender step the agent has under way (`Session.blender_jobs`,
//! `ops/blender_background.zig`). A stage, a render or an export takes
//! seconds to minutes; it runs off the frame, so the editor stays live, and
//! the card says what Blender is doing:
//!
//! - what runs (the stage's name, "script", "render", "export") and on
//!   which `.blend`;
//! - for how long, in seconds, by the session's clock;
//! - where: headless (autoexec off) or in the connected Blender window.
//!
//! The card goes when the step is done: its answer is the agent's, on the
//! tool's own card in the transcript.
//!
//! `pump` runs once a frame from `ChatPane.pumpAgent`: it marks the session
//! as a host that steps the jobs (so the mailbox hands Blender calls over
//! instead of running them on the frame) and answers every call whose
//! Blender is done. `draw` only reads them.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops_mod = @import("../ops/ops.zig");
const blender_background = @import("../ops/blender_background.zig");

const Session = ops_mod.Session;
const Job = blender_background.Job;

/// Each step's card (one per job, told apart by `id_extra`).
pub const card_tag = "blender-job-card";

pub const BlenderJobsCard = struct {
    /// Once a frame, before drawing: Blender calls run off the frame from
    /// now on, and every finished one is answered.
    pub fn pump(self: *BlenderJobsCard, session: *Session) void {
        _ = self;
        session.blender_jobs.host_steps = true;
        session.blender_jobs.step(session);
    }

    /// One card per step under way, in the order they started.
    pub fn draw(self: *BlenderJobsCard, session: *Session) void {
        _ = self;
        for (session.blender_jobs.list.items, 0..) |job, index| drawJob(job, index, job.seconds(session.io));
    }
};

/// The step's line: "Running for 12 s" (whole seconds; tenths under ten).
pub fn stepLine(buffer: []u8, seconds: f64) []const u8 {
    if (seconds < 10) return std.fmt.bufPrint(buffer, "Running for {d:.1} s", .{seconds}) catch "Running";
    return std.fmt.bufPrint(buffer, "Running for {d} s", .{@as(u64, @intFromFloat(@floor(seconds)))}) catch "Running";
}

/// Where it runs, and that the editor is free meanwhile.
pub fn whereLine(job: *const Job) []const u8 {
    return if (job.window)
        "In your Blender window if it answers, else headless with autoexec off. The editor stays live; the agent gets the answer when Blender is done."
    else
        "Headless, with autoexec off. The editor stays live; the agent gets the answer when Blender is done.";
}

fn drawJob(job: *const Job, index: usize, seconds: f64) void {
    const theme = ds.tokens.current;
    // A tagged box around the card: the card builder carries no tag, and a
    // test (or `ui dump`) finds the card by it.
    var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = card_tag, .id_extra = index, .expand = .horizontal });
    defer frame.deinit();
    var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();

    var title_buffer: [96]u8 = undefined;
    ds.label(@src(), std.fmt.bufPrint(&title_buffer, "Blender · {s}", .{job.what}) catch "Blender").style(.title).padding(0).draw();
    var step_buffer: [64]u8 = undefined;
    dvui.labelNoFmt(@src(), stepLine(&step_buffer, seconds), .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_primary },
        .expand = .horizontal,
        // Flush with the sentences under it (a label pads itself by default).
        .padding = dvui.Rect.all(0),
    });
    wrapped(@src(), job.file, ds.font(theme.font_size_md), theme.text_secondary);
    wrapped(@src(), whereLine(job), ds.font(theme.font_size_md), theme.text_muted);
}

fn wrapped(src: std.builtin.SourceLocation, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    var sentence = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
    });
    sentence.addText(text, .{});
    sentence.deinit();
}

test {
    _ = @import("blender_jobs_card_tests.zig");
}
