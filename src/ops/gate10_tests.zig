//! **The Phase 10 gate, as a test.** (docs/TESTING.md)
//!
//! The gate reads: *from the top-down template a non-developer builds a
//! collect-and-avoid game with the drawer only — a `PlayerController` preset,
//! three `Mover` enemies on waypoints, ten `Collectible`s feeding `{coins}` on a
//! label, a `Trigger` that loads a win scene, music with a fade, gamepad works —
//! then asks the agent for one custom Lua behaviour on top, tweaks its speed
//! field from the drawer, and `zigame run` plays the result standalone.*
//!
//! Everything in that sentence is a **step** below, and every step is driven
//! through `ops` — the drawer's own door — so the file is the whole gate from
//! day one. A step a later stream owns `SkipZigTest`s with that stream named in
//! the reason, and the file shrinks its skips as those streams land: stream 2
//! took the `Mover`, music and damage steps, stream 3 the `PlayerController`,
//! the gamepad, standalone play, the input map and save/load, and only the
//! drawer-only build (step 15) is still waiting on stream 4. Nothing here is
//! written by hand twice: the same scenario runs three times for the
//! byte-identical check, and the mutation checks break the variable
//! substitution, the dead zone and the `Persist` marker on purpose and assert
//! the steps that depend on them go red.
//!
//! Written **before** the components it drives (2026-09-05): the first run was
//! `error.InvalidComponent` on `Variables`, which is what a gate written first
//! looks like.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");
const serialization = @import("../scene/serialization.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Frames per stepped second (the fixed step every `step` op uses).
const fps: u32 = 60;

/// A throwaway **top-down** project, opened with its default scene loaded. The
/// gate builds its game on top of the template exactly as a person would: it
/// keeps the template's player, camera and HUD, and adds components.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Gate", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Gate) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Gate) api.Ops {
        return self.session.ops();
    }

    /// The entity with this name, or a failure naming it.
    fn find(self: *Gate, name: []const u8) !Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        std.debug.print("no entity called \"{s}\"\n", .{name});
        return error.NoSuchEntity;
    }

    fn set(self: *Gate, entity: Entity, component: []const u8, fields_json: []const u8) !void {
        return self.ops().setComponent(.{ .entity = entity, .component = component, .fields_json = fields_json });
    }

    fn spawn(self: *Gate, name: []const u8, components_json: []const u8) !Entity {
        return self.ops().spawn(.{ .name = name, .components_json = components_json });
    }

    fn play(self: *Gate) !void {
        return self.ops().setPlayState(.playing);
    }

    /// Step `seconds` worth of frames at the fixed step.
    fn stepSeconds(self: *Gate, seconds: f32) !void {
        const frames: u32 = @intFromFloat(@round(seconds * @as(f32, @floatFromInt(fps))));
        return self.ops().step(@max(frames, 1));
    }

    /// A game variable's value, read through the `get_variables` door the drawer
    /// and the agent use.
    fn variable(self: *Gate, name: []const u8) !f64 {
        const list = try self.ops().getVariables(allocator);
        defer Session.freeVariables(allocator, list);
        for (list) |row| {
            if (std.mem.eql(u8, row.name, name)) return row.number;
        }
        std.debug.print("no variable called \"{s}\"\n", .{name});
        return error.NoSuchVariable;
    }

    /// **What the player reads on screen**: the Label's text after `{name}`
    /// substitution, which is what the HUD draws (docs/HUD.md).
    fn labelText(self: *Gate, entity_name: []const u8) ![]const u8 {
        const entity = try self.find(entity_name);
        const label = self.session.world.getComponent(entity, components.Label) orelse return error.NoLabel;
        return label.getText();
    }

    fn eventCount(self: *Gate, kind: []const u8) !usize {
        const list = try self.ops().events(allocator, .{ .kind = kind, .max = 500 });
        defer Session.freeEventRecords(allocator, list);
        return list.len;
    }

    /// Whether the trace holds an event of `kind` whose detail mentions `needle`.
    fn sawEvent(self: *Gate, kind: []const u8, needle: []const u8) !bool {
        const list = try self.ops().events(allocator, .{ .kind = kind, .max = 500 });
        defer Session.freeEventRecords(allocator, list);
        for (list) |record| {
            if (std.mem.indexOf(u8, record.detail_json, needle) != null) return true;
        }
        return false;
    }

    /// The three script-driven pickups the template ships, out of the way: the
    /// gate counts its own ten and nothing else.
    fn clearTemplatePickups(self: *Gate) !void {
        var doomed: [8]Entity = undefined;
        var count: usize = 0;
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            const tag = self.session.world.getComponent(entity, components.Tag) orelse continue;
            if (!std.mem.eql(u8, tag.slice(), "pickup")) continue;
            if (count == doomed.len) break;
            doomed[count] = entity;
            count += 1;
        }
        for (doomed[0..count]) |entity| try self.ops().destroy(entity);
    }
};

/// How many collectibles are still standing in the live world.
fn countCollectibles(gate: *Gate) usize {
    var found: usize = 0;
    var iter = gate.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (gate.session.world.getComponent(entity, components.Collectible) != null) found += 1;
    }
    return found;
}

/// The ten collectibles, in a line the player walks along when it holds "right".
/// 0.6 m apart from x = 0.4, so 1.2 s of walking covers all ten.
fn placeTenCollectibles(gate: *Gate) !void {
    for (0..10) |index| {
        const x = 0.4 + 0.6 * @as(f32, @floatFromInt(index));
        const json = try std.fmt.allocPrint(allocator,
            \\{{"Transform":{{"position":[{d},0.4,0]}},
            \\  "MeshRenderer":{{"mesh":"sphere","material":"gold"}},
            \\  "Collectible":{{"collector_tag":"player","radius":0.5,"variable":"coins","amount":1}}}}
        , .{x});
        defer allocator.free(json);
        _ = try gate.spawn("Coin", json);
    }
}

// ─── Step 1: ten Collectibles feed {coins} on a Label ───────────────────────

/// The counting half of the gate, as a function so the determinism run and the
/// mutation check drive exactly the same scenario. `label_text` is what the
/// Counter's `Label.text` is set to before playing.
fn runCountingStep(gate: *Gate, label_text: []const u8) !void {
    try gate.clearTemplatePickups();
    // The template counts its own three pickups from a script; the gate's game
    // counts ten `Collectible`s with no Lua at all, so the script goes. That is
    // the Phase 10 claim in one line.
    try gate.ops().removeComponent(try gate.find("Counter"), "Script");
    const game = try gate.find("Game");
    // The template ships the variables; the gate's game has ten coins to find.
    try gate.set(game, "Variables",
        \\{"vars":[{"name":"coins","number":0,"description":"Coins collected"},
        \\         {"name":"total","number":10,"description":"How many there are"}]}
    );
    const counter = try gate.find("Counter");
    const json = try std.fmt.allocPrint(allocator, "{{\"text\":{f}}}", .{std.json.fmt(label_text, .{})});
    defer allocator.free(json);
    try gate.set(counter, "Label", json);
    try placeTenCollectibles(gate);

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 90 });
    try gate.stepSeconds(1.6);
}

