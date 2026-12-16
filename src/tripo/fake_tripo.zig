//! **A fake Tripo** for tests (D44 → 5: tests never reach Tripo): an
//! `update.Fetcher` that answers the v3 API the way Tripo's docs describe it —
//! uploads, task creation, a task's states one poll at a time, the balance,
//! refusals — and serves the finished model and its picture as downloads.
//! It records what it was sent, so a test can say what reached "Tripo".
const std = @import("std");
const update = @import("../package/update.zig");

pub const base_url = "https://openapi.tripo3d.ai/v3";
pub const model_url = "https://tripo-data.example/task_1/model.glb";
pub const preview_url = "https://tripo-data.example/task_1/preview.webp";

/// A refusal the fake answers instead of the real thing.
pub const Refusal = struct {
    status: u16,
    code: i64,
    message: []const u8 = "",
    suggestion: []const u8 = "",
};

pub const FakeTripo = struct {
    /// The only key it accepts.
    key: []const u8 = "tsk_test_key",
    balance: f64 = 1000,
    /// The status each GET of the task answers in turn; the last repeats.
    statuses: []const []const u8 = &.{ "queued", "running", "success" },
    /// What a successful task says it cost.
    credits: f64 = 30,
    /// A failed task's `error_code` and words.
    error_code: ?i64 = null,
    error_message: []const u8 = "",
    /// Refuse every upload, or every task creation, this way.
    refuse_upload: ?Refusal = null,
    refuse_create: ?Refusal = null,
    /// No answer at all (a dead network) for every call.
    unreachable_server: bool = false,
    /// The percent each GET of the task answers in turn (the last repeats);
    /// empty answers 40 until it succeeds, then 100. A slow task is
    /// `.{ 0, 40, 100 }` over `queued`, `running`, `success`.
    progresses: []const u8 = &.{},
    /// While set, every call waits before it is answered: a test holds a
    /// background step half way to see it under way, then lets it go.
    hold: std.atomic.Value(bool) = .init(false),
    model_bytes: []const u8 = "glTF-model-bytes",
    preview_bytes: []const u8 = "RIFF\x0c\x00\x00\x00WEBPVP8 preview",

    // ─── What it saw ───
    uploads: u32 = 0,
    creates: u32 = 0,
    polls: u32 = 0,
    balances: u32 = 0,
    downloads: u32 = 0,
    refused_keys: u32 = 0,
    /// The last task creation's path and JSON body.
    create_path: [64]u8 = undefined,
    create_path_len: usize = 0,
    create_body: [4096]u8 = undefined,
    create_body_len: usize = 0,
    /// The last upload's file name, from its multipart header.
    upload_name: [64]u8 = undefined,
    upload_name_len: usize = 0,

    pub fn fetcher(self: *FakeTripo) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetch, .send = send } };
    }

    pub fn createdBody(self: *const FakeTripo) []const u8 {
        return self.create_body[0..self.create_body_len];
    }

    pub fn createdPath(self: *const FakeTripo) []const u8 {
        return self.create_path[0..self.create_path_len];
    }

    pub fn uploadedName(self: *const FakeTripo) []const u8 {
        return self.upload_name[0..self.upload_name_len];
    }

    /// Wait while a test holds the calls (`hold`).
    fn held(self: *FakeTripo) void {
        while (self.hold.load(.acquire)) std.Thread.yield() catch {};
    }

    fn fetch(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeTripo = @ptrCast(@alignCast(context));
        self.held();
        if (self.unreachable_server) return update.FetchError.FetchFailed;
        const bytes = if (std.mem.eql(u8, url, model_url))
            self.model_bytes
        else if (std.mem.eql(u8, url, preview_url))
            self.preview_bytes
        else
            return update.FetchError.FetchFailed;
        self.downloads += 1;
        sink.writeAll(bytes) catch return update.FetchError.WriteFailed;
    }

    fn send(context: *anyopaque, request: update.SendRequest, sink: *std.Io.Writer) update.FetchError!u16 {
        const self: *FakeTripo = @ptrCast(@alignCast(context));
        self.held();
        if (self.unreachable_server) return update.FetchError.FetchFailed;
        if (!std.mem.startsWith(u8, request.url, base_url)) return update.FetchError.FetchFailed;
        const path = request.url[base_url.len..];
        const bearer = request.bearer orelse "";
        if (!std.mem.eql(u8, bearer, self.key)) {
            self.refused_keys += 1;
            return answer(sink, 401, "{\"code\":1002,\"status\":\"error\",\"message\":\"Invalid API key\",\"suggestion\":\"Check your API key\"}");
        }
        if (request.method == .POST and std.mem.eql(u8, path, "/files")) {
            const body = request.body orelse "";
            const content_type = request.content_type orelse "";
            if (!std.mem.startsWith(u8, content_type, "multipart/form-data; boundary=") or std.mem.indexOf(u8, body, "name=\"file\"") == null)
                return answer(sink, 400, "{\"code\":2004,\"message\":\"Unsupported file type\"}");
            if (self.refuse_upload) |refusal| return refuse(sink, refusal);
            self.uploads += 1;
            if (std.mem.indexOf(u8, body, "filename=\"")) |at| {
                const rest = body[at + "filename=\"".len ..];
                const end = std.mem.indexOfScalar(u8, rest, '"') orelse 0;
                self.upload_name_len = copy(&self.upload_name, rest[0..end]);
            }
            var buffer: [96]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{{\"code\":0,\"data\":{{\"file_token\":\"file_{d}\"}}}}", .{self.uploads}) catch unreachable;
            return answer(sink, 200, text);
        }
        if (request.method == .POST and std.mem.startsWith(u8, path, "/generation/")) {
            self.create_path_len = copy(&self.create_path, path);
            self.create_body_len = copy(&self.create_body, request.body orelse "");
            if (self.refuse_create) |refusal| return refuse(sink, refusal);
            self.creates += 1;
            return answer(sink, 200, "{\"code\":0,\"data\":{\"task_id\":\"task_1\"}}");
        }
        if (request.method == .GET and std.mem.eql(u8, path, "/tasks/task_1")) {
            const status = self.statuses[@min(self.polls, self.statuses.len - 1)];
            const given: ?u8 = if (self.progresses.len > 0) self.progresses[@min(self.polls, self.progresses.len - 1)] else null;
            self.polls += 1;
            var buffer: [1024]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            const success = std.mem.eql(u8, status, "success");
            writer.print("{{\"code\":0,\"data\":{{\"task_id\":\"task_1\",\"status\":\"{s}\",\"progress\":{d}", .{ status, given orelse @as(u8, if (success) 100 else 40) }) catch unreachable;
            if (success) writer.print(",\"credits_consumed\":{d},\"output\":{{\"model_url\":\"{s}\",\"rendered_image_url\":\"{s}\"}}", .{ self.credits, model_url, preview_url }) catch unreachable;
            if (self.error_code) |code| writer.print(",\"error_code\":{d},\"error_message\":\"{s}\"", .{ code, self.error_message }) catch unreachable;
            writer.writeAll("}}") catch unreachable;
            return answer(sink, 200, writer.buffered());
        }
        if (request.method == .GET and std.mem.eql(u8, path, "/account/balance")) {
            self.balances += 1;
            var buffer: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{{\"code\":0,\"data\":{{\"balance\":{d},\"frozen\":0}}}}", .{self.balance}) catch unreachable;
            return answer(sink, 200, text);
        }
        return answer(sink, 404, "{\"code\":4001,\"message\":\"Endpoint not found\"}");
    }

    fn refuse(sink: *std.Io.Writer, refusal: Refusal) update.FetchError!u16 {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{{\"code\":{d},\"status\":\"error\",\"message\":\"{s}\",\"suggestion\":\"{s}\"}}", .{ refusal.code, refusal.message, refusal.suggestion }) catch unreachable;
        return answer(sink, refusal.status, text);
    }

    fn answer(sink: *std.Io.Writer, status: u16, text: []const u8) update.FetchError!u16 {
        sink.writeAll(text) catch return update.FetchError.WriteFailed;
        return status;
    }

    fn copy(buffer: []u8, text: []const u8) usize {
        const length = @min(buffer.len, text.len);
        @memcpy(buffer[0..length], text[0..length]);
        return length;
    }
};
