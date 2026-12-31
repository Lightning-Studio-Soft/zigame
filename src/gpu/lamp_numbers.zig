//! Which number each lamp of a scene has, from 1 on. The probes of the bounced light keep by it how much of a lamp's light gets round to where
//! they stand (`PROBE_GUIDE_LAMPS` in light_probe_update.wgsl), over many pictures. So a lamp keeps its number for as long as it is there, also
//! while it is dark, and whatever else comes and goes. A sun has 0.
const std = @import("std");
const Entity = @import("../ecs/sparse_set.zig").Entity;

const Allocator = std.mem.Allocator;

pub const LampNumbers = struct {
    /// As many as there are, with the suns' (`LAMP_NUMBERS` in environment.wgsl). Of more lamps some share one.
    pub const count = 12;

    lamps: std.ArrayList(Entity) = .empty,
    numbers: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *LampNumbers, allocator: Allocator) void {
        self.lamps.deinit(allocator);
        self.numbers.deinit(allocator);
        self.* = .{};
    }

    /// The numbers of `lamps`, in their order. One that wasn't there the last time has the number that fewest others have.
    pub fn of(self: *LampNumbers, allocator: Allocator, lamps: []const Entity) Allocator.Error![]const u8 {
        if (std.mem.eql(Entity, self.lamps.items, lamps)) return self.numbers.items;
        var before: std.AutoHashMapUnmanaged(Entity, u8) = .empty;
        defer before.deinit(allocator);
        try before.ensureTotalCapacity(allocator, @intCast(self.lamps.items.len));
        for (self.lamps.items, self.numbers.items) |lamp, number| before.putAssumeCapacity(lamp, number);
        try self.lamps.ensureTotalCapacity(allocator, lamps.len);
        try self.numbers.ensureTotalCapacity(allocator, lamps.len);
        self.lamps.clearRetainingCapacity();
        self.numbers.clearRetainingCapacity();
        self.lamps.appendSliceAssumeCapacity(lamps);
        var taken: [count]u32 = @splat(0);
        taken[0] = std.math.maxInt(u32);
        for (lamps) |lamp| {
            const number = before.get(lamp) orelse 0;
            self.numbers.appendAssumeCapacity(number);
            if (number != 0) taken[number] += 1;
        }
        for (self.numbers.items) |*number| if (number.* == 0) {
            number.* = @intCast(std.mem.findMin(u32, &taken));
            taken[number.*] += 1;
        };
        return self.numbers.items;
    }
};

const testing = std.testing;

test "a lamp keeps its number whatever comes and goes" {
    var numbers: LampNumbers = .{};
    defer numbers.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, try numbers.of(testing.allocator, &.{ 10, 20, 30, 40 }));
    // One goes, and the last takes its place in the list.
    try testing.expectEqualSlices(u8, &.{ 1, 4, 3 }, try numbers.of(testing.allocator, &.{ 10, 40, 30 }));
    // A new one takes the number that is free.
    try testing.expectEqualSlices(u8, &.{ 2, 1, 4, 3 }, try numbers.of(testing.allocator, &.{ 50, 10, 40, 30 }));
}

test "of more lamps than numbers as few as can be share one, and none has the suns'" {
    var numbers: LampNumbers = .{};
    defer numbers.deinit(testing.allocator);
    var lamps: [30]Entity = undefined;
    for (&lamps, 1..) |*lamp, id| lamp.* = @intCast(id);
    var have: [LampNumbers.count]u32 = @splat(0);
    for (try numbers.of(testing.allocator, &lamps)) |number| have[number] += 1;
    try testing.expectEqual(0, have[0]);
    for (have[1..]) |many| try testing.expect(many == 2 or many == 3);
}
