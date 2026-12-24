//! **`zigame drive <file> status | transcript [--since N] [--detail] | send
//! <text> | answer <json> | decide approve|deny [words] | stop | capture
//! <png>`** — the terminal's door to a running editor's driver.
//! A thin MCP
//! client: it reads the `{port, token, pid}` the editor wrote to `<file>`
//! (`zigame editor <dir> --driver <file>`), calls one driver tool on
//! 127.0.0.1 with the bearer token and prints the tool's answer. A coordinator
//! uses it from a terminal without adding a server to its own MCP config.
//!
//! The driver drives the editor's UI rather than the Session, so this is not
//! an `ops` door — like `zigame ui dump`. Core tier: the parse of the file and
//! the client are tested in the fast `zig build test`.
const std = @import("std");
const driver_tools = @import("../mcp/driver_tools.zig");
const http_fetch = @import("../util/http_fetch.zig");
const shell_word = @import("../util/shell_word.zig");

const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;

/// The tool answered.
pub const exit_ok: u8 = 0;
/// The tool answered with an error, or the editor could not be reached.
pub const exit_failure: u8 = 1;
/// The command line itself was wrong (an answer that is not JSON).
pub const exit_usage: u8 = 2;

/// What `zigame drive` was asked (`cli/args.zig` reads the words).
pub const Action = @import("args.zig").DriveAction;

/// The driver's door as the editor wrote it (`mcp/driver_tools.zig`).
pub const Endpoint = driver_tools.Endpoint;
pub const EndpointError = driver_tools.EndpointError;
pub const parseEndpoint = driver_tools.parseEndpoint;

/// Read the driver file at `path`.
pub fn readEndpoint(arena: std.mem.Allocator, io: std.Io, path: []const u8) !Endpoint {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(driver_tools.max_file_bytes));
    return parseEndpoint(arena, bytes);
}

/// One tool's answer: its text, and whether it is an error.
pub const Reply = struct {
    text: []const u8,
    is_error: bool,
};

pub const CallError = error{
    /// The server answered something that is not an MCP tool result.
    BadReply,
    /// The server refused the token (401).
    Unauthorized,
};

/// Call `tool` with `arguments_json` (an object) on the driver at `endpoint`.
/// The reply's strings live in `arena`.
pub fn call(arena: std.mem.Allocator, io: std.Io, endpoint: Endpoint, tool: []const u8, arguments_json: []const u8) !Reply {
    var body: Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &body.writer };
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    try json.write(1);
    try json.objectField("method");
    try json.write("tools/call");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("name");
    try json.write(tool);
    try json.objectField("arguments");
    try json.print("{s}", .{arguments_json});
    try json.endObject();
    try json.endObject();

    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{endpoint.port});
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{endpoint.token});
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: Writer.Allocating = .init(arena);
    const result = try http_fetch.fetch(&client, .{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body.written(),
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = .{ .override = bearer },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        .response_writer = &response.writer,
    });
    if (result.status == .unauthorized) return error.Unauthorized;
    return readReply(arena, response.written());
}

/// The text of a JSON-RPC response to `tools/call`: the result's text
/// blocks joined, or the error's message (an error).
pub fn readReply(arena: std.mem.Allocator, bytes: []const u8) !Reply {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return error.BadReply;
    if (parsed != .object) return error.BadReply;
    if (parsed.object.get("error")) |failure| {
        if (failure == .object) if (failure.object.get("message")) |message| if (message == .string) {
            return .{ .text = message.string, .is_error = true };
        };
        return error.BadReply;
    }
    const result = parsed.object.get("result") orelse return error.BadReply;
    if (result != .object) return error.BadReply;
    const content = result.object.get("content") orelse return error.BadReply;
    if (content != .array) return error.BadReply;
    var text: Writer.Allocating = .init(arena);
    for (content.array.items) |block| {
        if (block != .object) continue;
        const value = block.object.get("text") orelse continue;
        if (value != .string) continue;
        if (text.written().len > 0) try text.writer.writeByte('\n');
        try text.writer.writeAll(value.string);
    }
    const is_error = if (result.object.get("isError")) |flag| flag == .bool and flag.bool else false;
    return .{ .text = text.written(), .is_error = is_error };
}

/// The command's words, read (`cli/args.zig` → `Invocation`).
pub const Request = struct {
    file: []const u8,
    action: Action,
    /// The words after the action: the text, the answer, the verdict and its
    /// words, the PNG's path.
    words: []const []const u8 = &.{},
    since: ?u64 = null,
    detail: bool = false,
};

