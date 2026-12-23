//! **Tripo, one approved step at a time** (docs/ASSETS.md → "Tripo"): the
//! ops behind `tripo_check`, `tripo_generate`, `tripo_poll`, `tripo_download`,
//! `tripo_import` and `tripo_jobs`, and the person's own
//! `zigame tripo <dir> budget`.
//!
//! - **check** is free and local: the pictures, the job's folder, the budget,
//!   whether a key is set, and the summary the approval card will show.
//! - **generate** is the one paid step. Its tool requires the person's yes,
//!   and it refuses a `summary` that is not the plan's own, so the card can
//!   only say what is really sent and what it is expected to cost.
//! - **poll** makes one call and writes nothing.
//! - **download** writes the job's outcome: the model and Tripo's picture of
//!   it, or why it ended without one (so it stops counting on the budget).
//! - **import** goes through `import_assets`, credited with the job's terms.
//!
//! The key is read from the person's own file (`tripo/key.zig`) when a call
//! needs it and sent as the bearer, nowhere else: never in an answer, a log or
//! a project file. A test build reads no key but the one its test names.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const asset_ops = @import("asset_ops.zig");
const update = @import("../package/update.zig");
const signing = @import("../package/signing.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const tripo = @import("../tripo/mod.zig");
const tripo_background = @import("tripo_background.zig");
const formats = @import("../project/formats.zig");
const log = @import("../util/log.zig").scoped(.assets);

const key_mod = tripo.key;
const presets = tripo.presets;
const client = tripo.client;
const check = tripo.check;
const job_mod = tripo.job;

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Leg = tripo_background.Leg;

/// Where the key is and what time it is: the seams a test fills. The network
/// is `Session.asset_host.fetcher`, the seam `fetch_asset` uses.
pub const Host = struct {
    /// The key file; null is the person's own (`tripo.json` beside
    /// `signing.json`) — and, in a test build, no key at all.
    key_file: ?[]const u8 = null,
    base_url: []const u8 = client.default_base_url,
    /// Unix seconds; null is the clock.
    now: ?i64 = null,
    /// Where a step run in line says what it does ("uploading …", "creating
    /// the task"): the CLI's terminal. Null says nothing.
    progress: ?*std.Io.Writer = null,
};

/// How long one API call may take.
pub const call_budget_ms: u32 = 60 * 1000;
/// How long a download (the task, the model and its picture) may take.
pub const download_budget_ms = asset_ops.download_budget_ms;
/// The `user-agent` Tripo's calls send.
pub const user_agent = "zigame-tripo/1";
/// `tripo_clean`, the free clean-up in Blender, is its own file.
pub const opTripoClean = @import("tripo_clean.zig").opTripoClean;
/// Where an imported job lands under `assets/` unless the caller says.
pub const default_into = "models/tripo";

pub const no_key_sentence = "no Tripo key is set: the person links their own Tripo account in Settings → Art tools, or with `zigame tripo key set` in a terminal (the key is never given to a tool, and never kept in the project)";
pub const no_fetcher_sentence = "no fetcher: a test build never reaches the network (set Session.asset_host.fetcher)";
const cancelled_sentence = "cancelled before Tripo had it: nothing was created and nothing spent";

// ─── check and generate ──────────────────────────────────────────────────

/// `tripo_check` (the vtable entry).
pub fn opTripoCheck(ctx: *anyopaque, allocator: Allocator, request: api.TripoPicturesRequest) api.Error!api.TripoPlanResult {
    const session = sessionOf(ctx);
    var result = api.TripoPlanResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    _ = try plan(session, result.arena.allocator(), request, &result);
    return result;
}

pub const untrusted_sentence = "this project was opened without trusting it, so Tripo network calls are off (trust it first)";

/// `tripo_generate` (the vtable entry).
pub fn opTripoGenerate(ctx: *anyopaque, allocator: Allocator, request: api.TripoGenerateRequest) api.Error!api.TripoPlanResult {
    const session = sessionOf(ctx);
    var result = api.TripoPlanResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    if (!session.trusted) {
        result.refused = untrusted_sentence;
        return result;
    }
    const planned = try plan(session, arena, request.pictures, &result) orelse return result;

    var problems: usize = 0;
    var first: []const u8 = "";
    for (planned.findings) |finding| {
        if (finding.severity != .problem) continue;
        if (problems == 0) first = finding.sentence;
        problems += 1;
    }
    if (problems > 0) {
        result.refused = if (problems == 1) first else try std.fmt.allocPrint(arena, "{s} (and {d} more problems: tripo_check lists them)", .{ first, problems - 1 });
        return result;
    }
    if (!std.mem.eql(u8, request.summary, result.summary)) {
        result.refused = try std.fmt.allocPrint(arena, "summary: pass tripo_check's summary for these pictures unchanged — it is what the person's approval card shows. For these pictures it is: {s}", .{result.summary});
        return result;
    }
    const send: Send = .{
        .name = planned.name,
        .preset = planned.preset.name,
        .input = planned.preset.input,
        .options = planned.options,
        .pictures = planned.pictures,
        .sheet = request.pictures.sheet,
        .expected = planned.expected,
    };
    // In the editor the job runs in the background: the answer comes now.
    if (session.tripo_jobs.background()) {
        _ = try session.tripo_jobs.startSend(session, send, planned.key.key);
        result.next = try std.fmt.allocPrint(arena, "sent in the background: the Tripo card in the chat shows each step, and your next turn is told when job {s} finishes, so there is no need to poll", .{planned.name});
        return result;
    }
    const leg = try sendLeg(session, send, planned.key.key, session.tripo_host.progress);
    defer leg.destroy();
    leg.runInline();
    result.balance = leg.balance;
    switch (try foldSend(session, arena, send, leg)) {
        .refused => |sentence| result.refused = sentence,
        .cancelled => result.refused = cancelled_sentence,
        .recorded => |recorded| {
            result.task_id = recorded.task_id;
            result.job_file = recorded.job_file;
        },
    }
    return result;
}

/// What `tripo_generate` sends: kept by a background job until the task is
/// recorded.
pub const Send = struct {
    name: []const u8,
    preset: []const u8,
    input: presets.Input,
    options: presets.Options,
    /// Labelled with the view ("image" for a prop), in Tripo's order.
    pictures: []const check.Picture,
    /// The sheet the views were cut from, or "".
    sheet: []const u8,
    expected: u32,

    /// A deep copy in `arena`, the pictures' bytes too.
    pub fn dupe(self: Send, arena: Allocator) error{OutOfMemory}!Send {
        var copy = self;
        copy.name = try arena.dupe(u8, self.name);
        copy.preset = try arena.dupe(u8, self.preset);
        copy.sheet = try arena.dupe(u8, self.sheet);
        copy.options.model = try arena.dupe(u8, self.options.model);
        copy.options.texture_quality = try arena.dupe(u8, self.options.texture_quality);
        const pictures = try arena.alloc(check.Picture, self.pictures.len);
        for (self.pictures, pictures) |picture, *into| into.* = .{
            .label = try arena.dupe(u8, picture.label),
            .path = try arena.dupe(u8, picture.path),
            .bytes = try arena.dupe(u8, picture.bytes),
        };
        copy.pictures = pictures;
        return copy;
    }
};

/// The send's step: the balance, each picture's upload, the task's creation.
pub fn sendLeg(session: *Session, send: Send, key: []const u8, progress: ?*std.Io.Writer) error{OutOfMemory}!*Leg {
    return Leg.create(std.heap.page_allocator, .{
        .kind = .send,
        .fetcher = session.asset_host.fetcher,
        .key = key,
        .base_url = session.tripo_host.base_url,
        .budget_ms = call_budget_ms,
        .max_download_bytes = session.asset_host.max_download_bytes,
        .pictures = send.pictures,
        .input = send.input,
        .options = send.options,
        .progress = progress,
    });
}

/// How a send ended, once folded in.
pub const Sent = union(enum) {
    refused: []const u8,
    /// Stopped by the card's Cancel before the task was created.
    cancelled,
    recorded: struct { task_id: []const u8, job_file: []const u8 },
};

/// A finished send folded in, on the Session's thread: the sheet's cuts,
/// `job.json` and the checkpoint, in `arena`.
pub fn foldSend(session: *Session, arena: Allocator, send: Send, leg: *const Leg) error{OutOfMemory}!Sent {
    const sent = switch (leg.outcome) {
        .sent => |value| value,
        .refused => |sentence| return .{ .refused = try arena.dupe(u8, sentence) },
        .cancelled => return .cancelled,
        .pending, .task, .downloaded => return .{ .refused = "the send to Tripo did not finish: nothing was recorded" },
    };
    const task_id = try arena.dupe(u8, sent.task_id);
    const inputs = try arena.alloc(job_mod.Input, send.pictures.len);
    for (send.pictures, sent.tokens, inputs) |picture, token, *input| input.* = .{
        .view = picture.label,
        .path = picture.path,
        .bytes = picture.bytes.len,
        .file_token = try arena.dupe(u8, token),
    };
    const at = nowOf(session);
    var time_buffer: [20]u8 = undefined;
    const record: job_mod.Job = .{
        .name = send.name,
        .preset = send.preset,
        .endpoint = presets.endpoint(send.input),
        .options = send.options,
        .inputs = inputs,
        .sheet = send.sheet,
        .expected_credits = send.expected,
        .task_id = task_id,
        .status = "queued",
        .balance_before = leg.balance,
        .submitted_at = try arena.dupe(u8, job_mod.isoTime(&time_buffer, at)),
        .submitted_unix = at,
    };
    // A sheet's cuts are what was sent: they stay in the job's folder.
    if (send.sheet.len > 0) {
        for (send.pictures) |picture| {
            if (try writeOrSay(session, arena, picture.path, picture.bytes)) |why|
                return .{ .refused = try std.fmt.allocPrint(arena, "Tripo task {s} was created, but {s}: poll it by that id from Tripo's site", .{ task_id, why }) };
        }
    }
    const job_file = try job_mod.pathOf(arena, send.name);
    if (try writeOrSay(session, arena, job_file, try job_mod.render(arena, record))) |why|
        return .{ .refused = try std.fmt.allocPrint(arena, "Tripo task {s} was created, but {s}: poll it by that id from Tripo's site", .{ task_id, why }) };
    log.info("tripo: job {s} sent as task {s}", .{ send.name, task_id });
    checkpoint(session, try std.fmt.allocPrint(arena, "tripo: generate {s} (task {s})", .{ send.name, task_id }));
    return .{ .recorded = .{ .task_id = task_id, .job_file = job_file } };
}

/// The key as a check found it.
const KeyState = union(enum) {
    key: []const u8,
    missing,
    /// Why the file there could not be used.
    unreadable: []const u8,
};

/// What `plan` worked out, for `tripo_generate` to send.
const Plan = struct {
    preset: *const presets.Preset,
    options: presets.Options,
    name: []const u8,
    /// Labelled with the view ("image" for a prop), in Tripo's order.
    pictures: []const check.Picture,
    findings: []const check.Finding,
    expected: u32,
    key: KeyState,
};

/// The free part both ops share: everything checked, `result` filled. Null
/// (with `result.refused`) when there was nothing to check.
fn plan(session: *Session, arena: Allocator, request: api.TripoPicturesRequest, result: *api.TripoPlanResult) error{OutOfMemory}!?Plan {
    const preset = presets.find(request.preset) orelse {
        result.refused = try std.fmt.allocPrint(arena, "preset: \"{s}\" is not one; use one of {s}", .{ request.preset, presets.names_list });
        return null;
    };
    var why: []const u8 = "";
    const options = presets.resolve(preset, .{
        .model = request.model,
        .quad = request.quad,
        .face_limit = request.face_limit,
        .texture = request.texture,
        .pbr = request.pbr,
        .texture_quality = request.texture_quality,
    }, &why) orelse {
        result.refused = why;
        return null;
    };

    const views_given = request.front.len > 0 or request.left.len > 0 or request.back.len > 0 or request.right.len > 0;
    var pictures: std.ArrayList(check.Picture) = .empty;
    var source: []const u8 = "";
    var what: []const u8 = "";
    var sheet_image: ?png.Image = null;
    defer if (sheet_image) |*image| image.deinit(arena);
    switch (preset.input) {
        .image => {
            if (request.image.len == 0 or views_given or request.sheet.len > 0) {
                result.refused = try std.fmt.allocPrint(arena, "the {s} preset sends one picture: give it as image (not views or a sheet)", .{preset.name});
                return null;
            }
            const bytes = try readPicture(session, arena, "image", request.image, result) orelse return null;
            try pictures.append(arena, .{ .label = "image", .path = request.image, .bytes = bytes });
            source = request.image;
            what = std.fs.path.basename(request.image);
        },
        .views => {
            if (request.image.len > 0 or (request.sheet.len > 0 and views_given) or (request.sheet.len == 0 and !views_given)) {
                result.refused = try std.fmt.allocPrint(arena, "the {s} preset sends views: give a sheet (four views side by side), or the views as front, left, back and right — one or the other", .{preset.name});
                return null;
            }
            if (request.sheet.len > 0) {
                const bytes = try readPicture(session, arena, "sheet", request.sheet, result) orelse return null;
                sheet_image = png.decode(arena, bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        result.refused = try std.fmt.allocPrint(arena, "sheet: {s} is not a PNG zigame can read; a sheet is cut into its views here, so it must be a PNG on a transparent background", .{request.sheet});
                        return null;
                    },
                };
                source = request.sheet;
                what = try std.fmt.allocPrint(arena, "{s} (4 views)", .{std.fs.path.basename(request.sheet)});
            } else {
                var named: std.ArrayList(u8) = .empty;
                const given = [_][]const u8{ request.front, request.left, request.back, request.right };
                var count: usize = 0;
                for (given, [_][]const u8{ "front", "left", "back", "right" }) |rel, label| {
                    if (rel.len == 0) continue;
                    const bytes = try readPicture(session, arena, label, rel, result) orelse return null;
                    try pictures.append(arena, .{ .label = label, .path = rel, .bytes = bytes });
                    if (count > 0) try named.appendSlice(arena, ", ");
                    try named.appendSlice(arena, std.fs.path.basename(rel));
                    count += 1;
                    if (source.len == 0) source = rel;
                }
                what = try std.fmt.allocPrint(arena, "{d} views ({s})", .{ count, named.items });
            }
        },
    }

    var name_buffer: [64]u8 = undefined;
    const wanted = if (request.job.len > 0) request.job else std.fs.path.stem(source);
    const name = try arena.dupe(u8, job_mod.cleanName(&name_buffer, wanted) orelse {
        result.refused = try std.fmt.allocPrint(arena, "job: \"{s}\" leaves no folder name; use letters, digits, - and _", .{wanted});
        return null;
    });

    if (sheet_image) |image| {
        const boxes = check.splitSheet(image) orelse {
            result.refused = try std.fmt.allocPrint(arena, "sheet: {s} does not show four figures side by side on a transparent background; give the views as front, left, back and right instead", .{request.sheet});
            return null;
        };
        for (boxes, [_][]const u8{ "front", "left", "back", "right" }) |box, label| {
            const cut = check.cropPng(arena, image, box) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    result.refused = try std.fmt.allocPrint(arena, "sheet: the {s} view of {s} could not be cut out", .{ label, request.sheet });
                    return null;
                },
            };
            const path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}.png", .{ job_mod.root_dir, name, label });
            try pictures.append(arena, .{ .label = label, .path = path, .bytes = cut });
        }
    }

    var findings: std.ArrayList(check.Finding) = .empty;
    try check.checkPictures(arena, preset.input, pictures.items, &findings);

    const job_file = try job_mod.pathOf(arena, name);
    if (session.project.exists(job_file)) try findings.append(arena, .{
        .severity = .problem,
        .about = "job",
        .sentence = try std.fmt.allocPrint(arena, "{s}/{s}/ already holds a job: name this one with job, or carry that one on", .{ job_mod.root_dir, name }),
    });
    // Sent in the background and not recorded yet: its file comes when Tripo
    // answers, and its credits count from now.
    if (session.tripo_jobs.find(name)) |sending| if (sending.phase == .sending) try findings.append(arena, .{
        .severity = .problem,
        .about = "job",
        .sentence = try std.fmt.allocPrint(arena, "job {s} is being sent to Tripo right now (the Tripo card in the chat shows it): name this one with job, or wait for it", .{name}),
    });

    const money = try readMoney(session, arena);
    const budget = money.budget;
    const left = if (money.unread.len > 0) 0 else @as(f64, @floatFromInt(budget)) - job_mod.charged(money.jobs) - session.tripo_jobs.heldCredits();
    var expected_source: []const u8 = "";
    const expected = job_mod.expectedCredits(money.jobs, preset, &expected_source);
    if (money.unread.len > 0) try findings.append(arena, .{
        .severity = .problem,
        .about = "budget",
        .sentence = try std.fmt.allocPrint(arena, "nothing is sent to Tripo while what was spent, or may be, cannot be read. {s}", .{money.unread}),
    }) else if (@as(f64, @floatFromInt(expected)) > left) try findings.append(arena, .{
        .severity = .problem,
        .about = "budget",
        .sentence = try std.fmt.allocPrint(arena, "this job is expected to cost about {d} credits and the project's Tripo budget has {d} of {d} left: the person raises it with `zigame tripo <dir> budget <credits>` (no tool can), or a cheaper preset is picked", .{ expected, wholeCredits(left), budget }),
    });

    const key = try readKey(session, arena);
    switch (key) {
        .key => {},
        .missing => try findings.append(arena, .{ .severity = .problem, .about = "key", .sentence = no_key_sentence }),
        .unreadable => |sentence| try findings.append(arena, .{ .severity = .problem, .about = "key", .sentence = sentence }),
    }

    var describe_buffer: [160]u8 = undefined;
    const described = try arena.dupe(u8, presets.describe(&describe_buffer, options));
    const sends = try arena.alloc(api.TripoSend, pictures.items.len);
    for (pictures.items, sends) |picture, *send| send.* = .{ .view = picture.label, .path = picture.path, .bytes = picture.bytes.len };
    const listed = try arena.alloc(api.TripoFinding, findings.items.len);
    for (findings.items, listed) |finding, *row| row.* = .{ .severity = @tagName(finding.severity), .about = finding.about, .sentence = finding.sentence };

    result.job = name;
    result.preset = preset.name;
    result.endpoint = presets.endpoint(preset.input);
    result.options = described;
    result.sends = sends;
    result.expected_credits = expected;
    result.expected_source = expected_source;
    result.budget = budget;
    result.budget_left = left;
    result.key_set = key == .key;
    result.findings = listed;
    result.summary = try std.fmt.allocPrint(arena, "Tripo {s} from {s}: about {d} credits (budget left {d}); {s}", .{ preset.name, what, expected, wholeCredits(left), described });
    return .{
        .preset = preset,
        .options = options,
        .name = name,
        .pictures = pictures.items,
        .findings = findings.items,
        .expected = expected,
        .key = key,
    };
}

