//! **What comes back is plain files** (D44 → 4; docs/PROJECT_FORMAT.md →
//! "Tripo jobs"): each job is a folder `art/tripo/<job>/` holding the views it
//! sent (a sheet's cuts), the download (`<job>.glb`, or `<job>.fbx` for a quad
//! model, and Tripo's picture of it, `preview.webp`), what the clean-up in
//! Blender made of it (`clean/<job>.glb`, `<job>.blend`) and
//! `job.json` — the task id, the model version and options, the credits
//! expected and used, the times, and a note for the plan's terms the person
//! fills in. `art/tripo/budget.json` is the project's cap on credits.
//!
//! A job file is read like any project file: a stranger's is hostile. Its
//! task id is checked before it goes into a URL (`client.validId`), and its
//! paths are project-relative and resolved through `Project.resolve` by the
//! ops, never opened as they stand.
const std = @import("std");
const presets = @import("presets.zig");
const client = @import("client.zig");
const formats = @import("../project/formats.zig");

const Allocator = std.mem.Allocator;

/// Every job's folder is under this.
pub const root_dir = "art/tripo";
/// The project's credit cap.
pub const budget_path = "art/tripo/budget.json";
/// The record in each job's folder.
pub const file_name = "job.json";
/// Value of `zigame_tripo_job` (`project/formats.zig`).
pub const format_version: u32 = formats.released(.tripo_job);
/// More than any job file this writes.
pub const max_file_bytes: usize = 64 * 1024;

/// **The budget when the project names none** (D44 leaves the default to the
/// owner; this is the assumption until it is ruled): 500 credits, about five
/// dollars at Tripo's one cent a credit — two character jobs at the presets'
/// estimates. The person raises it with `zigame tripo <dir> budget <credits>`;
/// no tool can.
pub const default_budget_credits: u32 = 500;

/// How long a job may stay unfinished before polling says it timed out.
/// Tripo's docs suggest about five minutes of polling; a P2 model with quads
/// can take longer, and the task may still finish after this.
pub const timeout_seconds: i64 = 15 * 60;

/// What `terms` says until the person writes what their plan allows.
pub const terms_note = "Tripo's terms for what it generates depend on the person's plan: write here what this plan allows (commercial use, attribution) before the model ships in a game.";

/// One picture a job sent.
pub const Input = struct {
    /// "image", or the view: front, left, back, right.
    view: []const u8,
    /// Project-relative: the picture as given, or the cut of a sheet.
    path: []const u8,
    bytes: u64 = 0,
    file_token: []const u8 = "",
};

pub const Job = struct {
    /// 0 in a file that is not one of ours; `render` writes the version.
    zigame_tripo_job: u32 = 0,
    name: []const u8,
    preset: []const u8,
    /// The Tripo endpoint, under its base URL.
    endpoint: []const u8,
    options: presets.Options,
    inputs: []const Input = &.{},
    /// The sheet the views were cut from, if any.
    sheet: []const u8 = "",
    expected_credits: u32 = 0,
    task_id: []const u8 = "",
    /// submitted, queued, running, success, failed, cancelled, banned,
    /// expired; `downloaded` once the files are here, `cleaned` once Blender
    /// made its GLB, `imported`.
    status: []const u8 = "submitted",
    /// The sentence that ended a job without a model.
    failure: []const u8 = "",
    /// What Tripo says the task cost (`credits_consumed`), once known.
    credits_used: ?f64 = null,
    /// The account's credits just before the task was created.
    balance_before: ?f64 = null,
    submitted_at: []const u8 = "",
    submitted_unix: i64 = 0,
    finished_at: []const u8 = "",
    /// Project-relative, once downloaded.
    model: []const u8 = "",
    preview: []const u8 = "",
    /// Project-relative, once `tripo_clean` ran: the GLB it made
    /// (`clean/<job>.glb`) and the `.blend` it saved beside the download.
    cleaned: []const u8 = "",
    blend: []const u8 = "",
    /// The asset it was imported as, once imported.
    imported: []const u8 = "",
    terms: []const u8 = terms_note,

    /// Ended without a model: it holds no credits.
    pub fn ended(self: *const Job) bool {
        for ([_][]const u8{ "failed", "cancelled", "banned", "expired" }) |word| {
            if (std.mem.eql(u8, self.status, word)) return true;
        }
        return false;
    }

    /// What it counts against the budget: what it cost, else (still running)
    /// what it was expected to, else (ended without a model) nothing.
    pub fn charged(self: *const Job) f64 {
        if (self.credits_used) |used| return used;
        if (self.ended()) return 0;
        return @floatFromInt(self.expected_credits);
    }
};

