//! **The collision-layer matrix** — what collides with what, said once.
//!
//! A project declares its layers and the pairs that ignore each other in
//! `project.json`:
//!
//! ```json
//! "collision": {
//!   "layers": ["default", "player", "enemy", "pickup", "ghost"],
//!   "ignore": [["player", "pickup"], ["enemy", "enemy"], ["ghost", "default"]]
//! }
//! ```
//!
//! and a `Collider` (or a `CharacterBody`) names its layer with a **word**, not
//! a number, so reordering the list never silently re-tags a level.
//!
//! Everything collides with everything until an `ignore` pair says otherwise —
//! the safe default, because a game that has said nothing about layers behaves
//! exactly as it did before there were any. `default` is always layer 0 and is
//! what an empty `Collider.layer` means, whether or not the project lists it.
//!
//! Both engines read this: Jolt packs the layer index into its object layer and
//! consults the matrix in its pair filter; Box2D turns it into
//! `categoryBits`/`maskBits`. `zigame check` names a `layer` no project
//! declares, which is the only way a typo here could ever be found.
const std = @import("std");
const log = @import("../util/log.zig").scoped(.physics);

/// How many layers a project may have. Sixteen is a `u16` mask per layer, which
/// is what Box2D's category bits are, and more layers than any 2D or 3D game
/// this engine is for has ever wanted.
pub const max_layers = @import("../project/physics_settings.zig").max_layers;
/// Longest layer name.
pub const max_name_len = @import("../project/physics_settings.zig").max_name_bytes;
/// The layer an empty `Collider.layer` means, and always index 0.
pub const default_name = "default";

/// The layers a project declares and the pairs that ignore each other.
pub const Matrix = extern struct {
    names: [max_layers][max_name_len + 1]u8 = @splat(@splat(0)),
    name_lens: [max_layers]u8 = @splat(0),
    /// Bit `j` of `mask[i]` is "layer i collides with layer j". Symmetric.
    mask: [max_layers]u16 = @splat(0xFFFF),
    /// How many layers are declared (at least 1: `default`).
    count: u8 = 1,

    /// The matrix a project with no `collision` key has: one layer, everything
    /// collides.
    pub fn init() Matrix {
        var self = Matrix{};
        self.setName(0, default_name);
        return self;
    }

    fn setName(self: *Matrix, index: usize, name: []const u8) void {
        const copy_len = @min(name.len, max_name_len);
        @memcpy(self.names[index][0..copy_len], name[0..copy_len]);
        @memset(self.names[index][copy_len..], 0);
        self.name_lens[index] = @intCast(copy_len);
    }

    /// The name of layer `index`.
    pub fn nameOf(self: *const Matrix, index: usize) []const u8 {
        if (index >= self.count) return "";
        return self.names[index][0..self.name_lens[index]];
    }

    /// The index of a named layer, or null when the project never declared it.
    /// An empty name is `default` (index 0), which is what a `Collider` that
    /// says nothing means.
    pub fn indexOf(self: *const Matrix, name: []const u8) ?u8 {
        if (name.len == 0) return 0;
        for (0..self.count) |index| {
            if (std.mem.eql(u8, self.nameOf(index), name)) return @intCast(index);
        }
        return null;
    }

    /// The index a body should use for `name`: the declared one, or `default`
    /// with the caller left to report the typo (`zigame check` does).
    pub fn indexOrDefault(self: *const Matrix, name: []const u8) u8 {
        return self.indexOf(name) orelse 0;
    }

    /// Whether two layers collide.
    pub fn collide(self: *const Matrix, first: u8, second: u8) bool {
        if (first >= max_layers or second >= max_layers) return true;
        return (self.mask[first] & (@as(u16, 1) << @intCast(second))) != 0;
    }

    /// Make two layers ignore each other, both ways.
    pub fn ignore(self: *Matrix, first: u8, second: u8) void {
        if (first >= max_layers or second >= max_layers) return;
        self.mask[first] &= ~(@as(u16, 1) << @intCast(second));
        self.mask[second] &= ~(@as(u16, 1) << @intCast(first));
    }

    /// The Box2D category bits of a layer: one bit, its own index.
    pub fn categoryBits(_: *const Matrix, layer: u8) u32 {
        return @as(u32, 1) << @intCast(@min(layer, max_layers - 1));
    }

    /// The Box2D mask bits of a layer: every layer it still collides with.
    pub fn maskBits(self: *const Matrix, layer: u8) u32 {
        if (layer >= max_layers) return 0xFFFF;
        return self.mask[layer];
    }
};

/// What the `collision` key of a manifest looks like. Unknown keys are ignored,
/// like everywhere else in the project format.
const CollisionKey = struct {
    collision: ?struct {
        layers: ?[]const []const u8 = null,
        ignore: ?[]const []const []const u8 = null,
    } = null,
};