test "gate 10 step 1: ten Collectibles feed {coins} and the Label shows the count" {
    var gate = try Gate.init();
    defer gate.deinit();

    try runCountingStep(&gate, "Coins: {coins} / {total}");

    try expectEqual(@as(f64, 10), try gate.variable("coins"));
    // What the player reads, after substitution: the HUD draws exactly this.
    try expectEqualStrings("Coins: 10 / 10", try gate.labelText("Counter"));
    // Ten collects and ten variable changes are in the trace, with frames on them.
    try expectEqual(@as(usize, 10), try gate.eventCount("variable_changed"));
    try expect(try gate.sawEvent("variable_changed", "\"coins\""));
    // The collectibles removed themselves.
    var left: usize = 0;
    var iter = gate.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (gate.session.world.getComponent(entity, components.Collectible) != null) left += 1;
    }
    try expectEqual(@as(usize, 0), left);
}

// ─── Step 2: a Trigger fires on enter, and its reaction loads a scene ───────

test "gate 10 step 2: a Trigger fires on enter and its reaction runs" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    _ = try gate.spawn("Gate",
        \\{"Transform":{"position":[3,0.5,0]},
        \\ "Trigger":{"size":[1,1,1],"filter_tag":"player",
        \\   "reactions":[{"on":"enter","do":"emit_event","target":"gate:reached"},
        \\                {"on":"enter","do":"add_to_variable","target":"coins","value":"7"}]}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.2);

    try expect(try gate.eventCount("trigger_enter") >= 1);
    try expect(try gate.sawEvent("script_event", "gate:reached"));
    try expectEqual(@as(f64, 7), try gate.variable("coins"));
}

test "gate 10 step 2b: the Trigger's reaction loads the win scene" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    try gate.session.project.writeFile("scenes/win.json",
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "You win", "parent": null, "components": {
        \\        "Label": { "text": "You win!", "size": 64 } } }
        \\  ]
        \\}
        \\
    );
    _ = try gate.spawn("Finish",
        \\{"Transform":{"position":[3,0.5,0]},
        \\ "Trigger":{"size":[1,1,1],"filter_tag":"player",
        \\   "reactions":[{"on":"enter","do":"load_scene","target":"scenes/win.json"}]}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.2);

    // The win scene is the open scene now, and a scene load stops play (the
    // file is the truth, the play snapshot is dropped — docs/PROJECT_FORMAT.md).
    _ = try gate.find("You win");
    try expectEqual(api.PlayState.stopped, gate.ops().getPlayState());
}

// ─── Step 3: a Timer with a reaction ───────────────────────────────────────

test "gate 10 step 3: a Timer fires once and its reaction adds to a variable" {
    var gate = try Gate.init();
    defer gate.deinit();
    const game = try gate.find("Game");
    try gate.set(game, "Variables", "{\"vars\":[{\"name\":\"coins\",\"number\":0}]}");
    try gate.set(game, "Timer",
        \\{"duration":0.5,"mode":"once","running":true,
        \\ "reactions":[{"on":"timer","do":"add_to_variable","target":"coins","value":"5"}]}
    );

    try gate.play();
    try gate.stepSeconds(0.3);
    try expectEqual(@as(f64, 0), try gate.variable("coins"));
    try gate.stepSeconds(0.4);
    try expectEqual(@as(f64, 5), try gate.variable("coins"));
    // `once` means once: another second changes nothing.
    try gate.stepSeconds(1.0);
    try expectEqual(@as(f64, 5), try gate.variable("coins"));
    try expect(try gate.sawEvent("script_event", "timer"));
}

// ─── Step 4: a Lifetime destroys, and reacts on the way out ────────────────

test "gate 10 step 4: a Lifetime destroys the entity and its death reaction runs" {
    var gate = try Gate.init();
    defer gate.deinit();
    const game = try gate.find("Game");
    try gate.set(game, "Variables", "{\"vars\":[{\"name\":\"coins\",\"number\":0}]}");

    const spark = try gate.spawn("Spark",
        \\{"Transform":{"position":[0,1,0]},
        \\ "Lifetime":{"seconds":0.25,
        \\   "reactions":[{"on":"death","do":"add_to_variable","target":"coins","value":"3"},
        \\                {"on":"death","do":"emit_event","target":"spark:gone"}]}}
    );

    try gate.play();
    try gate.stepSeconds(0.1);
    try expect(gate.session.world.isAlive(spark));
    try gate.stepSeconds(0.3);

    try expect(!gate.session.world.isAlive(spark));
    try expectEqual(@as(f64, 3), try gate.variable("coins"));
    try expect(try gate.sawEvent("script_event", "spark:gone"));
}

// ─── Step 5: a script-declared field, in the scene file and in the drawer ──

/// A behaviour an agent would write, with one number a person can tweak.
const tuned_lua =
    \\zigame.fields { speed = { 5, min = 0, max = 20, desc = "metres per second" } }
    \\
    \\function on_update(self, dt)
    \\  local position = self:get("Transform").position
    \\  self:set("Transform", { position = { x = position.x + self.fields.speed * dt } })
    \\end
    \\
;

test "gate 10 step 5: a script field is in the registry, in the scene file, and settable" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.session.project.writeFile("scripts/tuned.lua", tuned_lua);

    const drifter = try gate.spawn("Drifter",
        \\{"Transform":{"position":[0,1,0]},
        \\ "Script":{"path":"scripts/tuned.lua"}}
    );

    // The declared default is the value the drawer and the agent see.
    {
        const detail = try gate.ops().getEntity(allocator, drifter);
        defer Session.freeEntityDetail(allocator, detail);
        try expect(std.mem.indexOf(u8, detail.components_json, "\"speed\": 5") != null);
    }

    // A person drags the slider: one `set_component`, and the value lives in
    // the scene file, never in the script.
    try gate.set(drifter, "Script", "{\"speed\":12}");
    try gate.ops().saveScene("scenes/main.json");
    const scene = try gate.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"speed\": 12") != null);
    const script = try gate.session.project.readFile(allocator, "scripts/tuned.lua", 1 << 20);
    defer allocator.free(script);
    try expect(std.mem.indexOf(u8, script, "12") == null);

    // The declared range is enforced — 20 is in, a hair over is not — and the
    // refusal leaves the value alone.
    try gate.set(drifter, "Script", "{\"speed\":20}");
    try std.testing.expectError(error.InvalidField, gate.set(drifter, "Script", "{\"speed\":20.001}"));
    try std.testing.expectError(error.InvalidField, gate.set(drifter, "Script", "{\"speed\":-1}"));
    try gate.set(drifter, "Script", "{\"speed\":12}");

    // ...and the diagnostic names the range, in the words the drawer and the
    // agent both get (the ops layer puts this message in the log).
    {
        const meta = gate.session.registry.getMetaByName("Script").?;
        const ptr = gate.session.world.getComponentByMetaMut(drifter, meta).?;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"speed\":99}", .{});
        defer parsed.deinit();
        var diag = serialization.Diag{};
        try std.testing.expectError(
            error.InvalidValue,
            serialization.applyComponentJsonRegistryDiag(&gate.session.registry, meta, ptr, parsed.value, &diag),
        );
        try expect(std.mem.indexOf(u8, diag.message(), "between 0 and 20") != null);
    }

    // And Lua reads it: 12 m/s for a fifth of a second is about 2.4 m.
    try gate.play();
    try gate.stepSeconds(0.2);
    const moved = gate.session.world.getComponent(drifter, components.Transform).?.position[0];
    try expect(moved > 2.0 and moved < 2.8);
}

