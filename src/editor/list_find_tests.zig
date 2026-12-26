//! `list_find.zig`: what a few typed words leave of a list, and in which order.
const std = @import("std");
const list_find = @import("list_find.zig");

const Entry = list_find.Entry;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

fn itself(entry: *const Entry) Entry {
    return entry.*;
}

fn left(query: []const u8, list: []const Entry, buffer: []usize) []const usize {
    var found = list_find.order(query, Entry, list, itself);
    var count: usize = 0;
    while (found.next()) |index| : (count += 1) buffer[count] = index;
    return buffer[0..count];
}

test "list_find: a list has a search from its eleventh entry on" {
    try expect(!list_find.needed(0));
    try expect(!list_find.needed(10));
    try expect(list_find.needed(11));
}

test "list_find: a name that starts with the words comes first, then one that holds them, then the rest" {
    const list = [_]Entry{
        .{ .name = "Sprite", .about = "a picture the lamp lights" },
        .{ .name = "Street lamp" },
        .{ .name = "Lamp" },
        .{ .name = "Crate" },
        .{ .name = "Lamp shade" },
    };
    var buffer: [list.len]usize = undefined;
    try expectEqualSlices(usize, &.{ 2, 4, 1, 0 }, left("lamp", &list, &buffer));
    try expectEqualSlices(usize, &.{ 2, 4, 1, 0 }, left("  LAMP ", &list, &buffer));
    // Nothing typed leaves everything where it was.
    try expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, left(" ", &list, &buffer));
    try expectEqualSlices(usize, &.{}, left("lamppost", &list, &buffer));
    var found = list_find.order("lamp", Entry, &list, itself);
    _ = found.next();
    try expectEqual(@as(usize, 4), found.count());
}

test "list_find: what is called so comes before what a description only mentions" {
    const list = [_]Entry{
        .{ .name = "Scatter", .group = "Rendering", .about = "Trees, the solid ones with collision" },
        .{ .name = "Cloth", .group = "Physics", .about = "A cape with self collision" },
        .{ .name = "Collider", .group = "Physics", .about = "The shape a body has", .also = "collision wall" },
        .{ .name = "Trees", .group = "Rendering", .about = "Physics leaves them alone" },
    };
    var buffer: [list.len]usize = undefined;
    // From its first letters on, so the best row does not change at the last one.
    for ([_][]const u8{ "collision", "collis" }) |query| {
        try expectEqualSlices(usize, &.{ 2, 0, 1 }, left(query, &list, &buffer));
    }
    // The group is a name too, and one word out of the description is enough to come later.
    try expectEqualSlices(usize, &.{ 1, 2, 3 }, left("physics", &list, &buffer));
    try expectEqualSlices(usize, &.{ 2, 1 }, left("physics collision", &list, &buffer));
    try expectEqual(list_find.Rank.mentioned, list_find.rankOf("wall shape", list[2]));
}

test "list_find: every word has to be somewhere in the entry, in any of its texts" {
    const entry: Entry = .{ .name = "Collider", .group = "Physics", .about = "The shape a body has", .also = "collision", .place = "packages/walls" };
    for ([_][]const u8{ "collision", "physics shape", "SHAPE collider", "walls body", "coll phys" }) |query| {
        try expect(list_find.matches(query, entry));
    }
    for ([_][]const u8{ "collision sound", "shapes", "physicsshape" }) |query| {
        try expect(!list_find.matches(query, entry));
    }
}

test "list_find: a word that is not shown is found from its start only, one that is shown anywhere" {
    const agent: Entry = .{ .name = "Which agent", .about = "Who works on the game", .also = "claude codex antigravity" };
    for ([_][]const u8{ "antigrav", "CODEX", "agent claude", "works", "orks" }) |query| {
        try expect(list_find.matches(query, agent));
    }
    for ([_][]const u8{ "gravity", "laude", "agent gravity" }) |query| {
        try expect(!list_find.matches(query, agent));
    }
}

test "list_find: a name of several words is found with and without what stands between them" {
    const cases = [_]struct { query: []const u8, name: []const u8, rank: list_find.Rank }{
        .{ .query = "follow camera", .name = "FollowCamera", .rank = .name_starts },
        .{ .query = "followcam", .name = "Follow camera", .rank = .name_starts },
        .{ .query = "ambient-occ", .name = "ambient_occlusion", .rank = .name_starts },
        .{ .query = "camera", .name = "FollowCamera", .rank = .name_holds },
        .{ .query = "camera follow", .name = "FollowCamera", .rank = .called_so },
        .{ .query = "_", .name = "a_b", .rank = .called_so },
        .{ .query = "camera", .name = "", .rank = .not_found },
    };
    for (cases) |case| {
        errdefer std.debug.print("\"{s}\" in \"{s}\"\n", .{ case.query, case.name });
        try expectEqual(case.rank, list_find.rankOf(case.query, .{ .name = case.name }));
    }
}

