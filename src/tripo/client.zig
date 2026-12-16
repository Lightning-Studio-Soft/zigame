//! **Tripo's v3 API, on the person's own key** (docs/ASSETS.md → "Tripo").
//! Checked against Tripo's own docs (developers.tripo3d.com, read 2026-11-12):
//!
//! - `POST /v3/files`, multipart, field `file` (PNG, JPEG or WebP, 20 MB at
//!   most) → `data.file_token`;
//! - `POST /v3/generation/image-to-model` `{input, model, …}` and
//!   `POST /v3/generation/multiview-to-model` `{inputs: [{front: token}, …],
//!   model, …}` → `data.task_id` (the `model` is required);
//! - `GET /v3/tasks/{id}` → `data.status` (queued, running, success, failed,
//!   cancelled; an older answer may still say banned or expired, and anything
//!   else is still pending), `progress`, `output.model_url`,
//!   `output.rendered_image_url`, `credits_consumed`, `error_code`;
//! - `GET /v3/account/balance` → `data.balance`, `data.frozen`;
//! - a refusal is `{code, message, suggestion}` with an HTTP status: 401 a
//!   key Tripo does not accept, 403 code 2010 too few credits, 429 too fast,
//!   2008 content Tripo does not allow.
//!
//! Where CharLab's `tools/tripo.py` differs, the docs win: it sends no
//! `model` when none is named (the docs require one), and its docstring's
//! date for the end of v2 is not in the docs.
//!
//! Every call goes through the `update.Fetcher` handed in (`send`, with the
//! key as a bearer), so a test is a fake server and never the network. The
//! key is never logged and never part of a sentence. A failure is an answer
//! (`Failure`), never an error: its sentence reaches the agent and the person.
const std = @import("std");
const update = @import("../package/update.zig");
const presets = @import("presets.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.assets);

/// The international API (a China-mainland key uses openapi.tripo3d.com).
pub const default_base_url = "https://openapi.tripo3d.ai/v3";

/// The most one API answer may be (they are a few hundred bytes).
pub const max_answer_bytes: usize = 1 << 20;

/// Tripo's own limit for one uploaded picture.
pub const max_upload_bytes: usize = 20 * 1024 * 1024;

/// Why a call came back without what it asked for.
pub const Failure = struct {
    kind: Kind,
    /// One or two sentences for the agent and the person. Never the key.
    sentence: []const u8,

    pub const Kind = enum {
        /// No network, a refused connection, a server that did not answer.
        unreachable_server,
        timeout,
        /// Tripo does not accept the key (401).
        bad_key,
        /// The account has too few credits (403, code 2010).
        no_credits,
        /// Too many calls, or too many tasks at once (429).
        rate_limited,
        /// Content Tripo does not allow (code 2008), or a banned task.
        banned,
        /// Any other refusal of the request (a parameter, a file type).
        refused,
        /// Tripo's own server failed (5xx).
        server,
        /// An answer that is not what the docs describe.
        garbled,
        /// The task ended without a model: failed, cancelled, expired.
        task_failed,
    };
};

pub fn Answer(comptime T: type) type {
    return union(enum) {
        ok: T,
        failed: Failure,
    };
}

/// A task's state as Tripo reports it.
pub const Status = enum {
    queued,
    running,
    success,
    failed,
    cancelled,
    banned,
    expired,
    /// Anything else: still pending, per the docs.
    unknown,

    pub fn finished(self: Status) bool {
        return switch (self) {
            .success, .failed, .cancelled, .banned, .expired => true,
            .queued, .running, .unknown => false,
        };
    }
};

pub const Task = struct {
    status: Status,
    /// Tripo's own word for it.
    status_text: []const u8,
    progress: u8 = 0,
    /// The model to download (`output.model_url`, or an older answer's
    /// `pbr_model`, `model`, `base_model`). Empty until it succeeded.
    model_url: []const u8 = "",
    /// Tripo's picture of the result (`output.rendered_image_url`).
    preview_url: []const u8 = "",
    credits_consumed: ?f64 = null,
    error_code: ?i64 = null,
    error_message: []const u8 = "",
};

pub const Balance = struct {
    balance: f64,
    frozen: f64 = 0,
};

/// One uploaded view: which it is and Tripo's token for it.
pub const ViewToken = struct {
    view: presets.View,
    token: []const u8,
};

/// A task id or file token is letters, digits, `_` and `-`: it goes into a
/// URL, and one read back from a stranger's `job.json` is hostile.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

/// The media type Tripo is told an upload is, by its extension; null for a
/// kind it does not take.
pub fn mediaType(path: []const u8) ?[]const u8 {
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(extension, ".jpg") or std.ascii.eqlIgnoreCase(extension, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(extension, ".webp")) return "image/webp";
    return null;
}

pub const Client = struct {
    /// Answers and sentences are allocated here.
    arena: Allocator,
    fetcher: update.Fetcher,
    /// The person's key, sent as the bearer and nowhere else.
    key: []const u8,
    base_url: []const u8 = default_base_url,

    /// Upload one picture; answers its file token.
    pub fn upload(self: *const Client, file_name: []const u8, media_type: []const u8, bytes: []const u8) error{OutOfMemory}!Answer([]const u8) {
        const boundary = try self.boundaryFor(bytes);
        var body: std.Io.Writer.Allocating = .init(self.arena);
        const writer = &body.writer;
        writer.print("--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n", .{ boundary, safeFileName(file_name), media_type }) catch return error.OutOfMemory;
        writer.writeAll(bytes) catch return error.OutOfMemory;
        writer.print("\r\n--{s}--\r\n", .{boundary}) catch return error.OutOfMemory;
        const content_type = try std.fmt.allocPrint(self.arena, "multipart/form-data; boundary={s}", .{boundary});
        const data = switch (try self.call(.POST, "/files", content_type, body.written())) {
            .ok => |data| data,
            .failed => |failure| return .{ .failed = failure },
        };
        const token = stringField(data, "file_token") orelse return garbledAnswer([]const u8, "the upload's answer has no file_token");
        if (!validId(token)) return garbledAnswer([]const u8, "the upload's file_token is not a token");
        return .{ .ok = token };
    }

    /// Create the task; answers its id. Charges the person's account once
    /// Tripo finishes it (credits are held at creation, spent on success,
    /// released on failure).
    pub fn createTask(self: *const Client, input: presets.Input, views: []const ViewToken, options: presets.Options) error{OutOfMemory}!Answer([]const u8) {
        const body = try taskBody(self.arena, input, views, options);
        const data = switch (try self.call(.POST, presets.endpoint(input), "application/json", body)) {
            .ok => |data| data,
            .failed => |failure| return .{ .failed = failure },
        };
        const id = stringField(data, "task_id") orelse return garbledAnswer([]const u8, "the task's answer has no task_id");
        if (!validId(id)) return garbledAnswer([]const u8, "the task_id Tripo answered is not an id");
        return .{ .ok = id };
    }

    /// The task's state now.
    pub fn task(self: *const Client, task_id: []const u8) error{OutOfMemory}!Answer(Task) {
        if (!validId(task_id)) return .{ .failed = .{ .kind = .refused, .sentence = "that is not a Tripo task id: a job.json names its task as Tripo answered it" } };
        const path = try std.fmt.allocPrint(self.arena, "/tasks/{s}", .{task_id});
        const data = switch (try self.call(.GET, path, null, null)) {
            .ok => |data| data,
            .failed => |failure| return .{ .failed = failure },
        };
        return .{ .ok = parseTask(data) orelse return garbledAnswer(Task, "the task's answer has no status") };
    }

    /// The account's credits.
    pub fn balance(self: *const Client) error{OutOfMemory}!Answer(Balance) {
        const data = switch (try self.call(.GET, "/account/balance", null, null)) {
            .ok => |data| data,
            .failed => |failure| return .{ .failed = failure },
        };
        const value = numberField(data, "balance") orelse return garbledAnswer(Balance, "the balance answer has no balance");
        return .{ .ok = .{ .balance = value, .frozen = numberField(data, "frozen") orelse 0 } };
    }

    /// One API call: the answer's `data` object, or why there is none.
    fn call(self: *const Client, method: std.http.Method, path: []const u8, content_type: ?[]const u8, body: ?[]const u8) error{OutOfMemory}!Answer(std.json.ObjectMap) {
        const url = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.base_url, path });
        var answer: std.Io.Writer.Allocating = .init(self.arena);
        var guard_buffer: [4096]u8 = undefined;
        var guard = update.Guarded.init(&answer.writer, max_answer_bytes, &guard_buffer);
        const status = self.fetcher.send(.{ .method = method, .url = url, .bearer = self.key, .content_type = content_type, .body = body }, &guard.writer) catch |err| {
            log.warn("tripo {s}: {s}", .{ path, @errorName(err) });
            return .{ .failed = switch (err) {
                error.Timeout => .{ .kind = .timeout, .sentence = "Tripo did not answer in time: try again in a minute" },
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => .{ .kind = .garbled, .sentence = "Tripo's answer was larger than any answer it should give: nothing was kept" },
                error.BadUrl, error.FetchFailed => .{ .kind = .unreachable_server, .sentence = "could not reach Tripo (no network, or its server did not answer): check the connection and try again" },
            } };
        };
        guard.writer.flush() catch return garbledAnswer(std.json.ObjectMap, "Tripo's answer was larger than any answer it should give");
        const text = answer.written();
        const root = std.json.parseFromSliceLeaky(std.json.Value, self.arena, text, .{}) catch null;
        const object: ?std.json.ObjectMap = if (root) |value| switch (value) {
            .object => |map| map,
            else => null,
        } else null;
        const code: ?i64 = if (object) |map| integerField(map, "code") else null;
        if (status != 200 or (code != null and code.? != 0)) {
            log.warn("tripo {s}: HTTP {d}, code {?d}", .{ path, status, code });
            return .{ .failed = try refusal(self.arena, status, code, if (object) |map| stringField(map, "message") else null, if (object) |map| stringField(map, "suggestion") else null) };
        }
        const map = object orelse return garbledAnswer(std.json.ObjectMap, "Tripo's answer is not JSON");
        const data = map.get("data") orelse return garbledAnswer(std.json.ObjectMap, "Tripo's answer has no data");
        return switch (data) {
            .object => |inner| .{ .ok = inner },
            else => garbledAnswer(std.json.ObjectMap, "Tripo's answer's data is not an object"),
        };
    }

    /// A multipart boundary the bytes do not contain.
    fn boundaryFor(self: *const Client, bytes: []const u8) error{OutOfMemory}![]const u8 {
        var seed: u64 = std.hash.Wyhash.hash(0, bytes);
        while (true) : (seed +%= 0x9e3779b97f4a7c15) {
            const boundary = try std.fmt.allocPrint(self.arena, "zigame-tripo-{x:0>16}", .{seed});
            if (std.mem.indexOf(u8, bytes, boundary) == null) return boundary;
        }
    }
};

