//! **The Tripo card** (D44 → 3): one card
//! per Tripo job the chat follows (`Session.tripo_jobs`,
//! `ops/tripo_background.zig`). A generation runs for minutes, and its
//! uploads, polls and download each take as long as the network does, so
//! they run in the background and the card shows where the job is:
//!
//! - the step (sending the pictures, Tripo making it, downloading, or how it
//!   came to rest), Tripo's percent with a bar;
//! - the credits: about what the task will take, what Tripo holds for it, or
//!   what it spent;
//! - **Cancel** while it is sent or made: zigame stops asking Tripo. Before
//!   the task is created nothing is spent; after, Tripo keeps the credits it
//!   holds (the card says so: zigame cannot refund them);
//! - **Ask again** for a job at rest with a task (cancelled, refused, or
//!   not finished in time): one more look at it;
//! - **Close** for a job at rest.
//!
//! `pump` runs once a frame from `ChatPane.pumpAgent`: it marks the session
//! as a host that steps the jobs (so `tripo_generate`, `tripo_poll` and
//! `tripo_download` answer at once), applies the last frame's click and
//! steps the jobs. `draw` only reads them, so the editor's two draws a frame
//! cost nothing.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops_mod = @import("../ops/ops.zig");
const tripo_background = @import("../ops/tripo_background.zig");

const Session = ops_mod.Session;
const Job = tripo_background.Job;

/// Each job's card (one per job, told apart by `id_extra`).
pub const card_tag = "tripo-card";
pub const cancel_tag = "tripo-card-cancel";
pub const again_tag = "tripo-card-again";
pub const close_tag = "tripo-card-close";

/// What a click on a card asks for.
pub const Action = enum { cancel, ask_again, close };

pub const TripoCard = struct {
    /// The last draw's click, applied by the next `pump`.
    pending: ?Pending = null,

    const Pending = struct {
        action: Action,
        name: [64]u8 = undefined,
        len: usize = 0,

        fn of(self: *const Pending) []const u8 {
            return self.name[0..self.len];
        }
    };

    /// Once a frame, before drawing: the session's jobs run in the
    /// background from now on, the last click is applied, and every job is
    /// stepped (a finished step folded in, the next one started when due).
    pub fn pump(self: *TripoCard, session: *Session) void {
        session.tripo_jobs.host_steps = true;
        if (self.pending) |*pending| {
            const name = pending.of();
            switch (pending.action) {
                .cancel => session.tripo_jobs.cancel(name),
                .ask_again => session.tripo_jobs.askAgain(session, name),
                .close => session.tripo_jobs.dismiss(name),
            }
            self.pending = null;
        }
        session.tripo_jobs.step(session);
    }

    /// One card per job, in the order they started.
    pub fn draw(self: *TripoCard, session: *Session) void {
        for (session.tripo_jobs.list.items, 0..) |job, index| {
            if (drawJob(job, index)) |action| {
                var pending: Pending = .{ .action = action };
                pending.len = @min(job.name.len, pending.name.len);
                @memcpy(pending.name[0..pending.len], job.name[0..pending.len]);
                self.pending = pending;
            }
        }
    }
};

fn drawJob(job: *const Job, index: usize) ?Action {
    const theme = ds.tokens.current;
    var clicked: ?Action = null;
    // A tagged box around the card: the card builder carries no tag, and a
    // test (or `ui dump`) finds the card by it.
    var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = card_tag, .id_extra = index, .expand = .horizontal });
    defer frame.deinit();
    var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();

    var title_buffer: [96]u8 = undefined;
    ds.label(@src(), std.fmt.bufPrint(&title_buffer, "Tripo · {s}", .{job.name}) catch "Tripo").style(.title).padding(0).draw();

    var step_buffer: [640]u8 = undefined;
    const done_well = job.phase == .downloaded or job.phase == .ready;
    dvui.labelNoFmt(@src(), stepLine(&step_buffer, job), .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = if (done_well) theme.success else theme.text_primary },
        .expand = .horizontal,
        // Flush with the sentences under it (a label pads itself by default).
        .padding = dvui.Rect.all(0),
    });
    if (job.phase == .generating or job.phase == .ready) {
        const percent: f32 = if (job.phase == .ready) 1 else @as(f32, @floatFromInt(percentOf(job))) / 100;
        dvui.progress(@src(), .{ .percent = percent }, .{ .expand = .horizontal, .min_size_content = .{ .h = 6 } });
    }
    if (detailLine(job)) |detail| wrapped(@src(), detail, ds.font(theme.font_size_md), theme.text_secondary);
    var credits_buffer: [256]u8 = undefined;
    wrapped(@src(), creditsLine(&credits_buffer, job), ds.font(theme.font_size_md), theme.text_muted);

    const cancellable = job.phase == .sending or job.phase == .generating;
    const askable = job.has_task and (job.phase == .cancelled or job.phase == .refused or job.phase == .timed_out);
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer row.deinit();
        if (cancellable and !job.cancel_requested) {
            if (ds.button(@src(), "Cancel").size(.sm).variant(.outlined).tag(cancel_tag).draw()) clicked = .cancel;
        }
        if (askable) {
            if (ds.button(@src(), "Ask again").size(.sm).variant(.outlined).tag(again_tag).draw()) clicked = .ask_again;
        }
        ds.spacer(@src());
        if (!job.phase.busy() and job.leg == null) {
            if (ds.button(@src(), "Close").size(.sm).variant(.ghost).tag(close_tag).draw()) clicked = .close;
        }
    }
    if (cancellable) {
        const note: []const u8 = if (job.cancel_requested)
            "Cancelling: zigame stops once the call under way returns."
        else if (job.phase == .sending)
            "Cancel stops it before Tripo creates the task, if it is not too late: then nothing is spent."
        else
            "Cancel stops zigame asking Tripo about it. It cannot refund the credits Tripo holds for it.";
        wrapped(@src(), note, ds.font(theme.font_size_md), theme.text_muted);
    }
    return clicked;
}

