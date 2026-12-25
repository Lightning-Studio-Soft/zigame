//! `zigame check` for fights (docs/FIGHTING.md → "Checking a fight"): every
//! moveset file parses — a bad one is named by its place in the file
//! (`moves[3].boxes[1]: frame 12 is past the move's 10 frames`) — and every
//! `Fighter` and `FightStage` in a scene points at what it needs.
//!
//! Called from `validate.zig` with its collector: `movesets` once per project,
//! `scene` from the scene pass.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const frame_data = @import("../fighting/frame_data.zig");
const system = @import("../fighting/system.zig");
const gltf = @import("../assets/gltf.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const action_map = @import("../runtime/action_map.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// What a moveset file is called.
pub const suffix = ".moves.json";

/// Every `assets/**/*.moves.json` must parse.
pub fn movesets(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project) error{OutOfMemory}!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, asset_path.assets_dir, suffix, &names);
    for (names.items) |path| try moveset(allocator, collector, project, path, path);
}

/// One moveset: read, parsed, every refusal as an error on the file.
/// `where` is the file a problem is reported against.
fn moveset(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, path: []const u8, where: []const u8) error{OutOfMemory}!void {
    const bytes = project.readFile(allocator, path, system.max_moveset_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, where, null, "cannot read the moveset {s} ({s})", .{ path, @errorName(err) }),
    };
    defer allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // A key the format does not have is read as its default: say so, and keep the file.
    for (try frame_data.unknownKeys(arena.allocator(), bytes)) |unknown| {
        const at: []const u8 = if (unknown.path.len == 0) "" else ": ";
        if (unknown.suggestion) |near| {
            try collector.add(.warn, path, null, "{s}{s}unknown key \"{s}\" (did you mean \"{s}\"?)", .{ unknown.path, at, unknown.key, near });
        } else {
            try collector.add(.warn, path, null, "{s}{s}unknown key \"{s}\"", .{ unknown.path, at, unknown.key });
        }
    }
    var diagnostic: frame_data.Diagnostic = .{};
    _ = frame_data.parse(arena.allocator(), bytes, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMoveset => {
            const at = diagnostic.pathText();
            if (at.len == 0) return collector.add(.err, path, null, "{s}", .{diagnostic.messageText()});
            return collector.add(.err, path, null, "{s}: {s}", .{ at, diagnostic.messageText() });
        },
    };
}

/// Every `Fighter` names a moveset that is there; every `FightStage` names
/// two different entities that are fighters.
pub fn scene(collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var label_buffer: [96]u8 = undefined;
    for (world.entitiesWith(components.Fighter)) |entity| {
        const fighter = world.getComponent(entity, components.Fighter) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        const path = fighter.movesetPath();
        if (path.len == 0) {
            try collector.add(.err, rel, null, "{s}: Fighter has no moveset (a *.moves.json under assets/)", .{label});
        } else if (asset_path.escapesProject(path)) {
            try collector.add(.err, rel, null, "{s}: moveset \"{s}\" leaves the project (..)", .{ label, path });
        } else if (!project.exists(path)) {
            try collector.add(.err, rel, null, "{s}: moveset \"{s}\" does not exist", .{ label, path });
        } else if (!std.mem.endsWith(u8, path, suffix)) {
            try collector.add(.warn, rel, null, "{s}: moveset \"{s}\" is not a {s} file, so check does not read it", .{ label, path, suffix });
        }
        if (!world.hasComponent(entity, components.Transform)) {
            try collector.add(.warn, rel, null, "{s}: a Fighter without a Transform fights where nobody can see it", .{label});
        }
        if (path.len > 0 and !asset_path.escapesProject(path) and project.exists(path) and std.mem.endsWith(u8, path, suffix)) {
            try clips(collector, project, world, entity, label, path, rel);
        }
    }
    for (world.entitiesWith(components.FightStage)) |entity| {
        const stage = world.getComponent(entity, components.FightStage) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        const sides = [2]struct { name: []const u8, entity: Entity }{ .{ .name = "fighter_a", .entity = stage.fighter_a }, .{ .name = "fighter_b", .entity = stage.fighter_b } };
        for (sides) |side| {
            if (side.entity == sparse_set.null_entity) {
                try collector.add(.err, rel, null, "{s}: FightStage.{s} names no entity", .{ label, side.name });
            } else if (!world.isAlive(side.entity)) {
                try collector.add(.err, rel, null, "{s}: FightStage.{s} names entity {d}, which is not in the scene", .{ label, side.name, side.entity });
            } else if (!world.hasComponent(side.entity, components.Fighter)) {
                try collector.add(.err, rel, null, "{s}: FightStage.{s} names entity {d}, which has no Fighter", .{ label, side.name, side.entity });
            }
        }
        if (stage.fighter_a == stage.fighter_b and stage.fighter_a != sparse_set.null_entity) {
            try collector.add(.err, rel, null, "{s}: FightStage names the same fighter twice", .{label});
        }
        const a = world.getComponent(stage.fighter_a, components.Fighter);
        const b = world.getComponent(stage.fighter_b, components.Fighter);
        if (a != null and b != null and stage.fighter_a != stage.fighter_b and readsTheSame(a.?, b.?) and
            !(stage.training and stage.dummy != .player))
        {
            try collector.add(.warn, rel, null, "{s}: both its fighters answer to player {d}, so one person's controls move them both: give one Fighter player {d}", .{ label, a.?.player, if (a.?.player == 1) @as(u8, 2) else 1 });
        }
        if (a != null and b != null and stage.fighter_a != stage.fighter_b) {
            try controls(collector, project, world, stage, rel);
        }
        if (stage.start_distance > stage.max_distance) {
            try collector.add(.warn, rel, null, "{s}: FightStage starts the fighters {d:.2} m apart, past its max_distance {d:.2} m (they are pulled in on the first frame)", .{ label, stage.start_distance, stage.max_distance });
        }
    }
}

