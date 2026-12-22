//! Tests for old_name.zig, and for the lookups that go through it
//! (component_meta.zig, component_registry.zig, field_access.zig).
const std = @import("std");
const old_name = @import("old_name.zig");
const component_meta = @import("component_meta.zig");
const component_registry = @import("component_registry.zig");
const field_access = @import("field_access.zig");
const fixture = @import("renamed_fixture.zig");
const components = @import("../components/mod.zig");

const testing = std.testing;
const ComponentRegistry = component_registry.ComponentRegistry;

fn expectSaid(expected: []const u8, use: old_name.Use) !void {
    var buffer: [160]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{use}));
}

test "old_name: a component, a field, a table, a row's field and a word answer to what they were called, and say so once" {
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try fixture.register(&registry);

    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);

    const meta = registry.getMetaByName("Clasp") orelse return error.TheOldNameIsGone;
    try testing.expectEqualStrings("Grip", meta.name);
    try testing.expectEqualStrings("reach", (meta.field("range") orelse return error.TheOldNameIsGone).name);
    try testing.expectEqualStrings("reach", (meta.field("distance") orelse return error.TheOldNameIsGone).name);
    const fingers = meta.rowTable("digits") orelse return error.TheOldNameIsGone;
    try testing.expectEqualStrings("fingers", fingers.name);
    try testing.expectEqualStrings("size", (fingers.field("width") orelse return error.TheOldNameIsGone).name);

    var value: fixture.Grip = .{};
    const bytes: [*]u8 = std.mem.asBytes(&value);
    try field_access.writeEnumName(bytes, meta.field("shape").?, "cube");
    try testing.expectEqual(fixture.Shape.box, value.shape);
    try testing.expectError(error.UnknownVariant, field_access.writeEnumName(bytes, meta.field("shape").?, "cone"));

    // Asked again, each is still said once.
    _ = registry.getMetaByName("Clasp");
    _ = meta.field("range");
    try testing.expectEqual(@as(usize, 6), heard.len);
    try expectSaid("the component Clasp is called Grip since zigame 1.2.0", heard.list[0]);
    try expectSaid("Grip.range is called Grip.reach since zigame 1.2.0", heard.list[1]);
    try expectSaid("Grip.distance is called Grip.reach since zigame 1.1.0", heard.list[2]);
    try expectSaid("Grip.digits is called Grip.fingers since zigame 1.2.0", heard.list[3]);
    try expectSaid("fingers.width is called fingers.size since zigame 1.2.0", heard.list[4]);
    try expectSaid("shape's word \"cube\" is \"box\" since zigame 1.2.0", heard.list[5]);
}

test "old_name: the new names say nothing, a name nobody had is still unknown, and nobody need listen" {
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try fixture.register(&registry);

    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    const meta = registry.getMetaByName("Grip").?;
    _ = meta.field("reach").?;
    _ = meta.rowTable("fingers").?.field("size").?;
    _ = meta.field("shape").?.word("box").?;
    try testing.expect(registry.getMetaByName("Clutch") == null);
    try testing.expect(meta.field("grip") == null);
    try testing.expect(meta.rowTable("toes") == null);
    try testing.expectEqual(@as(usize, 0), heard.len);
    _ = old_name.listen(before);

    try testing.expect(registry.getMetaByName("Clasp") != null);
    try testing.expectEqual(@as(usize, 0), heard.len);
}

test "old_name: a component that takes a name another one had keeps it, and a dropped one takes its old names with it" {
    const Newer = struct { value: f32 = 0 };
    const newer = component_meta.describe(Newer, .{ .name = "Clasp" }, &.{.{ .name = "value", .field_type = .float }});

    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try fixture.register(&registry);
    try registry.register(newer);
    try testing.expectEqual(newer.type_id, registry.getMetaByName("Clasp").?.type_id);

    registry.truncate(1);
    try testing.expectEqualStrings("Grip", registry.getMetaByName("Clasp").?.name);
    registry.truncate(0);
    try testing.expect(registry.getMetaByName("Clasp") == null);
}

test "old_name: of two names of one thing the new one counts, and a newer old one before an older" {
    const olds = [_]old_name.OldName{ .{ .name = "range", .since = "1.3.0" }, .{ .name = "distance", .since = "1.1.0" } };
    const Said = struct {
        list: []const []const u8,
        pub fn contains(self: @This(), name: []const u8) bool {
            for (self.list) |each| if (std.mem.eql(u8, each, name)) return true;
            return false;
        }
    };
    for ([_]struct { []const []const u8, []const []const u8 }{
        .{ &.{"distance"}, &.{} },
        .{ &.{ "distance", "note" }, &.{} },
        .{ &.{ "range", "distance" }, &.{"distance"} },
        .{ &.{ "distance", "range" }, &.{"distance"} },
        .{ &.{ "distance", "reach" }, &.{"distance"} },
        .{ &.{ "range", "reach", "distance" }, &.{ "range", "distance" } },
    }) |case| {
        for (case[0]) |name| {
            const says_nothing = for (case[1]) |each| {
                if (std.mem.eql(u8, each, name)) break true;
            } else false;
            if (std.mem.eql(u8, name, "note")) continue;
            try std.testing.expectEqual(says_nothing, old_name.isSaidAnew(Said{ .list = case[0] }, name, "reach", &olds));
        }
    }
}

test "old_name: what never had another name is not asked about" {
    // A scene asks this of every field of every entity.
    const Asked = struct {
        times: *usize,

        pub fn contains(self: @This(), _: []const u8) bool {
            self.times.* += 1;
            return true;
        }
    };
    var times: usize = 0;
    try testing.expect(!old_name.isSaidAnew(Asked{ .times = &times }, "reach", "reach", &.{}));
    _ = old_name.isSaidAnew(Asked{ .times = &times }, "size", "reach", &.{});
    try testing.expectEqual(@as(usize, 0), times);
}

test "old_name: more old names than a call can keep are cut, never written past the end" {
    var heard: old_name.Heard = .{};
    var names: [old_name.Heard.max + 4][4]u8 = undefined;
    for (&names, 0..) |*name, index| {
        _ = std.fmt.bufPrint(name, "n{d:0>3}", .{index}) catch unreachable;
        const new = heard.add(.{ .kind = .lua, .was = name, .now = "now", .since = "1.2.0" });
        try testing.expectEqual(index < old_name.Heard.max, new);
    }
    try testing.expectEqual(old_name.Heard.max, heard.uses().len);
}

test "old_name: nothing in this engine was renamed, so no file is searched for old names" {
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    try testing.expect(!registry.anyRenamed());
    try fixture.register(&registry);
    try testing.expect(registry.anyRenamed());
}