/// A file name as the multipart header carries it: no quote, no line break.
fn safeFileName(name: []const u8) []const u8 {
    const base = std.fs.path.basename(name);
    for (base) |byte| {
        if (byte == '"' or byte == '\r' or byte == '\n' or byte == '\\' or byte < ' ') return "picture";
    }
    return if (base.len == 0) "picture" else base;
}

/// The JSON a task is created with: the options Tripo's docs name, the ones
/// at their defaults left out where Tripo's default is the same.
pub fn taskBody(arena: Allocator, input: presets.Input, views: []const ViewToken, options: presets.Options) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    write(&json, input, views, options) catch return error.OutOfMemory;
    return out.written();
}

fn write(json: *std.json.Stringify, input: presets.Input, views: []const ViewToken, options: presets.Options) std.Io.Writer.Error!void {
    try json.beginObject();
    switch (input) {
        .image => {
            try json.objectField("input");
            try json.write(if (views.len > 0) views[0].token else "");
        },
        .views => {
            try json.objectField("inputs");
            try json.beginArray();
            for (views) |view| {
                try json.beginObject();
                try json.objectField(@tagName(view.view));
                try json.write(view.token);
                try json.endObject();
            }
            try json.endArray();
        },
    }
    try json.objectField("model");
    try json.write(options.model);
    try json.objectField("texture");
    try json.write(options.texture);
    try json.objectField("pbr");
    try json.write(options.pbr);
    if (options.texture) {
        try json.objectField("texture_quality");
        try json.write(options.texture_quality);
    }
    if (options.face_limit) |limit| {
        try json.objectField("face_limit");
        try json.write(limit);
    }
    if (options.quad) {
        try json.objectField("quad");
        try json.write(true);
    }
    if (options.auto_size) {
        try json.objectField("auto_size");
        try json.write(true);
    }
    try json.endObject();
}

