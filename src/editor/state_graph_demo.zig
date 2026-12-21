//! **A machine to measure the state graph with** (`zigame ui dump --pane
//! graph`, the fixtures and the tests): eight states over the `Animator` and
//! an `Arms` layer, transitions from a state, back and from "*", caught in the
//! middle of a cross-fade from Idle to Walk with an attack playing on the
//! arms. Made by hand, so a dump needs no project, no model and no play.
const std = @import("std");
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");
const live_mod = @import("state_graph_live.zig");

const machine_mod = animation.states_machine;
const Machine = machine_mod.Machine;

/// The puppet's clips (`animation/puppet_fixture.zig`), so a real session
/// can play the same file.
pub const json =
    \\{
    \\  "parameters": [
    \\    { "name": "speed" },
    \\    { "name": "grounded", "kind": "bool", "value": 1 },
    \\    { "name": "jump", "kind": "trigger" },
    \\    { "name": "attack", "kind": "trigger" },
    \\    { "name": "block", "kind": "bool" }
    \\  ],
    \\  "states": [
    \\    { "name": "Idle", "clip": "Stand" },
    \\    { "name": "Walk", "clip": "Walk" },
    \\    { "name": "Run", "clip": "Walk", "speed": 2 },
    \\    { "name": "Jump", "clip": "Lunge", "loop": false },
    \\    { "name": "Fall", "clip": "Stand", "speed": 0.5 },
    \\    { "name": "Rest", "layer": "Arms", "clip": "" },
    \\    { "name": "Attack", "layer": "Arms", "clip": "Slash", "loop": false },
    \\    { "name": "Block", "layer": "Arms", "clip": "Slash", "speed": 0.5 }
    \\  ],
    \\  "transitions": [
    \\    { "from": "Idle", "to": "Walk", "when": "speed > 0.1", "fade": 0.2 },
    \\    { "from": "Walk", "to": "Idle", "when": "speed <= 0.1", "fade": 0.2 },
    \\    { "from": "Walk", "to": "Run", "when": "speed > 3", "fade": 0.25 },
    \\    { "from": "Run", "to": "Walk", "when": "speed <= 3", "fade": 0.25 },
    \\    { "from": "*", "to": "Jump", "when": "jump, grounded", "fade": 0.1 },
    \\    { "from": "Jump", "to": "Fall", "when": "finished" },
    \\    { "from": "*", "to": "Fall", "when": "!grounded", "fade": 0.2 },
    \\    { "from": "Fall", "to": "Idle", "when": "grounded", "fade": 0.1 },
    \\    { "from": "Rest", "to": "Attack", "when": "attack", "fade": 0.05 },
    \\    { "from": "Attack", "to": "Rest", "when": "finished", "fade": 0.2 },
    \\    { "from": "Rest", "to": "Block", "when": "block", "fade": 0.1 },
    \\    { "from": "Block", "to": "Rest", "when": "!block", "fade": 0.1 }
    \\  ],
    \\  "events": [
    \\    { "state": "Walk", "time": 0.5, "name": "step" },
    \\    { "state": "Fall", "name": "airborne" },
    \\    { "state": "Attack", "time": 0.25, "name": "hit" }
    \\  ]
    \\}
;

pub const path = "assets/animations/hero.states.json";
pub const title = "Hero";

/// The machine, parsed (`allocator` is only the parser's scratch).
pub fn machine(allocator: std.mem.Allocator) machine_mod.ParseError!Machine {
    var parsed: Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(allocator, json, &parsed, &diag);
    return parsed;
}

/// Frame 412 of a run: Idle → Walk 40 % of the way, an attack on the arms.
pub fn live() live_mod.Live {
    var result: live_mod.Live = .{ .playing = true };
    const states = &result.states;
    states.setMachine(path);
    _ = states.setParameter("speed", 1.4);
    states.steps = 412;
    const base = states.addLayer("").?;
    base.setState("Walk");
    base.time = 0.08;
    base.setFrom("Idle");
    base.from_time = 1.37;
    base.fade = 0.2;
    base.fade_time = 0.08;
    base.started = true;
    const arms = states.addLayer("Arms").?;
    arms.setState("Attack");
    arms.time = 0.31;
    arms.started = true;
    states.remember(taken(380, 1, 8, "Rest", "Attack"));
    states.remember(taken(407, 0, 0, "Idle", "Walk"));
    result.events[0] = note(400, "hit", "Attack", "Arms");
    result.events[1] = note(372, "step", "Walk", "");
    result.event_count = 2;
    return result;
}

fn taken(step: u32, row: u8, transition: u16, from: []const u8, to: []const u8) components.animation_states_mod.Taken {
    var row_taken: components.animation_states_mod.Taken = .{ .step = step, .row = row, .transition = transition };
    @memcpy(row_taken.from[0..from.len], from);
    row_taken.from_len = @intCast(from.len);
    @memcpy(row_taken.to[0..to.len], to);
    row_taken.to_len = @intCast(to.len);
    return row_taken;
}

fn note(step: u32, name: []const u8, state: []const u8, layer: []const u8) live_mod.EventNote {
    var log: @import("../ops/animation_graph_ops.zig").EventLog = .{};
    log.note(1, 1, step, name, state, layer);
    return log.notes[0];
}

/// **The demo as the sheet shows it**, owned in one allocation: what
/// `zigame ui dump --pane graph` and the fixtures open the sheet on.
pub const Shown = struct {
    machine: Machine,
    live: live_mod.Live,

    pub fn create(allocator: std.mem.Allocator) !*Shown {
        const shown = try allocator.create(Shown);
        errdefer allocator.destroy(shown);
        shown.* = .{ .machine = try machine(allocator), .live = live() };
        return shown;
    }

    pub fn destroy(self: *Shown, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    /// What the sheet draws instead of a session's character.
    pub fn fixed(self: *const Shown) @import("state_graph_sheet.zig").Fixed {
        return .{ .machine = &self.machine, .live = &self.live, .title = title, .path = path };
    }
};
