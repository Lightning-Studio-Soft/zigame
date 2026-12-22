//! `zigame player`: a player's own controls and options from the command line
//! (docs/CONTROLS.md → "The player's own settings"). The game's side of the
//! same input map is `zigame input` (`input_commands.zig`).
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const ops_mod = @import("../ops/ops.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;

/// `zigame player`.
pub fn runPlayer(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return run(init.arena.allocator(), session, invocation, out);
}

/// `runPlayer` on a session that is open.
pub fn run(arena: std.mem.Allocator, session: *ops_mod.Session, invocation: Invocation, out: *Writer) !u8 {
    var request: api.PlayerSettingsRequest = .{};
    var words: [5][]const u8 = undefined;
    var count: usize = 0;
    for (invocation.rest()) |word| {
        if (numberAfter(word, "player=")) |number| {
            request.player = number;
        } else if (numberAfter(word, "slot=")) |number| {
            request.slot = number;
        } else {
            words[count] = word;
            count += 1;
        }
    }
    const said = words[0..count];
    const action = invocation.player_action.?;
    const usage = switch (action) {
        .ls => said.len == 0,
        .set => said.len == 2,
        .bind => said.len == 2 or (said.len == 3 and std.meta.stringToEnum(api.ControlWay, said[2]) != null),
        .clear => said.len == 2 and std.meta.stringToEnum(api.ControlDevice, said[1]) != null,
        .once => said.len == 2 and onOff(said[1]) != null,
        .reset => said.len <= 1,
    };
    if (!usage) {
        try out.writeAll(switch (action) {
            .ls => "zigame: player ls takes only player=N\n",
            .set => "zigame: player set takes an option and its value (`zigame player . set text.size 1.5`)\n",
            .bind => "zigame: player bind takes a control, an input and, when another control has it, swap, take or both\n",
            .clear => "zigame: player clear takes a control and keyboard or pad\n",
            .once => "zigame: player once takes a control and on or off\n",
            .reset => "zigame: player reset takes controls, options or one control\n",
        });
        return exit_usage;
    }
    switch (action) {
        .ls => {},
        .set => {
            request.option = said[0];
            request.value = said[1];
        },
        .bind => {
            request.control = said[0];
            request.input = said[1];
            if (said.len == 3) request.way = std.meta.stringToEnum(api.ControlWay, said[2]);
        },
        .clear => {
            request.control = said[0];
            request.input = "";
            request.device = std.meta.stringToEnum(api.ControlDevice, said[1]);
        },
        .once => {
            request.control = said[0];
            request.once = onOff(said[1]);
        },
        .reset => if (said.len == 0) {
            request.reset = .all;
        } else if (std.meta.stringToEnum(api.PlayerSettingsReset, said[0])) |what| {
            request.reset = what;
        } else {
            request.reset = .controls;
            request.control = said[0];
        },
    }
    const settings = session.ops().playerSettings(arena, request) catch |err| return command_session.describeOpsError(err, out);
    const wrong = if (settings.refused.len != 0) settings.refused else if (action != .ls) settings.not_kept else "";
    const code = if (wrong.len == 0) exit_ok else exit_failure;
    if (invocation.json) {
        try writeJson(out, &settings);
        return code;
    }
    if (code != exit_ok) {
        try out.print("zigame: {s}\n", .{wrong});
        return code;
    }
    switch (action) {
        .ls, .reset => try writeText(out, &settings),
        .set => for (settings.options) |*option| if (std.ascii.eqlIgnoreCase(option.name, request.option)) {
            try out.print("{s}: {s} ({s})\n", .{ option.name, option.value, option.label });
        },
        .bind, .clear, .once => for (settings.controls) |*row| if (names(row, request.control)) try writeRow(out, row),
    }
    if (action != .ls) try out.print("kept in {s}\n", .{settings.kept});
    return exit_ok;
}

fn numberAfter(word: []const u8, prefix: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, word, prefix)) return null;
    return std.fmt.parseInt(u8, word[prefix.len..], 10) catch 0;
}

fn onOff(word: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(word, "on")) return true;
    if (std.ascii.eqlIgnoreCase(word, "off")) return false;
    return null;
}

/// Whether a row is the one a command named.
fn names(row: *const api.ControlRow, control: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(row.name, control)) return true;
    for (row.actions) |action| if (std.ascii.eqlIgnoreCase(action, control)) return true;
    return false;
}

fn writeText(out: *Writer, settings: *const api.PlayerSettings) Writer.Error!void {
    try out.print("player {d}'s own controls and options (* is changed; {s})\n", .{ settings.player, if (settings.kept.len == 0) "this run's only" else settings.kept });
    for (settings.controls) |*row| try writeRow(out, row);
    try out.writeAll("options:\n");
    for (settings.options) |*option| {
        try out.print("  {s:<22}{s:<10}{s} {s}: {s}\n", .{ option.name, option.value, if (option.changed) "*" else " ", option.label, option.takes });
    }
}

fn writeRow(out: *Writer, row: *const api.ControlRow) Writer.Error!void {
    try out.print("  {s:<22}{s} ", .{ row.name, if (row.changed) "*" else " " });
    try writeInputs(out, row.keyboard);
    try out.writeAll(" / ");
    try writeInputs(out, row.pad);
    if (row.one_hand.len != 0) {
        try out.writeAll(" (one hand: ");
        try writeInputs(out, row.one_hand);
        try out.writeByte(')');
    }
    if (row.once) try out.writeAll(" (pressed once)");
    if (row.clash.len != 0) try out.print(" ({s})", .{row.clash});
    try out.writeByte('\n');
}

fn writeInputs(out: *Writer, list: []const []const u8) Writer.Error!void {
    if (list.len == 0) try out.writeAll("nothing");
    for (list, 0..) |name, index| try out.print("{s}{s}", .{ if (index == 0) "" else ", ", name });
}

fn writeJson(out: *Writer, settings: *const api.PlayerSettings) Writer.Error!void {
    var jws: std.json.Stringify = .{ .writer = out };
    jws.write(.{ .player = settings.player, .refused = settings.refused, .kept = settings.kept, .not_kept = settings.not_kept, .controls = settings.controls, .options = settings.options }) catch return error.WriteFailed;
    try out.writeByte('\n');
}

test {
    _ = @import("player_commands_tests.zig");
}
