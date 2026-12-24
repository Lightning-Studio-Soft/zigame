//! **A model's body drawn over its pictures** (`render_asset` with `body`,
//! docs/PHYSICS.md → "A body from a skeleton"): the file beside the model, put
//! on it at rest as the simulation puts it, in strokes over the picture the
//! renderer made (`debug_draw/body_draw.zig` says what the colours are). The
//! model is turned down behind them, and every stroke shows through it.
//!
//! Core tier: painted on the finished pixels, so it needs nothing of the
//! renderer and looks the same from each one. Over a clip it is where the clip
//! has the bones (`follow`).
const std = @import("std");
const Session = @import("ops.zig").Session;
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const rig_mod = @import("../animation/rig.zig");
const animator = @import("../animation/animator.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");
const body_plan = @import("../physics/body_plan.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");

const Allocator = std.mem.Allocator;

/// How far the model is turned down behind the strokes.
const muted = 0.55;
/// A stroke's width, as a share of the picture's shorter side.
const stroke_share = 1.0 / 300.0;

/// A body ready to draw over pictures of its model. Lives in the arena it was
/// read with.
pub const BodyPicture = struct {
    /// The body's file.
    file: []const u8,
    plan: body_plan.Plan,
    places: [body_plan.max_parts]body_plan.Place,
    left: math.Vec,
    /// Every bone at rest, its import settings applied.
    rest: []const math.Mat,
    import_root: math.Mat,

    /// Read the body beside the model at `path`; null when there is none to
    /// draw, with the reason in `refused`.
    pub fn read(arena: Allocator, session: *Session, model: *const gltf.Model, path: []const u8, import_root: math.Mat, refused: *[]const u8) error{OutOfMemory}!?BodyPicture {
        const file = try std.mem.concat(arena, u8, &.{ path, skeleton_body.suffix });
        if (!session.project.exists(file)) {
            refused.* = try std.fmt.allocPrint(arena, "{s} has no body to draw: make_body fits one to it", .{path});
            return null;
        }
        const text = session.project.readFile(arena, file, skeleton_body.max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                refused.* = try std.fmt.allocPrint(arena, "{s} cannot be read ({s})", .{ file, @errorName(err) });
                return null;
            },
        };
        const body = try arena.create(skeleton_body.Body);
        var diag: skeleton_body.Diag = .{};
        skeleton_body.parse(arena, text, body, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                refused.* = try std.fmt.allocPrint(arena, "{s}: {s}", .{ file, diag.message() });
                return null;
            },
        };
        const rig = rig_mod.of(arena, model, import_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSkeleton => {
                refused.* = try std.fmt.allocPrint(arena, "{s} has no skeleton for a body to follow", .{path});
                return null;
            },
        };
        const rest = try body_plan.restOf(arena, model, import_root);
        const plan = try body_plan.put(arena, model, rest, body, null);
        return .{ .file = file, .plan = plan, .places = plan.atRest(), .left = rig.left, .rest = rest, .import_root = import_root };
    }

    /// Put its parts where `clip` has the bones at `time`.
    pub fn follow(self: *BodyPicture, scratch: Allocator, model: *const gltf.Model, clip: *const gltf.Animation, time: f32) !void {
        const locals = try animator.evaluateLocals(scratch, model, clip, time);
        defer scratch.free(locals);
        const world = try animator.worldMatrices(scratch, model, locals);
        defer scratch.free(world);
        for (world) |*matrix| matrix.* = math.mul(matrix.*, self.import_root);
        self.places = self.plan.inPose(self.rest, world);
    }

    /// Draw it over one picture, seen from `position` turned by `rotation` with
    /// `fov` degrees top to bottom.
    pub fn over(self: *const BodyPicture, allocator: Allocator, pixels: []u8, width: u32, height: u32, position: math.Vec, rotation: math.Quat, fov: f32, near: f32, far: f32) !void {
        const wide: f32 = @floatFromInt(width);
        const high: f32 = @floatFromInt(height);
        const forward = math.rotate(rotation, math.vec3(0, 0, -1));
        const up = math.rotate(rotation, math.vec3(0, 1, 0));
        const view = debug_draw.View.init(
            math.lookAtRh(position, position + forward, up),
            math.perspectiveFovRh(math.toRadians(fov), wide / high, near, far),
            wide,
            high,
        ).withStroke(@max(1.2, @min(wide, high) * stroke_share));
        var batch = debug_draw.Batch.init(allocator);
        defer batch.deinit();
        var pen = debug_draw.pen.Pen.init(&batch, view);
        try debug_draw.body_draw.draw(&pen, &self.plan, &self.places, .{}, .{ .left = self.left });
        debug_draw.on_pixels.mute(pixels, muted);
        try debug_draw.on_pixels.draw(allocator, pixels, width, height, &batch, view);
    }
};