/// A refusal's sentence, by HTTP status and Tripo's code.
fn refusal(arena: Allocator, status: u16, code: ?i64, message: ?[]const u8, suggestion: ?[]const u8) error{OutOfMemory}!Failure {
    const said = try tripoSays(arena, code, message, suggestion);
    if (status == 401 or code == @as(?i64, 1002) or code == @as(?i64, 2)) return .{
        .kind = .bad_key,
        .sentence = try std.fmt.allocPrint(arena, "Tripo does not accept the key (it is wrong, expired or revoked){s}: the person sets it again in Settings → General → Tripo account, or with `zigame tripo key set` in a terminal", .{said}),
    };
    if (code == @as(?i64, 2010)) return .{
        .kind = .no_credits,
        .sentence = try std.fmt.allocPrint(arena, "the Tripo account has too few credits for this{s}: the person adds credits on Tripo's site, or picks a cheaper preset", .{said}),
    };
    if (status == 429 or code == @as(?i64, 1007) or code == @as(?i64, 2000)) return .{
        .kind = .rate_limited,
        .sentence = try std.fmt.allocPrint(arena, "Tripo is limiting how fast this key may call, or how many tasks run at once{s}: wait a minute and try again", .{said}),
    };
    if (code == @as(?i64, 2008)) return .{
        .kind = .banned,
        .sentence = try std.fmt.allocPrint(arena, "Tripo refused the picture as content it does not allow{s}", .{said}),
    };
    if (status >= 500) return .{
        .kind = .server,
        .sentence = try std.fmt.allocPrint(arena, "Tripo's server failed (HTTP {d}){s}: try again later", .{ status, said }),
    };
    return .{
        .kind = .refused,
        .sentence = try std.fmt.allocPrint(arena, "Tripo refused the request (HTTP {d}){s}", .{ status, said }),
    };
}

