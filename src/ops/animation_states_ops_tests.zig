//! Animation state machines through a real `Session` (docs/RENDERING.md →
//! "Animation" → "State machines"): what a script sets and reads
//! (`zigame.animation.set_param`, `fire`, `param`, `state`), the
//! `animation_event` it hears, the errors that name the right parameter or
//! layer, the `animation_states` report behind the op, the MCP tool and
//! the CLI, and Stop putting the machine back where the scene has it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const states_tests = @import("../animation/states_tests.zig");
const mcp_tools = @import("../mcp/tools.zig");
const answer_budget = @import("../mcp/answer_budget.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The empty template with the puppet and the hero machine, and one `Hero`
/// that runs it with an `Arms` layer and the script under test.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    hero: api.Entity,

    pub fn init(script: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "states" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "States", .{ .git = false });
        const glb = puppet.puppetGlb(allocator) catch |err| {
            project.deinit();
            return err;
        };
        defer allocator.free(glb);
        {
            defer project.deinit();
            try project.writeFile("assets/puppet.glb", glb);
            try project.writeFile(states_tests.hero_path, states_tests.hero_json);
            try project.writeFile("scripts/hero.lua", script);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        const hero = try session.ops().spawn(.{
            .name = "Hero",
            .components_json =
            \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"assets/puppet.glb"},"Animator":{"clip":"Stand"},
            \\ "AnimationLayers":{"layers":[{"name":"Arms","clip":"","bones":"Spine","loop":false}]},
            \\ "AnimationStates":{"machine":"assets/animations/hero.states.json"},
            \\ "Script":{"path":"scripts/hero.lua"}}
            ,
        });
        return .{ .tmp = tmp, .root = root, .session = session, .hero = hero };
    }

    pub fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn ticks(self: *Fixture, count: usize) void {
        for (0..count) |_| self.session.tick(1.0 / 60.0);
    }

    fn expectNoScriptError(self: *Fixture) !void {
        for (self.session.script_errors.items) |failure| std.debug.print("script error: {s}\n", .{failure.message});
        try expectEqual(@as(usize, 0), self.session.script_errors.items.len);
    }
};

pub const walk_then_attack =
    \\local heard = {}
    \\local frames = 0
    \\function on_start(self)
    \\  zigame.on("animation_event", function(ev)
    \\    heard[#heard + 1] = ev.name .. "@" .. ev.state .. ":" .. (ev.layer or "")
    \\  end)
    \\  assert(zigame.animation.state(self) == nil)
    \\  assert(zigame.animation.param(self, "speed") == 0)
    \\  assert(zigame.animation.param(self, "grounded") == true)
    \\  assert(zigame.animation.param(self, "jump") == false)
    \\  zigame.animation.set_param(self, "speed", 2)
    \\end
    \\function on_update(self, dt)
    \\  frames = frames + 1
    \\  if frames == 30 then
    \\    local state, time = zigame.animation.state(self)
    \\    assert(state == "Walk", tostring(state))
    \\    assert(time > 0.45 and time < 0.5, tostring(time))
    \\    assert(zigame.animation.state(self, "Arms") == "Rest")
    \\    zigame.animation.fire(self, "attack")
    \\    assert(zigame.animation.param(self, "attack") == true)
    \\  end
    \\  if frames == 31 then
    \\    assert(zigame.animation.state(self, "Arms") == "Attack")
    \\    assert(zigame.animation.param(self, "attack") == false)
    \\  end
    \\  if frames == 70 then
    \\    local all = table.concat(heard, " ")
    \\    assert(all == "step@Walk: hit@Attack:Arms", all)
    \\  end
    \\end
;

test "animation states: a script drives the machine by its parameters and hears its events" {
    var fixture = try Fixture.init(walk_then_attack);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(70);
    try fixture.expectNoScriptError();
    const states = fixture.session.world.getComponent(fixture.hero, components.AnimationStates).?;
    try expectEqualStrings("Walk", states.layerList()[0].getState());
    try expectEqualStrings("Walk", fixture.session.world.getComponent(fixture.hero, components.Animator).?.getClip());
    // The trigger was taken and spent; the speed stays as the script set it.
    try expectEqual(@as(usize, 1), states.parameterList().len);
    try expectEqualStrings("speed", states.parameterList()[0].getName());
}

test "animation states: the report names each layer's state, the parameters and the transitions taken" {
    var fixture = try Fixture.init(walk_then_attack);
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Stopped, the machine has not run: each layer shows where it starts.
    const before = try fixture.session.ops().animationStates(allocator, .{ .entity = fixture.hero });
    defer Session.freeAnimationStates(allocator, before);
    try expect(before.loaded);
    try expectEqualStrings("Hero", before.name);
    try expectEqual(@as(usize, 2), before.rows.len);
    try expectEqualStrings("Idle", before.rows[0].state);
    try expectEqualStrings("Stand", before.rows[0].clip);
    try expect(!before.rows[0].started);
    try expectEqualStrings("Arms", before.rows[1].layer);
    try expectEqualStrings("Rest", before.rows[1].state);
    try expectEqual(@as(usize, 0), before.taken.len);

    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(70);
    try fixture.expectNoScriptError();
    const after = try fixture.session.ops().animationStates(allocator, .{ .entity = fixture.hero });
    defer Session.freeAnimationStates(allocator, after);
    try expectEqual(@as(u32, 70), after.frame);
    try expectEqualStrings("Walk", after.rows[0].state);
    try expect(after.rows[0].started);
    // The attack ended at 0.5 s and is fading back to Rest.
    try expectEqualStrings("Rest", after.rows[1].state);
    try expectEqualStrings("Attack", after.rows[1].from);
    try expect(after.rows[1].fade > 0 and after.rows[1].fade < 1);
    try expectEqual(@as(usize, 4), after.parameters.len);
    try expectEqualStrings("speed", after.parameters[0].name);
    try expectEqualStrings("float", after.parameters[0].kind);
    try expectEqual(@as(f32, 2), after.parameters[0].value);
    try expect(after.parameters[0].set);
    try expectEqualStrings("grounded", after.parameters[1].name);
    try expect(!after.parameters[1].set);
    try expectEqual(@as(f32, 1), after.parameters[1].value);
    // The newest first: Attack -> Rest, Rest -> Attack, Idle -> Walk.
    try expectEqual(@as(usize, 3), after.taken.len);
    try expectEqualStrings("Attack", after.taken[0].from);
    try expectEqualStrings("finished", after.taken[0].when);
    try expectEqualStrings("Rest", after.taken[1].from);
    try expectEqualStrings("attack", after.taken[1].when);
    try expectEqualStrings("Arms", after.taken[1].layer);
    try expectEqual(@as(u32, 40), after.taken[1].frames_ago);
    try expectEqualStrings("Idle", after.taken[2].from);
    try expectEqualStrings("Walk", after.taken[2].to);
    try expectEqualStrings("speed > 0.1", after.taken[2].when);
    try expectEqual(@as(u32, 69), after.taken[2].frames_ago);

    // A shorter window leaves the older ones out and says how many.
    const recent = try fixture.session.ops().animationStates(allocator, .{ .entity = fixture.hero, .frames = 41 });
    defer Session.freeAnimationStates(allocator, recent);
    try expectEqual(@as(usize, 2), recent.taken.len);
    try expectEqual(@as(u32, 1), recent.older);

    // The agent's door answers the same, short.
    const arguments = try std.fmt.allocPrint(arena, "{{\"entity\":{d}}}", .{fixture.hero});
    const text = try callTool(&fixture, arena, "animation_states", arguments);
    try expect(text.len < answer_budget.ceiling);
    try expect(std.mem.indexOf(u8, text, "\"layer\":\"Arms\",\"state\":\"Rest\"") != null);
    try expect(std.mem.indexOf(u8, text, "\"when\":\"speed > 0.1\"") != null);

    // Stop puts the machine back where the scene has it.
    try fixture.session.ops().setPlayState(.stopped);
    const stopped = try fixture.session.ops().animationStates(allocator, .{ .entity = fixture.hero });
    defer Session.freeAnimationStates(allocator, stopped);
    try expect(!stopped.rows[0].started);
    try expectEqualStrings("Idle", stopped.rows[0].state);
    try expectEqual(@as(usize, 0), stopped.taken.len);
}

test "animation states: the report refuses an entity without a machine" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    const bare = try fixture.session.ops().spawn(.{ .name = "Bare", .components_json = "{\"Transform\":{}}" });
    try std.testing.expectError(error.InvalidComponent, fixture.session.ops().animationStates(allocator, .{ .entity = bare }));
    try std.testing.expectError(error.NotFound, fixture.session.ops().animationStates(allocator, .{ .entity = 999 }));
}

