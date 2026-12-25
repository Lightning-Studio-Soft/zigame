//! **What is kept beside a character, with memory that runs out**: reading,
//! writing, fitting and borrowing are done over with each allocation failing
//! once. Every time the failure comes back as `error.OutOfMemory`, what was
//! taken is given back, and the model has the clips it had.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const climb_fixture = @import("climb_fixture.zig");
const clip_file = @import("clip_file.zig");
const figures = @import("figure_fixture.zig");
const pose_file = @import("pose_file.zig");
const body_fit = @import("../physics/body_fit.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");
const steady_memory = @import("../util/steady_memory.zig");

const Allocator = std.mem.Allocator;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

fn failEach(comptime case: anytype, given: anytype) !void {
    try std.testing.checkAllAllocationFailures(steady_memory.allocator, case, given);
}

fn readBody(memory: Allocator, json: []const u8) !void {
    var body: skeleton_body.Body = .{};
    var diag: skeleton_body.Diag = .{};
    try skeleton_body.parse(memory, json, &body, &diag);
    memory.free(try skeleton_body.encode(memory, &body));
}

fn fitBody(memory: Allocator, model: *const gltf.Model) !void {
    const body = try body_fit.fit(memory, model, math.identity(), .{});
    try expectEqual(@as(usize, 16), body.list().len);
}

test "a body is fitted, written and read again, or nothing is left of it" {
    var model = try climb_fixture.climberModel(allocator);
    defer model.deinit();
    try failEach(fitBody, .{@as(*const gltf.Model, &model)});
    const body = try body_fit.fit(allocator, &model, math.identity(), .{});
    const json = try skeleton_body.encode(allocator, &body);
    defer allocator.free(json);
    try failEach(readBody, .{@as([]const u8, json)});
}

/// The model is read with the memory that fails: what is added to it is its own.
fn addPoses(memory: Allocator, glb: []const u8, json: []const u8) !void {
    var problem: pose_file.Problem = .{};
    var file = try pose_file.parse(memory, json, &problem);
    defer file.deinit();
    memory.free(try pose_file.encode(memory, file.poses));
    var model = try gltf.parse(memory, glb, null, null);
    defer model.deinit();
    const own = model.animations.len;
    pose_file.addTo(&model, &file) catch |err| {
        try expectEqual(own, model.animations.len);
        return err;
    };
    try expectEqual(own + 2, model.animations.len);
}

test "the poses beside a model are read and added, or it has its own clips" {
    const glb = try climb_fixture.climberGlb(allocator);
    defer allocator.free(glb);
    try failEach(addPoses, .{
        @as([]const u8, glb),
        @as([]const u8,
            \\{"poses": {"Aim": {"LeftUpperArm": [0, 0, 90]}, "Sit": {"Hips": {"turn": [-8, 0, 0], "move": [0, -0.42, 0]}, "LeftThigh": [-85, 0, 0]}}}
        ),
    });
}

fn borrowClips(memory: Allocator, glb: []const u8, other: *const gltf.Model, json: []const u8) !void {
    var problem: clip_file.Problem = .{};
    var file = try clip_file.parse(memory, json, &problem);
    defer file.deinit();
    memory.free(try clip_file.encode(memory, file.lenders));
    var model = try gltf.parse(memory, glb, null, null);
    defer model.deinit();
    const own = model.animations.len;
    var told: std.ArrayList(clip_file.Lent) = .empty;
    defer told.deinit(memory);
    clip_file.borrow(memory, &model, other, &file.lenders[0], &told) catch |err| {
        try expectEqual(own, model.animations.len);
        return err;
    };
    try expectEqual(own + 1, model.animations.len);
}

test "another model's clip is read, made over and added, or the model has its own" {
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    var other = try gltf.parse(allocator, hero, null, null);
    defer other.deinit();
    try failEach(borrowClips, .{
        @as([]const u8, stocky), @as(*const gltf.Model, &other),
        @as([]const u8,
            \\{"assets/hero.glb": {"clips": {"Go": "Walk"}, "bones": {"spine_02": ""}, "stride": 0.6}}
        ),
    });
}
