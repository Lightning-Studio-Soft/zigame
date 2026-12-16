//! `resources/list` and `resources/read`: the read-only views listed in
//! `api.resources` — the open scene (`ops.sceneJson`: the bytes a save would
//! write, written nowhere), the scene schema (`ops.schema(null)`) and the
//! recent engine log lines (`ops.logs`).
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const history_json = @import("../ops/history_json.zig");
const Stringify = std.json.Stringify;

/// How many log lines `zigame://logs` returns.
pub const log_line_count = 200;
/// How many events `zigame://events` returns (docs/TESTING.md).
pub const event_count = 200;
/// How many checkpoints `zigame://history` returns (docs/HISTORY.md).
pub const checkpoint_count = 200;

pub const ReadError = error{
    /// Not a URI in `api.resources` (JSON-RPC `-32002`).
    ResourceNotFound,
    /// The op behind the resource failed; `problem` says how (`-32603`).
    Failed,
    OutOfMemory,
    WriteFailed,
};

const Kind = enum { scene, schema, logs, events, history, selection };

fn kindOf(uri: []const u8) ?Kind {
    if (std.mem.eql(u8, uri, "zigame://scene")) return .scene;
    if (std.mem.eql(u8, uri, "zigame://schema")) return .schema;
    if (std.mem.eql(u8, uri, "zigame://logs")) return .logs;
    if (std.mem.eql(u8, uri, "zigame://events")) return .events;
    if (std.mem.eql(u8, uri, "zigame://history")) return .history;
    if (std.mem.eql(u8, uri, "zigame://selection")) return .selection;
    return null;
}

comptime {
    for (api.resources) |resource| {
        if (kindOf(resource.uri) == null) @compileError("mcp/resources.zig: no reader for resource " ++ resource.uri);
    }
}

fn findResource(uri: []const u8) ?api.Resource {
    for (api.resources) |resource| {
        if (std.mem.eql(u8, resource.uri, uri)) return resource;
    }
    return null;
}

/// Writes the `resources` array of a `resources/list` result from `api.resources`.
pub fn writeResourceList(out: *Stringify) Stringify.Error!void {
    try out.beginArray();
    for (api.resources) |resource| {
        try out.beginObject();
        try out.objectField("uri");
        try out.write(resource.uri);
        try out.objectField("name");
        try out.write(resource.name);
        try out.objectField("description");
        try out.write(resource.description);
        try out.objectField("mimeType");
        try out.write(resource.mime_type);
        try out.endObject();
    }
    try out.endArray();
}

/// Serves one `resources/read`: writes the result object (`contents` with one
/// text entry) into `out`. On `Failed`, `problem.*` carries the message.
pub fn read(ctx: tools.Context, uri: []const u8, out: *Stringify, problem: *[]const u8) ReadError!void {
    const resource = findResource(uri) orelse return error.ResourceNotFound;
    const kind = kindOf(uri) orelse return error.ResourceNotFound;
    const text: []const u8 = switch (kind) {
        .scene => try sceneText(ctx, problem),
        .schema => ctx.ops.schema(ctx.arena, null) catch |err|
            return fail(ctx, problem, "schema failed: {s}", .{tools.describeOpsError(err)}),
        .logs => try logsText(ctx, problem),
        .events => try eventsText(ctx, problem),
        .history => try historyText(ctx, problem),
        .selection => try selectionText(ctx, problem),
    };
    try out.beginObject();
    try out.objectField("contents");
    try out.beginArray();
    try out.beginObject();
    try out.objectField("uri");
    try out.write(resource.uri);
    try out.objectField("mimeType");
    try out.write(resource.mime_type);
    try out.objectField("text");
    try out.write(text);
    try out.endObject();
    try out.endArray();
    try out.endObject();
}

fn fail(ctx: tools.Context, problem: *[]const u8, comptime format: []const u8, format_args: anytype) ReadError {
    problem.* = std.fmt.allocPrint(ctx.arena, format, format_args) catch return error.OutOfMemory;
    return error.Failed;
}

/// The live world as its scene file would hold it. Never `saveScene` to a
/// cache file: a save remembers its path, and every later checkpoint then
/// wrote the git-ignored cache instead of the scene.
fn sceneText(ctx: tools.Context, problem: *[]const u8) ReadError![]const u8 {
    return ctx.ops.sceneJson(ctx.arena) catch |err|
        return fail(ctx, problem, "scene failed: {s}", .{tools.describeOpsError(err)});
}

fn logsText(ctx: tools.Context, problem: *[]const u8) ReadError![]const u8 {
    const lines = ctx.ops.logs(ctx.arena, log_line_count) catch |err|
        return fail(ctx, problem, "logs failed: {s}", .{tools.describeOpsError(err)});
    var allocating: std.Io.Writer.Allocating = .init(ctx.arena);
    for (lines) |line| {
        allocating.writer.print("[{s}] {s}: {s}\n", .{ line.level, line.scope, line.text }) catch return error.OutOfMemory;
    }
    return allocating.written();
}

/// What the person has selected, as the `get_selection` tool returns it: the
/// entity behind "make THIS one red", without a tool call.
fn selectionText(ctx: tools.Context, problem: *[]const u8) ReadError![]const u8 {
    const selection = ctx.ops.getSelection(ctx.arena) catch |err|
        return fail(ctx, problem, "get_selection failed: {s}", .{tools.describeOpsError(err)});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    tools.writeSelection(&json, selection) catch return error.OutOfMemory;
    return document.written();
}

/// The checkpoint list as the `history` tool returns it, so a client can pull
/// "what has happened to this project" in without a tool call.
///
/// **A refusal is not a failure here.** A project that is not a git repository,
/// one mid-merge, or a host with no engine behind it (the stub) has no history
/// to show — and a read-only view that errors out in those cases would make
/// `resources/read` unusable for every client that reads them all. The document
/// keeps its shape and carries the reason instead. The `history` TOOL still
/// answers with the named refusal: an agent about to act on the history has to
/// know the difference between "nothing has happened" and "there is no history".
/// Only `OutOfMemory` and a write failure propagate.
fn historyText(ctx: tools.Context, problem: *[]const u8) ReadError![]const u8 {
    _ = problem;
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    const log = ctx.ops.history(ctx.arena, .{ .limit = checkpoint_count }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refused| {
            history_json.writeEmptyLog(&json, tools.describeHistoryError(refused)) catch return error.OutOfMemory;
            return document.written();
        },
    };
    defer log.deinit();
    history_json.writeLog(&json, log) catch return error.OutOfMemory;
    return document.written();
}

/// The last `event_count` events as the same JSON array the `events` tool
/// returns, so a client can pull the trace in without a tool call.
fn eventsText(ctx: tools.Context, problem: *[]const u8) ReadError![]const u8 {
    const records = ctx.ops.events(ctx.arena, .{ .max = event_count }) catch |err|
        return fail(ctx, problem, "events failed: {s}", .{tools.describeOpsError(err)});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    tools.writeEventArray(&json, records) catch return error.OutOfMemory;
    return document.written();
}
