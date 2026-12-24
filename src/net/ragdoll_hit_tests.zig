//! **A character that a car or a rocket hits**, over a real match (docs/NETWORKING.md →
//! "Characters that fall"): on another machine it flies as it does on the host, every
//! limb of it, and lies as it lies there. Its flight is no respawn, however fast.
const std = @import("std");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const input_frame = @import("input_frame.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;
const Joints = @import("ragdoll_eye.zig").Joints;
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const test_project = @import("state_sync_test_project.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const cast = [_]test_project.Extra{
    .{ .name = "Villain", .json = "{\"Transform\":{\"position\":[0,0.9,-4]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3},\"Replicated\":{}}" },
    .{ .name = "VillainModel", .parent = "Villain", .json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{},\"Ragdoll\":{},\"Replicated\":{\"fields\":\"Animator, Ragdoll\",\"velocity\":false}}" },
    .{ .name = "Judge", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/judge.lua\"}}" },
};

/// What the host drew, and how far from it another machine drew the same character.
const Eyes = struct {
    /// Ticks the host's last pictures reach back.
    const back = 40;

    arena: std.heap.ArenaAllocator = .init(allocator),
    host: std.ArrayList(Joints) = .empty,
    /// The most a joint was off, and its pelvis alone.
    off: f32 = 0,
    pelvis: f32 = 0,
    /// Off by more than a hand, in ticks.
    past: u32 = 0,
    /// How fast the pelvis went there, m/s.
    speed: f32 = 0,
    /// The tick it came to rest in there, and how far off it lies here after that.
    rests: ?u64 = null,
    lies: f32 = 0,
    failed: ?anyerror = null,

    fn deinit(self: *Eyes) void {
        self.host.deinit(allocator);
        self.arena.deinit();
    }

    fn drive(_: *anyopaque, _: u8, _: u64, _: *Session) ?input_frame.InputFrame {
        return .{};
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Eyes = @ptrCast(@alignCast(ctx));
        self.look(slot, tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn look(self: *Eyes, slot: u8, tick: u64, session: *Session) !void {
        if (tick < 40) return;
        _ = self.arena.reset(.retain_capacity);
        const model = session.findEntityByName("VillainModel") orelse return error.NoSuchCharacter;
        const ragdoll = session.world.getComponent(model, components.Ragdoll).?;
        const joints = try Joints.of(self.arena.allocator(), session, model);
        if (slot == 1) {
            if (self.host.getLastOrNull()) |last| self.speed = @max(self.speed, math.length3(joints.at[0] - last.at[0])[0] * 60);
            if (ragdoll.settled and self.rests == null) self.rests = tick;
            return self.host.append(allocator, joints);
        }
        if (ragdoll.state != .limp) return;
        self.see(&joints);
        if (self.rests) |rested| if (tick > rested + back) {
            self.lies = @max(self.lies, joints.from(&self.host.items[self.host.items.len - 1]));
        };
    }

    /// From the nearest place its body went through there, the way between two ticks
    /// included: at 50 m/s that is a metre.
    fn see(self: *Eyes, here: *const Joints) void {
        const drawn = self.host.items[self.host.items.len -| back..];
        var least: f32 = std.math.inf(f32);
        var pelvis: f32 = 0;
        for (drawn[0 .. drawn.len - 1], drawn[1..]) |*one, *next| for (0..9) |eighth| {
            const share = math.splat3(@as(f32, @floatFromInt(eighth)) / 8);
            var there = one.*;
            for (there.at[0..there.count], next.at[0..there.count]) |*at, to| at.* += (to - at.*) * share;
            const off = here.from(&there);
            if (off >= least) continue;
            least = off;
            pelvis = math.length3(here.at[0] - there.at[0])[0];
        };
        self.off = @max(self.off, least);
        self.pelvis = @max(self.pelvis, pelvis);
        self.past += @intFromBool(least > 0.15);
    }
};

test "one that a car or a rocket hits flies on another machine as it does on the host, and lies as it lies there" {
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    var worst: f32 = 0;
    var lies: f32 = 0;
    for ([_]f32{ 1500, 4000 }) |impulse| for ([_]sim_network.Conditions{
        .{ .latency_ms = 40, .jitter_ms = 5 },
        .{ .latency_ms = 100, .jitter_ms = 20, .loss_percent = 8 },
    }) |conditions| {
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self) self.state.tick = 0 end
            \\function on_update(self, dt)
            \\  self.state.tick = self.state.tick + 1
            \\  if self.state.tick == 50 then zigame.ragdoll.fall(zigame.world.find("Villain"), {{ x = 0, y = {d}, z = {d} }}, "chest") end
            \\end
        , .{ impulse * 0.25, -impulse });
        defer allocator.free(script);
        var project = try test_project.createWith(.{
            .players = 0,
            .crates = 0,
            .dropper = false,
            .extra = &cast,
            .files = &.{ .{ "assets/climber.glb", glb }, .{ "scripts/judge.lua", script } },
        });
        defer project.deinit();
        var eyes = Eyes{};
        defer eyes.deinit();
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .state_sync,
            .peers = 2,
            .players = 2,
            .ticks = 560,
            .conditions = conditions,
            .seed = 33,
            .drive = .{ .ctx = &eyes, .call = Eyes.drive },
            .watch = .{ .ctx = &eyes, .call = Eyes.watch },
        });
        defer report.deinit(allocator);
        if (eyes.failed) |err| return err;
        std.debug.print("\n[hit] {d} kg m/s, {d} % lost: {d:.0} m/s there; off by {d:.2} m at most, its pelvis by {d:.2}, past 15 cm for {d} ticks; at rest there in tick {?d}, and {d:.3} m off", .{ impulse, conditions.loss_percent, eyes.speed, eyes.off, eyes.pelvis, eyes.past, eyes.rests, eyes.lies });
        try expect(eyes.speed > impulse / 100);
        worst = @max(worst, eyes.off);
        lies = @max(lies, eyes.lies);
    };
    std.debug.print("\n", .{});
    try expect(worst < 0.5);
    try expect(lies < 0.02);
}
