//! Animation layers through a real `Session` (docs/RENDERING.md → "Animation"
//! → "Layers"): what a script reads and sets (`zigame.animation.set_layer`,
//! `layer`, `is_finished`), the errors that name a wrong layer, field, clip or
//! bone, the `animation_finished` event of a layer's one-shot, and Stop
//! putting a layer back as the scene has it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const animation = @import("../animation/animation.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The empty template with the puppet, and one `Hero` that walks with a
/// waiting `Arms` layer and the script under test.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    hero: api.Entity,

    fn init(script: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "layers" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Layers", .{ .git = false });
        const glb = puppet.puppetGlb(allocator) catch |err| {
            project.deinit();
            return err;
        };
        defer allocator.free(glb);
        {
            defer project.deinit();
            try project.writeFile("assets/puppet.glb", glb);
            try project.writeFile("scripts/hero.lua", script);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        const hero = try session.ops().spawn(.{
            .name = "Hero",
            .components_json =
            \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"assets/puppet.glb"},"Animator":{"clip":"Walk"},
            \\ "AnimationLayers":{"layers":[{"name":"Arms","clip":"","bones":"Spine","loop":false,"fade":0.1},{"clip":"Recoil","mode":"additive","weight":0}]},
            \\ "Script":{"path":"scripts/hero.lua"}}
            ,
        });
        return .{ .tmp = tmp, .root = root, .session = session, .hero = hero };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn arms(self: *Fixture) *components.AnimationLayer {
        return self.session.world.getComponentMut(self.hero, components.AnimationLayers).?.find("Arms").?;
    }
};

test "animation layers: a script sets a layer's clip and weight, reads them back, and hears the one-shot end" {
    var fixture = try Fixture.init(
        \\local heard, event, told = 0, nil, false
        \\function on_start(self)
        \\  zigame.on("animation_finished", function(ev)
        \\    heard = heard + 1
        \\    event = ev.layer .. ":" .. ev.clip
        \\  end)
        \\  zigame.animation.set_layer(self, "Arms", { clip = "Slash", speed = 2 })
        \\  zigame.animation.set_layer(self, 2, { weight = 0.5 })
        \\end
        \\function on_update(self, dt)
        \\  local arms = zigame.animation.layer(self, "Arms")
        \\  assert(arms.clip == "Slash" and arms.speed == 2 and arms.bones == "Spine" and arms.loop == false)
        \\  assert(zigame.animation.layer(self, 2).weight == (told and 1 or 0.5))
        \\  assert(zigame.animation.layer(self, "Legs") == nil and zigame.animation.layer(self, 3) == nil)
        \\  if zigame.animation.is_finished(self, "Arms") then
        \\    assert(heard <= 1)
        \\    if event then assert(event == "Arms:Slash") end
        \\    if heard == 1 then
        \\      told = true
        \\      zigame.animation.set_layer(self, 2, { weight = 1 })
        \\    end
        \\  end
        \\end
    );
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    // 0.5 s of clip at double speed: over in 15 ticks of 60 a second.
    for (0..8) |_| fixture.session.tick(1.0 / 60.0);
    try expectEqualStrings("Slash", fixture.arms().getClip());
    try expect(!fixture.arms().finished);
    for (0..16) |_| fixture.session.tick(1.0 / 60.0);
    try expect(fixture.arms().finished);
    try expectApproxEqAbs(@as(f32, 0.5), fixture.arms().time, 1e-6);
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    // The event came once, with the layer's name and the clip's.
    const layers = fixture.session.world.getComponent(fixture.hero, components.AnimationLayers).?;
    try expectEqual(@as(f32, 1), layers.layers[1].weight);
    // Stop puts the layer back as the scene has it.
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("", fixture.arms().getClip());
    try expectEqual(@as(f32, 0), fixture.arms().time);
}

test "animation layers: the arm a script swings is where boneWorldTransform and the script's bone_transform say" {
    var fixture = try Fixture.init(
        \\function on_update(self, dt)
        \\  zigame.animation.set_layer(self, "Arms", { clip = "Point", weight = 1 })
        \\  local hand = zigame.animation.bone_transform(self, "Hand")
        \\  local foot = zigame.animation.bone_transform(self, "Foot")
        \\  assert(hand.position.y > foot.position.y)
        \\end
    );
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    for (0..20) |_| fixture.session.tick(1.0 / 60.0);
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    const library = &fixture.session.animation_library;
    const hand = animation.boneWorldTransform(&fixture.session.world, library, fixture.hero, "Hand").?;
    // `Point` holds the arm a quarter turn about Y: the hand is 0.3 m behind
    // the shoulder, not 0.3 m beside it as in `Walk`.
    const hips = animation.boneWorldTransform(&fixture.session.world, library, fixture.hero, "Hips").?;
    try expectApproxEqAbs(@as(f32, 0.2), hand.position[0], 1e-3);
    try expectApproxEqAbs(hips.position[2] - 0.3, hand.position[2], 1e-3);
}

fn expectError(script: []const u8, message: []const u8) !void {
    var fixture = try Fixture.init(script);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    for (0..2) |_| fixture.session.tick(1.0 / 60.0);
    const errors = fixture.session.script_errors.items;
    if (errors.len == 0) return error.NoScriptError;
    if (std.mem.indexOf(u8, errors[0].message, message) == null) {
        std.debug.print("got: {s}\n", .{errors[0].message});
        return error.OtherMessage;
    }
    // A refused write leaves the layer as it was.
    try expectEqualStrings("", fixture.arms().getClip());
    try expectEqual(@as(f32, 1), fixture.arms().weight);
}

test "animation layers: a wrong layer, field, clip or bone is an error that names the right one" {
    try expectError("function on_start(self) zigame.animation.set_layer(self, 'Legs', { weight = 0 }) end", "has no such animation layer (it has: Arms, 2)");
    try expectError("function on_start(self) zigame.animation.set_layer(self, 'Arms', { wieght = 0 }) end", "a layer has no field \"wieght\"");
    try expectError("function on_start(self) zigame.animation.set_layer(self, 'Arms', { weight = 3 }) end", "AnimationLayers.weight must be between 0 and 1");
    try expectError("function on_start(self) zigame.animation.set_layer(self, 'Arms', { clip = 'Slahs' }) end", "no clip and no BlendTree called \"Slahs\" (did you mean \"Slash\"?)");
    try expectError("function on_start(self) zigame.animation.set_layer(self, 'Arms', { bones = 'spine' }) end", "no bone called \"spine\" (did you mean \"Spine\"?)");
    try expectError("function on_start(self) self:set('AnimationLayers', { layers = { { clip = 'Slash' }, { wieght = 0 } } }) end", "AnimationLayers.layers[2] has no field \"wieght\"");
}