// ─── Step 6: every component and every field documents itself ─────────────

test "gate 10 step 6: every component and every field carries a description" {
    var gate = try Gate.init();
    defer gate.deinit();

    var missing: usize = 0;
    for (gate.session.registry.allMetas()) |*meta| {
        if (meta.description.len == 0) {
            std.debug.print("component {s} has no description\n", .{meta.name});
            missing += 1;
        }
        for (meta.fields) |field| {
            if (field.tooltip.len != 0) continue;
            std.debug.print("{s}.{s} has no description\n", .{ meta.name, field.name });
            missing += 1;
        }
    }
    try expectEqual(@as(usize, 0), missing);

    // The same words reach the agent through the schema.
    const text = try gate.ops().schema(allocator, "Spinner");
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "Degrees per second") != null);
}

// ─── Step 7: three runs, byte-identical ───────────────────────────────────

test "gate 10 step 7: three runs of the counting step agree on every byte" {
    var previous: ?[]u8 = null;
    defer if (previous) |bytes| allocator.free(bytes);
    var digest: u64 = 0;
    for (0..3) |run| {
        var gate = try Gate.init();
        defer gate.deinit();
        try runCountingStep(&gate, "Coins: {coins} / {total}");

        const state = try gate.ops().getState(allocator, .{});
        defer Session.freeStateResult(allocator, state);
        if (run == 0) digest = state.digest else if (state.digest != digest) {
            std.debug.print("run {d}: digest {x} != {x}\n", .{ run, state.digest, digest });
            return error.NotDeterministic;
        }

        try gate.ops().saveScene("scenes/run.json");
        const scene = try gate.session.project.readFile(allocator, "scenes/run.json", 1 << 20);
        if (previous) |earlier| {
            defer allocator.free(scene);
            if (!std.mem.eql(u8, earlier, scene)) {
                std.debug.print("run {d} wrote a different scene than the one before it\n", .{run});
                return error.SceneNotDeterministic;
            }
        } else previous = scene;
    }
}

// ─── Step 8: the mutation check ───────────────────────────────────────────

test "gate 10 step 8: the mutation check — break the substitution and step 1 goes red" {
    var gate = try Gate.init();
    defer gate.deinit();

    // One letter wrong in the binding. The counting still works (the coins are
    // real), but the label the player reads no longer says what step 1 asserts,
    // and `check` says so by name.
    try runCountingStep(&gate, "Coins: {coinz} / {total}");

    try expectEqual(@as(f64, 10), try gate.variable("coins"));
    const shown = try gate.labelText("Counter");
    try expect(!std.mem.eql(u8, shown, "Coins: 10 / 10"));
    try expect(std.mem.indexOf(u8, shown, "{coinz}") != null);

    try gate.ops().saveScene("scenes/main.json");
    const result = try gate.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var named_it = false;
    for (result.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "coinz") != null) named_it = true;
    }
    try expect(named_it);
}

// ─── The steps stream 3 filled in ─────────────────────────────────────────
//
// The person's half of the game: the thing they drive, what drives it, and
// being able to stop and come back. Every one of them was red first — step 9
// as `set_component: unknown component: PlayerController`, steps 26 to 28 as
// `no field or member function named 'setInputMap'`.

// ─── Step 9: a PlayerController preset drives the player ──────────────────

/// The gate's player, tuned for the steps below. The top-down template already
/// ships a `PlayerController` on a `CharacterBody` over a ground collider — one
/// component instead of forty lines of Lua, which is the Phase 10 claim — so
/// this only sets the numbers the assertions are written against.
fn makePlayerCharacter(gate: *Gate) !Entity {
    const player = try gate.find("Player");
    try gate.set(player, "Transform", "{\"position\":[0,0.6,0]}");
    try gate.set(player, "CharacterBody", "{\"radius\":0.3,\"height\":1,\"lock_2d\":false}");
    try gate.set(player, "PlayerController",
        \\{"preset":"top_down","speed":5,"acceleration":40,"rotate_to_move":true}
    );
    return player;
}

test "gate 10 step 9: a PlayerController preset walks the player, with no script" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.0);

    const moved = gate.session.world.getComponent(player, components.Transform).?.position;
    // 5 m/s with a short ramp: real ground covered, and only on the axis asked
    // for — a top-down preset does not drift.
    try expect(moved[0] > 3.0);
    try expect(@abs(moved[2]) < 0.2);
    // It said so: `moved` fires when it starts walking, not every frame.
    try expect(try gate.sawEvent("script_event", "moved"));
    // `rotate_to_move` turned it to face where it is going (+X).
    const facing = gate.session.world.getComponent(player, components.Transform).?.forward();
    try expect(facing[0] > 0.85);

    // Let go and it stops rather than sliding forever.
    try gate.stepSeconds(0.6);
    const stopped = gate.session.world.getComponent(player, components.Transform).?.position;
    try gate.stepSeconds(0.4);
    const later = gate.session.world.getComponent(player, components.Transform).?.position;
    try expect(@abs(later[0] - stopped[0]) < 0.05);
}

test "gate 10 step 9b: the platformer preset jumps, and lands" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);
    try gate.set(player, "CharacterBody", "{\"lock_2d\":true}");
    try gate.set(player, "PlayerController",
        \\{"preset":"platformer","speed":6,"jump_height":1.5,"coyote_time":0.12,"jump_buffer":0.12}
    );

    try gate.play();
    // Land first, so the jump is a jump and not a fall.
    try gate.stepSeconds(0.4);
    const ground_y = gate.session.world.getComponent(player, components.Transform).?.position[1];

    try gate.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .press, .frames = 20 });
    try gate.stepSeconds(0.35);
    const top = gate.session.world.getComponent(player, components.Transform).?.position[1];
    try expect(top > ground_y + 0.7);
    try expect(try gate.sawEvent("script_event", "jumped"));

    // …and it comes back down and lands, which the character reports itself.
    try gate.stepSeconds(1.5);
    const back = gate.session.world.getComponent(player, components.Transform).?.position[1];
    try expect(@abs(back - ground_y) < 0.15);
    try expect(try gate.sawEvent("script_event", "landed"));
}

// ─── Step 10: three Mover enemies patrol their waypoints ───────────────────

