//! `zigame.player.*` in a runtime with no session behind it (docs/CONTROLS.md
//! → "From a script"): every option is the game's own, there are no controls,
//! and a wrong name is still an error. In a game: `ops/player_ops_tests.zig`.
const std = @import("std");
const control_listen = @import("../runtime/control_listen.zig");
const control_rows = @import("../runtime/control_rows.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const runtime_mod = @import("runtime.zig");
const support = @import("test_support.zig");

test "player_bindings: with no game behind them the options are the defaults and there are no controls" {
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/alone.lua",
        \\function on_start(self)
        \\  assert(zigame.player.option("text.size") == 1)
        \\  assert(zigame.player.option("text.size", 1.5) == 1)
        \\  assert(zigame.player.option("colors") == "off")
        \\  assert(zigame.player.options().subtitles == true)
        \\  assert(#zigame.player.controls() == 0)
        \\  assert(#zigame.player.controls{ control = "Jump", input = "K" } == 0)
        \\  zigame.player.reset()
        \\  zigame.player.read_aloud("A door opens")
        \\  zigame.player.read_aloud("Look out!", { now = true })
        \\  assert(not pcall(zigame.player.read_aloud))
        \\  assert(not pcall(zigame.player.read_aloud, "Look out!", true))
        \\  assert(zigame.input.device() == "keyboard" and zigame.input.device(2) == "keyboard")
        \\  assert(not pcall(zigame.input.device, 99))
        \\  assert(zigame.player.listen("keyboard") == false)
        \\  assert(not pcall(zigame.player.listen, "mouse"))
        \\  assert(not pcall(zigame.player.option, "text.colour"))
        \\  assert(not pcall(function() zigame.player.option = nil end))
        \\end
    );
    _ = try harness.spawnScript("Alone", "scripts/alone.lua");
    harness.runtime.update(0.0);
    try harness.expectNoErrors();
}

/// A game with many controls behind the calls, and nothing else.
const Crowded = struct {
    const names: [200][]const u8 = @splat("a control with quite a long name");

    fn hook(self: *Crowded) runtime_mod.ScriptRuntime.PlayerHook {
        return .{
            .ctx = self,
            .option = option,
            .setOption = setOption,
            .controls = controls,
            .reset = reset,
            .device = device,
            .listen = listen,
            .readAloud = readAloud,
        };
    }

    fn controls(_: *anyopaque, arena: std.mem.Allocator, _: *const control_rows.Asked, said: *[]const u8) ?[]const control_rows.View {
        const rows = arena.alloc(control_rows.View, names.len) catch {
            said.* = "out of memory";
            return null;
        };
        for (rows, names) |*row, name| row.* = .{ .name = name };
        return rows;
    }

    fn option(_: *anyopaque, _: u8, which: player_options.Option) f32 {
        return which.info().default;
    }
    fn setOption(_: *anyopaque, _: u8, _: player_options.Option, _: f32) void {}
    fn reset(_: *anyopaque, _: u8, _: bool, _: bool) void {}
    fn device(_: *anyopaque, _: u8) []const u8 {
        return "keyboard";
    }
    fn listen(_: *anyopaque, _: u8, _: player_settings.Device) control_listen.Answer {
        return .waiting;
    }
    fn readAloud(_: *anyopaque, _: []const u8, _: bool) void {}
};

test "player_bindings: a script that runs out of memory as it is handed the controls leaves none of ours behind" {
    var game: Crowded = .{};
    var harness: support.Harness = undefined;
    // The runtime's memory is counted: what is lost is a failed test.
    try harness.start(.{ .memory_limit_bytes = 3 * 1024 * 1024 });
    defer harness.deinit();
    harness.runtime.player_hook = game.hook();
    try harness.write("scripts/greedy.lua",
        \\function on_start(self)
        \\  -- All of it but a little for the calls below: the rows need more.
        \\  local kept, size = {}, 262144
        \\  while size >= 2048 do
        \\    local fits, piece = pcall(string.rep, "x", size)
        \\    if fits then kept[#kept + 1] = piece else size = size // 2 end
        \\  end
        \\  for _ = 1, 3 do assert(not pcall(zigame.player.controls)) end
        \\  kept = nil
        \\  assert(#zigame.player.controls() == 200)
        \\end
    );
    _ = try harness.spawnScript("Greedy", "scripts/greedy.lua");
    harness.runtime.update(0.0);
    try harness.expectNoErrors();
}
