//! **Shot in the shoulder, off a ledge, and up again, on two machines**: the
//! match the gate of falling characters plays (docs/NETWORKING.md →
//! "Characters that fall"). A person with get-up clips, a fox on four legs and
//! a strider with a tail of twelve bones stand with their toes near the edge of
//! a ledge. The client fires at the three one after another; the host works
//! each shot out as that client saw it (`as_seen_by`) and pushes the bone it
//! met. `ragdoll_gate_tests.zig` measures it, `gpu/ragdoll_gate_render_tests.zig`
//! draws what both see.
const std = @import("std");
const figure_fixture = @import("../animation/figure_fixture.zig");
const input_frame_mod = @import("input_frame.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const Session = @import("../ops/ops.zig").Session;

const InputFrame = input_frame_mod.InputFrame;
const allocator = std.testing.allocator;

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

/// Who is shot. The strider is the first of them, and the fox the last: a long
/// tail comes to rest late, and there is a moment in which all three lie.
pub const names = [_][]const u8{ "Person", "Fox", "Strider" };
/// The bone each is aimed at, half way down to the next: a shoulder, and the
/// foreleg of the fox, whose shoulder is in its trunk.
pub const aimed = [_][]const u8{ "LeftArm", "b_LeftForeArm_010", "LeftArm" };
pub const ledge_height: f32 = 1.4;
/// The client pulls the trigger in these ticks of its own.
const shots = [_]u64{ 90, 100, 110 };

/// The host's: each press of slot 2's fire is a shot at the next of them, from
/// behind on their left, as slot 2 saw it. What it met is told by an entity's
/// name.
const gun_script =
    \\local targets = {
    \\  { name = "Strider", bone = "LeftArm", toward = "LeftForeArm", push = 420 },
    \\  { name = "Person", bone = "LeftArm", toward = "LeftForeArm", push = 230 },
    \\  { name = "Fox", bone = "b_LeftForeArm_010", toward = "b_LeftHand_011", push = 270 },
    \\}
    \\local aim = { x = -0.6, y = -0.08, z = 0.8 }
    \\function on_start(self)
    \\  self.state.next = 1
    \\end
    \\function on_update(self, dt)
    \\  if not zigame.input.player(2).pressed("fire") then return end
    \\  local target = targets[self.state.next]
    \\  self.state.next = self.state.next + 1
    \\  if not target then return end
    \\  local model = zigame.world.find(target.name)
    \\  local joint = zigame.animation.bone_transform(model, target.bone).position
    \\  local after = zigame.animation.bone_transform(model, target.toward).position
    \\  local from = {
    \\    x = (joint.x + after.x) / 2 - aim.x * 6,
    \\    y = (joint.y + after.y) / 2 - aim.y * 6,
    \\    z = (joint.z + after.z) / 2 - aim.z * 6,
    \\  }
    \\  local hit = zigame.physics.raycast(from, aim, 20, { as_seen_by = 2, ignore = self.id })
    \\  if not (hit and hit.bone) then return end
    \\  zigame.world.spawn(target.name .. " hit in " .. hit.bone)
    \\  local push = target.push
    \\  zigame.ragdoll.push(hit.entity, { x = aim.x * push, y = 0.1 * push, z = aim.z * push }, hit.part, hit.point)
    \\end
;

const block = "\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"#6a7480\"},\"RigidBody\":{\"motion\":\"static\"}";

const extras = [_]test_project.Extra{
    .{ .name = "Ledge", .json = "{\"Transform\":{\"position\":[0,0.7,-1.2],\"scale\":[9,1.4,3.2]}," ++ block ++ ",\"Collider\":{\"shape\":\"box\",\"size\":[4.5,0.7,1.6]}}" },
    .{ .name = "Sun", .json = "{\"Transform\":{\"rotation\":[-0.4,0.25,0.12,0.87]},\"Light\":{\"kind\":\"directional\",\"intensity\":2.6}}" },
    .{ .name = "Gun", .json = "{\"Transform\":{\"position\":[0,3,-9]},\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/gun.lua\"},\"Replicated\":{}}" },
    .{ .name = "PersonBody", .json = bodyJson(3, "-2.6", 1.75, "0.3") },
    .{ .name = "Person", .parent = "PersonBody", .json = modelJson("-0.875", "1", "assets/hero.glb", "Idle", "\"from_back\":\"Get up back\",\"from_front\":\"Get up front\",") },
    .{ .name = "FoxBody", .json = bodyJson(4, "0", 0.8, "0.25") },
    .{ .name = "Fox", .parent = "FoxBody", .json = modelJson("-0.4", "0.01", "assets/fox.glb", "Survey", "") },
    .{ .name = "StriderBody", .json = bodyJson(5, "2.4", 1.3, "0.3") },
    .{ .name = "Strider", .parent = "StriderBody", .json = modelJson("-0.65", "1", "assets/strider.glb", "Idle", "") },
};

fn bodyJson(comptime slot: u8, comptime x: []const u8, comptime height: f32, comptime radius: []const u8) []const u8 {
    return std.fmt.comptimePrint("{{\"Transform\":{{\"position\":[{s},{d},0.05]}},\"CharacterBody\":{{\"height\":{d},\"radius\":{s},\"layer\":\"players\"}},\"PlayerSlot\":{{\"slot\":{d}}},\"Replicated\":{{}}}}", .{ x, ledge_height + height / 2, height, radius, slot });
}

fn modelJson(comptime down: []const u8, comptime scale: []const u8, comptime mesh: []const u8, comptime clip: []const u8, comptime rises: []const u8) []const u8 {
    return "{\"Transform\":{\"position\":[0," ++ down ++ ",0],\"scale\":[" ++ scale ++ "," ++ scale ++ "," ++ scale ++ "]},\"MeshRenderer\":{\"mesh\":\"" ++ mesh ++ "\"}," ++
        "\"Animator\":{\"clip\":\"" ++ clip ++ "\"},\"Ragdoll\":{" ++ rises ++ "\"get_up_after\":2.5},\"Replicated\":{\"fields\":\"Animator, Ragdoll\",\"velocity\":false}}";
}

pub fn createProject() !test_project.Created {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return test_project.createWith(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &extras,
        .files = &.{
            .{ "assets/hero.glb", try figure_fixture.heroGlb(arena.allocator()) },
            .{ "assets/fox.glb", fox_glb },
            .{ "assets/strider.glb", try figure_fixture.striderGlb(arena.allocator()) },
            .{ "scripts/gun.lua", gun_script },
        },
    });
}

/// Slot 2 fires three times.
fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
    var frame = InputFrame{};
    if (slot == 2 and std.mem.indexOfScalar(u64, &shots, tick) != null) frame.setButton(&session.input_map, "fire", true);
    return frame;
}

/// A host and one client, 150 ms each way, 20 ms jitter, 5 % lost.
pub fn play(root: []const u8, ticks: u64, watch: sim_harness.Watch) !sim_harness.Report {
    return sim_harness.run(allocator, std.testing.io, root, .{
        .model = .state_sync,
        .peers = 2,
        .players = 5,
        .ticks = ticks,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 17,
        .verify_replay = true,
        .drive = .{ .ctx = watch.ctx, .call = drive },
        .watch = watch,
    });
}
