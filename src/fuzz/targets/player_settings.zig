//! Fuzz target: a player's own settings (`player settings.json`,
//! `runtime/player_settings.zig`), a file beside the saved games. What loads
//! makes the map each player plays with, over the engine's own actions, with
//! its rows, its clashes and the button prompt of every action; then it is
//! written back, parsed again and written again: the bytes must not move. Over
//! the file it came from it is written too, which must say the same as before.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const action_map = @import("../../runtime/action_map.zig");
const control_rows = @import("../../runtime/control_rows.zig");
const player_settings = @import("../../runtime/player_settings.zig");
const button_prompt = @import("../../ui/button_prompt.zig");
const button_run = @import("../../ui/button_run.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A player's `player settings.json` (`runtime/player_settings.zig`).
pub const target = Target{
    .name = "player_settings",
    .format = .json,
    .run = runPlayerSettings,
    .dictionary = &.{
        "zigame_player_settings", "players",      "controls",          "options",
        "keyboard",               "pad",          "negative_keyboard", "negative_pad",
        "once",                   "jump",         "Horizontal",        "Vertical",
        "Space",                  "Mouse2",       "Ctrl+S",            "west",
        "-lefty",                 "righttrigger", "look.mouse",        "colors",
        "deutan",                 "hold.once",    "sticks.dead_zone",  "text.size",
    },
};

fn runPlayerSettings(allocator: Allocator, input: []const u8) anyerror!void {
    var book = try player_settings.parse(allocator, input);
    defer book.deinit(allocator);
    var base = action_map.builtin();
    defer base.deinit();
    const rows = try control_rows.build(allocator, &base);
    defer allocator.free(rows);
    for (&book.players) |*player| {
        var own = try player_settings.effective(allocator, &base, player);
        defer own.deinit();
        var found: [8]control_rows.Found = undefined;
        _ = control_rows.clashes(&base, &own, rows, &found);
        for (base.slice(), own.slice()) |*action, *theirs| {
            // The network's frames and a replay's rows are in the map's order.
            if (!std.mem.eql(u8, action.getName(), theirs.getName())) return common.oracle("player_settings: a player's map has another order than the game's", action.getName(), theirs.getName());
            try readPrompts(&own, theirs);
        }
    }

    const first = try player_settings.write(allocator, &book);
    defer allocator.free(first);
    var again = player_settings.parse(allocator, first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("player_settings: the engine refused the settings it wrote", first, err);
    };
    defer again.deinit(allocator);
    const second = try player_settings.write(allocator, &again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) {
        return common.oracle("player_settings: writing it again wrote different bytes", first, second);
    }
    try writeOverIt(allocator, input, &book, first);
}

/// What stands in a file and this version does not know stays there, and what
/// it does know is still the same.
fn writeOverIt(allocator: Allocator, input: []const u8, book: *const player_settings.Book, first: []const u8) anyerror!void {
    const over = try player_settings.writeOver(allocator, book, input);
    defer allocator.free(over);
    var kept = player_settings.parse(allocator, over) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("player_settings: the engine refused the file it wrote over another", over, err);
    };
    defer kept.deinit(allocator);
    const same = try player_settings.write(allocator, &kept);
    defer allocator.free(same);
    if (!std.mem.eql(u8, first, same)) return common.oracle("player_settings: written over its own file it says something else", first, same);
    const twice = try player_settings.writeOver(allocator, &kept, over);
    defer allocator.free(twice);
    if (!std.mem.eql(u8, over, twice)) return common.oracle("player_settings: written over it twice the bytes moved", over, twice);
}

/// `{action:…}` on every device: whatever a file calls its keys, a painter gets
/// whole characters, and the words for it are whole too.
fn readPrompts(map: *const action_map.ActionMap, action: *const action_map.Action) anyerror!void {
    for ([_]button_prompt.Hands{ .{}, .{ .family = .playstation, .pad = .playstation }, .{ .family = .touch } }) |hands| {
        var buffer: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        button_prompt.write(&writer, map, .{ .action = action }, hands, .{}) catch continue;
        var words_buffer: [1024]u8 = undefined;
        const words = button_run.plain(writer.buffered(), .{}, &words_buffer);
        if (!std.unicode.utf8ValidateSlice(writer.buffered()) or !std.unicode.utf8ValidateSlice(words)) {
            return common.oracleRefused("player_settings: a button prompt is broken text", writer.buffered(), error.InvalidUtf8);
        }
    }
}