/// A picture's bytes, or null with `result.refused` saying why.
fn readPicture(session: *Session, arena: Allocator, label: []const u8, rel: []const u8, result: *api.TripoPlanResult) error{OutOfMemory}!?[]const u8 {
    return session.project.readFile(arena, rel, client.max_upload_bytes) catch |err| {
        result.refused = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => try std.fmt.allocPrint(arena, "{s}: {s} is outside the project; copy the picture under art/ first", .{ label, rel }),
            error.FileNotFound, error.NotDir, error.IsDir => try std.fmt.allocPrint(arena, "{s}: {s} is not a file in the project", .{ label, rel }),
            error.StreamTooLong => try std.fmt.allocPrint(arena, "{s}: {s} is larger than the {d} MB Tripo takes", .{ label, rel, client.max_upload_bytes / (1024 * 1024) }),
            else => try std.fmt.allocPrint(arena, "{s}: {s} could not be read ({s})", .{ label, rel, @errorName(err) }),
        };
        return null;
    };
}

// ─── poll, download, import, jobs ────────────────────────────────────────

/// `tripo_poll` (the vtable entry): one call, nothing written. In the editor
/// it answers from the job the chat follows, which asks Tripo on its own.
pub fn opTripoPoll(ctx: *anyopaque, allocator: Allocator, request: api.TripoJobRequest) api.Error!api.TripoJobResult {
    const session = sessionOf(ctx);
    var result = api.TripoJobResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    const record = try loadJob(session, arena, request.job, &result) orelse return result;
    if (try answeredFromFile(arena, record, &result)) return result;
    if (!session.trusted) {
        result.refused = untrusted_sentence;
        return result;
    }
    if (session.tripo_jobs.background()) {
        try session.tripo_jobs.poll(session, record, &result);
        return result;
    }
    const leg = try legFor(session, arena, .poll, record, session.tripo_host.progress, &result) orelse return result;
    defer leg.destroy();
    leg.runInline();
    try foldPoll(session, arena, record, leg.outcome, &result);
    return result;
}

