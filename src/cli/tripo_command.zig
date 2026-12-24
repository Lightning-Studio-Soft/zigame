//! `zigame tripo …` (docs/ASSETS.md → "Tripo"): what the person types.
//!
//! - `zigame tripo key set|clear|status` — the person's own key, beside
//!   `signing.json`. `set` reads it from the terminal, never from the command
//!   line (which shells keep in their history); `status` never prints it.
//! - `zigame tripo <dir> check|generate|poll|download|clean|import|jobs|budget` — a
//!   job's steps through the same ops the tools call. `generate` asks the
//!   person to type yes at a terminal, so a script or an agent's shell (no
//!   terminal) cannot spend credits through it; `budget` is the person's alone.
//!
//! Core tier: `commands.zig` opens the session and the terminal; what is
//! asked and printed is here, with a reader and a writer a test hands in.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const tripo_ops = @import("../ops/tripo_ops.zig");
const tripo = @import("../tripo/mod.zig");
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const Session = ops_mod.Session;

pub const exit_ok: u8 = 0;
pub const exit_failure: u8 = 1;

/// The terminal the person answers at.
pub const Terminal = struct {
    reader: *Reader,
    /// False for a pipe or a file: nothing is asked, and `generate` and
    /// `key set` refuse.
    interactive: bool,
    /// What is typed is not shown (`hideTyping` took).
    hidden: bool = false,
};

/// The terminal's settings before `hideTyping`.
pub const Echo = if (builtin.os.tag == .windows) void else std.posix.termios;

/// Stop the terminal showing what is typed (POSIX); null when it cannot (a
/// pipe, Windows), and the key then shows as it is pasted.
pub fn hideTyping() ?Echo {
    if (builtin.os.tag == .windows) return null;
    const before = std.posix.tcgetattr(std.posix.STDIN_FILENO) catch return null;
    var quiet = before;
    quiet.lflag.ECHO = false;
    std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, quiet) catch return null;
    return before;
}

pub fn showTyping(before: Echo) void {
    if (builtin.os.tag == .windows) return;
    std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, before) catch {};
}

// ─── the key ─────────────────────────────────────────────────────────────

/// `zigame tripo key set|clear|status`; `path` is the per-user key file
/// (`tripo.key.pathFrom`), null when the machine names no config directory.
pub fn key(allocator: Allocator, io: std.Io, action: args.TripoKeyAction, path: ?[]const u8, terminal: Terminal, out: *Writer) !u8 {
    const file = path orelse {
        try out.writeAll("zigame: this machine names no config directory (no APPDATA, XDG_CONFIG_HOME or HOME), so there is nowhere to keep a Tripo key\n");
        return exit_failure;
    };
    switch (action) {
        .status => {
            const loaded = tripo.key.load(allocator, io, file) catch |err| switch (err) {
                error.InvalidKeyFile => {
                    try out.print("Tripo key: the file {s} is not one zigame wrote; `zigame tripo key set` replaces it\n", .{file});
                    return exit_failure;
                },
                else => return err,
            };
            if (loaded) |value| {
                std.crypto.secureZero(u8, value);
                allocator.free(value);
                try out.print("Tripo key: set ({s}; yours, on this machine, never part of a project)\n", .{file});
            } else {
                try out.writeAll("Tripo key: not set; `zigame tripo key set` links your Tripo account\n");
            }
            return exit_ok;
        },
        .clear => {
            if (try tripo.key.clear(io, file)) {
                try out.print("forgot the Tripo key (deleted {s})\n", .{file});
            } else {
                try out.writeAll("no Tripo key was set\n");
            }
            return exit_ok;
        },
        .set => {
            if (!terminal.interactive) {
                try out.writeAll("zigame: `zigame tripo key set` reads the key from a terminal, so it never sits in a script or a shell's history; run it in one\n");
                return exit_failure;
            }
            try out.writeAll(if (terminal.hidden) "Paste your Tripo API key (Tripo's site, API keys), then Enter. It is not shown: " else "Paste your Tripo API key (Tripo's site, API keys), then Enter. It shows as you paste, so clear the screen after: ");
            try out.flush();
            const line = terminal.reader.takeDelimiter('\n') catch null;
            try out.writeAll("\n");
            const typed = line orelse {
                try out.writeAll("zigame: no key was given; nothing was saved\n");
                return exit_failure;
            };
            defer std.crypto.secureZero(u8, typed);
            const cleaned = tripo.key.clean(typed) catch |err| {
                try out.print("zigame: {s}; nothing was saved\n", .{tripo.key.describe(err)});
                return exit_failure;
            };
            try tripo.key.save(allocator, io, file, cleaned);
            try out.print("saved the Tripo key in {s} (yours alone, on this machine; never part of a project, never given to a tool)\n", .{file});
            return exit_ok;
        },
    }
}

// ─── a project's jobs ────────────────────────────────────────────────────