/// The "avoid" half of the gate: three enemies walking a fixed path in the XZ
/// plane, built the way a person would from the drawer — one component, a mode
/// and two points each. Returns them in spawn order.
fn placeThreeEnemies(gate: *Gate) ![3]Entity {
    var enemies: [3]Entity = undefined;
    for (0..3) |index| {
        const z = -3.0 + 3.0 * @as(f32, @floatFromInt(index));
        const json = try std.fmt.allocPrint(allocator,
            \\{{"Transform":{{"position":[-4,0.5,{d}]}},
            \\  "MeshRenderer":{{"mesh":"cube","material":"red"}},
            \\  "Tag":{{"value":"enemy"}},
            \\  "Mover":{{"mode":"waypoints","speed":4,"loop":"ping_pong","wait":0,
            \\    "points":[{{"position":[4,0.5,{d}]}},{{"position":[-4,0.5,{d}]}}],
            \\    "reactions":[{{"on":"arrived","do":"add_to_variable","target":"steps","value":"1"}}]}}}}
        , .{ z, z, z });
        defer allocator.free(json);
        enemies[index] = try gate.spawn("Enemy", json);
    }
    return enemies;
}

test "gate 10 step 10: three Mover enemies walk their waypoints and turn round" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    try gate.set(try gate.find("Game"), "Variables", "{\"vars\":[{\"name\":\"steps\",\"number\":0}]}");
    const enemies = try placeThreeEnemies(&gate);

    try gate.play();
    try gate.stepSeconds(1.0);

    // 4 m/s for a second from x = -4: each is most of the way to its first point
    // and none has passed it.
    for (enemies) |enemy| {
        const x = gate.session.world.getComponent(enemy, components.Transform).?.position[0];
        try expect(x > -0.5 and x <= 4.0);
    }

    // Two more seconds: each reaches x = 4 (one `arrived`), turns round
    // (ping-pong) and heads back.
    try gate.stepSeconds(2.0);
    try expectEqual(@as(f64, 3), try gate.variable("steps"));
    try expect(try gate.sawEvent("script_event", "arrived"));
    for (enemies) |enemy| {
        const x = gate.session.world.getComponent(enemy, components.Transform).?.position[0];
        try expect(x < 4.0);
    }
}

test "gate 10 step 10b: the same Mover also turns, bobs and looks at things" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    // The other three modes are the same component: a turntable (this is what
    // `Spinner` was), a bobbing platform and a sentry that turns to face the
    // player.
    const player = try gate.find("Player");
    const turntable = try gate.spawn("Turntable",
        \\{"Transform":{"position":[0,1,0]},"Mover":{"mode":"rotate","degrees_per_second":90}}
    );
    const bobber = try gate.spawn("Platform",
        \\{"Transform":{"position":[2,1,0]},"Mover":{"mode":"oscillate","axis":[0,1,0],"amplitude":1,"period":2}}
    );
    const json = try std.fmt.allocPrint(allocator,
        \\{{"Transform":{{"position":[0,1,-4]}},"Mover":{{"mode":"look_at","target":{d},"turn_speed":360}}}}
    , .{player});
    defer allocator.free(json);
    const sentry = try gate.spawn("Sentry", json);
    const before = gate.session.world.getComponent(turntable, components.Transform).?.rotation;

    try gate.play();
    try gate.stepSeconds(0.5);

    try expect(!std.meta.eql(before, gate.session.world.getComponent(turntable, components.Transform).?.rotation));
    // A quarter period up from where it started: 1 m of amplitude.
    try expect(gate.session.world.getComponent(bobber, components.Transform).?.position[1] > 1.9);
    // The sentry now faces +Z, which is where the player is.
    const facing = gate.session.world.getComponent(sentry, components.Transform).?.forward();
    try expect(facing[2] > 0.9);
}

// ─── Step 11: the win scene is a SceneLoader with a fade ───────────────────

test "gate 10 step 11: a SceneLoader fades, then opens the win scene" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    try gate.session.project.writeFile("scenes/win.json",
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "You win", "parent": null, "components": {
        \\        "Label": { "text": "You win!", "size": 64 } } }
        \\  ]
        \\}
        \\
    );
    _ = try gate.spawn("Finish",
        \\{"Transform":{"position":[3,0.5,0]},
        \\ "SceneLoader":{"scene":"scenes/win.json","fade":1.5,"filter_tag":"player","size":[1,1,1]}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.0);

    // The player is in the volume and the fade is under way, but the scene has
    // not been swapped yet: the transition is real time, not an instant cut.
    try expect(try gate.sawEvent("script_event", "scene_loading"));
    _ = try gate.find("Finish");
    try expectEqual(api.PlayState.playing, gate.ops().getPlayState());

    try gate.stepSeconds(1.5);
    _ = try gate.find("You win");
    try expectEqual(api.PlayState.stopped, gate.ops().getPlayState());
}

// ─── Step 12: music fades in, crossfades and fades out ────────────────────

test "gate 10 step 12: Music fades in, crossfades to a second track and fades out" {
    var gate = try Gate.init();
    defer gate.deinit();
    const game = try gate.find("Game");
    try gate.set(game, "Music",
        \\{"track":"assets/music/theme.ogg","volume":0.8,"fade_in":1,"fade_out":0.5,"looping":true}
    );

    try gate.play();
    // Silence at the start, then a ramp: a quarter of the way in is a quarter
    // of the volume, not all of it.
    try gate.stepSeconds(0.25);
    const quarter = gate.session.world.getComponent(game, components.Music).?.gain;
    try expect(quarter > 0.15 and quarter < 0.35);
    try gate.stepSeconds(1.0);
    try expectEqual(@as(f32, 1), gate.session.world.getComponent(game, components.Music).?.gain);

    // A second track crossfades: the old one is still audible while the new one
    // comes up.
    try gate.set(game, "Music", "{\"track\":\"assets/music/boss.ogg\"}");
    try gate.stepSeconds(0.25);
    {
        const music = gate.session.world.getComponent(game, components.Music).?;
        try expect(music.gain > 0.15 and music.gain < 0.35);
        try expect(music.previous_gain > 0.6);
        try expectEqualStrings("assets/music/boss.ogg", music.getTrack());
    }

    // Let the crossfade finish, then stop: fading out is not cutting.
    try gate.stepSeconds(1.0);
    try expectEqual(@as(f32, 1), gate.session.world.getComponent(game, components.Music).?.gain);
    try gate.set(game, "Music", "{\"playing\":false}");
    try gate.stepSeconds(0.25);
    try expect(gate.session.world.getComponent(game, components.Music).?.gain > 0);
    try gate.stepSeconds(1.2);
    try expectEqual(@as(f32, 0), gate.session.world.getComponent(game, components.Music).?.gain);
}

// ─── Step 13: the gamepad plays the game ──────────────────────────────────