/// The tool as the agent calls it, through the mailbox's ops.
fn callTool(fixture: *Fixture, arena: std.mem.Allocator, tool: []const u8, arguments_json: []const u8) ![]const u8 {
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const ctx: mcp_tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = fixture.session.agentOps(), .project_dir = fixture.root };
    mcp_tools.call(ctx, tool, arguments.object, &out, &problem) catch |err| {
        std.debug.print("{s} {s}: {s} ({s})\n", .{ tool, arguments_json, @errorName(err), problem });
        return err;
    };
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    const content = parsed.object.get("content").?.array.items;
    try expect(parsed.object.get("isError") == null);
    return content[content.len - 1].object.get("text").?.string;
}

fn expectScriptError(script: []const u8, message: []const u8) !void {
    var fixture = try Fixture.init(script);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(2);
    const errors = fixture.session.script_errors.items;
    if (errors.len == 0) return error.NoScriptError;
    if (std.mem.indexOf(u8, errors[0].message, message) == null) {
        std.debug.print("got: {s}\n", .{errors[0].message});
        return error.OtherMessage;
    }
    // A refused write leaves the parameters as they were.
    const states = fixture.session.world.getComponent(fixture.hero, components.AnimationStates).?;
    try expectEqual(@as(usize, 0), states.parameterList().len);
}

test "animation states: a wrong parameter or layer is an error that names the right one" {
    try expectScriptError("function on_start(self) zigame.animation.set_param(self, 'sped', 1) end", "has no parameter \"sped\" (did you mean \"speed\"?)");
    try expectScriptError("function on_start(self) zigame.animation.set_param(self, 'xyzzyplugh', 1) end", "has no parameter \"xyzzyplugh\" (it has: speed, grounded, jump, attack)");
    try expectScriptError("function on_start(self) zigame.animation.fire(self, 'speed') end", "\"speed\" is a float, not a trigger");
    try expectScriptError("function on_start(self) zigame.animation.fire(self, 'atack') end", "(did you mean \"attack\"?)");
    try expectScriptError("function on_start(self) zigame.animation.param(self, 'grounde') end", "(did you mean \"grounded\"?)");
    try expectScriptError("function on_start(self) zigame.animation.state(self, 'Arm') end", "plays nothing on layer \"Arm\" (did you mean \"Arms\"?)");
    try expectScriptError("function on_start(self) zigame.animation.set_param(self, 'speed', 'fast') end", "is a number or true/false");
}