/// `tripo_download` (the vtable entry). In the editor the download runs in
/// the background, or as soon as Tripo has finished.
pub fn opTripoDownload(ctx: *anyopaque, allocator: Allocator, request: api.TripoJobRequest) api.Error!api.TripoJobResult {
    const session = sessionOf(ctx);
    var result = api.TripoJobResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    var record = try loadJob(session, arena, request.job, &result) orelse return result;
    if (try answeredFromFile(arena, record, &result)) return result;
    if (!session.trusted) {
        result.refused = untrusted_sentence;
        return result;
    }
    if (session.tripo_jobs.background()) {
        try session.tripo_jobs.download(session, record, &result);
        return result;
    }
    const leg = try legFor(session, arena, .download, record, session.tripo_host.progress, &result) orelse return result;
    defer leg.destroy();
    leg.runInline();
    try foldDownload(session, arena, &record, leg.outcome, &result);
    return result;
}

/// A poll or a download of `record`'s task, the key read now; null with
/// `result.refused` when there is no key to send.
pub fn legFor(session: *Session, arena: Allocator, kind: Leg.Kind, record: job_mod.Job, progress: ?*std.Io.Writer, result: *api.TripoJobResult) error{OutOfMemory}!?*Leg {
    const key = switch (try readKey(session, arena)) {
        .key => |value| value,
        .missing => {
            result.refused = no_key_sentence;
            return null;
        },
        .unreadable => |sentence| {
            result.refused = sentence;
            return null;
        },
    };
    return try Leg.create(std.heap.page_allocator, .{
        .kind = kind,
        .fetcher = session.asset_host.fetcher,
        .key = key,
        .base_url = session.tripo_host.base_url,
        .budget_ms = if (kind == .download) download_budget_ms else call_budget_ms,
        .max_download_bytes = session.asset_host.max_download_bytes,
        .task_id = record.task_id,
        .progress = progress,
    });
}