test "gate 10 step 13: a stick and the keyboard drive the player through the same action" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);

    try gate.play();
    // The keyboard first: one second of the `right` action.
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.0);
    const by_key = gate.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(by_key > 3.0);

    // …and now the left stick, which is bound to the SAME `Horizontal` action.
    // Nothing on the player mentions a key or a stick: it reads the action.
    try gate.ops().setPlayState(.stopped);
    try gate.play();
    try gate.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 1 });
    try gate.stepSeconds(1.0);
    const by_stick = gate.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(@abs(by_stick - by_key) < 0.25);

    // A stick is analogue, and the map keeps it analogue: half over is about
    // half the ground, which a digital key could never say.
    try gate.ops().setPlayState(.stopped);
    try gate.play();
    try gate.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 0.5 });
    try gate.stepSeconds(1.0);
    const half_over = gate.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(half_over > by_stick * 0.35 and half_over < by_stick * 0.7);

    // A gamepad BUTTON is the same story: it presses the action it is bound to.
    try gate.ops().setPlayState(.stopped);
    try gate.play();
    try gate.ops().injectInput(.{ .kind = .gamepad_button, .name = "dpright", .phase = .hold });
    try gate.stepSeconds(1.0);
    try expect(gate.session.world.getComponent(player, components.Transform).?.position[0] > 3.0);
}

test "gate 10 step 13b: a stick inside the dead zone moves nothing" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);

    try gate.play();
    // A resting stick never reads exactly zero; the dead zone is what stops a
    // worn controller from walking the player into a wall on its own.
    try gate.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 0.08 });
    try gate.stepSeconds(1.0);
    try expect(@abs(gate.session.world.getComponent(player, components.Transform).?.position[0]) < 0.05);
}

// ─── Step 14: the finished game plays standalone ──────────────────────────

/// Write `path` under the project: a `.replay` that holds the left stick over
/// for `seconds`, which is what `zigame run --replay` re-runs.
fn writeStickReplay(gate: *Gate, path: []const u8, hold: bool, seconds: f32) !void {
    const frames: u64 = @intFromFloat(@round(seconds * @as(f32, fps)));
    const header =
        \\{"zigame_replay":1,"project":"Gate","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"0.1.0"}
        \\
    ;
    const stick = if (hold)
        \\{"frame":0,"kind":"gamepad_axis","name":"leftx","phase":"hold","value":1}
        \\
    else
        "";
    const text = try std.fmt.allocPrint(allocator, "{s}{s}{{\"frame\":{d}}}\n", .{ header, stick, frames });
    defer allocator.free(text);
    try gate.session.project.writeFile(path, text);
}

test "gate 10 step 14: `zigame run --replay` plays the finished game standalone, with a gamepad" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    _ = try makePlayerCharacter(&gate);
    try placeTenCollectibles(&gate);
    try gate.ops().saveScene("scenes/main.json");

    try writeStickReplay(&gate, "replays/stick.replay", true, 2.0);
    try writeStickReplay(&gate, "replays/still.replay", false, 2.0);

    // The `replay` op is the door `zigame run --replay` takes: a SECOND session
    // on the same project, so the live world here is never touched.
    var digest: u64 = 0;
    for (0..3) |run| {
        const result = try gate.ops().replay(allocator, .{ .path = "replays/stick.replay" });
        defer Session.freeReplayResult(allocator, result);
        try expect(result.frames >= 120);
        try expectEqual(@as(u32, 0), result.skipped_inputs);
        if (run == 0) digest = result.final_digest else if (result.final_digest != digest) {
            std.debug.print("standalone run {d}: digest {x} != {x}\n", .{ run, result.final_digest, digest });
            return error.NotDeterministic;
        }
    }

    // …and the stick is what made the difference: the same two seconds with
    // nothing held end somewhere else entirely.
    const still = try gate.ops().replay(allocator, .{ .path = "replays/still.replay" });
    defer Session.freeReplayResult(allocator, still);
    try expect(still.final_digest != digest);

    // The live world is untouched by all of that: the player never moved.
    try expectEqual(api.PlayState.stopped, gate.ops().getPlayState());
    try expect(@abs(gate.session.world.getComponent(try gate.find("Player"), components.Transform).?.position[0]) < 0.01);
}

test "gate 10 step 15: the whole game is built from the drawer alone" {
    // **This step is a whole file**: `src/editor/gate10_tests.zig`, thirteen
    // steps driven with a real mouse and real keys through the pane harness
    // over the same top-down template — the Add-component picker, the property
    // grid, the reaction row editor's two dropdowns and a value, `/input`,
    // `/settings` and the status strip. It cannot run from here: this module is
    // the CORE tier and a pane needs a GPU device, so it hangs off
    // `src/editor/shell.zig`'s test block with the other editor gates.
    //
    // What is asserted here is that the two halves are about the same game: the
    // editor half builds it on `top_down_2d`, and this half's `Gate` fixture
    // opens the same template, so a template change that broke one would break
    // both rather than silently splitting them.
    var gate = try Gate.init();
    defer gate.deinit();
    _ = try gate.find("Player");
    _ = try gate.find("Game");
    _ = try gate.find("Counter");
    // …and the components the drawer half adds are components this registry
    // knows, so "add it from the picker" is reachable from here too.
    for ([_][]const u8{ "PlayerController", "Mover", "Collectible", "Trigger", "Music", "Script" }) |name| {
        try expect(gate.session.registry.getMetaByName(name) != null);
    }
}

// ─── The steps stream 2 added to the gate's story ─────────────────────────
//
// "Collect and avoid" needs the avoiding half: things that hurt, things that
// shoot, somewhere to come back to, a door that opens. Each is a component
// group with its own step, driven through `ops` exactly like the eight above.

// ─── Step 16: Health, Damage and Hitbox ───────────────────────────────────

test "gate 10 step 16: a Hitbox hurts the player's Health, once per cooldown" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    try gate.set(try gate.find("Game"), "Variables", "{\"vars\":[{\"name\":\"deaths\",\"number\":0}]}");

    const player = try gate.find("Player");
    try gate.set(player, "Health",
        \\{"max":100,"current":100,"invulnerable":0.4,"destroy_on_death":false,
        \\ "reactions":[{"on":"death","do":"add_to_variable","target":"deaths","value":"1"}]}
    );
    // A spike at the far wall the player is pinned against: its Hitbox is the
    // volume, its Damage the number and who it applies to.
    _ = try gate.spawn("Spike",
        \\{"Transform":{"position":[6,0.5,0]},
        \\ "Hitbox":{"size":[1.2,1,1.2]},
        \\ "Damage":{"amount":10,"cooldown":0.4,"tag_filter":"player"}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 360 });
    // A second and a half inside it: a few hits, not ninety. The invulnerability
    // window is the whole point of this assertion.
    try gate.stepSeconds(1.5);
    {
        const health = gate.session.world.getComponent(player, components.Health).?;
        try expect(health.current < 100 and health.current >= 70);
    }
    try expect(try gate.sawEvent("script_event", "\"event\":\"hit\""));

    // Standing in it long enough drains the rest and dies exactly once.
    try gate.stepSeconds(5.0);
    try expectEqual(@as(f32, 0), gate.session.world.getComponent(player, components.Health).?.current);
    try expectEqual(@as(f64, 1), try gate.variable("deaths"));
}

