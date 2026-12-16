//! Fuzz target: a fighter moveset (`*.moves.json`, `fighting/frame_data.zig`)
//! — a project asset read at load time and by `zigame check`. What parses is
//! walked the way the fighting system walks it: command order, move lookup,
//! button bits, action names, startup/active/recovery/advantage and combo
//! scaling.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const frame_data = @import("../../fighting/frame_data.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A fighter's `*.moves.json` (`fighting/frame_data.zig`).
pub const target = Target{
    .name = "moves",
    .format = .json,
    .run = runMoves,
    .dictionary = &.{
        "name",       "health",           "meter_max",      "walk_forward",
        "walk_back",  "jump_velocity",    "jump_forward",   "gravity",
        "friction",   "knockdown_frames", "landing_frames", "buttons",
        "actions",    "standing",         "crouching",      "airborne",
        "hurt",       "push",             "hit",            "throw",
        "scaling",    "full_hits",        "step",           "minimum",
        "animation",  "moves",            "command",        "level",
        "normal",     "command_normal",   "special",        "super",
        "from",       "frames",           "boxes",          "kind",
        "box",        "damage",           "chip",           "hitstun",
        "blockstun",  "hitstop",          "pushback",       "guard",
        "mid",        "high",             "low",            "unblockable",
        "knockdown",  "launch",           "meter_gain",     "impact_frames",
        "cancels",    "into",             "on",             "block",
        "whiff",      "movement",         "dx",             "dy",
        "meter_cost", "tech_window",      "invincible",     "clip",
        "hold",       "236L",             "623H",           "236S",
        "LM",
    },
};

fn runMoves(allocator: Allocator, input: []const u8) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var diagnostic: frame_data.Diagnostic = .{};
    const moveset = try frame_data.parse(arena.allocator(), input, &diagnostic);

    if (moveset.order.len != moveset.moves.len) {
        return common.oracle("moves: order length differs from moves length", input, "");
    }
    for (moveset.order) |move_index| {
        if (move_index >= moveset.moves.len) {
            return common.oracle("moves: order contains out-of-range move index", input, "");
        }
    }
    for (moveset.moves) |move| {
        if (moveset.find(move.name) == null) {
            return common.oracle("moves: parsed move is not found by its own name", move.name, "");
        }
        _ = move.clipName();
        _ = move.invincibleOn(1);
        _ = move.invincibleOn(move.total);
        _ = move.startup();
        _ = move.active();
        _ = move.recovery();
        _ = move.advantage(false);
        _ = move.advantage(true);
    }
    var action_scratch: [1]u8 = undefined;
    for (moveset.buttons, 0..) |letter, index| {
        if (moveset.buttonBit(letter) == null) {
            return common.oracle("moves: parsed button letter has no bit", moveset.buttons, "");
        }
        _ = moveset.actionFor(index, &action_scratch);
    }
    _ = moveset.scaling.percent(1);
    _ = moveset.scaling.percent(10);
}
