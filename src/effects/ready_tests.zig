//! The effects the engine carries are files anybody could have written.
const std = @import("std");
const ready = @import("ready.zig");
const format = @import("format.zig");
const compile_mod = @import("compile.zig");
const definition_mod = @import("definition.zig");
const testing = std.testing;

test "effects: every ready effect reads, says what it is and is written the way the engine writes" {
    for (&ready.all) |*one| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var diag: format.Diag = .{};
        const definition = format.parse(arena.allocator(), one.text, &diag) catch |err| {
            std.debug.print("{s}: {s}\n", .{ one.name, diag.message() });
            return err;
        };
        try testing.expect(definition.about.len > 10);
        const compiled = try compile_mod.compile(arena.allocator(), definition);
        try testing.expect(compiled.length > 0);
        try testing.expectEqual(@as(?*const ready.Ready, one), ready.find(one.name));
        const again = try format.stringify(arena.allocator(), definition);
        testing.expectEqualStrings(again, one.text) catch |err| {
            std.debug.print("{s} is not written as `format.write` writes it\n", .{one.name});
            return err;
        };
    }
}

/// The first part of `definition` that a floor or a wall cuts in a line, or
/// null: it fades there over next to nothing for how large it is. What lies
/// flat on the ground is cut by nothing it lies on.
pub fn cutHard(definition: *const definition_mod.Definition) ?[]const u8 {
    for (definition.emitters) |*part| {
        if (part.draw == .mesh or part.facing == .up) continue;
        if (part.soft) |soft| if (soft < least_soft * part.size.high) return part.name.slice();
    }
    for (definition.beams) |*part| if (part.soft) |soft| if (soft < least_soft * part.width) return part.name.slice();
    for (definition.ribbons) |*part| if (part.soft) |soft| if (soft <= 0) return part.name.slice();
    return null;
}

/// The least share of its size a part may fade over.
const least_soft = 0.04;

test "effects: no part of a ready effect is cut in a line by the floor or by a wall" {
    for (&ready.all) |*one| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var diag: format.Diag = .{};
        const definition = try format.parse(arena.allocator(), one.text, &diag);
        if (cutHard(definition)) |part| {
            std.debug.print("{s}.{s} is cut hard\n", .{ one.name, part });
            return error.CutHard;
        }
        // Whoever says nothing gets a share of its own size.
        const compiled = try compile_mod.compile(arena.allocator(), definition);
        for (definition.emitters, compiled.emitters) |*part, *made| if (part.soft == null) {
            const own: f32 = if (part.facing == .up) 0 else -definition_mod.own_soft;
            try testing.expectEqual(own, made.params.surface[1]);
        };
    }
}
