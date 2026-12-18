//! The gate 16 stand-in CLI (`gate16/agent.zig`'s `writeStandIn`) never loses
//! a line of a turn. On Windows it is a PowerShell script that prints each
//! numbered file as it appears; a file another process holds for a moment
//! (an antivirus scan, the writer's rename) made `ReadAllLines` throw, and
//! PowerShell went on to the next file — the turn arrived one tool short
//! ("$0.21 · 48 s · 9 tools" for 10, the PC under `test:all`, 2026-12-08).

const std = @import("std");
const builtin = @import("builtin");
const stand_in = @import("gate16/agent.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;

const tool_line = "{\"type\":\"assistant\",\"step\":0}";
const result_line = "{\"type\":\"result\",\"step\":1}";

test "the gate 16 stand-in prints a step its file was locked for a moment, rather than skipping it" {
    // Only Windows locks a file against another process's read.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, ".", &buffer);
    const dir_path = buffer[0..length];

    const cli = try stand_in.writeStandIn(allocator, io, dir_path);
    defer allocator.free(cli);
    // The turn's two steps are both there before it starts; the first is held
    // locked, as a scanner holds a file it has just seen.
    try tmp.dir.writeFile(io, .{ .sub_path = "t0-0.jsonl", .data = tool_line ++ "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "t0-1.jsonl", .data = result_line ++ "\n" });
    var held: ?std.Io.File = try tmp.dir.openFile(io, "t0-0.jsonl", .{ .lock = .exclusive });
    defer if (held) |file| file.close(io);

    var child = try std.process.spawn(io, .{ .argv = &.{cli}, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe, .create_no_window = true });
    var waited = false;
    defer if (!waited) {
        child.kill(io);
    };
    try child.stdin.?.writeStreamingAll(io, "{\"type\":\"user\"}\n");
    // Until the stand-in has met the locked file, however long a busy machine
    // takes to start PowerShell: it says so on standard error each time it
    // tries ("… not readable yet"). Then the scan ends.
    var error_buffer: [4096]u8 = undefined;
    var errors = child.stderr.?.readerStreaming(io, &error_buffer);
    while (true) {
        const line = (try errors.interface.takeDelimiter('\n')) orelse return error.StandInEnded;
        if (std.mem.indexOf(u8, line, "not readable yet") != null) break;
    }
    held.?.close(io);
    held = null;
    child.stdin.?.close(io);
    child.stdin = null;
    // The rest of its standard error (a retry line or two written meanwhile),
    // so a full pipe never holds it.
    const said = try errors.interface.allocRemaining(allocator, .limited(1 << 20));
    defer allocator.free(said);

    var read_buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &read_buffer);
    const printed = try reader.interface.allocRemaining(allocator, .limited(1 << 20));
    defer allocator.free(printed);
    _ = try child.wait(io);
    waited = true;

    try expect(std.mem.indexOf(u8, printed, result_line) != null);
    if (std.mem.indexOf(u8, printed, tool_line) == null) {
        std.debug.print("the stand-in printed:\n{s}\n", .{printed});
        return error.StepSkipped;
    }
}
