//! A path-traced `screenshot` between the frames (`path_trace_background.zig`), with a
//! renderer whose paths are all followed when the test says so: the editor's frames and
//! other calls go on while the agent waits for its picture, a second picture waits its
//! turn, what goes wrong is answered, and a host without frames makes a picture in
//! line. No check reads a clock, and no wait has a deadline.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const path_trace_background = @import("path_trace_background.zig");
const path_trace_ops = @import("path_trace_ops.zig");
const Patience = @import("../harness/patience.zig").Patience;
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A screenshot backend that draws nothing and remembers what it was asked.
const Slow = struct {
    drawn: [8]Drawn = undefined,
    count: usize = 0,
    /// How often it went on with a picture, and whether that was all of it.
    shares: usize = 0,
    followed: bool = false,
    fails: enum { nothing, start, paths, end } = .nothing,

    const Drawn = struct { part: path_trace_ops.Part, width: u32 };
    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderSession = renderSession, .followPaths = followPaths };
    /// One that can't stop in the middle.
    const in_one_go = ops_mod.Renderer.VTable{ .render = render, .renderSession = renderSession };

    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.NotSupported;
    }

    fn renderSession(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, _: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        const self: *Slow = @ptrCast(@alignCast(ctx));
        const part = session.render_path_part;
        const wanted = session.render_path_traced orelse return error.NotSupported;
        try expect(wanted.samples == 40);
        self.drawn[self.count] = .{ .part = part, .width = width };
        self.count += 1;
        if ((part == .start and self.fails == .start) or (part == .end and self.fails == .end)) return error.DeviceLost;
        const pixels = try gpa.alloc(u8, if (part == .start) 0 else @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return pixels;
    }

    fn followPaths(ctx: *anyopaque, _: u64) anyerror!bool {
        const self: *Slow = @ptrCast(@alignCast(ctx));
        self.shares += 1;
        return if (self.fails == .paths) error.WorkRefused else self.followed;
    }

    fn hadThree(self: *Slow) bool {
        return self.shares >= 3;
    }

    fn expectDrawn(self: *const Slow, drawn: []const Drawn) !void {
        try std.testing.expectEqualSlices(Drawn, drawn, self.drawn[0..self.count]);
    }
};