pub const Request = struct {
    action: args.TripoAction,
    /// The words after the action.
    words: []const []const u8,
    /// `--name`: the job's folder name.
    name: ?[]const u8 = null,
    into: ?[]const u8 = null,
    fit_height: ?f32 = null,
    /// `clean --turn D`.
    turn_degrees: ?f32 = null,
};

/// `zigame tripo <dir> <action> …` on an open session.
pub fn project(arena: Allocator, session: *Session, request: Request, terminal: Terminal, out: *Writer) !u8 {
    const ops = session.ops();
    // The terminal waits on each step, and is told each as it starts (the
    // uploads, the task's creation, the downloads): the editor's Tripo card
    // shows the same steps.
    session.tripo_host.progress = out;
    defer session.tripo_host.progress = null;
    switch (request.action) {
        .check, .generate => {
            const pictures = picturesOf(request) orelse {
                try out.writeAll("zigame: a prop takes one picture; character and character_part take one sheet, or two to four views (front, left, back, right)\n");
                return exit_failure;
            };
            var plan = try ops.tripoCheck(arena, pictures);
            defer plan.deinit();
            if (plan.refused.len > 0) {
                try out.print("zigame: {s}\n", .{plan.refused});
                return exit_failure;
            }
            try printPlan(out, &plan);
            var problem = false;
            for (plan.findings) |finding| {
                if (std.mem.eql(u8, finding.severity, "problem")) problem = true;
            }
            if (problem) {
                if (request.action == .generate) try out.writeAll("not sent: the problems above stop it\n");
                return exit_failure;
            }
            if (request.action == .check) return exit_ok;
            if (!terminal.interactive) {
                try out.writeAll("zigame: generating spends your Tripo credits, so it is asked at a terminal: run it in one (an agent asks through tripo_generate, whose approval card shows the summary)\n");
                return exit_failure;
            }
            try out.print("Send it to Tripo and spend about {d} credits? Type yes: ", .{plan.expected_credits});
            try out.flush();
            const answer = terminal.reader.takeDelimiter('\n') catch null;
            if (answer == null or !std.mem.eql(u8, std.mem.trim(u8, answer.?, " \t\r"), "yes")) {
                try out.writeAll("\nnot sent\n");
                return exit_failure;
            }
            var sent = try ops.tripoGenerate(arena, .{ .pictures = pictures, .summary = plan.summary });
            defer sent.deinit();
            if (sent.refused.len > 0) {
                try out.print("not sent: {s}\n", .{sent.refused});
                return exit_failure;
            }
            try out.print("sent: Tripo task {s}, recorded in {s}; `zigame tripo <dir> poll {f}` says when it is ready\n", .{ sent.task_id, sent.job_file, shell_word.of(sent.job) });
            return exit_ok;
        },
        .poll, .download, .clean, .import => {
            const job = request.words[0];
            var result = switch (request.action) {
                .poll => try ops.tripoPoll(arena, .{ .job = job }),
                .download => try ops.tripoDownload(arena, .{ .job = job }),
                .clean => try ops.tripoClean(arena, .{ .job = job, .height = request.fit_height, .turn_degrees = request.turn_degrees orelse 0 }),
                else => try ops.tripoImport(arena, .{ .job = job, .into = request.into orelse "", .fit_height = request.fit_height }),
            };
            defer result.deinit();
            return printJob(out, &result);
        },
        .jobs => {
            var result = try ops.tripoJobs(arena);
            defer result.deinit();
            try out.print("Tripo key: {s}\nbudget: {d} credits, {d} spent or held by jobs\n", .{ if (result.key_set) "set" else "not set (`zigame tripo key set`)", result.budget, wholeCredits(result.charged) });
            if (result.unread.len > 0) try out.print("nothing is sent to Tripo: {s}\n", .{result.unread});
            if (result.jobs.len == 0) try out.writeAll("no jobs yet\n");
            for (result.jobs) |row| {
                try out.print("  {s}: {s} {s}, task {s}, submitted {s}", .{ row.job, row.preset, row.status, row.task_id, row.submitted_at });
                if (row.credits_used) |used| try out.print(", {d} credits", .{wholeCredits(used)}) else try out.print(", about {d} credits", .{row.expected_credits});
                if (row.imported.len > 0) try out.print(", imported as {s}", .{row.imported}) else if (row.model.len > 0) try out.print(", model {s}", .{row.model});
                try out.writeAll("\n");
            }
            try out.writeAll("presets:\n");
            for (result.presets) |preset| try out.print("  {s} ({s}, about {d} credits): {s}; {s}\n", .{ preset.name, preset.input, preset.expected_credits, preset.options, preset.purpose });
            return exit_ok;
        },
        .budget => {
            if (request.words.len == 1) {
                const credits = std.fmt.parseInt(u32, request.words[0], 10) catch {
                    try out.print("zigame: budget: \"{s}\" is not a whole number of credits\n", .{request.words[0]});
                    return exit_failure;
                };
                tripo_ops.setBudget(session, credits) catch |err| {
                    try out.print("zigame: {s} could not be written ({s})\n", .{ tripo.job.budget_path, @errorName(err) });
                    return exit_failure;
                };
                try out.print("Tripo budget: {d} credits (in {s})\n", .{ credits, tripo.job.budget_path });
                return exit_ok;
            }
            var result = try ops.tripoJobs(arena);
            defer result.deinit();
            if (result.unread.len > 0) {
                try out.print("zigame: what was spent on Tripo, or may be, cannot be read, so nothing is sent. {s}\n", .{result.unread});
                return exit_failure;
            }
            try out.print("Tripo budget: {d} credits; the jobs have spent or hold {d}, so {d} are left\n", .{ result.budget, wholeCredits(result.charged), wholeCredits(@as(f64, @floatFromInt(result.budget)) - result.charged) });
            return exit_ok;
        },
    }
}