/// Tripo's last percent for the job.
fn percentOf(job: *const Job) u8 {
    const last = job.last orelse return 0;
    return @min(last.progress, 100);
}

/// Where the job is, in a few words.
pub fn stepLine(buffer: []u8, job: *const Job) []const u8 {
    const status = if (job.last) |last| last.status else "";
    return switch (job.phase) {
        .sending => blk: {
            const total = job.pictureCount();
            const uploaded = job.uploaded();
            break :blk if (uploaded < total)
                std.fmt.bufPrint(buffer, "Sending: uploading picture {d} of {d}", .{ uploaded + 1, total }) catch "Sending"
            else
                "Sending: creating the task";
        },
        .generating => std.fmt.bufPrint(buffer, "Tripo is making it: {s}, {d} %", .{ if (status.len > 0) status else "queued", percentOf(job) }) catch "Tripo is making it",
        .ready => "Tripo made the model",
        .ended => "Tripo ended it without a model",
        .downloading => "Downloading the model and Tripo's picture of it",
        .downloaded => "Downloaded",
        .recorded => "Ended without a model",
        .refused => "Stopped",
        .timed_out => std.fmt.bufPrint(buffer, "Not finished after {d} minutes ({d} %)", .{ @divTrunc(tripo_background.timeout_seconds, 60), percentOf(job) }) catch "Not finished in time",
        .cancelled => "Cancelled",
    };
}

/// The sentence under the step: what came of it, or what happens next.
fn detailLine(job: *const Job) ?[]const u8 {
    const last = job.last orelse return switch (job.phase) {
        .cancelled => "zigame stopped asking Tripo about it.",
        else => null,
    };
    return switch (job.phase) {
        .ready => "The agent brings it in with tripo_download; its next turn is told.",
        .ended, .recorded => if (last.failure.len > 0) last.failure else null,
        .downloaded => if (last.files.len > 0) last.files[0] else null,
        .refused => if (last.refused.len > 0) last.refused else null,
        .timed_out => "Tripo may still finish it: Ask again looks once more.",
        .cancelled => if (job.has_task)
            "zigame stopped asking Tripo about it; Tripo may still finish it."
        else
            "Stopped before Tripo had it.",
        .sending, .generating, .downloading => null,
    };
}

/// What the job costs, as far as zigame knows.
pub fn creditsLine(buffer: []u8, job: *const Job) []const u8 {
    const used: ?f64 = if (job.last) |last| last.credits_used else null;
    if (used) |credits| if (credits > 0 and (job.phase == .ready or job.phase == .downloading or job.phase == .downloaded))
        return std.fmt.bufPrint(buffer, "Credits: {d} spent.", .{whole(credits)}) catch "Credits spent.";
    return switch (job.phase) {
        .sending => std.fmt.bufPrint(buffer, "Credits: about {d}, held by Tripo once it creates the task.", .{job.expected_credits}) catch "Credits: held once the task is created.",
        .ended, .recorded => "Credits: none spent; Tripo releases the credits of a task that does not succeed.",
        .refused, .cancelled => if (job.has_task)
            std.fmt.bufPrint(buffer, "Credits: about {d} held by Tripo for this task; a Cancel does not refund them.", .{job.expected_credits}) catch "Credits: held by Tripo."
        else
            "Credits: none spent.",
        else => std.fmt.bufPrint(buffer, "Credits: about {d} held by Tripo for this task.", .{job.expected_credits}) catch "Credits: held by Tripo.",
    };
}

fn whole(credits: f64) i64 {
    if (!(credits > 0)) return 0;
    return @intFromFloat(@floor(credits));
}

/// A sentence that wraps at the card's width (as the Blender card's do).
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
    _ = @import("tripo_card_tests.zig");
}