// ─── Step 17: a Spawner makes the enemies ─────────────────────────────────

test "gate 10 step 17: a Spawner clones its prefab on an interval, capped by max alive" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    const prefab = try gate.spawn("Bat",
        \\{"Transform":{"position":[0,0.5,-8]},
        \\ "MeshRenderer":{"mesh":"sphere","material":"red"},
        \\ "Tag":{"value":"enemy"}}
    );
    const json = try std.fmt.allocPrint(allocator,
        \\{{"Transform":{{"position":[0,0.5,-4]}},
        \\  "Spawner":{{"prefab":{d},"interval":0.25,"max_alive":3,"area":[1,0,1],"lifetime":1.0,
        \\    "reactions":[{{"on":"spawned","do":"add_to_variable","target":"made","value":"1"}}]}}}}
    , .{prefab});
    defer allocator.free(json);
    const spawner = try gate.spawn("Nest", json);
    try gate.set(try gate.find("Game"), "Variables", "{\"vars\":[{\"name\":\"made\",\"number\":0}]}");

    try gate.play();
    try gate.stepSeconds(1.2);

    // Four intervals in 1.2 s, but never more than three alive at once.
    try expect(try gate.variable("made") >= 3);
    try expect(gate.session.world.getComponent(spawner, components.Spawner).?.alive_count <= 3);
    try expect(try gate.sawEvent("script_event", "spawned"));
    // The clones are real entities with the prefab's components, scattered
    // inside the area rather than stacked.
    var clones: usize = 0;
    var spread = false;
    var iter = gate.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (entity == prefab) continue;
        const tag = gate.session.world.getComponent(entity, components.Tag) orelse continue;
        if (!std.mem.eql(u8, tag.slice(), "enemy")) continue;
        clones += 1;
        const position = gate.session.world.getComponent(entity, components.Transform).?.position;
        if (@abs(position[0]) > 0.01) spread = true;
    }
    try expect(clones >= 1);
    try expect(spread);

    // ...and the `spawn_now` op is the verb: one more, right now. The cap is
    // on what is ALIVE, so one has to go first — which is the cap doing its job.
    try gate.ops().destroy(gate.session.world.getComponent(spawner, components.Spawner).?.alive[0]);
    const before = try gate.variable("made");
    _ = try gate.ops().spawnNow(spawner);
    try expectEqual(before + 1, try gate.variable("made"));
}

// ─── Step 18: a Shooter fires Projectiles that kill ───────────────────────

test "gate 10 step 18: the fire action shoots a Projectile that kills an enemy" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    const bullet = try gate.spawn("Bullet",
        \\{"Transform":{"position":[0,0.5,-20]},
        \\ "MeshRenderer":{"mesh":"sphere","material":"yellow"},
        \\ "Projectile":{"speed":20,"lifetime":2,"damage":25,"hit_tag":"enemy","direction":[1,0,0]}}
    );
    const target = try gate.spawn("Enemy",
        \\{"Transform":{"position":[6,0.5,0]},
        \\ "Tag":{"value":"enemy"},
        \\ "Health":{"max":20,"current":20,"invulnerable":0}}
    );
    const player = try gate.find("Player");
    const json = try std.fmt.allocPrint(allocator,
        \\{{"projectile":{d},"rate":3,"muzzle":[1,0,0],"action":"fire"}}
    , .{bullet});
    defer allocator.free(json);
    try gate.set(player, "Shooter", json);

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "fire", .phase = .press, .frames = 2 });
    try gate.stepSeconds(0.6);

    try expect(try gate.sawEvent("script_event", "fire"));
    // The enemy took the hit and is gone; the projectile went with it.
    try expect(!gate.session.world.isAlive(target));
    var flying: usize = 0;
    var iter = gate.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (entity == bullet) continue;
        if (gate.session.world.getComponent(entity, components.Projectile) != null) flying += 1;
    }
    try expectEqual(@as(usize, 0), flying);
}

// ─── Step 19: Checkpoint and Respawn ──────────────────────────────────────

test "gate 10 step 19: dying puts the player back at the last Checkpoint" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    const player = try gate.find("Player");
    try gate.set(player, "Health", "{\"max\":10,\"current\":10,\"invulnerable\":0,\"destroy_on_death\":false}");
    try gate.set(player, "Respawn", "{\"delay\":0.25,\"reset_health\":true}");
    _ = try gate.spawn("Flag",
        \\{"Transform":{"position":[2,0.5,0]},
        \\ "Checkpoint":{"size":[0.8,0.8,0.8],"filter_tag":"player"}}
    );
    _ = try gate.spawn("Pit",
        \\{"Transform":{"position":[5,0.5,0]},
        \\ "Hitbox":{"size":[0.8,0.8,0.8]},
        \\ "Damage":{"amount":50,"cooldown":0.5,"tag_filter":"player"}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 70 });
    try gate.stepSeconds(2.5);

    // It walked over the flag, into the pit, died and came back.
    try expect(try gate.sawEvent("script_event", "\"event\":\"death\""));
    try expect(try gate.sawEvent("script_event", "respawn"));
    const respawn = gate.session.world.getComponent(player, components.Respawn).?;
    // The flag is what it came back to: the Checkpoint wrote its point.
    try expect(respawn.has_point);
    try expectEqual(@as(f32, 2), respawn.point[0]);
    try expect(respawn.used >= 1);
    // ...and it is nowhere near the pit it died in, with a full bar.
    const back = gate.session.world.getComponent(player, components.Transform).?.position;
    try expect(back[0] < 4.2);
    try expectEqual(@as(f32, 10), gate.session.world.getComponent(player, components.Health).?.current);
}

// ─── Step 20: a Switch opens a Door ───────────────────────────────────────

test "gate 10 step 20: a Switch opens the Door it is linked to by name" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    const door = try gate.spawn("Gate",
        \\{"Transform":{"position":[6,1,0]},
        \\ "MeshRenderer":{"mesh":"cube","material":"metal"},
        \\ "Door":{"link":"north","move":[0,3,0],"speed":6}}
    );
    _ = try gate.spawn("Lever",
        \\{"Transform":{"position":[2,0.5,0]},
        \\ "Switch":{"link":"north","trigger":"enter","filter_tag":"player","toggle":false}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.4);

    try expect(gate.session.world.getComponent(door, components.Door).?.open);
    // It moved out of the way rather than just flipping a flag.
    try expect(gate.session.world.getComponent(door, components.Transform).?.position[1] > 3.5);
}

// ─── Step 21: the camera follows the player ───────────────────────────────