/// A finished poll folded in: Tripo's word, its percent, and what to do
/// next at Tripo's pace (3 s growing to 20 s, then "not finished after 15
/// minutes"). Writes nothing. `result`'s strings are its own.
pub fn foldPoll(session: *Session, arena: Allocator, record: job_mod.Job, outcome: Leg.Outcome, result: *api.TripoJobResult) error{OutOfMemory}!void {
    const task = switch (outcome) {
        .task => |value| value,
        .refused => |sentence| {
            result.refused = try arena.dupe(u8, sentence);
            return;
        },
        .pending, .cancelled, .sent, .downloaded => {
            result.refused = "the call to Tripo did not finish: poll again";
            return;
        },
    };
    result.status = try arena.dupe(u8, task.status_text);
    result.progress = task.progress;
    result.credits_used = task.credits_consumed;
    if (task.status == .success) {
        result.finished = true;
        result.next = try std.fmt.allocPrint(arena, "finished: tripo_download job={s} brings the model and Tripo's picture of it into {s}/{s}/", .{ record.name, job_mod.root_dir, record.name });
    } else if (task.status.finished()) {
        result.finished = true;
        result.failure = (try client.taskFailure(arena, task)).sentence;
        result.next = try std.fmt.allocPrint(arena, "no model: tripo_download job={s} records how it ended in job.json (nothing is downloaded), so it stops counting against the budget", .{record.name});
    } else {
        const elapsed = @max(nowOf(session) - record.submitted_unix, 0);
        if (elapsed > job_mod.timeout_seconds) {
            result.timed_out = true;
            result.next_poll_seconds = 60;
            result.next = try std.fmt.allocPrint(arena, "Tripo has not finished after {d} minutes (it says {s}, {d} %): it may still finish, so poll again later; if Tripo ends it without a model, the credits it holds come back", .{ @divTrunc(job_mod.timeout_seconds, 60), result.status, task.progress });
        } else {
            result.next_poll_seconds = @intCast(std.math.clamp(@divTrunc(elapsed, 10), 3, 20));
            result.next = try std.fmt.allocPrint(arena, "not finished ({s}, {d} %): poll again in {d} s", .{ result.status, task.progress, result.next_poll_seconds });
        }
    }
}

