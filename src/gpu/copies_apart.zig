//! **Why the copies of a model are drawn one by one.** As a rule those of a `ModelScatter`
//! are drawn from what is kept of them (`kept_models.zig`), a few draws for all.
//! What cannot be drawn like that makes each copy a draw of its own in every
//! frame, which takes the processor many times as long and looks the same. So
//! it is said: in the log once it goes on, and in the frame report by name
//! (docs/RENDERING.md → "Copies drawn one by one").
const std = @import("std");
const Entity = @import("../ecs/world.zig").Entity;
const Set = @import("model_scatter.zig").Set;

const log = std.log.scoped(.render);
const Allocator = std.mem.Allocator;

pub const Why = enum {
    /// A still, or a side of a probe: no picture that comes again.
    aside,
    not_kept,
    see_through,
    moves,
    too_many,
    layers,
    surface,
    changes,
    /// The models of a `TerrainScatter` rule, whose cells come and go.
    grown,

    /// After "because".
    pub fn words(self: Why) []const u8 {
        return switch (self) {
            .aside => "this picture is drawn once",
            .not_kept => "nothing is kept of this picture",
            .see_through => "their material is see-through",
            .moves => "the entity they belong to moves",
            .too_many => "there are more copies than can be kept",
            .layers => "their material has a coat, a sheen, glass or another layer",
            .surface => "their material has depth, detail or wear",
            .changes => "their material changes in every frame",
            .grown => "a TerrainScatter rule grows them",
        };
    }

    /// What to do about it. One sentence.
    pub fn next(self: Why) []const u8 {
        return switch (self) {
            .aside, .not_kept => "Look in the log for what the renderer could not keep.",
            .see_through => "Give them a material that is solid, or cut out (`alpha_mode` cutout).",
            .moves => "Keep the entity with the ModelScatter still, and give what has to move a small ModelScatter of its own.",
            .too_many => "Take copies out of the places files.",
            .layers => "Give them a material without a coat, a sheen or glass.",
            .surface => "Take the depth, the detail and the wear off their material.",
            .changes => "Leave their Material as it is, and have a shader of your own change its look by the time.",
            .grown => "Lower the rule's `density` or its `draw_distance`, or put them in a places file of a ModelScatter.",
        };
    }
};

/// One scatter of the frame, or one rule of it. `mesh` is the world's own text.
pub const Told = struct { owner: Entity, rule: u32 = 0, mesh: []const u8, copies: usize, why: Why };

/// Frames in a row before the log says so: a level that loads and an entity
/// that is put elsewhere are over by then.
const patience = 20;
/// Fewer copies than this are drawn as fast one by one.
pub const worth_saying = 1000;

pub const Log = struct {
    list: std.ArrayList(Told) = .empty,
    /// How many frames in a row, by the reason.
    going: std.EnumArray(Why, u32) = .initFill(0),
    said: std.EnumSet(Why) = .empty,

    pub fn deinit(self: *Log, allocator: Allocator) void {
        self.list.deinit(allocator);
        self.* = .{};
    }

    pub fn begin(self: *Log) void {
        self.list.clearRetainingCapacity();
    }

    pub fn note(self: *Log, allocator: Allocator, set: *const Set, copies: usize, why: Why) error{OutOfMemory}!void {
        if (why == .aside or copies == 0) return;
        // A model of several parts is said once.
        for (self.list.items) |*told| if (told.owner == set.owner and told.rule == set.rule) return;
        try self.list.append(allocator, .{ .owner = set.owner, .rule = set.rule, .mesh = set.mesh, .copies = copies, .why = why });
    }

    /// Once the frame's scatters are in, and no picture between two frames.
    pub fn tell(self: *Log) void {
        for (std.enums.values(Why)) |why| {
            var copies: usize = 0;
            var most: ?*const Told = null;
            for (self.list.items) |*told| if (told.why == why) {
                copies += told.copies;
                if (most == null or told.copies > most.?.copies) most = told;
            };
            const going = self.going.getPtr(why);
            going.* = if (copies < worth_saying) 0 else going.* +| 1;
            if (going.* != patience or self.said.contains(why)) continue;
            self.said.insert(why);
            log.warn("{d} copies of {s} are drawn one by one, each a draw of its own in every frame, because {s}. {s}", .{ copies, most.?.mesh, why.words(), why.next() });
        }
    }
};

test "copies drawn one by one are said once, when it goes on, and not of a few" {
    const allocator = std.testing.allocator;
    var apart = Log{};
    defer apart.deinit(allocator);
    const Frames = struct {
        fn draw(of: *Log, count: usize, frames: usize) !void {
            for (0..frames) |_| {
                of.begin();
                try of.list.append(allocator, .{ .owner = 1, .mesh = "assets/pine.glb", .copies = count, .why = .see_through });
                of.tell();
            }
        }
    };
    try Frames.draw(&apart, worth_saying - 1, patience * 2);
    try Frames.draw(&apart, worth_saying, patience - 1);
    try std.testing.expect(!apart.said.contains(.see_through));
    apart.begin();
    apart.tell();
    try Frames.draw(&apart, worth_saying, patience - 1);
    try std.testing.expect(!apart.said.contains(.see_through));
    try Frames.draw(&apart, worth_saying, 1);
    try std.testing.expect(apart.said.contains(.see_through));
    try std.testing.expectEqual(1, apart.said.count());
}