test "gate 10 step 21: a FollowCamera keeps the player in frame, with damping" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    const player = try gate.find("Player");
    const camera = try gate.find("Camera");
    const json = try std.fmt.allocPrint(allocator,
        \\{{"target":{d},"preset":"top_down","damping":8,"dead_zone":0.2}}
    , .{player});
    defer allocator.free(json);
    try gate.set(camera, "FollowCamera", json);

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 90 });
    try gate.stepSeconds(0.4);
    const early = gate.session.world.getComponent(camera, components.Transform).?.position[0];
    const player_early = gate.session.world.getComponent(player, components.Transform).?.position[0];
    // Damped: it trails the player rather than being welded to it.
    try expect(early < player_early - 0.1);

    try gate.stepSeconds(3.0);
    const late = gate.session.world.getComponent(camera, components.Transform).?.position;
    const player_late = gate.session.world.getComponent(player, components.Transform).?.position;
    try expect(@abs(late[0] - player_late[0]) < 0.4);
    // The top-down preset keeps the height the camera was authored at.
    try expect(late[1] > 10);
}

// ─── Step 22: a SpriteAnimator plays named clips ──────────────────────────

test "gate 10 step 22: a SpriteAnimator advances the Sprite frame and ends its clip" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    const sprite = try gate.spawn("Hero",
        \\{"Transform":{"position":[0,1,0]},
        \\ "Sprite":{"size":[1,1],"frames":[4,2]},
        \\ "SpriteAnimator":{"state":"walk",
        \\   "clips":[{"name":"walk","first":0,"count":4,"fps":10,"loop":true},
        \\            {"name":"die","first":4,"count":4,"fps":8,"loop":false}],
        \\   "reactions":[{"on":"clip_end","do":"add_to_variable","target":"ends","value":"1"}]}}
    );
    try gate.set(try gate.find("Game"), "Variables", "{\"vars\":[{\"name\":\"ends\",\"number\":0}]}");

    try gate.play();
    try gate.stepSeconds(0.25);
    try expectEqual(@as(u32, 2), gate.session.world.getComponent(sprite, components.Sprite).?.frame);

    // Switching state restarts at the clip's first frame, and a clip that does
    // not loop stops on its last one and says so.
    try gate.set(sprite, "SpriteAnimator", "{\"state\":\"die\"}");
    try gate.stepSeconds(0.05);
    try expectEqual(@as(u32, 4), gate.session.world.getComponent(sprite, components.Sprite).?.frame);
    try gate.stepSeconds(0.6);
    try expectEqual(@as(u32, 7), gate.session.world.getComponent(sprite, components.Sprite).?.frame);
    try expectEqual(@as(f64, 1), try gate.variable("ends"));
    try expect(try gate.sawEvent("script_event", "clip_end"));
}

// ─── Step 23: the collision-layer matrix ──────────────────────────────────

test "gate 10 step 23: a project's collision layers decide what passes through what" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    // The project declares its layers and which pairs ignore each other.
    try gate.session.project.writeFile("project.json",
        \\{
        \\  "name": "Gate",
        \\  "zigame_version": "0.1.0",
        \\  "default_scene": "scenes/main.json",
        \\  "collision": {
        \\    "layers": ["default", "player", "ghost"],
        \\    "ignore": [["player", "ghost"]]
        \\  }
        \\}
        \\
    );
    const result = try gate.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    try expect(result.ok);

    // A collider naming a layer the project never declared is a `check` error
    // that says so by name — a typo in the drawer, caught before play.
    _ = try gate.spawn("Wall",
        \\{"Transform":{"position":[3,0.5,0]},
        \\ "RigidBody":{"motion":"static"},
        \\ "Collider":{"shape":"box","size":[0.5,1,3],"layer":"gost"}}
    );
    try gate.ops().saveScene("scenes/main.json");
    const second = try gate.ops().check(allocator);
    defer Session.freeCheckResult(allocator, second);
    var named_it = false;
    for (second.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "gost") != null) named_it = true;
    }
    try expect(named_it);
}

// ─── Step 24: the mutation checks for stream 2's groups ───────────────────

test "gate 10 step 24: break each new behaviour and its step goes red" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();

    // A `Mover` with no waypoints must not move: a mode without its data does
    // nothing rather than drifting somewhere plausible.
    const still = try gate.spawn("Still",
        \\{"Transform":{"position":[1,0.5,1]},"Mover":{"mode":"waypoints","speed":4}}
    );
    // A `Damage` whose tag filter matches nothing must not hurt.
    const player = try gate.find("Player");
    try gate.set(player, "Health", "{\"max\":30,\"current\":30,\"invulnerable\":0}");
    _ = try gate.spawn("Dud",
        \\{"Transform":{"position":[0,0.5,0]},
        \\ "Hitbox":{"size":[1,1,1]},
        \\ "Damage":{"amount":10,"cooldown":0.1,"tag_filter":"dragon"}}
    );
    // A `Spawner` with no prefab must spawn nothing rather than empty entities.
    const empty = try gate.spawn("Nothing",
        \\{"Transform":{"position":[0,0.5,3]},"Spawner":{"interval":0.1,"max_alive":9}}
    );
    const before = gate.session.world.entityCount();

    try gate.play();
    try gate.stepSeconds(1.0);

    const position = gate.session.world.getComponent(still, components.Transform).?.position;
    try expect(@abs(position[0] - 1) < 1e-4 and @abs(position[2] - 1) < 1e-4);
    try expectEqual(@as(f32, 30), gate.session.world.getComponent(player, components.Health).?.current);
    try expectEqual(@as(u8, 0), gate.session.world.getComponent(empty, components.Spawner).?.alive_count);
    try expectEqual(before, gate.session.world.entityCount());
}

// ─── Step 25: the avoiding half is deterministic too ──────────────────────

test "gate 10 step 25: three runs of the avoid scenario agree on every byte" {
    var digest: u64 = 0;
    for (0..3) |run| {
        var gate = try Gate.init();
        defer gate.deinit();
        try gate.clearTemplatePickups();
        try gate.set(try gate.find("Game"), "Variables", "{\"vars\":[{\"name\":\"steps\",\"number\":0},{\"name\":\"made\",\"number\":0}]}");
        _ = try placeThreeEnemies(&gate);
        const prefab = try gate.spawn("Bat",
            \\{"Transform":{"position":[0,0.5,-8]},"Tag":{"value":"enemy"}}
        );
        const json = try std.fmt.allocPrint(allocator,
            \\{{"Transform":{{"position":[0,0.5,-4]}},
            \\  "Spawner":{{"prefab":{d},"interval":0.2,"max_alive":4,"area":[2,0,2],"lifetime":0.5}}}}
        , .{prefab});
        defer allocator.free(json);
        _ = try gate.spawn("Nest", json);

        try gate.play();
        try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
        try gate.stepSeconds(2.0);

        const state = try gate.ops().getState(allocator, .{});
        defer Session.freeStateResult(allocator, state);
        if (run == 0) digest = state.digest else if (state.digest != digest) {
            std.debug.print("run {d}: digest {x} != {x}\n", .{ run, state.digest, digest });
            return error.NotDeterministic;
        }
    }
}

// ─── Step 26: the input map is the project's, and a person can rebind it ──