/// A finished download folded in: the model and Tripo's picture of it
/// written, or how the task ended without one, in `job.json`, with a
/// checkpoint. `result`'s strings are its own.
pub fn foldDownload(session: *Session, arena: Allocator, record: *job_mod.Job, outcome: Leg.Outcome, result: *api.TripoJobResult) error{OutOfMemory}!void {
    const task, const got: ?Leg.Downloaded = switch (outcome) {
        .task => |value| .{ value, null },
        .downloaded => |value| .{ value.task, value },
        .refused => |sentence| {
            result.refused = try arena.dupe(u8, sentence);
            return;
        },
        .pending, .cancelled, .sent => {
            result.refused = "the download from Tripo did not finish: try tripo_download again";
            return;
        },
    };
    const job_file = try job_mod.pathOf(arena, record.name);
    var time_buffer: [20]u8 = undefined;
    const finished_at = try arena.dupe(u8, job_mod.isoTime(&time_buffer, nowOf(session)));
    result.status = try arena.dupe(u8, task.status_text);
    result.progress = task.progress;
    result.credits_used = task.credits_consumed;

    if (!task.status.finished()) {
        result.refused = try std.fmt.allocPrint(arena, "job {s} is not finished (Tripo says {s}, {d} %): poll it with tripo_poll, then download", .{ record.name, result.status, task.progress });
        return;
    }
    if (task.status != .success) {
        const failure = (try client.taskFailure(arena, task)).sentence;
        record.status = result.status;
        record.failure = failure;
        record.credits_used = task.credits_consumed;
        record.finished_at = finished_at;
        if (try writeOrSay(session, arena, job_file, try job_mod.render(arena, record.*))) |why| {
            result.refused = why;
            return;
        }
        checkpoint(session, try std.fmt.allocPrint(arena, "tripo: job {s} ended without a model", .{record.name}));
        result.finished = true;
        result.failure = failure;
        result.files = try dupeList(arena, &.{job_file});
        result.next = "nothing to import; check the pictures with tripo_check before the person decides whether to try again";
        return;
    }
    const downloaded = got orelse {
        result.refused = "the download from Tripo did not finish: try tripo_download again";
        return;
    };

    const model_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}.{s}", .{ job_mod.root_dir, record.name, record.name, downloaded.model_kind });
    var files: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    for (downloaded.warnings) |warning| try warnings.append(arena, try arena.dupe(u8, warning));
    if (try writeOrSay(session, arena, model_path, downloaded.model)) |why| {
        result.refused = why;
        return;
    }
    try files.append(arena, model_path);

    var preview_path: []const u8 = "";
    if (downloaded.preview_kind.len > 0) {
        preview_path = try std.fmt.allocPrint(arena, "{s}/{s}/preview.{s}", .{ job_mod.root_dir, record.name, downloaded.preview_kind });
        if (try writeOrSay(session, arena, preview_path, downloaded.preview)) |why| {
            try warnings.append(arena, why);
            preview_path = "";
        } else try files.append(arena, preview_path);
    }

    record.status = "downloaded";
    record.credits_used = task.credits_consumed;
    record.finished_at = finished_at;
    record.model = model_path;
    record.preview = preview_path;
    if (try writeOrSay(session, arena, job_file, try job_mod.render(arena, record.*))) |why| {
        result.refused = why;
        return;
    }
    try files.append(arena, job_file);
    checkpoint(session, try std.fmt.allocPrint(arena, "tripo: download {s}", .{record.name}));
    result.status = "downloaded";
    result.finished = true;
    result.files = files.items;
    result.warnings = warnings.items;
    result.next = if (std.mem.eql(u8, downloaded.model_kind, "fbx"))
        try std.fmt.allocPrint(arena, "{s} is FBX (Tripo sends a quad model as FBX), which zigame does not import: tripo_clean job={s} makes a GLB of it in Blender (free, on this machine), then tripo_import", .{ model_path, record.name })
    else
        try std.fmt.allocPrint(arena, "tripo_import job={s} brings it into assets/{s}/ (tripo_clean job={s} first puts its feet at the origin and welds its seams, free, in Blender); look at it in zigame's own views before it is used", .{ record.name, default_into, record.name });
}

