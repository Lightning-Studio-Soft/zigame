//! `blender_stage` through `tools.call` on a real session, as an agent's CLI
//! calls it (docs/ASSETS.md → "Side by side"): a stage that makes a model is
//! answered once it has started, one that is run for its answer when it is done.
//! With the fake Blender (`ops/gate23/fixture.zig`) held, so "answered while
//! Blender works" is an event and no clock.
const std = @import("std");
const tools = @import("tools.zig");
const background_tests = @import("../ops/blender_background_tests.zig");
const fixture = @import("../ops/gate23/fixture.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Machine = background_tests.Machine;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;

/// One call of the tool, on a thread of its own.
const Asker = struct {
    machine: *const Machine,
    arguments: []const u8,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    text: []const u8 = "",
    broke: ?anyerror = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn main(self: *Asker) void {
        self.ask() catch |err| {
            self.broke = err;
        };
        self.finished.store(true, .release);
    }

    fn ask(self: *Asker) !void {
        const arena = self.arena.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, self.arguments, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const ctx: tools.Context = .{ .arena = arena, .io = io, .ops = self.machine.session.threadSafeOps(), .project_dir = self.machine.project };
        try tools.call(ctx, "blender_stage", arguments.object, &out, &problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        self.text = reply.object.get("content").?.array.items[0].object.get("text").?.string;
    }

    /// The session's frames until it is answered; whether it was while Blender
    /// was held, which it is until a job was there for `release_after` of them.
    fn answeredHeld(self: *Asker, release_after: u32) !bool {
        const thread = try std.Thread.spawn(.{}, main, .{self});
        defer thread.join();
        const session = self.machine.session;
        var patience: Patience = .start(io, "blender_stage to be answered");
        var held = true;
        var working: u32 = 0;
        while (!self.finished.load(.acquire)) {
            _ = patience.due();
            _ = session.pump();
            if (held and session.blender_jobs.list.items.len > 0) working += 1;
            if (held and working == release_after) {
                held = false;
                fixture.release(allocator, self.machine.bin) catch {};
            }
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        return held;
    }

    fn expectSays(self: *const Asker, needle: []const u8) !void {
        if (self.broke) |err| return err;
        if (std.mem.indexOf(u8, self.text, needle) != null) return;
        std.debug.print("{s}\n  does not say {s}; it answered:\n{s}\n", .{ self.arguments, needle, self.text });
        return error.NotSaid;
    }
};

test "blender_stage: lods and report are answered when they are done, a stage that makes a model once it has started" {
    const Case = struct { arguments: []const u8, waits: bool, says: []const []const u8 };
    const levels = "{\"to\":\"assets/models/hero_lods.glb\",\"apply\":{\"Lod\":{\"distance1\":12.5}}}";
    for ([_]Case{
        .{ .arguments = "{\"stage\":\"rock\",\"file\":\"art/hero.blend\"}", .waits = false, .says = &.{"\"started\":true"} },
        .{ .arguments = "{\"stage\":\"rock\",\"file\":\"art/hero.blend\",\"wait\":true}", .waits = true, .says = &.{levels} },
        .{ .arguments = "{\"stage\":\"lods\",\"file\":\"art/hero.blend\"}", .waits = true, .says = &.{levels} },
        .{ .arguments = "{\"stage\":\"report\",\"file\":\"art/hero.blend\"}", .waits = true, .says = &.{levels} },
        // Told not to wait: where its levels will be, not only the file's own model.
        .{ .arguments = "{\"stage\":\"lods\",\"file\":\"art/hero.blend\",\"wait\":false}", .waits = false, .says = &.{ "\"started\":true", "\"to\":\"assets/models/hero_lods.glb\"" } },
    }) |case| {
        var machine = try background_tests.openSideBySide("answers", 8);
        defer machine.deinit();
        try fixture.answerWith(allocator, machine.bin, levels);
        try fixture.hold(allocator, machine.bin);
        var asker: Asker = .{ .machine = &machine, .arguments = case.arguments };
        defer asker.arena.deinit();
        // One that must not wait is given its time on a busy machine.
        const held = try asker.answeredHeld(if (case.waits) 20 else 10_000);
        for (case.says) |needle| try asker.expectSays(needle);
        if (held == case.waits) {
            std.debug.print("{s} was answered {s}\n", .{ case.arguments, if (held) "with Blender still at work" else "only when Blender was done" });
            return error.WrongMoment;
        }
        try fixture.release(allocator, machine.bin);
        machine.session.blender_jobs.finishAll(machine.session);
    }
}
