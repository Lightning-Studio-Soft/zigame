//! The `check_colorblind` tool: which colours of a picture look alike to somebody
//! (docs/CONTROLS.md → "Colours").
const std = @import("std");
const api = @import("../ops/api.zig");
const color_tools = @This();
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Args = tool_args.Args;
const CallError = tools.CallError;
const Context = tools.Context;
const Stringify = std.json.Stringify;

/// `check_colorblind`.
pub fn checkColorblind(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.ColorblindRequest = .{
        .picture = try args.requiredString("picture"),
        .seen_by = if (try args.optionalString("seen_by")) |word| std.meta.stringToEnum(api.ColorEyes, word) orelse
            return args.fail("argument \"seen_by\" must be protan, deutan or tritan", .{}) else null,
        .helped = (try args.optionalBool("helped")) orelse false,
        .out = (try args.optionalString("out")) orelse "",
    };
    const answer = ctx.ops.checkColorblind(ctx.arena, request) catch |err| return tool_args.writeOpsError(out, err);
    if (answer.refused.len != 0) return tool_args.writeErrorText(out, answer.refused);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try color_tools.write(&json, &answer);
    try tool_args.writeTextResult(out, document.written());
}

/// The answer as the tool and `zigame colorblind --json` give it.
pub fn write(json: *Stringify, answer: *const api.ColorblindReport) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("size");
    try json.write([2]u32{ answer.width, answer.height });
    try json.objectField("colors");
    try json.write(answer.colors);
    try json.objectField("alike");
    try json.beginArray();
    for (answer.alike) |*pair| {
        try json.beginObject();
        try json.objectField("to");
        try json.write(@tagName(pair.kind));
        inline for (.{ "first", "second" }) |which| {
            const area: *const api.ColorArea = &@field(pair, which);
            try json.objectField(which);
            try json.beginObject();
            try json.objectField("color");
            try json.print("\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ area.color[0], area.color[1], area.color[2] });
            try json.objectField("percent");
            try json.print("{d:.1}", .{area.share * 100});
            try json.objectField("around");
            try json.write([2]u32{ pixel(area.at[0], answer.width), pixel(area.at[1], answer.height) });
            try json.endObject();
        }
        inline for (.{ .{ "apart", pair.others }, .{ "apart_to_them", pair.theirs }, .{ "apart_with_their_option", pair.helped } }) |row| {
            try json.objectField(row[0]);
            try json.print("{d:.0}", .{row[1]});
        }
        try json.endObject();
    }
    try json.endArray();
    if (answer.written.len != 0) {
        try json.objectField("picture");
        try json.write(answer.written);
    }
    try json.endObject();
}

/// Where the middle of a colour is, in the picture's own pixels.
pub fn pixel(share: f32, size: u32) u32 {
    return @min(@as(u32, @intFromFloat(std.math.clamp(share, 0, 1) * @as(f32, @floatFromInt(size)))), size -| 1);
}

test {
    _ = @import("color_tools_tests.zig");
}