/// Whether two fighters answer to the very same actions (docs/FIGHTING.md →
/// "In a scene"): one player's, under one prefix.
fn readsTheSame(a: *const components.Fighter, b: *const components.Fighter) bool {
    return a.player == b.player and std.mem.eql(u8, a.inputPrefix(), b.inputPrefix());
}

/// **Every fighter a person drives can be driven** (docs/FIGHTING.md → "Two
/// people"): the names it reads (`readInput`: its plain ones unless it shares
/// a player under a prefix, its prefixed ones) are actions the input map
/// declares; and with two or more people at the machine, one of them is on a
/// gamepad button or stick, so the controller of its player moves it. A
/// training dummy that is not the player's is the dummy's to drive.
fn controls(collector: anytype, project: *const project_mod.Project, world: *const World, stage: *const components.FightStage, rel: []const u8) error{OutOfMemory}!void {
    var arena_state = std.heap.ArenaAllocator.init(collector.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = project.readFile(arena, "project.json", 1 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // the manifest check reports it
    };
    const map = action_map.fromManifestJson(arena, manifest) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return,
    };
    const entities = [2]Entity{ stage.fighter_a, stage.fighter_b };
    for (entities, 0..) |entity, index| {
        if (index == 1 and stage.training and stage.dummy != .player) continue;
        const fighter = world.getComponent(entity, components.Fighter) orelse continue;
        const other = world.getComponent(entities[1 - index], components.Fighter) orelse continue;
        const prefix = fighter.inputPrefix();
        const plain = fighter.player != other.player or prefix.len == 0;

        // The four directions and the moveset's buttons (its defaults when
        // the file does not parse: the moveset pass says why).
        var names: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "left", "right", "up", "down" }) |name| try names.append(arena, name);
        if (project.readFile(arena, fighter.movesetPath(), system.max_moveset_bytes)) |bytes| {
            var diagnostic: frame_data.Diagnostic = .{};
            if (frame_data.parse(arena, bytes, &diagnostic)) |set| {
                for (0..set.buttons.len) |button| {
                    var scratch: [1]u8 = undefined;
                    try names.append(arena, try arena.dupe(u8, set.actionFor(button, &scratch)));
                }
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;

        var read: std.ArrayList([]const u8) = .empty;
        for (names.items) |name| {
            if (plain) try read.append(arena, name);
            if (prefix.len > 0) try read.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, name }));
        }
        var declared: usize = 0;
        var on_pad = false;
        for (read.items) |name| {
            const action = map.find(name) orelse continue;
            declared += 1;
            for (action.slice()) |binding| on_pad = on_pad or binding.source == .button or binding.source == .axis;
        }
        var label_buffer: [96]u8 = undefined;
        const label = labelOf(world, entity, &label_buffer);
        if (declared == 0) {
            // A game that drives its fighters from Lua on purpose (Run 9's
            // Afterimage routes every press itself) is not told so on every
            // check: a warning that is always there is one the agent learns
            // to skip. Only when nothing moves this fighter.
            if (try scriptsDriveFighters(arena, project, world)) continue;
            try collector.add(.warn, rel, null, "{s}: the input map declares none of the actions this Fighter reads ({s}, {s} …) and no script calls zigame.fight.set_input, so nothing moves it: declare them under \"input\" in project.json, or fix its input_prefix", .{ label, read.items[0], read.items[read.items.len - 1] });
        } else if (map.local_players >= 2 and fighter.player >= 1 and fighter.player <= map.local_players and !on_pad) {
            try collector.add(.warn, rel, null, "{s}: player {d}'s controller drives nothing on this Fighter: none of its actions ({s} …) is bound to a gamepad button or stick", .{ label, fighter.player, read.items[read.items.len - 1] });
        }
    }
}

/// Longest script read looking for `zigame.fight.set_input`.
const max_script_bytes: usize = 1 << 20;