/// The tool a request calls and its arguments as a JSON object, or null with
/// `problem` set when the words do not make one.
pub fn toolCall(arena: std.mem.Allocator, io: std.Io, request: Request, problem: *[]const u8) !?struct { tool: []const u8, arguments: []const u8 } {
    var arguments: Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &arguments.writer };
    const tool: driver_tools.Tool = switch (request.action) {
        .status => .editor_status,
        .stop => .editor_stop,
        .transcript => .editor_transcript,
        .send => .editor_send,
        .answer => .editor_answer,
        .decide => .editor_decide,
        .capture => .editor_capture,
        .dismiss => .editor_dismiss,
    };
    switch (request.action) {
        .status, .stop, .dismiss => {
            try json.beginObject();
            try json.endObject();
        },
        .transcript => {
            try json.beginObject();
            try json.objectField("since");
            try json.write(request.since orelse 0);
            try json.objectField("detail");
            try json.write(request.detail);
            try json.endObject();
        },
        .send => {
            // The words as one line, the way a shell hands them over.
            const text = try std.mem.join(arena, " ", request.words);
            try json.write(.{ .text = text });
        },
        .answer => {
            const raw = if (request.words.len > 0) request.words[0] else "";
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
                problem.* = "the answer is not JSON: give the answers as a list, one per question (`'[\"One level\", {\"pick\": [1, 2], \"words\": \"warm colours\"}]'`)";
                return null;
            };
            try json.beginObject();
            try json.objectField("answers");
            switch (value) {
                // The list alone, or the tool's own `{"answers": [...]}`.
                .array => try json.write(value),
                .object => |object| try json.write(object.get("answers") orelse value),
                else => try json.write(value),
            }
            try json.endObject();
        },
        .decide => {
            const verdict = if (request.words.len > 0) request.words[0] else "";
            const note = if (request.words.len > 1) try std.mem.join(arena, " ", request.words[1..]) else "";
            try json.write(.{ .verdict = verdict, .note = note });
        },
        .capture => {
            const raw = if (request.words.len > 0) request.words[0] else "";
            // The editor runs in another folder: a relative path is this
            // terminal's, made absolute here.
            const cwd = try std.process.currentPathAlloc(io, arena);
            const path = try std.fs.path.resolve(arena, &.{ cwd, raw });
            try json.write(.{ .path = path });
        },
    }
    return .{ .tool = @tagName(tool), .arguments = arguments.written() };
}

/// Run one request: read the file, call the tool, print its answer.
pub fn run(arena: std.mem.Allocator, io: std.Io, request: Request, out: *Writer) !u8 {
    var problem: []const u8 = "";
    const planned = (try toolCall(arena, io, request, &problem)) orelse {
        try out.print("zigame: {s}\n", .{problem});
        return exit_usage;
    };
    const endpoint = readEndpoint(arena, io, request.file) catch |err| {
        switch (err) {
            error.FileNotFound => try out.print("zigame: no driver file at {s}: start the editor with `zigame editor <dir> --driver {f}` (it is removed when the editor closes)\n", .{ request.file, shell_word.of(request.file) }),
            error.NotADriverFile => try out.print("zigame: {s} is not a driver file (it holds {{port, token, pid}})\n", .{request.file}),
            else => try out.print("zigame: could not read {s}: {s}\n", .{ request.file, @errorName(err) }),
        }
        return exit_failure;
    };
    const reply = call(arena, io, endpoint, planned.tool, planned.arguments) catch |err| {
        switch (err) {
            error.Unauthorized => try out.print("zigame: the driver on port {d} refused the token in {s}: is it another editor's file?\n", .{ endpoint.port, request.file }),
            error.ConnectionRefused => try out.print("zigame: nothing listens on port {d}: the editor that wrote {s} has closed\n", .{ endpoint.port, request.file }),
            else => try out.print("zigame: the driver on port {d} did not answer: {s}\n", .{ endpoint.port, @errorName(err) }),
        }
        return exit_failure;
    };
    try out.writeAll(reply.text);
    if (reply.text.len == 0 or reply.text[reply.text.len - 1] != '\n') try out.writeByte('\n');
    return if (reply.is_error) exit_failure else exit_ok;
}

/// **`zigame editor <dir> --driver FILE`**: `file` made absolute against
/// this terminal's folder (the editor opens projects in others), refused
/// when it is inside `project_dir` — the agent can read the project, and the
/// token must never be where it can.
pub fn editorDriverFile(arena: std.mem.Allocator, io: std.Io, file: []const u8, project_dir: ?[]const u8) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, arena);
    const absolute = try std.fs.path.resolve(arena, &.{ cwd, file });
    if (project_dir) |dir| {
        const folder = try std.fs.path.resolve(arena, &.{ cwd, dir });
        if (driver_tools.isInside(io, folder, absolute)) return error.InsideProject;
    }
    return absolute;
}

test {
    _ = @import("drive_command_tests.zig");
    _ = @import("../mcp/driver_tools.zig");
}