/// Build the backend matrix from a validated settings draft.
pub fn fromSettings(settings: @import("../project/physics_settings.zig").Collision) !Matrix {
    try settings.validate();
    var matrix = Matrix.init();
    for (settings.layers) |name| {
        if (std.mem.eql(u8, name, default_name)) continue;
        matrix.setName(matrix.count, name);
        matrix.count += 1;
    }
    for (settings.ignore) |pair| matrix.ignore(matrix.indexOf(pair[0]).?, matrix.indexOf(pair[1]).?);
    return matrix;
}

/// Read the matrix out of a `project.json`'s bytes. Every failure answers the
/// default matrix — a project must never fail to open over a collision table —
/// but each one is logged, because it is a typo the author wants to see.
pub fn fromManifest(allocator: std.mem.Allocator, json: []const u8) Matrix {
    var matrix = Matrix.init();
    const parsed = std.json.parseFromSlice(CollisionKey, allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return matrix;
    defer parsed.deinit();
    const collision = parsed.value.collision orelse return matrix;

    if (collision.layers) |names| {
        var next: usize = 1;
        for (names) |name| {
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, default_name)) continue;
            if (next >= max_layers) {
                log.warn("project.json: at most {d} collision layers; \"{s}\" and the rest are ignored", .{ max_layers, name });
                break;
            }
            if (matrix.indexOf(name) != null) {
                log.warn("project.json: collision layer \"{s}\" is declared twice", .{name});
                continue;
            }
            matrix.setName(next, name);
            next += 1;
            matrix.count = @intCast(next);
        }
    }

    if (collision.ignore) |pairs| {
        for (pairs) |pair| {
            if (pair.len != 2) {
                log.warn("project.json: a collision \"ignore\" entry is a pair of layer names", .{});
                continue;
            }
            const first = matrix.indexOf(pair[0]) orelse {
                log.warn("project.json: collision ignore names \"{s}\", which is not a declared layer", .{pair[0]});
                continue;
            };
            const second = matrix.indexOf(pair[1]) orelse {
                log.warn("project.json: collision ignore names \"{s}\", which is not a declared layer", .{pair[1]});
                continue;
            };
            matrix.ignore(first, second);
        }
    }
    return matrix;
}

test "a project with no collision key collides with everything" {
    const matrix = fromManifest(std.testing.allocator, "{\"name\":\"Game\"}");
    try std.testing.expectEqual(@as(u8, 1), matrix.count);
    try std.testing.expectEqualStrings("default", matrix.nameOf(0));
    try std.testing.expect(matrix.collide(0, 0));
    try std.testing.expectEqual(@as(?u8, 0), matrix.indexOf(""));
    try std.testing.expect(matrix.indexOf("ghost") == null);
}

test "declared layers get indices and ignored pairs stop colliding, both ways" {
    const json =
        \\{"name":"Game","collision":{"layers":["default","player","ghost"],
        \\ "ignore":[["player","ghost"],["ghost","ghost"]]}}
    ;
    const matrix = fromManifest(std.testing.allocator, json);
    try std.testing.expectEqual(@as(u8, 3), matrix.count);
    const player = matrix.indexOf("player").?;
    const ghost = matrix.indexOf("ghost").?;
    try std.testing.expect(!matrix.collide(player, ghost));
    try std.testing.expect(!matrix.collide(ghost, player));
    try std.testing.expect(!matrix.collide(ghost, ghost));
    try std.testing.expect(matrix.collide(player, 0));
    try std.testing.expect(matrix.collide(player, player));
}

test "the Box2D bits say the same thing as the matrix" {
    const json = "{\"collision\":{\"layers\":[\"player\",\"ghost\"],\"ignore\":[[\"player\",\"ghost\"]]}}";
    const matrix = fromManifest(std.testing.allocator, json);
    const player = matrix.indexOf("player").?;
    const ghost = matrix.indexOf("ghost").?;
    try std.testing.expect((matrix.maskBits(player) & matrix.categoryBits(ghost)) == 0);
    try std.testing.expect((matrix.maskBits(player) & matrix.categoryBits(player)) != 0);
}

test "a malformed table is the default matrix and never a failure" {
    try std.testing.expectEqual(@as(u8, 1), fromManifest(std.testing.allocator, "not json").count);
    try std.testing.expectEqual(@as(u8, 1), fromManifest(std.testing.allocator, "{\"collision\":5}").count);
    const bad_pair = fromManifest(std.testing.allocator, "{\"collision\":{\"ignore\":[[\"a\"]]}}");
    try std.testing.expectEqual(@as(u8, 1), bad_pair.count);
}