/// " (Tripo: <message> <suggestion>, code N)", or "" when it said nothing.
fn tripoSays(arena: Allocator, code: ?i64, message: ?[]const u8, suggestion: ?[]const u8) error{OutOfMemory}![]const u8 {
    const words = clip(message orelse "");
    const advice = clip(suggestion orelse "");
    if (words.len == 0 and advice.len == 0 and code == null) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll(" (Tripo") catch return error.OutOfMemory;
    if (words.len > 0) writer.print(": {s}", .{words}) catch return error.OutOfMemory;
    if (advice.len > 0) writer.print("; {s}", .{advice}) catch return error.OutOfMemory;
    if (code) |number| writer.print(", code {d}", .{number}) catch return error.OutOfMemory;
    writer.writeAll(")") catch return error.OutOfMemory;
    return out.written();
}

/// A server's words, kept to one short line.
fn clip(text: []const u8) []const u8 {
    const line = std.mem.trim(u8, text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len], " .");
    return line[0..@min(line.len, 200)];
}

fn parseTask(data: std.json.ObjectMap) ?Task {
    const status_text = stringField(data, "status") orelse return null;
    var result = Task{
        .status = std.meta.stringToEnum(Status, status_text) orelse .unknown,
        .status_text = status_text,
    };
    if (integerField(data, "progress")) |progress| result.progress = @intCast(std.math.clamp(progress, 0, 100));
    result.credits_consumed = numberField(data, "credits_consumed") orelse numberField(data, "consumed_credit");
    result.error_code = integerField(data, "error_code");
    result.error_message = stringField(data, "error_message") orelse "";
    if (data.get("output")) |output| switch (output) {
        .object => |map| {
            for ([_][]const u8{ "model_url", "pbr_model", "model", "base_model" }) |name| {
                if (stringField(map, name)) |url| {
                    result.model_url = url;
                    break;
                }
            }
            result.preview_url = stringField(map, "rendered_image_url") orelse stringField(map, "rendered_image") orelse "";
        },
        else => {},
    };
    return result;
}

/// The sentence for a task that ended without a model.
pub fn taskFailure(arena: Allocator, task: Task) error{OutOfMemory}!Failure {
    const said = try tripoSays(arena, task.error_code, task.error_message, null);
    if (task.status == .banned or task.error_code == @as(?i64, 2008)) return .{
        .kind = .banned,
        .sentence = try std.fmt.allocPrint(arena, "Tripo refused the picture as content it does not allow{s}: no model was made, and Tripo releases the credits of a task that does not succeed", .{said}),
    };
    return .{ .kind = .task_failed, .sentence = switch (task.status) {
        .expired => try std.fmt.allocPrint(arena, "the task expired at Tripo before it finished{s}: generate again; Tripo releases the credits of a task that does not succeed", .{said}),
        .cancelled => try std.fmt.allocPrint(arena, "the task was cancelled at Tripo{s}: no model was made", .{said}),
        else => try std.fmt.allocPrint(arena, "Tripo could not make this model{s}: try clearer pictures (one subject, plain or transparent background), or another preset; Tripo releases the credits of a task that does not succeed", .{said}),
    } };
}

fn stringField(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = map.get(name) orelse return null;
    return switch (value) {
        .string => |text| if (text.len == 0) null else text,
        else => null,
    };
}

fn integerField(map: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = map.get(name) orelse return null;
    return switch (value) {
        .integer => |number| number,
        .float => |number| if (std.math.isFinite(number)) @intFromFloat(number) else null,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

fn numberField(map: std.json.ObjectMap, name: []const u8) ?f64 {
    const value = map.get(name) orelse return null;
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| if (std.math.isFinite(number)) number else null,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        .string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

test {
    _ = @import("client_tests.zig");
}

/// A failure for an answer that is not what Tripo's docs describe.
fn garbledAnswer(comptime T: type, comptime what: []const u8) Answer(T) {
    return .{ .failed = .{ .kind = .garbled, .sentence = "Tripo answered something its docs do not describe (" ++ what ++ "): try again later" } };
}