/// The pictures a `check` or `generate` names: a prop's one picture, a views
/// preset's one sheet or two to four views in Tripo's order. Null when the
/// count does not fit the preset.
pub fn picturesOf(request: Request) ?api.TripoPicturesRequest {
    if (request.words.len < 2) return null;
    var pictures: api.TripoPicturesRequest = .{ .preset = request.words[0], .job = request.name orelse "" };
    const given = request.words[1..];
    const preset = tripo.presets.find(request.words[0]) orelse {
        // The op names the presets.
        pictures.image = given[0];
        return pictures;
    };
    switch (preset.input) {
        .image => {
            if (given.len != 1) return null;
            pictures.image = given[0];
        },
        .views => switch (given.len) {
            1 => pictures.sheet = given[0],
            2, 3, 4 => {
                const slots = [_]*[]const u8{ &pictures.front, &pictures.left, &pictures.back, &pictures.right };
                for (given, slots[0..given.len]) |path, slot| slot.* = path;
            },
            else => return null,
        },
    }
    return pictures;
}

fn printPlan(out: *Writer, plan: *const api.TripoPlanResult) !void {
    try out.print("job {s}: Tripo {s} ({s})\n  options: {s}\n", .{ plan.job, plan.preset, plan.endpoint, plan.options });
    for (plan.sends) |send| try out.print("  sends {s}: {s} ({d} KB)\n", .{ send.view, send.path, (send.bytes + 1023) / 1024 });
    try out.print("  expected: about {d} credits ({s})\n  budget: {d} of {d} left\n  Tripo key: {s}\n", .{ plan.expected_credits, plan.expected_source, wholeCredits(plan.budget_left), plan.budget, if (plan.key_set) "set" else "not set" });
    for (plan.findings) |finding| {
        if (finding.about.len > 0) try out.print("  {s} ({s}): {s}\n", .{ finding.severity, finding.about, finding.sentence }) else try out.print("  {s}: {s}\n", .{ finding.severity, finding.sentence });
    }
    try out.print("summary: {s}\n", .{plan.summary});
}

fn printJob(out: *Writer, result: *const api.TripoJobResult) !u8 {
    if (result.refused.len > 0) {
        try out.print("zigame: {s}\n", .{result.refused});
        return exit_failure;
    }
    try out.print("job {s}: {s}", .{ result.job, result.status });
    if (!result.finished) try out.print(" ({d} %)", .{result.progress});
    if (result.credits_used) |used| try out.print(", {d} credits", .{wholeCredits(used)});
    try out.writeAll("\n");
    if (result.failure.len > 0) try out.print("  {s}\n", .{result.failure});
    if (result.clean) |clean| try out.print("  {s}: {d} mesh(es), {d} faces ({d} quads), {d} vertices ({d} welded), {d:.2} x {d:.2} x {d:.2} m\n", .{ clean.source_format, clean.meshes, clean.faces, clean.quads, clean.vertices, clean.welded, clean.size[0], clean.size[1], clean.size[2] });
    for (result.files) |file| try out.print("  {s}\n", .{file});
    if (result.views) |views| {
        if (views.sheet.len > 0) try out.print("  drawn: {s} (", .{views.sheet}) else try out.print("  not drawn: {s}\n", .{views.refused});
        for (views.views, 0..) |view, at| try out.print("{s}{s}", .{ if (at > 0) ", " else "", view });
        if (views.sheet.len > 0) try out.writeAll(")\n");
    }
    for (result.warnings) |warning| try out.print("  note: {s}\n", .{warning});
    if (result.next.len > 0) try out.print("next: {s}\n", .{result.next});
    return if (result.timed_out) exit_failure else exit_ok;
}

fn wholeCredits(credits: f64) i64 {
    if (!(credits > 0)) return 0;
    return @intFromFloat(@floor(credits));
}

test {
    _ = @import("tripo_command_tests.zig");
}
