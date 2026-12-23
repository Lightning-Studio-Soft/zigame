//! The `player_settings` tool: a player's own controls and options
//! (docs/CONTROLS.md → "The player's own settings").
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Args = tool_args.Args;
const CallError = tools.CallError;
const Context = tools.Context;
const Stringify = std.json.Stringify;

/// `player_settings`: look, or change one thing and answer that one.
pub fn playerSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var request: api.PlayerSettingsRequest = .{};
    const player = try args.optionalU32("player", 1);
    const slot = try args.optionalU32("slot", 1);
    if (player < 1 or player > 8) return args.fail("argument \"player\" is 1 to 8", .{});
    if (slot < 1 or slot > 2) return args.fail("argument \"slot\" is 1 (what prompts show) or 2", .{});
    request.player = @intCast(player);
    request.slot = @intCast(slot);
    request.option = (try args.optionalString("option")) orelse "";
    request.value = try valueText(ctx, args);
    request.control = (try args.optionalString("control")) orelse "";
    request.input = try args.optionalString("input");
    request.reset = try word(api.PlayerSettingsReset, args, "reset", "controls, options or all");
    request.device = try word(api.ControlDevice, args, "device", "keyboard or pad");
    request.way = try word(api.ControlWay, args, "way", "swap, take or both");
    request.once = try args.optionalBool("once");
    if ((request.input != null or request.once != null) and request.control.len == 0) return args.fail("say which control: its name on the page (Jump) or an action (jump)", .{});
    const settings = ctx.ops.playerSettings(ctx.arena, request) catch |err| return tool_args.writeOpsError(out, err);
    if (settings.refused.len != 0) return tool_args.writeErrorText(out, settings.refused);
    const detail = (try args.optionalBool("detail")) orelse false;
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try write(&json, ctx.arena, &settings, &request, detail);
    try tool_args.writeTextResult(out, document.written());
}

/// An enum's word, or what it may be.
fn word(comptime Choice: type, args: Args, name: []const u8, comptime choices: []const u8) CallError!?Choice {
    const text = (try args.optionalString(name)) orelse return null;
    return std.meta.stringToEnum(Choice, text) orelse args.fail("argument \"{s}\" must be " ++ choices, .{name});
}

/// `value` as text, whichever way it was written: "deutan", 1.5, true.
fn valueText(ctx: Context, args: Args) CallError!?[]const u8 {
    return switch (args.get("value") orelse return null) {
        .string => |text| text,
        .bool => |on| if (on) "on" else "off",
        .integer => |whole| std.fmt.allocPrint(ctx.arena, "{d}", .{whole}) catch error.OutOfMemory,
        .float => |number| std.fmt.allocPrint(ctx.arena, "{d}", .{number}) catch error.OutOfMemory,
        else => args.fail("argument \"value\" is a word, a number, true or false", .{}),
    };
}

/// The answer: the row or the option a call was about; for a look, every
/// control in a line of its own and only the options that are changed, with
/// the rest by name (`detail` has them whole).
fn write(json: *Stringify, arena: std.mem.Allocator, settings: *const api.PlayerSettings, request: *const api.PlayerSettingsRequest, detail: bool) CallError!void {
    try json.beginObject();
    try json.objectField("player");
    try json.write(settings.player);
    try json.objectField("kept");
    if (settings.not_kept.len != 0)
        try json.print("\"in this run only: {s}\"", .{settings.not_kept})
    else
        try json.write(if (settings.kept.len == 0) "in this run only: the person's own settings are untouched" else settings.kept);
    if (settings.now.len != 0) {
        try json.objectField("now");
        try json.write(settings.now);
    }
    if (request.control.len != 0 or request.option.len != 0) {
        for (settings.controls) |*row| {
            if (!isRow(row, request.control)) continue;
            try json.objectField("control");
            try json.write(row.*);
        }
        for (settings.options) |*option| {
            if (!std.ascii.eqlIgnoreCase(option.name, request.option)) continue;
            try json.objectField("option");
            try json.write(option.*);
        }
        return json.endObject();
    }
    if (detail) {
        try json.objectField("controls");
        try json.write(settings.controls);
        try json.objectField("options");
        try json.write(settings.options);
        return json.endObject();
    }
    try json.objectField("controls");
    try json.beginArray();
    for (settings.controls) |*row| {
        var line: std.Io.Writer.Allocating = .init(arena);
        const writer = &line.writer;
        try writer.print("{s}: ", .{row.name});
        try writeList(writer, row.keyboard);
        try writer.writeAll(" / ");
        try writeList(writer, row.pad);
        if (row.one_hand.len != 0) {
            try writer.writeAll(" (one hand: ");
            try writeList(writer, row.one_hand);
            try writer.writeByte(')');
        }
        if (row.changed) try writer.writeAll(" (changed)");
        if (row.once) try writer.writeAll(" (pressed once)");
        if (row.clash.len != 0) try writer.print(" (clash: {s})", .{row.clash});
        try json.write(line.written());
    }
    try json.endArray();
    try json.objectField("changed_options");
    try json.beginObject();
    for (settings.options) |*option| {
        if (!option.changed) continue;
        try json.objectField(option.name);
        try json.write(option.value);
    }
    try json.endObject();
    try json.objectField("options");
    try json.beginArray();
    for (settings.options) |*option| try json.write(option.name);
    try json.endArray();
    return json.endObject();
}

fn isRow(row: *const api.ControlRow, control: []const u8) bool {
    if (control.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(row.name, control)) return true;
    for (row.actions) |action| if (std.ascii.eqlIgnoreCase(action, control)) return true;
    return false;
}

fn writeList(writer: *std.Io.Writer, list: []const []const u8) std.Io.Writer.Error!void {
    if (list.len == 0) try writer.writeAll("nothing");
    for (list, 0..) |name, index| try writer.print("{s}{s}", .{ if (index == 0) "" else ", ", name });
}

test {
    _ = @import("player_tools_tests.zig");
}
