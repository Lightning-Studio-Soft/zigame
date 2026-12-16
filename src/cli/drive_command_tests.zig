//! `zigame drive`: the driver file, the reply, and the words it sends.
const std = @import("std");
const builtin = @import("builtin");
const drive = @import("drive_command.zig");

/// A path absolute on this machine, as the capture action keeps it (a
/// `/tmp/…` path is relative to the drive on Windows, so it is resolved).
const shot_path = if (builtin.os.tag == .windows) "C:\\shots\\shot.png" else "/tmp/shot.png";
const shot_arguments = if (builtin.os.tag == .windows) "{\"path\":\"C:\\\\shots\\\\shot.png\"}" else "{\"path\":\"/tmp/shot.png\"}";

const allocator = std.testing.allocator;

test "a driver file is read for its port and token, and anything else is refused" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const endpoint = try drive.parseEndpoint(arena, "{\"port\":51234,\"token\":\"ab12\",\"pid\":4242}");
    try std.testing.expectEqual(@as(u16, 51234), endpoint.port);
    try std.testing.expectEqualStrings("ab12", endpoint.token);
    try std.testing.expectEqual(@as(i64, 4242), endpoint.pid);
    for ([_][]const u8{ "", "[]", "{\"port\":0,\"token\":\"x\"}", "{\"port\":70000,\"token\":\"x\"}", "{\"port\":5,\"token\":\"\"}", "{\"port\":\"5\",\"token\":\"x\"}", "{\"token\":\"x\"}" }) |bytes| {
        try std.testing.expectError(error.NotADriverFile, drive.parseEndpoint(arena, bytes));
    }
}

test "a reply is the tool's text, or its error's message" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try drive.readReply(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"agent idle\"},{\"type\":\"text\",\"text\":\"no card\"}]}}");
    try std.testing.expectEqualStrings("agent idle\nno card", ok.text);
    try std.testing.expect(!ok.is_error);
    const refused = try drive.readReply(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"a turn is running\"}],\"isError\":true}}");
    try std.testing.expect(refused.is_error);
    const unknown = try drive.readReply(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"Unknown tool: x\"}}");
    try std.testing.expectEqualStrings("Unknown tool: x", unknown.text);
    try std.testing.expect(unknown.is_error);
    try std.testing.expectError(error.BadReply, drive.readReply(arena, "<html>"));
}

fn planned(arena: std.mem.Allocator, request: drive.Request) ![2][]const u8 {
    var problem: []const u8 = "";
    const call = (try drive.toolCall(arena, std.testing.io, request, &problem)) orelse {
        std.debug.print("no call: {s}\n", .{problem});
        return error.NoCall;
    };
    return .{ call.tool, call.arguments };
}

test "each action calls its tool with the words as arguments" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { request: drive.Request, tool: []const u8, arguments: []const u8 };
    for ([_]Case{
        .{ .request = .{ .file = "f", .action = .status }, .tool = "editor_status", .arguments = "{}" },
        .{ .request = .{ .file = "f", .action = .stop }, .tool = "editor_stop", .arguments = "{}" },
        .{ .request = .{ .file = "f", .action = .dismiss }, .tool = "editor_dismiss", .arguments = "{}" },
        .{ .request = .{ .file = "f", .action = .transcript }, .tool = "editor_transcript", .arguments = "{\"since\":0,\"detail\":false}" },
        .{ .request = .{ .file = "f", .action = .transcript, .since = 7, .detail = true }, .tool = "editor_transcript", .arguments = "{\"since\":7,\"detail\":true}" },
        .{ .request = .{ .file = "f", .action = .send, .words = &.{ "make", "a", "\"coin\"" } }, .tool = "editor_send", .arguments = "{\"text\":\"make a \\\"coin\\\"\"}" },
        .{ .request = .{ .file = "f", .action = .send, .words = &.{"/compact"} }, .tool = "editor_send", .arguments = "{\"text\":\"/compact\"}" },
        .{ .request = .{ .file = "f", .action = .answer, .words = &.{"[\"One level\",{\"pick\":[1,2],\"words\":\"warm\"}]"} }, .tool = "editor_answer", .arguments = "{\"answers\":[\"One level\",{\"pick\":[1,2],\"words\":\"warm\"}]}" },
        .{ .request = .{ .file = "f", .action = .answer, .words = &.{"{\"answers\":[2]}"} }, .tool = "editor_answer", .arguments = "{\"answers\":[2]}" },
        .{ .request = .{ .file = "f", .action = .decide, .words = &.{"approve"} }, .tool = "editor_decide", .arguments = "{\"verdict\":\"approve\",\"note\":\"\"}" },
        .{ .request = .{ .file = "f", .action = .decide, .words = &.{ "deny", "not", "that", "file" } }, .tool = "editor_decide", .arguments = "{\"verdict\":\"deny\",\"note\":\"not that file\"}" },
        .{ .request = .{ .file = "f", .action = .capture, .words = &.{shot_path} }, .tool = "editor_capture", .arguments = shot_arguments },
    }) |case| {
        const got = try planned(arena, case.request);
        try std.testing.expectEqualStrings(case.tool, got[0]);
        try std.testing.expectEqualStrings(case.arguments, got[1]);
    }
}

test "an answer that is not JSON is refused before anything is called" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var problem: []const u8 = "";
    const call = try drive.toolCall(arena_state.allocator(), std.testing.io, .{ .file = "f", .action = .answer, .words = &.{"One level"} }, &problem);
    try std.testing.expect(call == null);
    try std.testing.expect(std.mem.startsWith(u8, problem, "the answer is not JSON"));
}

test "a capture's relative path is made absolute against this terminal's folder" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = try planned(arena, .{ .file = "f", .action = .capture, .words = &.{"shot.png"} });
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, got[1], .{});
    const path = value.object.get("path").?.string;
    try std.testing.expect(std.fs.path.isAbsolute(path));
    try std.testing.expect(std.mem.endsWith(u8, path, "shot.png"));
}

test "with no driver file it says how to start one, and exits 1" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(arena_state.allocator());
    const code = try drive.run(arena_state.allocator(), std.testing.io, .{ .file = "zig-cache-no-such-driver.json", .action = .status }, &out.writer);
    try std.testing.expectEqual(drive.exit_failure, code);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "--driver zig-cache-no-such-driver.json") != null);
}

test "zigame editor --driver makes the file absolute and refuses one inside the project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "game/.zigame");
    const project = try std.fs.path.join(arena, &.{ base, "game" });

    const outside = try drive.editorDriverFile(arena, io, try std.fs.path.join(arena, &.{ base, "driver.json" }), project);
    try std.testing.expect(std.fs.path.isAbsolute(outside));
    // A relative one is this terminal's.
    const relative = try drive.editorDriverFile(arena, io, "driver.json", null);
    try std.testing.expect(std.fs.path.isAbsolute(relative));
    try std.testing.expect(std.mem.endsWith(u8, relative, "driver.json"));
    for ([_][]const u8{ "game/driver.json", "game/.zigame/driver.json", "game/./x/../driver.json" }) |inside| {
        try std.testing.expectError(error.InsideProject, drive.editorDriverFile(arena, io, try std.fs.path.join(arena, &.{ base, inside }), project));
    }
    // A sibling whose name starts like the project's is not inside it.
    _ = try drive.editorDriverFile(arena, io, try std.fs.path.join(arena, &.{ base, "game-notes.json" }), project);
}
