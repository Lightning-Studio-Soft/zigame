//! `zigame input`: the project's input map from the command line (docs/COMMANDS.md): what
//! is bound to what, one action or one context written, the rumble switch, how many people
//! play at this machine and the join screen. Split out of `settings_commands.zig`.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const ops_mod = @import("../ops/ops.zig");
const action_extras = @import("../runtime/action_extras.zig");
const action_map = @import("../runtime/action_map.zig");
const pad_light = @import("../runtime/pad_light.zig");
const pad_settings = @import("../runtime/pad_settings.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const sdl_keys = @import("../runtime/sdl_keys.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const describeOpsError = command_session.describeOpsError;
const splitList = command_session.splitList;
const writeNames = command_session.writeNames;
const writeJsonNames = command_session.writeJsonNames;

/// `zigame input`.
pub fn runInput(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return run(init.arena.allocator(), session, invocation, out);
}

/// `runInput` on a session that is open.
pub fn run(arena: std.mem.Allocator, session: *ops_mod.Session, invocation: Invocation, out: *Writer) !u8 {
    const ops = session.ops();
    const rest = invocation.rest();

    switch (invocation.input_action.?) {
        .ls => {
            const rows = ops.getInputMap(arena) catch |err| return describeOpsError(err, out);
            const contexts = ops.getInputContexts(arena) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.writeAll("[");
                for (contexts, 0..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"context\":{f},\"priority\":{d},\"on\":{},\"alone\":{},\"menus\":{}}}", .{ std.json.fmt(row.name, .{}), row.priority, row.on, row.alone, row.menus });
                }
                for (rows, contexts.len..) |row, index| {
                    if (index > 0) try out.writeAll(",");
                    try out.print("{{\"action\":{f},\"kind\":\"{s}\",", .{ std.json.fmt(row.name, .{}), @tagName(row.kind) });
                    try writeJsonNames(out, "keys", row.keys);
                    try writeJsonNames(out, "negative_keys", row.negative_keys);
                    try writeJsonNames(out, "mouse", row.mouse);
                    try writeJsonNames(out, "buttons", row.buttons);
                    try writeJsonNames(out, "negative_buttons", row.negative_buttons);
                    try writeJsonNames(out, "axes", row.axes);
                    try out.print("\"dead_zone\":{d},\"invert\":{},\"scale\":{d},\"description\":{f}", .{
                        row.dead_zone,
                        row.invert,
                        row.scale,
                        std.json.fmt(row.description, .{}),
                    });
                    var extras: Writer.Allocating = .init(arena);
                    var jws: std.json.Stringify = .{ .writer = &extras.writer };
                    try jws.beginObject();
                    try action_extras.writeFields(&jws, row.extras);
                    try jws.endObject();
                    const fields = extras.written();
                    if (fields.len > 2) try out.print(",{s}", .{fields[1 .. fields.len - 1]});
                    try out.writeAll("}");
                }
                try out.writeAll("]\n");
                return exit_ok;
            }
            for (rows) |row| {
                try out.print("{s:<14}{s:<8}", .{ row.name, @tagName(row.kind) });
                try writeNames(out, "", row.keys);
                try writeNames(out, "-", row.negative_keys);
                try writeNames(out, "mouse:", row.mouse);
                try writeNames(out, "pad:", row.buttons);
                try writeNames(out, "pad:-", row.negative_buttons);
                try writeNames(out, "axis:", row.axes);
                if (!row.extras.isEmpty()) {
                    try out.writeAll(" [");
                    try action_extras.writeWords(out, row.extras);
                    try out.writeAll("]");
                }
                if (row.description.len > 0) try out.print("  ({s})", .{row.description});
                try out.writeAll("\n");
            }
            try out.print("{d} action(s) in project.json\n", .{rows.len});
            for (contexts) |row| {
                try out.print("context {s:<14}priority {d}{s}{s}{s}\n", .{ row.name, row.priority, if (row.on) ", on at the start" else "", if (row.alone) ", alone" else "", if (row.menus) ", while a menu is up" else "" });
            }
            if (session.input_map.controls.given) try writeControls(session, out);
            try out.print("rumble {s}\n", .{if (session.input_map.haptics) "on" else "off (input.haptics)"});
            const pads = &session.input_map.pads;
            for (pads.rumbles.slice()) |*pattern| {
                const whole = rumble_patterns.sum(pattern.slice());
                try out.print("rumble pattern {s}: {d} beat(s), {d} s\n", .{ pattern.name.slice(), pattern.count, @round(whole.seconds * 1000) / 1000 });
            }
            for (pads.lights.slice(), 1..) |color, player| {
                var buffer: [7]u8 = undefined;
                try out.print("player {d}'s light: {s}\n", .{ player, pad_light.write(color, &buffer) });
            }
            if (pads.lost == .pause) try out.writeAll("a lost controller pauses the game\n");
            if (pads.drop_in) try out.writeAll("a controller joins during play (drop_in)\n");
        },
        .set => {
            var request = api.SetInputMapRequest{ .action = rest[0] };
            request.kind = invocation.input_kind;
            request.keys = try splitList(arena, invocation.keys);
            request.negative_keys = try splitList(arena, invocation.negative_keys);
            request.mouse = try splitList(arena, invocation.mouse_buttons);
            request.buttons = try splitList(arena, invocation.pad_buttons);
            request.negative_buttons = try splitList(arena, invocation.negative_pad_buttons);
            request.axes = try splitList(arena, invocation.pad_axes);
            request.dead_zone = invocation.dead_zone;
            if (invocation.invert) request.invert = true;
            if (invocation.scale_given) request.scale = invocation.scale;
            var names: action_extras.Names = .{};
            if (rest.len > 1) {
                const row = std.json.parseFromSliceLeaky(std.json.Value, arena, rest[1], .{}) catch std.json.Value.null;
                if (row != .object) {
                    try out.writeAll("zigame: input set takes the rest as the JSON of its row: '{\"trigger\":\"hold\",\"seconds\":0.4}'\n");
                    return exit_usage;
                }
                const said = action_extras.gather(row, &names);
                if (said.trouble.any()) {
                    try out.print("zigame: input set: {s}\n", .{action_extras.describe(said.trouble)});
                    return exit_usage;
                }
                request.extras = said.extras;
            }
            ops.setInputMap(request) catch |err| return describeOpsError(err, out);
            try out.print("{s} rebound (saved project.json)\n", .{rest[0]});
        },
        .context => {
            var request = api.SetInputMapRequest{ .action = "", .context = .{ .name = rest[0] } };
            const change = &request.context.?;
            for (rest[1..]) |word| {
                const cut = std.mem.indexOfScalar(u8, word, '=');
                const name = if (cut) |at| word[0..at] else word;
                const value = if (cut) |at| word[at + 1 ..] else "on";
                const flag = std.ascii.eqlIgnoreCase(value, "on") or std.ascii.eqlIgnoreCase(value, "true");
                if (std.mem.eql(u8, name, "rm")) {
                    request.remove = true;
                } else if (std.mem.eql(u8, name, "priority")) {
                    change.priority = std.fmt.parseInt(i16, value, 10) catch {
                        try out.print("zigame: input context: priority is a whole number (got \"{s}\")\n", .{value});
                        return exit_usage;
                    };
                } else if (std.mem.eql(u8, name, "on")) {
                    change.on = flag;
                } else if (std.mem.eql(u8, name, "alone")) {
                    change.alone = flag;
                } else if (std.mem.eql(u8, name, "menus")) {
                    change.menus = flag;
                } else {
                    try out.print("zigame: input context takes priority=N, on, alone, menus (=off undoes one) or rm (got \"{s}\")\n", .{word});
                    return exit_usage;
                }
            }
            ops.setInputMap(request) catch |err| return describeOpsError(err, out);
            try out.print("context {s} {s} (saved project.json)\n", .{ rest[0], if (request.remove) "removed" else "set" });
        },
        .rm => {
            ops.setInputMap(.{ .action = rest[0], .remove = true }) catch |err| return describeOpsError(err, out);
            try out.print("{s} removed (saved project.json)\n", .{rest[0]});
        },
        .haptics => {
            const word = rest[0];
            const on = if (std.ascii.eqlIgnoreCase(word, "on") or std.ascii.eqlIgnoreCase(word, "true"))
                true
            else if (std.ascii.eqlIgnoreCase(word, "off") or std.ascii.eqlIgnoreCase(word, "false"))
                false
            else {
                try out.print("zigame: input haptics takes on or off (got \"{s}\")\n", .{word});
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .haptics = on }) catch |err| return describeOpsError(err, out);
            try out.print("rumble is {s} for this project (saved project.json)\n", .{if (on) "on" else "off"});
        },
        .rumble => {
            var pattern: rumble_patterns.Pattern = .{ .name = rumble_patterns.Name.of(rest[0]) orelse {
                try out.print("zigame: input rumble: {s} (got \"{s}\")\n", .{ rumble_patterns.Wrong.name.describe(), rest[0] });
                return exit_usage;
            } };
            const gone = rest.len == 2 and std.mem.eql(u8, rest[1], "rm");
            if (!gone) for (rest[1..], 0..) |word, index| {
                pattern.beats[index] = rumble_patterns.beatOf(word) orelse {
                    try out.print("zigame: input rumble: {s} (got \"{s}\")\n", .{ rumble_patterns.Wrong.beat.describe(), word });
                    return exit_usage;
                };
                pattern.count += 1;
            };
            ops.setInputMap(.{ .action = "", .pads = .{ .rumble = pattern } }) catch |err| return describeOpsError(err, out);
            try out.print("rumble pattern {s} {s} (saved project.json)\n", .{ rest[0], if (gone) "removed" else "set" });
        },
        .lights => {
            var colors: pad_light.Colors = .{};
            const none = rest.len == 1 and std.ascii.eqlIgnoreCase(rest[0], "off");
            if (!none) for (rest) |word| {
                // A shell takes a `#` for the start of a comment.
                var buffer: [8]u8 = undefined;
                const color = if (word.len == 6) std.fmt.bufPrint(&buffer, "#{s}", .{word}) catch word else word;
                if (colors.add(color)) continue;
                try out.print("zigame: input lights: {s} (got \"{s}\")\n", .{ pad_light.what_they_are, word });
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .pads = .{ .lights = colors } }) catch |err| return describeOpsError(err, out);
            if (none) {
                try out.writeAll("the controllers keep their own light (saved project.json)\n");
            } else {
                try out.print("{d} player(s) have a colour of their own (saved project.json)\n", .{colors.count});
            }
        },
        .lost_controller => {
            const lost = std.meta.stringToEnum(pad_settings.Lost, rest[0]) orelse {
                try out.print("zigame: input lost_controller takes pause or go_on (got \"{s}\")\n", .{rest[0]});
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .pads = .{ .lost = lost } }) catch |err| return describeOpsError(err, out);
            try out.print("a lost controller {s} (saved project.json)\n", .{if (lost == .pause) "pauses the game" else "changes nothing"});
        },
        .drop_in => {
            const on = if (std.ascii.eqlIgnoreCase(rest[0], "on")) true else if (std.ascii.eqlIgnoreCase(rest[0], "off")) false else {
                try out.print("zigame: input drop_in takes on or off (got \"{s}\")\n", .{rest[0]});
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .pads = .{ .drop_in = on } }) catch |err| return describeOpsError(err, out);
            try out.print("joining during play is {s} (saved project.json)\n", .{if (on) "on" else "off"});
        },
        .players => {
            const players = std.fmt.parseInt(u8, rest[0], 10) catch {
                try out.print("zigame: input players takes a number from 1 to 8 (got \"{s}\")\n", .{rest[0]});
                return exit_usage;
            };
            ops.setInputMap(.{ .action = "", .local_players = players }) catch |err| return describeOpsError(err, out);
            try out.print("{d} {s} at this machine (saved project.json)\n", .{ players, if (players == 1) "person plays" else "people play" });
        },
        .join => {
            const word = rest[0];
            var request = api.SetInputMapRequest{ .action = "" };
            if (std.ascii.eqlIgnoreCase(word, "on") or std.ascii.eqlIgnoreCase(word, "true")) {
                request.join_screen = true;
            } else if (std.ascii.eqlIgnoreCase(word, "off") or std.ascii.eqlIgnoreCase(word, "false")) {
                request.join_screen = false;
            } else {
                const seats = std.fmt.parseInt(u8, word, 10) catch 0;
                if (seats < 1 or seats > 8) {
                    try out.print("zigame: input join takes on, off or how many seats it waits for, 1 to 8 (got \"{s}\")\n", .{word});
                    return exit_usage;
                }
                request.join_screen = true;
                request.join_minimum = seats;
            }
            ops.setInputMap(request) catch |err| return describeOpsError(err, out);
            if (request.join_screen.?) {
                try out.print("the join screen is on, waiting for {d} seat(s) before Start plays (saved project.json)\n", .{request.join_minimum orelse session.input_map.join_minimum});
            } else {
                try out.writeAll("the join screen is off: the controllers are dealt (saved project.json)\n");
            }
        },
        .hands => {
            const off = rest.len == 1 and std.ascii.eqlIgnoreCase(rest[0], "off");
            var prefixes: [4][]const u8 = undefined;
            var labels: [4][]const u8 = undefined;
            var labelled: usize = 0;
            const count = if (off) 0 else rest.len;
            for (rest[0..count], 0..) |word, index| {
                const split = std.mem.indexOfScalar(u8, word, '=');
                prefixes[index] = if (split) |at| word[0..at] else word;
                labels[index] = if (split) |at| word[at + 1 ..] else "";
                if (split != null) labelled = index + 1;
            }
            ops.setInputMap(.{ .action = "", .keyboard_hands = prefixes[0..count], .hand_names = labels[0..labelled] }) catch |err| return describeOpsError(err, out);
            if (off) {
                try out.writeAll("the keyboard is whole: one person's (saved project.json)\n");
            } else {
                try out.print("the keyboard is {d} hands, each taking its own seat on the join screen (saved project.json)\n", .{count});
                for (0..session.input_map.hand_count) |hand| {
                    const key = session.input_map.handJoinKey(hand) orelse "no key: name a join action it binds (input join_actions)";
                    try out.print("  {s:<8}{s:<14}joins with {s}\n", .{ session.input_map.handPrefix(hand), session.input_map.handName(hand), key });
                }
            }
        },
        .join_actions => {
            const reset = rest.len == 1 and std.ascii.eqlIgnoreCase(rest[0], "default");
            ops.setInputMap(.{ .action = "", .join_actions = if (reset) &.{} else rest }) catch |err| return describeOpsError(err, out);
            try out.writeAll("these take a seat on the join screen:");
            for (0..session.input_map.joinActionCount()) |index| try out.print(" {s}", .{session.input_map.joinAction(index)});
            try out.writeAll(" (saved project.json)\n");
        },
        .controls => {
            var names: std.ArrayList([]const u8) = .empty;
            if (!(rest.len == 1 and std.ascii.eqlIgnoreCase(rest[0], "all"))) {
                for (rest) |word| {
                    var parts = std.mem.tokenizeScalar(u8, word, ',');
                    while (parts.next()) |name| try names.append(arena, name);
                }
            }
            ops.setInputMap(.{ .action = "", .controls = names.items }) catch |err| return describeOpsError(err, out);
            if (!session.input_map.controls.given) {
                try out.writeAll("every action is a control of the player's (saved project.json)\n");
                return exit_ok;
            }
            try writeControls(session, out);
            try out.writeAll("saved project.json\n");
        },
        .controllers => {
            _ = sdl_keys.discoverGamepads(session.io, 400);
            session.setHaptics(sdl_keys.hapticsDevice());
            defer {
                session.setHaptics(null);
                sdl_keys.closeGamepads();
            }
            const result = ops.controllers(arena, .{}) catch |err| return describeOpsError(err, out);
            if (invocation.json) {
                try out.print("{f}\n", .{std.json.fmt(result, .{})});
                return exit_ok;
            }
            if (result.keyboard == 1) {
                try out.print("{d} local player(s); the keyboard and mouse are player 1\n", .{result.local_players});
            } else if (result.keyboard == 0) {
                try out.print("{d} local player(s); the keyboard drives nobody, the mouse player 1\n", .{result.local_players});
            } else {
                try out.print("{d} local player(s); the keyboard is player {d}, the mouse player 1\n", .{ result.local_players, result.keyboard });
            }
            if (result.local_players >= 2) {
                try out.print("join screen: {s}, waiting for {d} seat(s)\n", .{ if (result.join_screen) "on" else "off", result.join_minimum });
            }
            for (result.controllers) |row| {
                try out.print("{d}  {s:<32}", .{ row.number, row.name });
                if (row.player == 0) try out.writeAll("nobody\n") else try out.print("player {d}\n", .{row.player});
            }
            if (result.controllers.len == 0) try out.writeAll("no controllers are plugged in\n");
            for (result.hands) |hand| {
                try out.print("{s:<3}{s:<32}", .{ hand.prefix, hand.name });
                if (hand.player == 0) try out.writeAll("no seat yet\n") else try out.print("player {d}\n", .{hand.player});
            }
        },
    }
    return exit_ok;
}

/// The actions the project says a player has, on one line.
fn writeControls(session: *const ops_mod.Session, out: *Writer) Writer.Error!void {
    try out.writeAll("the player's controls:");
    for (session.input_map.slice()) |*action| {
        if (action.player and !action_map.isMenuAction(action.getName())) try out.print(" {s}", .{action.getName()});
    }
    try out.writeAll("\n");
}

test {
    _ = @import("input_commands_tests.zig");
}