test "gate 10 step 26: the input map binds an action to a key and a stick, and check validates it" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);

    // Rebinding is an op, so the `/input` sheet, the CLI and the agent all take
    // the same door. Here: "sprint is Shift, or the right trigger".
    try gate.ops().setInputMap(.{
        .action = "sprint",
        .keys = &.{"Left Shift"},
        .axes = &.{"righttrigger"},
        .description = "Run rather than walk",
    });
    {
        const map = try gate.ops().getInputMap(allocator);
        defer Session.freeInputMap(allocator, map);
        var found = false;
        for (map) |action| {
            if (!std.mem.eql(u8, action.name, "sprint")) continue;
            found = true;
            try expectEqual(@as(usize, 1), action.keys.len);
            try expectEqualStrings("Left Shift", action.keys[0]);
            try expectEqualStrings("righttrigger", action.axes[0]);
        }
        try expect(found);
        // The defaults are still there: rebinding one action leaves the rest.
        try expect(map.len > 8);
    }
    // …and it is in `project.json`, so it survives the editor being closed.
    const manifest = try gate.session.project.readFile(allocator, "project.json", 64 * 1024);
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "sprint") != null);
    try expect(std.mem.indexOf(u8, manifest, "righttrigger") != null);

    // A project may move the whole of `Horizontal` onto other keys, and the
    // controller follows without knowing anything about it.
    try gate.ops().setInputMap(.{
        .action = "Horizontal",
        .kind = .axis,
        .keys = &.{"L"},
        .negative_keys = &.{"J"},
        .axes = &.{"leftx"},
        .dead_zone = 0.2,
    });
    try gate.play();
    try gate.ops().injectInput(.{ .kind = .key, .name = "L", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.0);
    try expect(gate.session.world.getComponent(player, components.Transform).?.position[0] > 3.0);

    // A nonsense binding is a `check` error that names the action.
    try gate.ops().setInputMap(.{ .action = "sprint", .dead_zone = 4 });
    const result = try gate.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var named_it = false;
    for (result.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "sprint") != null) named_it = true;
    }
    try expect(named_it);
}

// ─── Step 27: save and load ───────────────────────────────────────────────

test "gate 10 step 27: a save written and read back restores the variables and the marked entities" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);
    try gate.set(player, "Persist", "{\"key\":\"player\"}");
    try gate.set(try gate.find("Game"), "Variables",
        \\{"vars":[{"name":"coins","number":0},{"name":"total","number":10}]}
    );
    try placeTenCollectibles(&gate);
    // Every coin is part of the save, so loading puts back exactly the ones
    // that had not been taken yet.
    var iter = gate.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (gate.session.world.getComponent(entity, components.Collectible) == null) continue;
        try gate.set(entity, "Persist", "{}");
    }

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 40 });
    try gate.stepSeconds(0.7);
    const saved_coins = try gate.variable("coins");
    const saved_left = countCollectibles(&gate);
    const saved_x = gate.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(saved_coins > 0 and saved_coins < 10);
    try expect(saved_left > 0);
    try gate.ops().saveGame(.{ .slot = "slot1" });

    // Writing the same state twice writes the same bytes: a save is diffable,
    // and there is no clock in it to make two of them differ.
    const first = try gate.session.project.readFile(allocator, "saves/slot1.json", 1024 * 1024);
    defer allocator.free(first);
    try gate.ops().saveGame(.{ .slot = "slot1" });
    const second = try gate.session.project.readFile(allocator, "saves/slot1.json", 1024 * 1024);
    defer allocator.free(second);
    try expectEqualStrings(first, second);

    // Keep playing: more coins, further along.
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 90 });
    try gate.stepSeconds(1.6);
    try expect(try gate.variable("coins") > saved_coins);
    try expect(gate.session.world.getComponent(player, components.Transform).?.position[0] > saved_x + 0.5);

    // Load: the numbers, where the player was and the coins it had not taken
    // all come back.
    try gate.ops().loadGame("slot1");
    try expectEqual(saved_coins, try gate.variable("coins"));
    const back = gate.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(@abs(back - saved_x) < 0.05);
    // Every coin that had not been taken is back, and no more than that.
    try expectEqual(saved_left, countCollectibles(&gate));

    // The slot is a file a person can find, and `list_saves` is what the title
    // screen's slot picker reads.
    const saves = try gate.ops().listSaves(allocator);
    defer Session.freeSaveList(allocator, saves);
    try expectEqual(@as(usize, 1), saves.len);
    try expectEqualStrings("slot1", saves[0].slot);
    try expectEqualStrings("scenes/main.json", saves[0].scene);
    try expect(saves[0].bytes > 0);
    try expect(saves[0].entities >= 5);
}

test "gate 10 step 27b: a save reaction and a SaveTrigger need no script either" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    _ = try makePlayerCharacter(&gate);
    try gate.set(try gate.find("Game"), "Variables", "{\"vars\":[{\"name\":\"coins\",\"number\":3}]}");

    // A pillar you walk into is the game's save point.
    _ = try gate.spawn("Shrine",
        \\{"Transform":{"position":[3,0.5,0]},
        \\ "SaveTrigger":{"slot":"auto","size":[1.2,1.5,1.2],"filter_tag":"player"}}
    );

    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 70 });
    try gate.stepSeconds(1.3);

    try expect(try gate.sawEvent("script_event", "saved"));
    const saves = try gate.ops().listSaves(allocator);
    defer Session.freeSaveList(allocator, saves);
    try expectEqual(@as(usize, 1), saves.len);
    try expectEqualStrings("auto", saves[0].slot);
}

// ─── Step 28: the mutation checks for the input map and the saves ─────────

test "gate 10 step 28: break the map or the save and the steps above go red" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.clearTemplatePickups();
    const player = try makePlayerCharacter(&gate);

    // A dead zone of 1 swallows the whole stick: step 13 could not pass.
    try gate.ops().setInputMap(.{ .action = "Horizontal", .kind = .axis, .axes = &.{"leftx"}, .dead_zone = 1 });
    try gate.play();
    try gate.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 1 });
    try gate.stepSeconds(1.0);
    try expect(@abs(gate.session.world.getComponent(player, components.Transform).?.position[0]) < 0.05);
    try gate.ops().setPlayState(.stopped);

    // An entity with no `Persist` is not in the save, so loading leaves it
    // exactly where the player left it: marking is what makes a save a save.
    try gate.ops().setInputMap(.{ .action = "Horizontal", .kind = .axis, .keys = &.{ "D", "Right" }, .negative_keys = &.{ "A", "Left" }, .axes = &.{"leftx"}, .dead_zone = 0.15 });
    try gate.ops().saveGame(.{ .slot = "empty" });
    try gate.play();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 60 });
    try gate.stepSeconds(1.0);
    const wandered = gate.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(wandered > 3.0);
    try gate.ops().loadGame("empty");
    try expectEqual(wandered, gate.session.world.getComponent(player, components.Transform).?.position[0]);

    // A slot nobody wrote is `NotFound`, not a silent nothing.
    try std.testing.expectError(api.Error.NotFound, gate.ops().loadGame("nope"));
    // …and a slot name that is a path is refused before anything is written.
    try std.testing.expectError(api.Error.InvalidField, gate.ops().saveGame(.{ .slot = "../escape" }));
}
