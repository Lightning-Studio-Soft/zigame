//! The agent's four tools for time lines (docs/STORY.md → "From the command line and
//! the agent"): `get_timeline`, `set_timeline`, `timeline_strip` and `play_timeline`.
//! Each is one `ops` call, and its answer is that op's own words, with the picture of
//! a strip beside them.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Stringify = std.json.Stringify;
const Value = std.json.Value;
const Args = tool_args.Args;
const Context = tools.Context;
const CallError = tools.CallError;

pub fn getTimeline(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const answer = ctx.ops.getTimeline(ctx.arena, .{
        .name = (try args.optionalString("name")) orelse "",
        .at = try optionalSeconds(args, "at"),
        .list = (try args.optionalString("list")) orelse "",
        .from = try args.optionalU32("from", 0),
        .detail = (try args.optionalBool("detail")) orelse false,
        .fields = (try args.optionalString("fields")) orelse "",
    }) catch |err| return tool_args.writeOpsError(out, err);
    return write(ctx, out, answer, "Nothing to read: ");
}

pub fn setTimeline(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const answer = ctx.ops.setTimeline(ctx.arena, .{
        .name = try args.requiredString("name"),
        .shots = try shotsOf(args),
        .edits = try editsOf(args),
    }) catch |err| return tool_args.writeOpsError(out, err);
    return write(ctx, out, answer, "Nothing was changed: ");
}

pub fn timelineStrip(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const usual: api.TimelineStripRequest = .{ .name = "" };
    const answer = ctx.ops.timelineStrip(ctx.arena, .{
        .name = try args.requiredString("name"),
        .at = try momentsOf(args),
        .count = try args.optionalU32("count", 0),
        .width = try args.optionalU32("width", usual.width),
        .height = try args.optionalU32("height", usual.height),
        .out = (try args.optionalString("out")) orelse "",
        .pictures = (try args.optionalBool("pictures")) orelse true,
    }) catch |err| return tool_args.writeOpsError(out, err);
    return write(ctx, out, answer, "No strip: ");
}

pub fn playTimeline(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const word = (try args.optionalString("action")) orelse "play";
    const action = std.meta.stringToEnum(api.PlayTimelineRequest.Action, word) orelse
        return args.fail("argument \"action\" is play, pause, resume, skip, stop or seek, not \"{s}\"", .{word});
    const answer = ctx.ops.playTimeline(ctx.arena, .{
        .name = try args.requiredString("name"),
        .action = action,
        .at = try optionalSeconds(args, "at"),
        .speed = try optionalSeconds(args, "speed"),
    }) catch |err| return tool_args.writeOpsError(out, err);
    return write(ctx, out, answer, "");
}

/// The op's words, and its picture when it made one.
fn write(ctx: Context, out: *Stringify, answer: api.TimelineAnswer, comptime lead: []const u8) CallError!void {
    defer answer.deinit();
    if (answer.refused.len > 0) return tool_args.writeErrorText(out, try std.fmt.allocPrint(ctx.arena, lead ++ "{s}", .{answer.refused}));
    if (answer.picture.len == 0) return tool_args.writeTextResult(out, answer.text);
    const words = try std.fmt.allocPrint(ctx.arena, "{s}\n{s} ({d}x{d})", .{ answer.text, answer.picture, answer.width, answer.height });
    // The words are worth having without it.
    const png = tools.readProjectFile(ctx, answer.picture) catch return tool_args.writeTextResult(out, words);
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try tool_args.writeTextBlock(out, words);
    const encoder = std.base64.standard.Encoder;
    try out.beginObject();
    try out.objectField("type");
    try out.write("image");
    try out.objectField("data");
    try out.write(encoder.encode(try ctx.arena.alloc(u8, encoder.calcSize(png.len)), png));
    try out.objectField("mimeType");
    try out.write("image/png");
    try out.endObject();
    try out.endArray();
    try out.endObject();
}

fn secondsOf(value: Value) ?f64 {
    return switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => null,
    };
}

fn optionalSeconds(args: Args, comptime key: []const u8) CallError!?f64 {
    const value = args.get(key) orelse return null;
    if (value == .null) return null;
    return secondsOf(value) orelse args.fail("argument \"" ++ key ++ "\" must be a number", .{});
}

/// One moment, or a list of them.
fn momentsOf(args: Args) CallError![]const f64 {
    const value = args.get("at") orelse return &.{};
    if (value == .null) return &.{};
    const items: []const Value = if (value == .array) value.array.items else &.{value};
    const moments = try args.arena.alloc(f64, items.len);
    for (moments, items) |*moment, item| {
        moment.* = secondsOf(item) orelse return args.fail("argument \"at\" must be a list of seconds ([1, 2.5])", .{});
    }
    return moments;
}

/// The shots in words: one text, or a list of them.
fn shotsOf(args: Args) CallError![]const u8 {
    const value = args.get("shots") orelse return "";
    switch (value) {
        .null => return "",
        .string => |text| return text,
        .array => |items| {
            var lines: std.ArrayList(u8) = .empty;
            for (items.items) |item| {
                if (item != .string) break;
                try lines.appendSlice(args.arena, item.string);
                try lines.append(args.arena, '\n');
            } else return lines.items;
        },
        else => {},
    }
    return args.fail("argument \"shots\" is words, one shot a line", .{});
}

fn editsOf(args: Args) CallError![]const api.TimelineEdit {
    const value = args.get("edits") orelse return &.{};
    if (value == .null) return &.{};
    if (value != .array) return args.fail("argument \"edits\" must be a list of {{\"op\", \"path\", \"value\"}}", .{});
    const edits = try args.arena.alloc(api.TimelineEdit, value.array.items.len);
    for (edits, value.array.items, 0..) |*edit, item, index| {
        const row = if (item == .object) item.object else return args.fail("edits[{d}] must be an object with a path", .{index});
        const path = row.get("path") orelse .null;
        if (path != .string) return args.fail("edits[{d}] needs a path (keys[3].at)", .{index});
        const op = row.get("op") orelse Value{ .string = "set" };
        if (op != .string) return args.fail("edits[{d}].op is set, add or remove", .{index});
        edit.* = .{
            .op = std.meta.stringToEnum(api.TimelineEdit.Op, op.string) orelse return args.fail("edits[{d}].op is set, add or remove, not \"{s}\"", .{ index, op.string }),
            .path = path.string,
            .value = row.get("value") orelse .null,
        };
        if (edit.op != .remove and !row.contains("value")) return args.fail("edits[{d}] needs a value (null takes a setting off)", .{index});
    }
    return edits;
}

test {
    _ = @import("timeline_tools_tests.zig");
}
