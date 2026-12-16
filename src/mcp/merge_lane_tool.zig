//! MCP handler for `merge_lane` (docs/HISTORY.md → "Merging"): one
//! `ops.mergeLane` call. The lane is `name`: `lane` is every tool's routing
//! argument (`lane_route.zig`), and `merge_lane` is answered by the main copy.
const std = @import("std");
const api = @import("../ops/api.zig");
const merge_lane_text = @import("../ops/merge_lane_text.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;

/// `merge_lane`: the merge made, or the plan, or the conflicts to choose.
pub fn mergeLane(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.MergeLaneRequest = .{
        .name = try args.requiredString("name"),
        .plan = (try args.optionalBool("plan")) orelse false,
        .take = try sideArg(args, "take", try args.optionalString("take")),
        .choices = try choicesArg(ctx, args),
        .files = (try args.optionalStringArray("files")) orelse &.{},
        .entities = (try args.optionalStringArray("entities")) orelse &.{},
    };
    const answer = ctx.ops.mergeLane(ctx.arena, request) catch |err| return tool_args.writeOpsError(out, err);
    defer answer.deinit();
    const text = try merge_lane_text.answerText(ctx.arena, &answer, .mcp);
    if (answer.refused.len > 0) return tool_args.writeErrorText(out, text);
    return tool_args.writeTextResult(out, text);
}

fn sideArg(args: Args, key: []const u8, value: ?[]const u8) CallError!?api.MergeSide {
    const word = value orelse return null;
    return std.meta.stringToEnum(api.MergeSide, word) orelse args.fail("argument \"{s}\" must be \"lane\" or \"main\"", .{key});
}

/// `choices`: {"<item>": "lane"|"main"}.
fn choicesArg(ctx: Context, args: Args) CallError![]const api.MergeChoice {
    const value = args.get("choices") orelse return &.{};
    const object = switch (value) {
        .object => |object| object,
        .null => return &.{},
        else => return args.fail("argument \"choices\" must be an object of item -> \"lane\" or \"main\"", .{}),
    };
    const list = try ctx.arena.alloc(api.MergeChoice, object.count());
    var entries = object.iterator();
    var index: usize = 0;
    while (entries.next()) |entry| : (index += 1) {
        const side = switch (entry.value_ptr.*) {
            .string => |word| std.meta.stringToEnum(api.MergeSide, word),
            else => null,
        } orelse return args.fail("choice \"{s}\" must be \"lane\" or \"main\"", .{entry.key_ptr.*});
        list[index] = .{ .item = entry.key_ptr.*, .take = side };
    }
    return list;
}
