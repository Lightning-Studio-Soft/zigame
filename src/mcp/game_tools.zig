//! The MCP tools for a game's own state: sounds and buses, game variables and spawners, screens and
//! their layout, strings, the input map, saves, progress and levels: the handlers `tools.call`
//! dispatches to (`callTool`'s switch), each one op through `ctx.ops` and its answer as the tool
//! result's text. Split out of `tools.zig`, which re-exports the public writers other doors share.
const std = @import("std");
const answer_budget = @import("answer_budget.zig");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const action_extras = @import("../runtime/action_extras.zig");
const pad_light = @import("../runtime/pad_light.zig");
const pad_settings = @import("../runtime/pad_settings.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeRefusal = tool_args.writeRefusal;
const writeSentence = tool_args.writeSentence;

/// `play_sound`: one fire-and-forget clip. The result says what was started
/// (and where, when it is spatial) — whether anyone can hear it depends on the
/// host's audio mode, which the editor owns and CI never turns on.
pub fn playSound(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.PlaySoundRequest = .{ .clip = "" };
    const request: api.PlaySoundRequest = .{
        .clip = try args.requiredString("clip"),
        .volume = try args.optionalF32("volume", defaults.volume),
        .pitch = try args.optionalF32("pitch", defaults.pitch),
        .bus = (try args.optionalString("bus")) orelse defaults.bus,
        .position = try args.optionalVec3("position"),
    };
    ctx.ops.playSound(request) catch |err| return writeOpsError(out, err);
    if (request.position) |at| {
        return writeSentence(ctx, out, "Playing \"{s}\" on the {s} bus (volume {d}, pitch {d}) at {d} {d} {d}.", .{
            request.clip, request.bus, request.volume, request.pitch, at[0], at[1], at[2],
        });
    }
    try writeSentence(ctx, out, "Playing \"{s}\" on the {s} bus (volume {d}, pitch {d}).", .{
        request.clip, request.bus, request.volume, request.pitch,
    });
}

/// `play_cue`: a cue in the running game. The reply says what was started and
/// what of it could not be shown (docs/NETWORKING.md → "Cues").
pub fn playCue(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.PlayCueRequest = .{ .name = "" };
    const seed = try args.optionalU64("seed");
    if (seed != null and seed.? > std.math.maxInt(u32)) return args.fail("argument \"seed\" is 0 to {d}", .{std.math.maxInt(u32)});
    const request: api.PlayCueRequest = .{
        .name = try args.requiredString("name"),
        .entity = try args.optionalEntity("entity"),
        .at = try args.optionalVec3("at"),
        .normal = try args.optionalVec3("normal"),
        .seed = if (seed) |value| @intCast(value) else null,
        .scale = try args.optionalF32("scale", defaults.scale),
    };
    const text = ctx.ops.playCue(ctx.arena, request) catch |err| return writeRefusal(ctx, out, "play_cue", err);
    try writeTextResult(out, text);
}

/// `set_variable`: write one of the game's numbers. The reply says what it is
/// now, because the next thing the agent does is usually read it back.
pub fn setVariable(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    var request = api.SetVariableRequest{ .name = name };
    if (args.get("number")) |value| switch (value) {
        .float => |number| request.number = number,
        .integer => |number| request.number = @floatFromInt(number),
        .null => {},
        else => return args.fail("argument \"number\" must be a number", .{}),
    };
    request.text = try args.optionalString("text");
    request.flag = try args.optionalBool("flag");
    request.add = (try args.optionalBool("add")) orelse false;
    request.declare = (try args.optionalBool("declare")) orelse false;
    if (request.number == null and request.text == null and request.flag == null) request.number = 0;
    ctx.ops.setVariable(request) catch |err| return writeOpsError(out, err);
    // The arena is the request's: nothing here has to be freed by hand.
    const rows = ctx.ops.getVariables(ctx.arena) catch |err| return writeOpsError(out, err);
    for (rows) |row| {
        if (!std.mem.eql(u8, row.name, name)) continue;
        if (std.mem.eql(u8, row.kind, "text")) {
            return writeSentence(ctx, out, "{s} is now \"{s}\".", .{ row.name, row.text });
        }
        if (std.mem.eql(u8, row.kind, "flag")) {
            return writeSentence(ctx, out, "{s} is now {s}.", .{ row.name, if (row.flag) "true" else "false" });
        }
        return writeSentence(ctx, out, "{s} is now {d}.", .{ row.name, row.number });
    }
    try writeSentence(ctx, out, "{s} was written.", .{name});
}

/// `spawn_now`: make a `Spawner` produce one copy of its prefab right now.
pub fn spawnNow(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const made = ctx.ops.spawnNow(entity) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Spawner {d} made entity {d}.", .{ entity, made });
}

/// `unpack_spawner`: a Spawner's burst made as ordinary, saved entities.
pub fn unpackSpawner(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const unpacked = ctx.ops.unpackSpawner(entity) catch |err| return writeOpsError(out, err);
    if (unpacked.refused.len > 0) return writeSentence(ctx, out, "Nothing was unpacked: {s}.", .{unpacked.refused});
    try writeSentence(ctx, out, "Spawner {d} made {d} ordinary entities, {d} onward; its burst is 0 now. Save the scene to keep them.", .{ entity, unpacked.copies, unpacked.first });
}

/// `set_bus_volume`: the player's mixer slider, for the agent.
pub fn setBusVolume(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const bus = try args.requiredString("bus");
    const volume = try args.optionalF32("volume", 1);
    ctx.ops.setBusVolume(.{ .bus = bus, .volume = volume }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Bus {s} is at {d}.", .{ bus, volume });
}

/// `get_buses`: every strip and where its slider is.
// ─── Screens, the theme and the strings table (docs/UI.md) ─────────────────

/// The `show_screen` tool.
pub fn showScreen(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const toggle = (try args.optionalBool("toggle")) orelse false;
    ctx.ops.showScreen(.{ .name = name, .toggle = toggle }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Screen \"{s}\" is up.", .{name});
}

/// The `hide_screen` tool.
pub fn hideScreen(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = (try args.optionalString("name")) orelse "";
    ctx.ops.hideScreen(.{ .name = name }) catch |err| return writeOpsError(out, err);
    if (name.len == 0) return writeSentence(ctx, out, "The front screen is down.", .{});
    try writeSentence(ctx, out, "Screen \"{s}\" is down.", .{name});
}

/// The `get_screens` tool.
pub fn getScreens(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.getScreens(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginArray() catch return error.OutOfMemory;
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("name") catch return error.OutOfMemory;
        json.write(row.name) catch return error.OutOfMemory;
        json.objectField("path") catch return error.OutOfMemory;
        json.write(row.path) catch return error.OutOfMemory;
        json.objectField("shown") catch return error.OutOfMemory;
        json.write(row.shown) catch return error.OutOfMemory;
        json.objectField("show_on_start") catch return error.OutOfMemory;
        json.write(row.show_on_start) catch return error.OutOfMemory;
        json.objectField("pauses_world") catch return error.OutOfMemory;
        json.write(row.pauses_world) catch return error.OutOfMemory;
        json.objectField("captures_input") catch return error.OutOfMemory;
        json.write(row.captures_input) catch return error.OutOfMemory;
        json.objectField("layer") catch return error.OutOfMemory;
        json.write(row.layer) catch return error.OutOfMemory;
        if (row.focus.len != 0) {
            json.objectField("focus") catch return error.OutOfMemory;
            json.write(row.focus) catch return error.OutOfMemory;
        }
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `screen_layout` tool.
pub fn screenLayout(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const screen = (try args.optionalString("screen")) orelse "";
    const width = try args.optionalU32("width", 1280);
    const height = try args.optionalU32("height", 720);
    const laid = ctx.ops.screenLayout(ctx.arena, .{
        .screen = screen,
        .width = width,
        .height = height,
        .detail = (try args.optionalBool("detail")) orelse false,
        .language = (try args.optionalString("language")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("screen") catch return error.OutOfMemory;
    json.write(laid.screen) catch return error.OutOfMemory;
    json.objectField("width") catch return error.OutOfMemory;
    json.write(laid.width) catch return error.OutOfMemory;
    json.objectField("height") catch return error.OutOfMemory;
    json.write(laid.height) catch return error.OutOfMemory;
    json.objectField("widgets") catch return error.OutOfMemory;
    json.beginArray() catch return error.OutOfMemory;
    for (laid.widgets) |widget| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("entity") catch return error.OutOfMemory;
        json.write(widget.entity) catch return error.OutOfMemory;
        json.objectField("kind") catch return error.OutOfMemory;
        json.write(widget.kind) catch return error.OutOfMemory;
        if (widget.part.len != 0) {
            json.objectField("part") catch return error.OutOfMemory;
            json.write(widget.part) catch return error.OutOfMemory;
        }
        if (widget.row != 0) {
            json.objectField("row") catch return error.OutOfMemory;
            json.write(widget.row) catch return error.OutOfMemory;
        }
        json.objectField("name") catch return error.OutOfMemory;
        json.write(widget.name) catch return error.OutOfMemory;
        json.objectField("rect") catch return error.OutOfMemory;
        json.beginArray() catch return error.OutOfMemory;
        for ([_]f32{ widget.x, widget.y, widget.w, widget.h }) |lane| {
            json.write(lane) catch return error.OutOfMemory;
        }
        json.endArray() catch return error.OutOfMemory;
        if (widget.text.len != 0) {
            json.objectField("text") catch return error.OutOfMemory;
            json.write(widget.text) catch return error.OutOfMemory;
        }
        if (widget.value.len != 0) {
            json.objectField("value") catch return error.OutOfMemory;
            json.write(widget.value) catch return error.OutOfMemory;
        }
        if (std.mem.eql(u8, widget.kind, "Bar")) {
            json.objectField("fill") catch return error.OutOfMemory;
            json.write(widget.fill) catch return error.OutOfMemory;
        }
        if (widget.focused) {
            json.objectField("focused") catch return error.OutOfMemory;
            json.write(true) catch return error.OutOfMemory;
        }
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    if (laid.lists.len != 0) {
        json.objectField("lists") catch return error.OutOfMemory;
        json.write(laid.lists) catch return error.OutOfMemory;
    }
    json.objectField("findings") catch return error.OutOfMemory;
    json.beginArray() catch return error.OutOfMemory;
    for (laid.findings) |finding| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("rule") catch return error.OutOfMemory;
        json.write(finding.rule) catch return error.OutOfMemory;
        json.objectField("severity") catch return error.OutOfMemory;
        json.write(finding.severity) catch return error.OutOfMemory;
        json.objectField("widget") catch return error.OutOfMemory;
        json.write(finding.widget) catch return error.OutOfMemory;
        json.objectField("detail") catch return error.OutOfMemory;
        json.write(finding.detail) catch return error.OutOfMemory;
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `screen_check` tool: what is wrong first, while it fits, then how much more there is.
pub fn screenCheck(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var sizes: std.ArrayList([2]u32) = .empty;
    if (try args.optionalStringArray("sizes")) |words| for (words) |word| {
        try sizes.append(ctx.arena, api.windowSize(word) orelse return args.fail("\"sizes\" are windows like \"1280x720\", not \"{s}\"", .{word}));
    };
    const detail = (try args.optionalBool("detail")) orelse false;
    const checked = ctx.ops.screenCheck(ctx.arena, .{
        .screen = (try args.optionalString("screen")) orelse "",
        .sizes = sizes.items,
        .language = (try args.optionalString("language")) orelse "",
    }) catch |err| return writeRefusal(ctx, out, "screen_check", err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    writeScreenCheck(ctx.arena, &text, checked, detail) catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

fn writeScreenCheck(arena: std.mem.Allocator, text: *std.Io.Writer.Allocating, checked: api.ScreenCheck, detail: bool) !void {
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_1 } };
    var errors: usize = 0;
    for (checked.faults) |fault| errors += @intFromBool(std.mem.eql(u8, fault.severity, "error"));
    try json.beginObject();
    try json.objectField("checked");
    try json.write(try checkedLine(arena, checked));
    try json.objectField("errors");
    try json.write(errors);
    try json.objectField("warnings");
    try json.write(checked.faults.len - errors);

    // Few notes are read; the faults have the room they leave.
    const notes = checked.notes[0..if (detail) checked.notes.len else @min(checked.notes.len, 3)];
    var room: usize = answer_budget.rows_chars;
    for (notes) |note| room -|= note.len;
    var told: usize = 0;
    try json.objectField("faults");
    try json.beginArray();
    for ([_][]const u8{ "error", "warning" }) |severity| for (checked.faults) |fault| {
        if (!std.mem.eql(u8, fault.severity, severity)) continue;
        if (!detail and text.written().len >= room) break;
        told += 1;
        try json.beginObject();
        inline for (.{ "file", "widget", "others", "rule", "severity", "message", "fix", "where" }) |field| {
            const value = @field(fault, field);
            const is_said = if (@TypeOf(value) == u32) value != 0 else value.len != 0;
            if (is_said) {
                try json.objectField(field);
                try json.write(value);
            }
        }
        try json.endObject();
    };
    try json.endArray();
    if (told < checked.faults.len) {
        try json.objectField("more");
        try json.write(try std.fmt.allocPrint(arena, "{d} more: put these right first, or ask for one \"screen\", or for all with detail: true", .{checked.faults.len - told}));
    }
    if (notes.len != 0) {
        try json.objectField("notes");
        try json.write(notes);
    }
    try json.endObject();
}

/// What was looked at, in one line.
fn checkedLine(arena: std.mem.Allocator, checked: api.ScreenCheck) ![]const u8 {
    if (checked.screens.len == 0) return "no screens: this project has no ui/*.json";
    var line: std.Io.Writer.Allocating = .init(arena);
    try line.writer.print("{d} screen{s}", .{ checked.screens.len, if (checked.screens.len == 1) "" else "s" });
    for (checked.screens, 0..) |screen, index| {
        // The names of the first ones: a game may have dozens.
        if (index == 12) {
            try line.writer.writeAll(", …");
            break;
        }
        try line.writer.print("{s}{s}", .{ if (index == 0) " (" else ", ", screen });
    }
    if (checked.screens.len != 0) try line.writer.writeAll(")");
    for (checked.sizes, 0..) |size, index| try line.writer.print("{s}{d}x{d}", .{ if (index == 0) " at " else ", ", size[0], size[1] });
    for (checked.languages, 0..) |language, index| try line.writer.print("{s}{s}", .{ if (index == 0) " in " else ", ", language });
    return line.written();
}

/// The `get_strings` tool.
pub fn getStrings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const rows = ctx.ops.getStrings(ctx.arena, (try args.optionalString("language")) orelse "") catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginObject() catch return error.OutOfMemory;
    for (rows) |row| {
        json.objectField(row.key) catch return error.OutOfMemory;
        json.write(row.value) catch return error.OutOfMemory;
    }
    json.endObject() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `set_string` tool.
pub fn setString(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const key = try args.requiredString("key");
    const value = (try args.optionalString("value")) orelse "";
    const remove = (try args.optionalBool("remove")) orelse false;
    ctx.ops.setString(.{ .key = key, .value = value, .remove = remove, .language = (try args.optionalString("language")) orelse "" }) catch |err| return writeRefusal(ctx, out, "set_string", err);
    if (remove) return writeSentence(ctx, out, "Key \"{s}\" is gone.", .{key});
    try writeSentence(ctx, out, "\"{s}\" is \"{s}\".", .{ key, value });
}

/// The `get_buses` tool.
pub fn getBuses(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.getBuses(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginArray() catch return error.OutOfMemory;
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("bus") catch return error.OutOfMemory;
        json.write(row.name) catch return error.OutOfMemory;
        json.objectField("volume") catch return error.OutOfMemory;
        json.write(row.volume) catch return error.OutOfMemory;
        // The live meter: is anything actually coming out of this strip.
        json.objectField("rms") catch return error.OutOfMemory;
        json.write(row.rms) catch return error.OutOfMemory;
        json.objectField("peak") catch return error.OutOfMemory;
        json.write(row.peak) catch return error.OutOfMemory;
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// `get_input_map`: the project's contexts, when it has any, then its actions
/// and what is bound to each — the one place to look before wiring anything to
/// input.
pub fn getInputMap(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.getInputMap(ctx.arena) catch |err| return writeOpsError(out, err);
    const contexts = ctx.ops.getInputContexts(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginArray() catch return error.OutOfMemory;
    for (contexts) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("context") catch return error.OutOfMemory;
        json.write(row.name) catch return error.OutOfMemory;
        json.objectField("priority") catch return error.OutOfMemory;
        json.write(row.priority) catch return error.OutOfMemory;
        inline for (.{ "on", "alone", "menus" }) |field| {
            if (@field(row, field)) {
                json.objectField(field) catch return error.OutOfMemory;
                json.write(true) catch return error.OutOfMemory;
            }
        }
        json.objectField("on_now") catch return error.OutOfMemory;
        json.write(row.now) catch return error.OutOfMemory;
        json.endObject() catch return error.OutOfMemory;
    }
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("action") catch return error.OutOfMemory;
        json.write(row.name) catch return error.OutOfMemory;
        json.objectField("kind") catch return error.OutOfMemory;
        json.write(@tagName(row.kind)) catch return error.OutOfMemory;
        try writeNamesField(&json, "keys", row.keys);
        try writeNamesField(&json, "negative_keys", row.negative_keys);
        try writeNamesField(&json, "mouse", row.mouse);
        try writeNamesField(&json, "buttons", row.buttons);
        try writeNamesField(&json, "negative_buttons", row.negative_buttons);
        try writeNamesField(&json, "axes", row.axes);
        json.objectField("dead_zone") catch return error.OutOfMemory;
        json.write(row.dead_zone) catch return error.OutOfMemory;
        if (row.invert) {
            json.objectField("invert") catch return error.OutOfMemory;
            json.write(true) catch return error.OutOfMemory;
        }
        if (row.scale != 1) {
            json.objectField("scale") catch return error.OutOfMemory;
            json.write(row.scale) catch return error.OutOfMemory;
        }
        action_extras.writeFields(&json, row.extras) catch return error.OutOfMemory;
        if (row.description.len != 0) {
            json.objectField("description") catch return error.OutOfMemory;
            json.write(row.description) catch return error.OutOfMemory;
        }
        json.objectField("value") catch return error.OutOfMemory;
        json.write(row.value) catch return error.OutOfMemory;
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

fn writeNamesField(json: *Stringify, field: []const u8, names: []const []const u8) CallError!void {
    if (names.len == 0) return;
    json.objectField(field) catch return error.OutOfMemory;
    json.beginArray() catch return error.OutOfMemory;
    for (names) |name| json.write(name) catch return error.OutOfMemory;
    json.endArray() catch return error.OutOfMemory;
}

/// The `context` argument: `{"name":"driving","priority":1,"alone":true}`.
fn contextArg(args: Args) CallError!?api.InputContextChange {
    const value = args.get("context") orelse return null;
    if (value != .object) return args.fail("argument \"context\" is an object: {{\"name\":\"driving\",\"priority\":1}}", .{});
    const inner: Args = .{ .arena = args.arena, .map = value.object, .problem = args.problem };
    var change: api.InputContextChange = .{ .name = try inner.requiredString("name") };
    if (inner.get("priority")) |priority| {
        if (priority != .integer or priority.integer < std.math.minInt(i16) or priority.integer > std.math.maxInt(i16)) {
            return args.fail("context \"priority\" is a whole number, higher first", .{});
        }
        change.priority = @intCast(priority.integer);
    }
    change.on = try inner.optionalBool("on");
    change.alone = try inner.optionalBool("alone");
    change.menus = try inner.optionalBool("menus");
    return change;
}

/// The `rumble`, `lights`, `lost_controller` and `drop_in` arguments: what the
/// project says of its controllers.
fn padsArg(args: Args) CallError!pad_settings.Change {
    var change: pad_settings.Change = .{ .drop_in = try args.optionalBool("drop_in") };
    if (try args.optionalString("lost_controller")) |word| {
        change.lost = std.meta.stringToEnum(pad_settings.Lost, word) orelse
            return args.fail("argument \"lost_controller\" is pause or go_on", .{});
    }
    if (try args.optionalStringArray("lights")) |colors| {
        change.lights = .{};
        for (colors) |color| if (!change.lights.?.add(color)) return args.fail("argument \"lights\": {s}", .{pad_light.what_they_are});
    }
    const row = args.get("rumble") orelse return change;
    change.rumble = switch (rumble_patterns.parse(row)) {
        .pattern => |pattern| pattern,
        .wrong => |wrong| return args.fail("argument \"rumble\": {s}", .{wrong.describe()}),
    };
    return change;
}

/// `set_input_map`: rebind one action, or write one context, in `project.json`
/// and in the live game.
pub fn setInputMap(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const haptics = try args.optionalBool("haptics");
    const players = try args.optionalU32("local_players", 0);
    if (players > 8) return args.fail("argument \"local_players\" is how many people play at this machine: 1 to 8", .{});
    const join_screen = try args.optionalBool("join_screen");
    const join_minimum = try args.optionalU32("join_minimum", 0);
    if (args.get("join_minimum") != null and (join_minimum < 1 or join_minimum > 8)) return args.fail("argument \"join_minimum\" is how many seats the join screen waits for: 1 to 8", .{});
    const keyboard_hands = try args.optionalStringArray("keyboard_hands");
    const hand_names = try args.optionalStringArray("hand_names");
    const join_actions = try args.optionalStringArray("join_actions");
    const controls = try args.optionalStringArray("controls");
    const context = try contextArg(args);
    const pads = try padsArg(args);
    const setting = haptics != null or players > 0 or join_screen != null or join_minimum > 0 or
        keyboard_hands != null or hand_names != null or join_actions != null or controls != null or context != null or pads.any();
    // `{"haptics": false}`, `{"local_players": 2}` or the join screen's alone
    // is the project's setting; anything else is about one action and has to name it.
    const action = if (setting)
        (try args.optionalString("action")) orelse ""
    else
        try args.requiredString("action");
    var request = api.SetInputMapRequest{
        .action = action,
        .haptics = haptics,
        .join_screen = join_screen,
        .keyboard_hands = keyboard_hands,
        .hand_names = hand_names,
        .join_actions = join_actions,
        .controls = controls,
        .pads = pads,
    };
    if (players > 0) request.local_players = @intCast(players);
    if (join_minimum > 0) request.join_minimum = @intCast(join_minimum);
    if (try args.optionalString("kind")) |text| {
        request.kind = std.meta.stringToEnum(api.InputActionKind, text) orelse
            return args.fail("argument \"kind\" must be digital or axis", .{});
    }
    request.keys = try args.optionalStringArray("keys");
    request.negative_keys = try args.optionalStringArray("negative_keys");
    request.mouse = try args.optionalStringArray("mouse");
    request.buttons = try args.optionalStringArray("buttons");
    request.negative_buttons = try args.optionalStringArray("negative_buttons");
    request.axes = try args.optionalStringArray("axes");
    if (args.get("dead_zone") != null) request.dead_zone = try args.optionalF32("dead_zone", 0.15);
    request.invert = try args.optionalBool("invert");
    if (args.get("scale") != null) request.scale = try args.optionalF32("scale", 1);
    request.description = try args.optionalString("description");
    request.remove = (try args.optionalBool("remove")) orelse false;
    request.context = context;
    // The rest of an action's row: when it answers, its contexts, its curves.
    var names: action_extras.Names = .{};
    if (args.map) |map| {
        const said = action_extras.gather(.{ .object = map }, &names);
        if (said.trouble.any()) return args.fail("{s}", .{action_extras.describe(said.trouble)});
        request.extras = said.extras;
    }
    ctx.ops.setInputMap(request) catch |err| return writeOpsError(out, err);
    if (action.len == 0 and context != null) {
        try writeSentence(ctx, out, "Context {s} {s} (input.contexts).", .{ context.?.name, if (request.remove) "removed" else "set" });
    } else if (action.len == 0 and players > 0) {
        try writeSentence(ctx, out, "{d} people play at this machine (input.local_players).", .{players});
    } else if (action.len == 0 and join_screen != null) {
        try writeSentence(ctx, out, "The join screen is {s} for this project (input.join_screen).", .{if (join_screen.?) "on" else "off"});
    } else if (action.len == 0 and (keyboard_hands != null or hand_names != null)) {
        const hands = keyboard_hands orelse hand_names.?;
        if (hands.len == 0) {
            try writeSentence(ctx, out, "The keyboard is whole again: one person's (input.keyboard_hands).", .{});
        } else {
            try writeSentence(ctx, out, "The keyboard is {d} hands, each taking its own seat on the join screen (input.keyboard_hands).", .{hands.len});
        }
    } else if (action.len == 0 and join_actions != null) {
        try writeSentence(ctx, out, "{s} (input.join_actions).", .{if (join_actions.?.len == 0) "A, Start, Enter, Space or a click takes a seat again" else "Those actions take a seat on the join screen"});
    } else if (action.len == 0 and controls != null) {
        if (controls.?.len == 0) {
            try writeSentence(ctx, out, "Every action is a control of the player's again (input.controls).", .{});
        } else {
            try writeSentence(ctx, out, "{d} action(s) are the player's controls; their page and a touch screen leave out the rest (input.controls).", .{controls.?.len});
        }
    } else if (action.len == 0 and join_minimum > 0) {
        try writeSentence(ctx, out, "The join screen waits for {d} seat(s) before Start plays (input.join_minimum).", .{join_minimum});
    } else if (action.len == 0 and pads.rumble != null) {
        const pattern = &pads.rumble.?;
        try writeSentence(ctx, out, "Rumble pattern {s} {s} (input.rumbles).", .{ pattern.name.slice(), if (pattern.count == 0) "removed" else "set" });
    } else if (action.len == 0 and pads.lights != null) {
        try writeSentence(ctx, out, "{d} player(s) have a colour of their own on their controller (input.lights).", .{pads.lights.?.count});
    } else if (action.len == 0 and pads.lost != null) {
        try writeSentence(ctx, out, "A lost controller {s} (input.lost_controller).", .{if (pads.lost.? == .pause) "pauses the game" else "changes nothing"});
    } else if (action.len == 0 and pads.drop_in != null) {
        try writeSentence(ctx, out, "Joining during play is {s} (input.drop_in).", .{if (pads.drop_in.?) "on" else "off"});
    } else if (action.len == 0) {
        try writeSentence(ctx, out, "Rumble is {s} for this project (input.haptics).", .{if (haptics.?) "on" else "off"});
    } else if (request.remove) {
        try writeSentence(ctx, out, "Action {s} removed.", .{action});
    } else {
        try writeSentence(ctx, out, "Action {s} rebound.", .{action});
    }
}

/// `save_game`: write the game's state to a slot.
pub fn saveGame(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const slot = try args.requiredString("slot");
    ctx.ops.saveGame(.{ .slot = slot }) catch |err| return writeRefusal(ctx, out, "save", err);
    try writeSentence(ctx, out, "Saved to {s}.", .{slot});
}

/// `load_game`: read a slot back into the live world.
pub fn loadGame(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const slot = try args.requiredString("slot");
    ctx.ops.loadGame(slot) catch |err| return writeRefusal(ctx, out, "load", err);
    try writeSentence(ctx, out, "Loaded {s}.", .{slot});
}

/// `get_progress`: the levels with the player's progress and options, the
/// document the CLI's `zigame progress <dir> ls --json` prints.
pub fn getProgress(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getProgress(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `reset_progress`: back to a first launch.
pub fn resetProgress(ctx: Context, out: *Stringify) CallError!void {
    ctx.ops.resetProgress() catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Progress forgotten: only the first level is open and the mix is the project's again.", .{});
}

/// `start_level`: a level now, as a `start_level` row starts one.
pub fn startLevel(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const level = (try args.optionalString("level")) orelse "";
    ctx.ops.startLevel(level) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Level started{s}{s}; get_progress says which, and how far.", .{ if (level.len == 0) "" else ": ", level });
}

/// `keep_save`: a saved game, or the player's progress, kept as a sample.
pub fn keepSave(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const slot = try args.requiredString("slot");
    const json = ctx.ops.sampleSaves(ctx.arena, .{ .action = .keep, .slot = slot, .name = try args.optionalString("name") }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `check_saves`: the samples loaded as a player's game loads them, and what
/// is lost.
pub fn checkSaves(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const detail = try args.optionalBool("detail") orelse false;
    const json = ctx.ops.sampleSaves(ctx.arena, .{ .action = .check, .name = try args.optionalString("name"), .detail = detail }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// `list_saves`: what a slot picker shows.
pub fn listSaves(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.listSaves(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, try savesJson(ctx.arena, rows));
}

/// The slots as JSON: what `list_saves` and `zigame saves ls --json` answer.
pub fn savesJson(arena: std.mem.Allocator, rows: []const api.SaveSummary) error{OutOfMemory}![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginArray() catch return error.OutOfMemory;
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("slot") catch return error.OutOfMemory;
        json.write(row.slot) catch return error.OutOfMemory;
        json.objectField("scene") catch return error.OutOfMemory;
        json.write(row.scene) catch return error.OutOfMemory;
        json.objectField("playtime") catch return error.OutOfMemory;
        json.write(row.playtime) catch return error.OutOfMemory;
        json.objectField("entities") catch return error.OutOfMemory;
        json.write(row.entities) catch return error.OutOfMemory;
        json.objectField("variables") catch return error.OutOfMemory;
        json.write(row.variables) catch return error.OutOfMemory;
        json.objectField("bytes") catch return error.OutOfMemory;
        json.write(row.bytes) catch return error.OutOfMemory;
        json.objectField("written_at") catch return error.OutOfMemory;
        json.write(row.written_at) catch return error.OutOfMemory;
        if (row.reason.len != 0) {
            json.objectField("reason") catch return error.OutOfMemory;
            json.write(row.reason) catch return error.OutOfMemory;
        }
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    return text.written();
}

/// `get_variables`: the whole table as JSON, with the descriptions, so the
/// agent can see what this game counts without opening the scene file.
pub fn getVariables(ctx: Context, args: Args, out: *Stringify) CallError!void {
    _ = args;
    const rows = ctx.ops.getVariables(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginArray() catch return error.OutOfMemory;
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("name") catch return error.OutOfMemory;
        json.write(row.name) catch return error.OutOfMemory;
        json.objectField("kind") catch return error.OutOfMemory;
        json.write(row.kind) catch return error.OutOfMemory;
        json.objectField("value") catch return error.OutOfMemory;
        if (std.mem.eql(u8, row.kind, "text")) {
            json.write(row.text) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, row.kind, "flag")) {
            json.write(row.flag) catch return error.OutOfMemory;
        } else {
            json.write(row.number) catch return error.OutOfMemory;
        }
        json.objectField("description") catch return error.OutOfMemory;
        json.write(row.description) catch return error.OutOfMemory;
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

test {
    _ = @import("screen_tools_tests.zig");
}