/// `tripo_import` (the vtable entry).
pub fn opTripoImport(ctx: *anyopaque, allocator: Allocator, request: api.TripoImportRequest) api.Error!api.TripoJobResult {
    const session = sessionOf(ctx);
    var result = api.TripoJobResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    var record = try loadJob(session, arena, request.job, &result) orelse return result;
    if (record.model.len == 0) {
        result.refused = if (record.ended())
            try std.fmt.allocPrint(arena, "job {s} ended without a model: nothing to import", .{record.name})
        else
            try std.fmt.allocPrint(arena, "job {s} has no model here yet: tripo_download it first", .{record.name});
        return result;
    }
    // The clean-up's GLB when there is one, else the download as it came.
    const model = if (record.cleaned.len > 0) record.cleaned else record.model;
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(model), ".fbx")) {
        result.refused = try std.fmt.allocPrint(arena, "{s} is FBX, which zigame does not import: tripo_clean job={s} makes a GLB of it in Blender (free, on this machine), then import", .{ model, record.name });
        return result;
    }
    const absolute = session.project.resolve(arena, model) catch {
        result.refused = try std.fmt.allocPrint(arena, "{s}/{s}/job.json names a model outside the project: nothing was imported", .{ job_mod.root_dir, record.name });
        return result;
    };
    var imported = try asset_ops.opImportAssets(session, allocator, .{
        .sources = &.{absolute},
        .into = if (request.into.len > 0) request.into else default_into,
        .kinds = "model",
        .fit_height = request.fit_height,
        .credit = .{
            .title = record.name,
            .author = "generated with Tripo",
            .source = try std.fmt.allocPrint(arena, "Tripo task {s} ({s})", .{ record.task_id, record.options.model }),
            .license = "custom",
            .attribution = record.terms,
        },
        .checkpoint = false,
    });
    defer imported.deinit();
    if (imported.refused.len > 0) {
        result.refused = try arena.dupe(u8, imported.refused);
        return result;
    }
    var files: std.ArrayList([]const u8) = .empty;
    for (imported.files) |file| {
        if (file.kind == .model and !file.dependency) try files.insert(arena, 0, try arena.dupe(u8, file.path)) else try files.append(arena, try arena.dupe(u8, file.path));
    }
    if (files.items.len == 0) {
        result.refused = try std.fmt.allocPrint(arena, "import_assets brought nothing in from {s}", .{model});
        return result;
    }
    record.status = "imported";
    record.imported = files.items[0];
    if (try writeOrSay(session, arena, try job_mod.pathOf(arena, record.name), try job_mod.render(arena, record))) |why| {
        result.refused = why;
        return result;
    }
    checkpoint(session, try std.fmt.allocPrint(arena, "tripo: import {s} as {s}", .{ record.name, record.imported }));
    result.job = record.name;
    result.status = "imported";
    result.finished = true;
    result.credits_used = record.credits_used;
    result.files = files.items;
    result.warnings = try dupeList(arena, imported.warnings);
    result.next = try std.fmt.allocPrint(arena, "in the project as {s}: look at it in zigame's own views (spawn it and take a screenshot) before it ships, and fill in job.json's terms with what the person's Tripo plan allows", .{record.imported});
    return result;
}

