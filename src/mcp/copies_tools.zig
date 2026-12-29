//! The MCP tools for the copies of a `ModelScatter` (docs/RENDERING.md → "Many copies of a model"): `list_copies` and
//! `edit_copies`, both the one op `copies`. `writeCopies` is their answer, and `zigame copies --json`'s.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;

/// Rows of an answer nobody asked for more of.
const usual_rows = 20;

/// `list_copies`: how many there are, and where the first of them stand.
pub fn listCopies(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const at = try args.optionalVec3("at");
    if (at == null and args.get("radius") != null) return args.fail("\"radius\" needs \"at\", the middle it is measured from", .{});
    return answer(ctx, out, .{
        .entity = try args.requiredEntity("entity"),
        .most_listed = try args.optionalU32("limit", usual_rows),
        .around = if (at) |center| .{ .center = center, .radius = try args.optionalF32("radius", std.math.inf(f32)) } else null,
    });
}

/// `edit_copies`: put some in, or take some out.
pub fn editCopies(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const Change = enum { place, remove };
    const word = try args.requiredString("op");
    const change = std.meta.stringToEnum(Change, word) orelse return args.fail("argument \"op\" must be place or remove", .{});
    const at = try args.optionalVec3("at");
    var request: api.CopiesRequest = .{ .entity = try args.requiredEntity("entity") };
    switch (change) {
        .remove => {
            const center = at orelse return args.fail("remove needs \"at\": the point the copy stands at", .{});
            request.nearest_only = args.get("radius") == null;
            request.remove = .{ .center = center, .radius = try args.optionalF32("radius", api.CopiesRequest.reach) };
        },
        .place => {
            request.standing = (try args.optionalBool("standing")) orelse false;
            request.place = if (args.get("copies")) |given|
                try rows(ctx, args, given)
            else blk: {
                const one = try ctx.arena.alloc(api.Copy, 1);
                one[0] = .{ .position = at orelse return args.fail("place needs \"at\", or \"copies\" for many", .{}) };
                one[0].rotation[1] = try args.optionalF32("turn", 0);
                one[0].scale = @splat(try args.optionalF32("scale", 1));
                break :blk one;
            };
        },
    }
    return answer(ctx, out, request);
}

/// `copies`: objects with a `position`, and a `rotation` and a `scale` where they have one.
fn rows(ctx: Context, args: Args, given: std.json.Value) CallError![]const api.Copy {
    if (given != .array) return args.fail("\"copies\" must be an array of {{\"position\", \"rotation\", \"scale\"}}", .{});
    const made = try ctx.arena.alloc(api.Copy, given.array.items.len);
    for (made, given.array.items, 0..) |*copy, item, index| {
        if (item != .object) return args.fail("copies[{d}] must be an object with a position", .{index});
        for (item.object.keys()) |key| for ([_][]const u8{ "position", "rotation", "scale" }) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else return args.fail("copies[{d}] has a \"{s}\": it takes position, rotation (degrees) and scale", .{ index, key });
        const own: Args = .{ .arena = args.arena, .map = item.object, .problem = args.problem };
        copy.* = .{ .position = (try own.optionalVec3("position")) orelse return args.fail("copies[{d}] has no position", .{index}) };
        if (try own.optionalVec3("rotation")) |degrees| copy.rotation = degrees;
        if (try own.optionalVec3("scale")) |scale| copy.scale = scale;
    }
    return made;
}

fn answer(ctx: Context, out: *Stringify, request: api.CopiesRequest) CallError!void {
    const result = ctx.ops.copies(ctx.arena, request) catch |err| return tool_args.writeOpsError(out, err);
    if (result.refused.len > 0) return tool_args.writeErrorText(out, result.refused);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeCopies(&json, &result);
    return tool_args.writeTextResult(out, document.written());
}

/// The answer as JSON. What does not apply is left out.
pub fn writeCopies(json: *Stringify, result: *const api.Copies) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("file");
    try json.write(result.file);
    try json.objectField("total");
    try json.write(result.total);
    for ([_]struct { []const u8, u32 }{ .{ "placed", result.placed }, .{ "removed", result.removed } }) |count| if (count[1] > 0) {
        try json.objectField(count[0]);
        try json.write(count[1]);
    };
    if (result.rows.len > 0 or result.found > 0) {
        if (result.found != result.total) {
            try json.objectField("within");
            try json.write(result.found);
        }
        try json.objectField("copies");
        try json.beginArray();
        for (result.rows) |*copy| {
            try json.beginObject();
            try json.objectField("index");
            try json.write(copy.index);
            try field(json, "position", copy.position);
            if (!std.mem.eql(f32, &copy.rotation, &.{ 0, 0, 0 })) try field(json, "rotation", copy.rotation);
            if (!std.mem.eql(f32, &copy.scale, &.{ 1, 1, 1 })) try field(json, "scale", copy.scale);
            try json.endObject();
        }
        try json.endArray();
        if (result.found > result.rows.len) {
            try json.objectField("not_listed");
            try json.write(result.found - result.rows.len);
        }
    }
    try json.endObject();
}

/// Three numbers, a millimetre being as fine as anybody reads them.
fn field(json: *Stringify, name: []const u8, value: [3]f32) Stringify.Error!void {
    try json.objectField(name);
    try json.beginArray();
    for (value) |number| {
        const whole = @round(number * 1000) / 1000;
        try json.print("{d}", .{if (whole == 0) 0 else whole});
    }
    try json.endArray();
}

test {
    _ = @import("copies_tools_tests.zig");
}