/// `art/tripo/<name>/job.json`.
pub fn pathOf(allocator: Allocator, name: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ root_dir, name, file_name });
}

/// A job name is letters, digits, `-` and `_`, lower case, at most 48 long:
/// it is a folder name on every system. Null when nothing usable is left.
pub fn cleanName(buffer: []u8, wanted: []const u8) ?[]const u8 {
    var length: usize = 0;
    var dash = false;
    for (wanted) |byte| {
        if (length == buffer.len or length == 48) break;
        const lower = std.ascii.toLower(byte);
        if (std.ascii.isAlphanumeric(lower) or lower == '_') {
            buffer[length] = lower;
            length += 1;
            dash = false;
        } else if (length > 0 and !dash) {
            buffer[length] = '-';
            length += 1;
            dash = true;
        }
    }
    while (length > 0 and buffer[length - 1] == '-') length -= 1;
    return if (length == 0) null else buffer[0..length];
}

pub fn parse(arena: Allocator, text: []const u8) !Job {
    const today = formats.text(arena, .tripo_job, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.NotAJobFile;
    const job = try std.json.parseFromSliceLeaky(Job, arena, today, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (job.zigame_tripo_job != formats.number(.tripo_job)) return error.NotAJobFile;
    if (job.task_id.len > 0 and !client.validId(job.task_id)) return error.NotAJobFile;
    return job;
}

pub fn render(allocator: Allocator, job: Job) error{OutOfMemory}![]u8 {
    var versioned = job;
    versioned.zigame_tripo_job = formats.number(.tripo_job);
    return std.json.Stringify.valueAlloc(allocator, versioned, .{ .whitespace = .indent_2 });
}

const BudgetFile = struct {
    credits: u32 = default_budget_credits,
};

/// What a project's `budget.json` says, or why it cannot be read, in words.
pub const Budget = union(enum) { credits: u32, unread: []const u8 };

/// The budget `text` names; the default when it names none, and when there is
/// no file (null).
pub fn readBudget(arena: Allocator, text: ?[]const u8) error{OutOfMemory}!Budget {
    const body = text orelse return .{ .credits = default_budget_credits };
    if (try formats.whyNot(arena, .tripo_budget, body)) |why| return .{ .unread = why };
    const parsed = parsed: {
        const today = formats.text(arena, .tripo_budget, body) catch |err| break :parsed err;
        break :parsed std.json.parseFromSliceLeaky(BudgetFile, arena, today, .{ .ignore_unknown_fields = true });
    } catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .unread = "it says no whole number of credits" };
    return .{ .credits = parsed.credits };
}

pub fn renderBudget(allocator: Allocator, credits: u32) error{OutOfMemory}![]u8 {
    return formats.stamp(allocator, .tripo_budget, try std.json.Stringify.valueAlloc(allocator, BudgetFile{ .credits = credits }, .{ .whitespace = .indent_2 }));
}

/// What a set of jobs has spent and holds against the budget.
pub fn charged(jobs: []const Job) f64 {
    var total: f64 = 0;
    for (jobs) |job| total += job.charged();
    return total;
}

/// What the next job of `preset` is expected to cost: the last one of it
/// this project recorded, else the preset's estimate. `source` says which.
pub fn expectedCredits(jobs: []const Job, preset: *const presets.Preset, source: *[]const u8) u32 {
    var best_time: i64 = std.math.minInt(i64);
    var measured: ?f64 = null;
    for (jobs) |job| {
        if (!std.mem.eql(u8, job.preset, preset.name)) continue;
        const used = job.credits_used orelse continue;
        if (job.submitted_unix >= best_time) {
            best_time = job.submitted_unix;
            measured = used;
        }
    }
    if (measured) |used| {
        source.* = "what this project's last job of the preset cost";
        return @intFromFloat(@ceil(used));
    }
    source.* = "an estimate: Tripo publishes no price per option";
    return preset.expected_credits;
}

/// "2026-11-12T10:04:05Z" for a Unix time.
pub fn isoTime(buffer: *[20]u8, unix: i64) []const u8 {
    const seconds: u64 = @intCast(@max(unix, 0));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
    }) catch unreachable;
}

test {
    _ = @import("job_tests.zig");
}