/// `tripo_jobs` (the vtable entry).
pub fn opTripoJobs(ctx: *anyopaque, allocator: Allocator) api.Error!api.TripoJobsResult {
    const session = sessionOf(ctx);
    var result = api.TripoJobsResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    const money = try readMoney(session, arena);
    const rows = try arena.alloc(api.TripoJobRow, money.jobs.len);
    for (money.jobs, rows) |record, *row| row.* = .{
        .job = record.name,
        .preset = record.preset,
        .status = record.status,
        .task_id = record.task_id,
        .expected_credits = record.expected_credits,
        .credits_used = record.credits_used,
        .submitted_at = record.submitted_at,
        .model = record.model,
        .cleaned = record.cleaned,
        .imported = record.imported,
    };
    const preset_rows = try arena.alloc(api.TripoPresetRow, presets.all.len);
    for (&presets.all, preset_rows) |*preset, *row| {
        var buffer: [160]u8 = undefined;
        row.* = .{
            .name = preset.name,
            .purpose = preset.purpose,
            .input = @tagName(preset.input),
            .options = try arena.dupe(u8, presets.describe(&buffer, preset.options)),
            .expected_credits = preset.expected_credits,
        };
    }
    result.key_set = (try readKey(session, arena)) == .key;
    result.budget = money.budget;
    result.unread = money.unread;
    result.charged = job_mod.charged(money.jobs);
    result.jobs = rows;
    result.presets = preset_rows;
    return result;
}

/// **The person's own cap** (`zigame tripo <dir> budget <credits>`): no tool
/// can raise what an agent may spend. One `edit:` checkpoint.
pub fn setBudget(session: *Session, credits: u32) !void {
    const text = try job_mod.renderBudget(session.allocator, credits);
    defer session.allocator.free(text);
    try session.project.writeFile(job_mod.budget_path, text);
    var caption_buffer: [64]u8 = undefined;
    checkpoint(session, std.fmt.bufPrint(&caption_buffer, "tripo: budget {d} credits", .{credits}) catch "tripo: budget");
}

// ─── shared steps ────────────────────────────────────────────────────────

/// A job that needs no call: downloaded, imported, or ended and recorded.
pub fn answeredFromFile(arena: Allocator, record: job_mod.Job, result: *api.TripoJobResult) error{OutOfMemory}!bool {
    const downloaded = std.mem.eql(u8, record.status, "downloaded") or std.mem.eql(u8, record.status, "cleaned") or std.mem.eql(u8, record.status, "imported");
    if (!downloaded and !record.ended()) return false;
    result.status = record.status;
    result.finished = true;
    result.progress = if (downloaded) 100 else 0;
    result.failure = record.failure;
    result.credits_used = record.credits_used;
    var files: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ record.model, record.preview, record.cleaned, record.blend, record.imported }) |path| {
        if (path.len > 0) try files.append(arena, path);
    }
    result.files = files.items;
    result.next = if (record.ended())
        "this job ended without a model (job.json says why); nothing more to do with it"
    else if (record.imported.len > 0)
        try std.fmt.allocPrint(arena, "already imported as {s}", .{record.imported})
    else if (record.cleaned.len == 0 and std.ascii.eqlIgnoreCase(std.fs.path.extension(record.model), ".fbx"))
        try std.fmt.allocPrint(arena, "already downloaded as FBX: tripo_clean job={s} makes a GLB of it in Blender, then tripo_import", .{record.name})
    else
        try std.fmt.allocPrint(arena, "already downloaded: tripo_import job={s} brings it into assets/", .{record.name});
    return true;
}

/// A job's record by its folder name, or null with `result.refused`.
pub fn loadJob(session: *Session, arena: Allocator, wanted: []const u8, result: *api.TripoJobResult) error{OutOfMemory}!?job_mod.Job {
    var buffer: [64]u8 = undefined;
    const name = job_mod.cleanName(&buffer, wanted) orelse "";
    if (name.len == 0 or !std.mem.eql(u8, name, wanted)) {
        result.refused = try std.fmt.allocPrint(arena, "job: \"{s}\" is not a job's name (letters, digits, - and _); tripo_jobs lists them", .{wanted});
        return null;
    }
    result.job = try arena.dupe(u8, name);
    const path = try job_mod.pathOf(arena, name);
    const text = session.project.readFile(arena, path, job_mod.max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => {
            result.refused = try std.fmt.allocPrint(arena, "there is no job {s} (no {s}); tripo_jobs lists them", .{ name, path });
            return null;
        },
        else => {
            result.refused = try std.fmt.allocPrint(arena, "{s} could not be read ({s})", .{ path, @errorName(err) });
            return null;
        },
    };
    const record = job_mod.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "{s}: {s}: nothing was asked of Tripo", .{ path, try whyNoJob(arena, text) });
            return null;
        },
    };
    var named = record;
    named.name = result.job;
    return named;
}

/// Why `job_mod.parse` makes nothing of a `job.json`.
fn whyNoJob(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return try formats.whyNot(arena, .tripo_job, text) orelse "not a job file zigame wrote, or its task id is not one";
}

/// What a project's files say of its Tripo money.
const Money = struct {
    jobs: []const job_mod.Job = &.{},
    budget: u32 = 0,
    /// The first file that cannot be read, and why ("" when all of them can).
    /// What was spent, or may be, is not known then, and `budget` is 0.
    unread: []const u8 = "",
    unread_count: u32 = 0,

    fn note(self: *Money, arena: Allocator, path: []const u8, why: []const u8) error{OutOfMemory}!void {
        if (self.unread_count == 0) self.unread = try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, why });
        self.unread_count += 1;
    }
};

/// **What was spent, and what may be**: every job and the budget.
fn readMoney(session: *Session, arena: Allocator) error{OutOfMemory}!Money {
    var money: Money = .{};
    const text = session.project.readFile(arena, job_mod.budget_path, 4096) catch |err| text: {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => {},
            else => try money.note(arena, job_mod.budget_path, try std.fmt.allocPrint(arena, "it could not be read ({s})", .{@errorName(err)})),
        }
        break :text null;
    };
    switch (try job_mod.readBudget(arena, text)) {
        .credits => |credits| money.budget = credits,
        .unread => |why| try money.note(arena, job_mod.budget_path, why),
    }
    money.jobs = try loadJobs(session, arena, &money);
    if (money.unread_count == 0) return money;
    money.budget = 0;
    if (money.unread_count > 1) money.unread = try std.fmt.allocPrint(arena, "{s} ({d} more such file{s}: `zigame check` names them)", .{ money.unread, money.unread_count - 1, if (money.unread_count == 2) "" else "s" });
    return money;
}