test "list_find: capital and small letters are alike in every alphabet with both, and accents don't count" {
    const cases = [_]struct { query: []const u8, entry: Entry, rank: list_find.Rank }{
        .{ .query = "épée", .entry = .{ .name = "Épée" }, .rank = .name_starts },
        .{ .query = "ÉPÉE", .entry = .{ .name = "épée" }, .rank = .name_starts },
        .{ .query = "epee", .entry = .{ .name = "Grande Épée" }, .rank = .name_holds },
        .{ .query = "épée", .entry = .{ .name = "Epee" }, .rank = .name_starts },
        .{ .query = "меч", .entry = .{ .name = "Меч героя" }, .rank = .name_starts },
        .{ .query = "мечгероя", .entry = .{ .name = "Меч_героя" }, .rank = .name_starts },
        .{ .query = "ГЕРОЯ меч", .entry = .{ .name = "Меч героя" }, .rank = .called_so },
        .{ .query = "σπαθί", .entry = .{ .name = "x", .about = "ΣΠΑΘΊ" }, .rank = .mentioned },
        .{ .query = "äpfel", .entry = .{ .name = "x", .group = "ÄPFEL" }, .rank = .called_so },
        // The middle of a word that is not shown is no beginning, whatever stands before it.
        .{ .query = "épée", .entry = .{ .name = "x", .also = "arme Épée" }, .rank = .called_so },
        .{ .query = "pée", .entry = .{ .name = "x", .also = "Épée" }, .rank = .not_found },
        .{ .query = "еч", .entry = .{ .name = "x", .also = "Меч" }, .rank = .not_found },
        .{ .query = "剑", .entry = .{ .name = "长剑" }, .rank = .name_holds },
        .{ .query = "œuf", .entry = .{ .name = "Œuf" }, .rank = .name_starts },
        // Its accents stand behind their letters.
        .{ .query = "épée", .entry = .{ .name = "E\u{301}pe\u{301}e.glb" }, .rank = .name_starts },
        // A name that is no text is an answer to nothing, and no crash.
        .{ .query = "épée", .entry = .{ .name = "\xC3", .also = "\xFF\xC3", .about = "p\xE9e" }, .rank = .not_found },
    };
    for (cases) |case| {
        errdefer std.debug.print("\"{s}\" in \"{s}\"\n", .{ case.query, case.entry.name });
        try expectEqual(case.rank, list_find.rankOf(case.query, case.entry));
    }
}

/// Entries under headings: a name in capitals is one, "+" is never drawn.
const Groups = struct {
    names: []const []const u8,
    len: usize,

    fn of(names: []const []const u8) Groups {
        return .{ .names = names, .len = names.len };
    }

    pub fn isHeading(self: Groups, index: usize) bool {
        return std.ascii.isUpper(self.names[index][0]);
    }

    pub fn isHidden(self: Groups, index: usize) bool {
        return self.names[index][0] == '+';
    }

    pub fn entry(self: Groups, index: usize) Entry {
        return .{ .name = self.names[index] };
    }
};

test "list_find: a heading stays above what is left of its group, and the best group comes first" {
    const list = Groups.of(&.{ "+ add", "SHAPES", "ball", "wall", "SOUNDS", "a ball rolls", "wind", "TOYS", "football" });
    var rows: [16]u16 = undefined;
    try expectEqualSlices(u16, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, list_find.grouped("", list, &rows));
    try expectEqualSlices(u16, &.{ 1, 2, 4, 5, 7, 8 }, list_find.grouped("ball", list, &rows));
    // Its group leads because its name starts with it.
    try expectEqualSlices(u16, &.{ 4, 6 }, list_find.grouped("wi", list, &rows));
    try expectEqualSlices(u16, &.{ 7, 8 }, list_find.grouped("foot", list, &rows));
    // A heading is no answer, and neither is what is never drawn.
    try expectEqualSlices(u16, &.{}, list_find.grouped("sounds", list, &rows));
    try expectEqualSlices(u16, &.{}, list_find.grouped("add", list, &rows));
    // No more than there is room for.
    try expectEqual(@as(usize, 3), list_find.grouped("", list, rows[0..3]).len);
}

test "list_find: the words of an answer can come from several lists of texts" {
    const first = [_][]const u8{ "Move forward", "keyboard" };
    const second = [_][]const u8{ "W", "Left stick up" };
    const lists = [_][]const []const u8{ &first, &second };
    try expect(list_find.foundIn("", &lists));
    try expect(list_find.foundIn("forward stick", &lists));
    try expect(list_find.foundIn("LEFT move", &lists));
    try expect(!list_find.foundIn("forward mouse", &lists));
    try expect(!list_find.foundIn("anything", &.{}));
}