const Editor = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    session: *Session,
    slow: Slow = .{},

    fn open(self: *Editor) !void {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        self.* = .{ .tmp = tmp, .root = root, .session = session };
        session.setRenderer(.{ .ctx = &self.slow, .vtable = &Slow.vtable });
    }

    fn close(self: *Editor) void {
        self.session.setRenderer(null);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Its frames until `done`, however late another thread runs.
    fn framesUntil(self: *Editor, what: []const u8, context: anytype, comptime done: fn (@TypeOf(context)) bool) void {
        var patience: Patience = .start(io, what);
        while (!done(context)) {
            _ = patience.due();
            _ = self.session.pump();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
    }

    fn oneWaits(self: *Editor) bool {
        return self.session.path_pictures.running != null and self.session.path_pictures.waiting.items.len == 1;
    }
};

/// The agent, on a thread of its own: one call through the mailbox.
const Agent = struct {
    ops: api.Ops,
    path: []const u8 = ".zigame/screenshots/traced.png",
    width: u32 = 8,
    samples: u32 = 40,
    result: api.Error!void = {},
    finished: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn screenshot(self: *Agent) !void {
        self.thread = try std.Thread.spawn(.{}, takePicture, .{self});
    }

    fn takePicture(self: *Agent) void {
        self.result = self.ops.screenshot(.{ .path = self.path, .width = self.width, .height = 8, .path_traced = .{ .samples = self.samples } });
        self.finished.store(true, .release);
    }

    /// Some other call.
    fn ask(self: *Agent) !void {
        self.thread = try std.Thread.spawn(.{}, askState, .{self});
    }

    fn askState(self: *Agent) void {
        self.result = if (self.ops.getDebugDraw()) |_| {} else |err| err;
        self.finished.store(true, .release);
    }

    fn done(self: *Agent) bool {
        return self.finished.load(.acquire);
    }

    fn answer(self: *Agent) api.Error!void {
        self.thread.join();
        return self.result;
    }
};

test "path_trace_background: the editor's frames and other calls go on while the agent's picture is made" {
    var editor: Editor = undefined;
    try editor.open();
    defer editor.close();
    const session = editor.session;
    const slow = &editor.slow;
    var painter: Agent = .{ .ops = session.threadSafeOps() };
    try painter.screenshot();
    editor.framesUntil("the picture to have had a share of three frames", slow, Slow.hadThree);

    // A call that comes meanwhile is answered.
    var other: Agent = .{ .ops = session.threadSafeOps() };
    try other.ask();
    editor.framesUntil("another call to be answered", &other, Agent.done);
    try other.answer();
    // A frame gives the picture one share, and it is still waited for.
    const before = slow.shares;
    _ = session.pump();
    try expectEqual(before + 1, slow.shares);
    try expect(!painter.done());
    try slow.expectDrawn(&.{.{ .part = .start, .width = 8 }});
    try expect(session.render_path_traced == null and session.render_path_part == .whole);

    slow.followed = true;
    editor.framesUntil("the picture to be answered", &painter, Agent.done);
    try painter.answer();
    try slow.expectDrawn(&.{ .{ .part = .start, .width = 8 }, .{ .part = .end, .width = 8 } });
    try expect(session.render_path_traced == null and session.render_path_part == .whole);
    const written = try session.project.resolve(allocator, painter.path);
    defer allocator.free(written);
    try std.Io.Dir.cwd().access(io, written, .{});
}

test "path_trace_background: a second picture waits for the first, and one that is wrong waits for nothing" {
    var editor: Editor = undefined;
    try editor.open();
    defer editor.close();
    const session = editor.session;
    const slow = &editor.slow;
    var first: Agent = .{ .ops = session.threadSafeOps() };
    try first.screenshot();
    editor.framesUntil("the first picture to be started", slow, Slow.hadThree);
    var second: Agent = .{ .ops = session.threadSafeOps(), .width = 16, .path = ".zigame/screenshots/second.png" };
    try second.screenshot();
    editor.framesUntil("the second picture to wait", &editor, Editor.oneWaits);

    var outside: Agent = .{ .ops = session.threadSafeOps(), .path = "../traced.png" };
    try outside.screenshot();
    editor.framesUntil("a picture outside the project to be refused", &outside, Agent.done);
    try expectError(error.IoFailed, outside.answer());
    var endless: Agent = .{ .ops = session.threadSafeOps(), .samples = api.PathTraced.most_samples + 1 };
    try endless.screenshot();
    editor.framesUntil("an endless picture to be refused", &endless, Agent.done);
    try expectError(error.InvalidField, endless.answer());
    try slow.expectDrawn(&.{.{ .part = .start, .width = 8 }});

    slow.followed = true;
    editor.framesUntil("the second picture to be answered", &second, Agent.done);
    try expect(first.done());
    try first.answer();
    try second.answer();
    try slow.expectDrawn(&.{
        .{ .part = .start, .width = 8 },  .{ .part = .end, .width = 8 },
        .{ .part = .start, .width = 16 }, .{ .part = .end, .width = 16 },
    });
}

test "path_trace_background: what goes wrong at any point is answered, and the next picture is made" {
    var editor: Editor = undefined;
    try editor.open();
    defer editor.close();
    const slow = &editor.slow;
    slow.followed = true;
    for ([_]@FieldType(Slow, "fails"){ .start, .paths, .end, .nothing }) |fails| {
        slow.fails = fails;
        slow.count = 0;
        var agent: Agent = .{ .ops = editor.session.threadSafeOps() };
        try agent.screenshot();
        editor.framesUntil("the picture to be answered", &agent, Agent.done);
        switch (fails) {
            .nothing => try agent.answer(),
            // Which is the graphics card's doing, and is said so.
            .paths => try expectError(error.CardRefused, agent.answer()),
            .start, .end => try expectError(error.RenderFailed, agent.answer()),
        }
        try expectEqual(@as(usize, if (fails == .start or fails == .paths) 1 else 2), slow.count);
        try expect(editor.session.path_pictures.running == null);
    }
}

test "path_trace_background: closing fails the calls that wait for a picture" {
    var editor: Editor = undefined;
    try editor.open();
    defer editor.close();
    var first: Agent = .{ .ops = editor.session.threadSafeOps() };
    try first.screenshot();
    editor.framesUntil("the first picture to be started", &editor.slow, Slow.hadThree);
    var second: Agent = .{ .ops = editor.session.threadSafeOps() };
    try second.screenshot();
    editor.framesUntil("the second picture to wait", &editor, Editor.oneWaits);
    editor.session.mailbox.close();
    try expectError(error.NotSupported, first.answer());
    try expectError(error.NotSupported, second.answer());
    try expect(editor.session.path_pictures.running == null);
}

test "path_trace_background: without frames, or a renderer that can't stop in the middle, a picture is made in line" {
    var editor: Editor = undefined;
    try editor.open();
    defer editor.close();
    const session = editor.session;
    const slow = &editor.slow;
    // A call on the session's own thread, and a host that sleeps until it is asked.
    try session.ops().screenshot(.{ .path = ".zigame/screenshots/own.png", .width = 8, .height = 8, .path_traced = .{ .samples = 40 } });
    var asked: Agent = .{ .ops = session.threadSafeOps(), .width = 9 };
    try asked.screenshot();
    while (slow.count < 2) _ = session.pumpBlocking();
    try asked.answer();
    try slow.expectDrawn(&.{ .{ .part = .whole, .width = 8 }, .{ .part = .whole, .width = 9 } });

    // Frames, and a renderer that makes a picture in one go.
    slow.count = 0;
    session.setRenderer(.{ .ctx = slow, .vtable = &Slow.in_one_go });
    var plain: Agent = .{ .ops = session.threadSafeOps() };
    try plain.screenshot();
    editor.framesUntil("the picture to be answered", &plain, Agent.done);
    try plain.answer();
    try slow.expectDrawn(&.{.{ .part = .whole, .width = 8 }});
    try expectEqual(@as(usize, 0), slow.shares);
}

test "path_trace_background: a picture has a third of the time, and more than that of nobody's frames" {
    const millisecond = std.time.ns_per_ms;
    const shareOf = path_trace_background.shareOf;
    // A window that is looked at, one with much to draw, and one that is hidden.
    try expectEqual(@as(u64, 8 * millisecond), shareOf(9 * millisecond));
    try expectEqual(@as(u64, 25 * millisecond), shareOf(50 * millisecond));
    try expectEqual(@as(u64, 250 * millisecond), shareOf(3000 * millisecond));
    try expectEqual(@as(u64, 8 * millisecond), shareOf(0));
}