/// Every job under `art/tripo/`, oldest first. A folder without a `job.json`
/// is no job; one whose `job.json` cannot be read is noted in `money`.
fn loadJobs(session: *Session, arena: Allocator, money: *Money) error{OutOfMemory}![]job_mod.Job {
    var jobs: std.ArrayList(job_mod.Job) = .empty;
    const root = session.project.resolve(arena, job_mod.root_dir) catch return jobs.items;
    const io = blocking_io.io();
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
        if (err != error.FileNotFound and err != error.NotDir) try money.note(arena, job_mod.root_dir, try std.fmt.allocPrint(arena, "it could not be read ({s})", .{@errorName(err)}));
        return jobs.items;
    };
    defer dir.close(io);
    var walker = dir.iterate();
    while (walker.next(io) catch |err| {
        try money.note(arena, job_mod.root_dir, try std.fmt.allocPrint(arena, "it could not be read ({s})", .{@errorName(err)}));
        return jobs.items;
    }) |entry| {
        if (entry.kind != .directory) continue;
        var buffer: [64]u8 = undefined;
        const name = job_mod.cleanName(&buffer, entry.name) orelse continue;
        if (!std.mem.eql(u8, name, entry.name)) continue;
        const path = try job_mod.pathOf(arena, name);
        const text = session.project.readFile(arena, path, job_mod.max_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => continue,
            else => {
                try money.note(arena, path, try std.fmt.allocPrint(arena, "it could not be read ({s})", .{@errorName(err)}));
                continue;
            },
        };
        var record = job_mod.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try money.note(arena, path, try whyNoJob(arena, text));
                continue;
            },
        };
        record.name = try arena.dupe(u8, name);
        try jobs.append(arena, record);
    }
    std.mem.sort(job_mod.Job, jobs.items, {}, struct {
        fn lessThan(_: void, a: job_mod.Job, b: job_mod.Job) bool {
            if (a.submitted_unix != b.submitted_unix) return a.submitted_unix < b.submitted_unix;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return jobs.items;
}

/// The person's key file: the host's, else the per-user one beside
/// `signing.json`. A test build reads no file its test did not name.
fn keyPath(session: *Session, arena: Allocator) error{OutOfMemory}!?[]const u8 {
    if (session.tripo_host.key_file) |path| return path;
    if (builtin.is_test) return null;
    var environ = try signing.readEnviron(arena);
    return key_mod.pathFrom(arena, &environ);
}

fn readKey(session: *Session, arena: Allocator) error{OutOfMemory}!KeyState {
    const path = try keyPath(session, arena) orelse return .missing;
    const loaded = key_mod.load(arena, blocking_io.io(), path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKeyFile => return .{ .unreadable = "the Tripo key file is not one zigame wrote, or holds no key: the person sets it again in Settings → Art tools, or with `zigame tripo key set` in a terminal" },
        else => return .{ .unreadable = try std.fmt.allocPrint(arena, "the Tripo key file could not be read ({s}): the person sets it again in Settings → Art tools, or with `zigame tripo key set` in a terminal", .{@errorName(err)}) },
    };
    return if (loaded) |value| .{ .key = value } else .missing;
}

/// "glb" or "fbx" by the file's first bytes; null for anything else.
pub fn modelExtension(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "glTF")) return "glb";
    if (std.mem.startsWith(u8, bytes, "Kaydara FBX Binary")) return "fbx";
    return null;
}

pub fn pictureExtension(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "webp";
    if (std.mem.startsWith(u8, bytes, "\x89PNG")) return "png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "jpg";
    return null;
}

/// Write a project file; null when it was written, else why not.
pub fn writeOrSay(session: *Session, arena: Allocator, rel: []const u8, bytes: []const u8) error{OutOfMemory}!?[]const u8 {
    session.project.writeFile(rel, bytes) catch |err| return try std.fmt.allocPrint(arena, "{s} could not be written ({s})", .{ rel, @errorName(err) });
    return null;
}

pub fn nowOf(session: *Session) i64 {
    return session.tripo_host.now orelse std.Io.Timestamp.now(session.io, .real).toSeconds();
}

/// Credits as the card says them: whole, never below zero.
fn wholeCredits(credits: f64) i64 {
    if (!(credits > 0)) return 0;
    return @intFromFloat(@floor(credits));
}

pub fn dupeList(arena: Allocator, items: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *copy| copy.* = try arena.dupe(u8, item);
    return out;
}

pub fn checkpoint(session: *Session, caption: []const u8) void {
    const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("tripo: no checkpoint ({s}); the files are still there", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(session.allocator, done);
}

pub fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

test {
    _ = @import("../tripo/mod.zig");
    _ = @import("tripo_ops_tests.zig");
    // The steps in the background (the editor's Tripo card) and their tests.
    _ = @import("tripo_background.zig");
    // The free clean-up in Blender (`tripo_clean`) and its tests.
    _ = @import("tripo_clean.zig");
    // The tools over MCP: reached otherwise only through `mcp/tools.zig`'s
    // body, which a filtered run never scans.
    _ = @import("../mcp/tripo_tools.zig");
    // `zigame tripo …`: the CLI door, its words and its terminal questions.
    _ = @import("../cli/tripo_command.zig");
}