/// **Does a script move fighters itself?** Whether any script the scene runs,
/// or any under `scripts/` (its modules), calls `zigame.fight.set_input`
/// (docs/FIGHTING.md → "Checking a fight"). Read as text, the way `check`
/// reads raw key reads: the name `set_input` as a word in code, a comment's
/// mention not counted. Which fighter it drives is the script's business at
/// run time, so this answers for the project, not for one fighter.
fn scriptsDriveFighters(arena: std.mem.Allocator, project: *const project_mod.Project, world: *const World) error{OutOfMemory}!bool {
    var paths: std.ArrayList([]u8) = .empty;
    try asset_usage.listFiles(arena, project, "scripts", ".lua", &paths);
    for (world.entitiesWith(components.ScriptComponent)) |entity| {
        const script = world.getComponent(entity, components.ScriptComponent) orelse continue;
        const path = script.getPath();
        if (path.len == 0 or asset_path.escapesProject(path)) continue;
        try paths.append(arena, try arena.dupe(u8, path));
    }
    for (paths.items) |path| {
        const source = project.readFile(arena, path, max_script_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (callsSetInput(source)) return true;
    }
    return false;
}

/// `set_input` as a whole word on a line's code (before any `--`).
pub fn callsSetInput(source: []const u8) bool {
    const word = "set_input";
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |whole| {
        const code = whole[0 .. std.mem.indexOf(u8, whole, "--") orelse whole.len];
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, word)) |at| : (from = at + word.len) {
            const before_ok = at == 0 or !isWordByte(code[at - 1]);
            const after = at + word.len;
            const after_ok = after == code.len or !isWordByte(code[after]);
            if (before_ok and after_ok) return true;
        }
    }
    return false;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Models a fighter's pose is written to, at most.
const max_models: usize = 8;

/// **Every clip the moveset names is in the fighter's model**: the glTF of
/// each `MeshRenderer` that an `Animator` plays, on the fighter's entity or a
/// child — the ones the fight poses (docs/FIGHTING.md → "Animation"). A
/// state or a move whose clip the model lacks shows the rest pose, so each
/// missing clip is a warning naming it and where the moveset names it. A
/// model that will not load is the mesh check's to report.
fn clips(collector: anytype, project: *const project_mod.Project, world: *const World, entity: Entity, label: []const u8, moveset_path: []const u8, rel: []const u8) error{OutOfMemory}!void {
    const allocator = collector.allocator;
    var models: [max_models][]const u8 = undefined;
    var count: usize = 0;
    const children = world.getChildren(entity) orelse &[_]Entity{};
    for ([_][]const Entity{ &.{entity}, children }) |group| {
        for (group) |candidate| {
            if (world.getComponent(candidate, components.Animator) == null) continue;
            const renderer = world.getComponent(candidate, components.MeshRenderer) orelse continue;
            const model = asset_path.parseRef(renderer.getMesh()).path;
            if (asset_path.kindOf(model) != .gltf) continue;
            var seen = false;
            for (models[0..count]) |earlier| seen = seen or std.mem.eql(u8, earlier, model);
            if (seen or count == max_models) continue;
            models[count] = model;
            count += 1;
        }
    }
    if (count == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = project.readFile(arena, moveset_path, system.max_moveset_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // the moveset pass reports it
    };
    var diagnostic: frame_data.Diagnostic = .{};
    const set = frame_data.parse(arena, bytes, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMoveset => return, // the moveset pass reports it
    };

    for (models[0..count]) |model_path| {
        if (asset_path.escapesProject(model_path) or !project.exists(model_path)) continue;
        const absolute = project.resolve(arena, model_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => continue,
        };
        var model = gltf.loadFile(allocator, absolute, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer model.deinit();
        try kept_clips.addTo(.disk, allocator, absolute, model_path, &model);
        // Each missing clip once, where the moveset first names it (landing,
        // thrown and ko fall back to the clips of crouch, hitstun, knockdown).
        var reported: std.ArrayList([]const u8) = .empty;
        inline for (frame_data.animation_states) |state| {
            const name = @field(set.animation, state).name;
            if (model.findAnimation(name) == null and !contains(reported.items, name)) {
                try reported.append(arena, name);
                try collector.add(.warn, rel, null, "{s}: its model {s} has no clip \"{s}\" (animation.{s} in {s}); that state shows the rest pose", .{ label, model_path, name, state, moveset_path });
            }
        }
        for (set.moves, 0..) |move, index| {
            const name = move.clipName();
            if (model.findAnimation(name) == null and !contains(reported.items, name)) {
                try reported.append(arena, name);
                try collector.add(.warn, rel, null, "{s}: its model {s} has no clip \"{s}\" (moves[{d}] {s} in {s}); that move shows the rest pose", .{ label, model_path, name, index, move.name, moveset_path });
            }
        }
    }
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("fight_check_tests.zig");
}
