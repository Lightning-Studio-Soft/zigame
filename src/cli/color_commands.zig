//! `zigame colorblind`: which colours of a picture look alike to somebody, from
//! the command line (docs/CONTROLS.md → "Colours").
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const color_tools = @import("../mcp/color_tools.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const ops_mod = @import("../ops/ops.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;

/// `zigame colorblind`.
pub fn runColorblind(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return run(init.arena.allocator(), session, invocation, out);
}

/// `runColorblind` on a session that is open.
pub fn run(arena: std.mem.Allocator, session: *ops_mod.Session, invocation: Invocation, out: *Writer) !u8 {
    var request: api.ColorblindRequest = .{ .picture = "" };
    if (!try read(invocation.rest(), &request, out)) return exit_usage;
    const answer = session.ops().checkColorblind(arena, request) catch |err| return command_session.describeOpsError(err, out);
    if (answer.refused.len != 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try color_tools.write(&json, &answer);
        try out.writeByte('\n');
    } else {
        try writeText(out, request.picture, &answer);
    }
    return exit_ok;
}

/// The words after the folder, or false when they are not what it takes.
fn read(words: []const []const u8, request: *api.ColorblindRequest, out: *Writer) Writer.Error!bool {
    for (words) |word| {
        if (std.mem.startsWith(u8, word, "see=")) {
            request.seen_by = std.meta.stringToEnum(api.ColorEyes, word["see=".len..]) orelse {
                try out.print("zigame: see= is protan (less red), deutan (less green) or tritan (less blue), not \"{s}\"\n", .{word["see=".len..]});
                return false;
            };
        } else if (std.mem.startsWith(u8, word, "out=")) {
            request.out = word["out=".len..];
        } else if (std.mem.eql(u8, word, "helped")) {
            request.helped = true;
        } else if (request.picture.len == 0) {
            request.picture = word;
        } else {
            try out.print("zigame: \"{s}\" is one word too many\n", .{word});
            return false;
        }
    }
    if (request.picture.len == 0) {
        try out.writeAll("zigame: colorblind takes a picture in the project (`zigame colorblind . .zigame/screenshots/shot.png see=deutan`)\n");
        return false;
    }
    if (request.seen_by == null and (request.helped or request.out.len != 0)) {
        try out.writeAll("zigame: helped and out= are about the picture as somebody sees it: say whose eyes with see=\n");
        return false;
    }
    return true;
}

fn writeText(out: *Writer, picture: []const u8, answer: *const api.ColorblindReport) Writer.Error!void {
    try out.print("{s}: {d} x {d}, {d} colour(s)\n", .{ picture, answer.width, answer.height, answer.colors });
    if (answer.alike.len == 0) try out.writeAll("no two of them look alike to anybody\n");
    var eyes: ?api.ColorEyes = null;
    for (answer.alike) |*pair| {
        if (eyes != pair.kind) try out.print("alike to somebody who sees less {s} ({t}):\n", .{ switch (pair.kind) {
            .protan => "red",
            .deutan => "green",
            .tritan => "blue",
        }, pair.kind });
        eyes = pair.kind;
        try out.writeAll("  ");
        try writeArea(out, answer, &pair.first);
        try out.writeAll(" and ");
        try writeArea(out, answer, &pair.second);
        try out.print(": {d:.0} apart, {d:.0} to them, {d:.0} with their option on\n", .{ pair.others, pair.theirs, pair.helped });
    }
    if (answer.written.len != 0) try out.print("as they see it: {s}\n", .{answer.written});
}

fn writeArea(out: *Writer, answer: *const api.ColorblindReport, area: *const api.ColorArea) Writer.Error!void {
    try out.print("#{x:0>2}{x:0>2}{x:0>2} ({d:.1} %, around {d},{d})", .{
        area.color[0],                               area.color[1],
        area.color[2],                               area.share * 100,
        color_tools.pixel(area.at[0], answer.width), color_tools.pixel(area.at[1], answer.height),
    });
}

test {
    _ = @import("color_commands_tests.zig");
}
