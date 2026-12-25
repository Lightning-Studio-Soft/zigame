//! Effects by name: the project's file first, then the ready set.
const std = @import("std");
const library_mod = @import("library.zig");
const settings_mod = @import("settings.zig");
const format = @import("format.zig");
const curve = @import("curve.zig");
const log = @import("../util/log.zig");
const Library = library_mod.Library;
const testing = std.testing;

const small = "{\"length\": 0.5, \"emitters\": [{\"name\": \"a\", \"burst\": 3}], \"settings\": [{\"name\": \"strength\", \"number\": 1, \"drives\": [\"a.burst\"]}]}";

test "effects: a name is a file in effects/, and a file has its name back" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("effects/fire.effect.json", library_mod.pathOf("fire", &buffer).?);
    try testing.expectEqualStrings("effects/boss/slam.effect.json", library_mod.pathOf("boss/slam", &buffer).?);
    try testing.expectEqualStrings("packages/x/puff.effect.json", library_mod.pathOf("packages/x/puff.effect.json", &buffer).?);
    try testing.expectEqualStrings("boss/slam", library_mod.nameOf("effects/boss/slam.effect.json").?);
    try testing.expectEqual(@as(?[]const u8, null), library_mod.nameOf("scenes/main.json"));
    try testing.expectEqual(@as(?[]const u8, null), library_mod.pathOf("", &buffer));
    try testing.expectEqual(@as(?[]const u8, null), library_mod.pathOf("x" ++ &@as([80]u8, @splat('y')), &buffer));
}

test "effects: the project's own file comes before a ready effect of that name" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "effects");
    try folder.dir.writeFile(testing.io, .{ .sub_path = "effects/fire.effect.json", .data = small });
    const root = try folder.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var library = Library.init(testing.allocator, root);
    defer library.deinit();
    const own = library.get("fire").?;
    try testing.expectEqualStrings("effects/fire.effect.json", own.path);
    try testing.expectEqual(@as(f32, 0.5), own.definition.length);
    // The file goes, and is read again: the ready one is back.
    try folder.dir.deleteFile(testing.io, "effects/fire.effect.json");
    try testing.expect(library.fileChanged("effects/fire.effect.json"));
    try testing.expectEqualStrings("", library.get("fire").?.path);
    try testing.expect(!library.fileChanged("scenes/main.json"));
}

test "effects: an effect that is not there, or will not read, says why, and is asked for once" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "effects");
    try folder.dir.writeFile(testing.io, .{ .sub_path = "effects/bad.effect.json", .data = "{\"emitters\": [{\"name\": \"a\", \"rat\": 3}]}" });
    const root = try folder.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var library = Library.init(testing.allocator, root);
    defer library.deinit();
    try testing.expect(library.get("bad") == null);
    try testing.expect(std.mem.find(u8, library.whyNot("bad"), "did you mean `rate`") != null);
    try testing.expect(library.get("nothing") == null);
    try testing.expect(std.mem.find(u8, library.whyNot("nothing"), "effects/nothing.effect.json") != null);
    try testing.expect(library.get("../../secret") == null);
    try testing.expect(std.mem.find(u8, library.whyNot("../../secret"), "outside") != null);
    // Mended, it plays.
    try folder.dir.writeFile(testing.io, .{ .sub_path = "effects/bad.effect.json", .data = small });
    _ = library.fileChanged("effects/bad.effect.json");
    try testing.expect(library.get("bad") != null);
}

test "effects: copies with the same settings share one variant, others have their own" {
    var library = Library.init(testing.allocator, "");
    defer library.deinit();
    var why: format.Diag = .{};
    const entry = try library.put("puff", small, &why);
    var plain: settings_mod.Values = .{};
    const first = try library.hold(entry, &plain);
    const second = try library.hold(entry, &plain);
    try testing.expectEqual(first, second);
    try settings_mod.set(&plain, entry.definition, "strength", .{ .number = 4 });
    const strong = try library.hold(entry, &plain);
    try testing.expect(strong != first);
    try testing.expectEqual(curve.Range.one(12), strong.definition.emitters[0].burst);
    try testing.expectEqual(curve.Range.one(3), first.definition.emitters[0].burst);
    library.release(first);
    library.release(second);
    library.release(strong);
}

