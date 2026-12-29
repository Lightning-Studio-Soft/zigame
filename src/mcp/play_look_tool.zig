//! The `play_look` tool (docs/TESTING.md → "Play and look in one call"): a list of moments,
//! each some input, frames and a look, through the one op (`ops/play_look_ops.zig`) in one call.
//! The answer is the report's few lines, then every picture as an image with a caption, so
//! the agent looks at all of them at once and writes one call where it wrote a `step` and a
//! `screenshot` for each.
const std = @import("std");
const api = @import("../ops/api.zig");
const report = @import("../ops/play_look_report.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");
const playtest_tools = @import("playtest_tools.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;

/// The `play_look` tool.
pub fn playLook(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.PlayLookRequest = .{ .moments = &.{}, .out = "" };
    const list = args.get("moments") orelse return args.fail("missing \"moments\": a list like [{{\"input\":[\"up:hold\"],\"frames\":90}},{{\"frames\":25}}]", .{});
    if (list != .array) return args.fail("argument \"moments\" must be a list of objects", .{});
    const moments = try ctx.arena.alloc(api.PlayMoment, list.array.items.len);
    for (list.array.items, moments, 1..) |item, *moment, number| moment.* = try readMoment(args, item, number);

    // `<time in milliseconds>` as a screenshot's own default name, so two calls never share one.
    const default_path = try playtest_tools.defaultScreenshotPath(ctx);
    const request: api.PlayLookRequest = .{
        .moments = moments,
        .from = try readEnum(args, "from", api.PlayLookFrom, "start or here") orelse defaults.from,
        .end = try readEnum(args, "end", api.PlayState, "stopped, paused or playing"),
        .width = try args.optionalU32("width", defaults.width),
        .height = try args.optionalU32("height", defaults.height),
        .sheet = (try args.optionalBool("sheet")) orelse defaults.sheet,
        .out = default_path[0 .. default_path.len - ".png".len],
    };
    const result = ctx.ops.playLook(ctx.arena, request) catch |err| return tool_args.writeOpsError(out, err);
    defer result.deinit();

    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    report.writeText(&text.writer, &result, answer_budget.rows_chars) catch return error.OutOfMemory;
    // Nothing ran: an error, in words. A drive that failed half way is an answer: a client
    // may not be given pictures in an error, and they show what went wrong.
    if (result.rows.len == 0) return tool_args.writeErrorText(out, text.written());

    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try tool_args.writeTextBlock(out, text.written());
    for (result.rows, 1..) |row, number| {
        for (row.pictures) |picture| {
            if (picture.path.len == 0) continue;
            const caption = try std.fmt.allocPrint(ctx.arena, "{d}{s}{s}, frame {d}, {s}: {s}", .{
                number, if (row.name.len > 0) " " else "", row.name, row.frame, picture.camera, picture.path,
            });
            try writePicture(ctx, out, caption, picture.path);
        }
    }
    if (result.sheet.len > 0) {
        const caption = try std.fmt.allocPrint(ctx.arena, "Every picture in order, {d} to a row, each labelled with its moment and frame: {s}", .{ result.sheet_columns, result.sheet });
        try writePicture(ctx, out, caption, result.sheet);
    }
    if (result.lacks_light) try tool_args.writeTextBlock(out, api.late_light);
    try out.endArray();
    try out.endObject();
}

/// A caption, then the picture under it. A file that cannot be read back leaves its
/// caption, which names it.
fn writePicture(ctx: Context, out: *Stringify, caption: []const u8, path: []const u8) CallError!void {
    try tool_args.writeTextBlock(out, caption);
    const png = tools.readProjectFile(ctx, path) catch return;
    try tool_args.writeImageBlock(ctx.arena, out, png);
}

/// One item of `moments`. Its own keys only: a misspelt one would play something else.
fn readMoment(args: Args, item: std.json.Value, number: usize) CallError!api.PlayMoment {
    // The command line's words: what `/play_look` sends.
    if (item == .string) {
        var bad: []const u8 = "";
        return api.parseMoment(args.arena, item.string, &bad) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadMoment => args.fail("moment {d}: \"{s}\" is not a number of frames, an input (jump, jump:20, up:hold, key:F9), until=, look=, read=, name= or perf", .{ number, bad }),
        };
    }
    if (item != .object) return args.fail("moment {d} must be an object like {{\"input\":[\"up:hold\"],\"frames\":90}}", .{number});
    for (item.object.keys()) |key| {
        for ([_][]const u8{ "input", "frames", "until", "look", "read", "perf", "name" }) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else return args.fail("moment {d} has no \"{s}\": it takes input, frames, until, look, read, perf and name", .{ number, key });
    }
    const fields = Args{ .arena = args.arena, .map = item.object, .problem = args.problem };
    var moment: api.PlayMoment = .{
        .name = (try fields.optionalString("name")) orelse "",
        .input = try readInput(args, fields, number),
        .frames = if (fields.get("frames") != null) try fields.optionalU32("frames", 1) else null,
        .until = (try fields.optionalString("until")) orelse "",
        .read = try readWords(fields, "read") orelse &.{},
        .perf = (try fields.optionalBool("perf")) orelse false,
    };
    if (try readWords(fields, "look")) |cameras| moment.look = cameras;
    return moment;
}

/// A list of strings, or one string as a list of one.
fn readWords(fields: Args, key: []const u8) CallError!?[]const []const u8 {
    const value = fields.get(key) orelse return null;
    if (value == .string) return try fields.arena.dupe([]const u8, &.{value.string});
    return fields.optionalStringArray(key);
}

/// `input`: words (`up:hold`) and `inject_input`'s own objects, or one of either.
fn readInput(args: Args, fields: Args, number: usize) CallError![]const api.InjectInputRequest {
    const value = fields.get("input") orelse return &.{};
    const items: []const std.json.Value = switch (value) {
        .array => |array| array.items,
        .null => return &.{},
        else => try args.arena.dupe(std.json.Value, &.{value}),
    };
    const inputs = try args.arena.alloc(api.InjectInputRequest, items.len);
    for (items, inputs) |item, *input| input.* = switch (item) {
        .string => |word| api.parseInputWord(word) orelse
            return args.fail("moment {d}: \"{s}\" is not an input: write \"jump\", \"jump:20\" (frames), \"up:hold\", \"up:release\" or \"key:F9\", or an inject_input object", .{ number, word }),
        .object => |object| try playtest_tools.readInjection(.{ .arena = args.arena, .map = object, .problem = args.problem }),
        else => return args.fail("moment {d}: input takes words like \"up:hold\" and inject_input objects", .{number}),
    };
    return inputs;
}

fn readEnum(args: Args, key: []const u8, comptime T: type, comptime names: []const u8) CallError!?T {
    const word = (try args.optionalString(key)) orelse return null;
    return std.meta.stringToEnum(T, word) orelse args.fail("argument \"{s}\" must be " ++ names, .{key});
}

test {
    _ = @import("play_look_tool_tests.zig");
}