test "effects: a changed file leaves what plays alone until it lets go" {
    var library = Library.init(testing.allocator, "");
    defer library.deinit();
    var why: format.Diag = .{};
    const entry = try library.put("puff", small, &why);
    const held = try library.hold(entry, &.{});
    _ = try library.put("puff", "{\"length\": 3}", &why);
    try testing.expectEqual(@as(f32, 0.5), held.definition.length);
    try testing.expectEqual(@as(f32, 3), library.get("puff").?.definition.length);
    library.release(held);
}

test "effects: a game that sets a new strength every frame keeps no more variants than wait" {
    var library = Library.init(testing.allocator, "");
    defer library.deinit();
    var why: format.Diag = .{};
    const entry = try library.put("puff", small, &why);
    for (0..500) |step| {
        var values: settings_mod.Values = .{};
        try settings_mod.set(&values, entry.definition, "strength", .{ .number = 1 + @as(f32, @floatFromInt(step)) * 0.01 });
        library.release(try library.hold(entry, &values));
    }
    try testing.expect(library.variants.items.len <= 65);
}

test "effects: what the particles of an effect play is read with it" {
    var library = Library.init(testing.allocator, "");
    defer library.deinit();
    var why: format.Diag = .{};
    const rocks = "{\"length\": 1, \"emitters\": [{\"name\": \"a\", \"burst\": 3, \"plays\": {\"effect\": \"dust\"}}, {\"name\": \"b\", \"burst\": 3, \"plays\": {\"effect\": \"gone\"}}]}";
    _ = try library.put("rocks", rocks, &why);
    try testing.expect(library.entries.contains("dust"));
    // One that is not there is told when it is to be played.
    try testing.expectEqual(@as(u32, 0), library.failed.count());
    try testing.expectEqual(library.entries.count(), library.read_count);
    // However long the chain, no more of it is read than can play.
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "effects");
    for (0..12) |number| {
        var path: [64]u8 = undefined;
        var text: [160]u8 = undefined;
        try folder.dir.writeFile(testing.io, .{
            .sub_path = try std.fmt.bufPrint(&path, "effects/link{d}.effect.json", .{number}),
            .data = try std.fmt.bufPrint(&text, "{{\"length\": 1, \"emitters\": [{{\"name\": \"a\", \"burst\": 1, \"plays\": {{\"effect\": \"link{d}\"}}}}]}}", .{(number + 1) % 12}),
        });
    }
    const root = try folder.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var chain = Library.init(testing.allocator, root);
    defer chain.deinit();
    chain.expect("link0");
    try testing.expectEqual(@as(u32, 4), chain.entries.count());
    try testing.expect(chain.get("link11") != null);
    try testing.expectEqual(@as(u32, 5), chain.entries.count());
}

test "effects: whoever asks quietly first does not keep the log from saying why one will not play" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "effects");
    try folder.dir.writeFile(testing.io, .{ .sub_path = "effects/bad.effect.json", .data = "{\"emitters\": [{\"name\": \"a\", \"rat\": 3}]}" });
    const root = try folder.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var library = Library.init(testing.allocator, root);
    defer library.deinit();
    var line: [512]u8 = undefined;
    _ = log.last.take(&line);
    // The drawer shows a row that names it, picture after picture.
    for (0..3) |_| try testing.expect(library.getQuietly("bad") == null);
    try testing.expectEqualStrings("", log.last.take(&line));
    // The game plays it: told now, and once.
    try testing.expect(library.get("bad") == null);
    try testing.expect(std.mem.find(u8, log.last.take(&line), "did you mean `rate`") != null);
    try testing.expect(library.get("bad") == null);
    try testing.expectEqualStrings("", log.last.take(&line));
}
