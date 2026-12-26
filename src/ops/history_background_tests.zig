//! A history that begins off the frame (`history_background.zig`), in a scratch
//! project whose repository, made by hand, has a filter that holds `git add`
//! until the test lets it go: the editor's frames (`Session.pump`) go on, and
//! no checkpoint and no Undo happens before the history is there. No check
//! reads a clock: a frame that waited for git would wait for the test itself.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const history_background = @import("history_background.zig");
const history_ops = @import("history_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const git_mod = @import("../history/git.zig");
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

/// It marks that it holds git, and lets go when the test's file is there or its
/// own mark is gone with the test's folder.
const hold_script =
    \\: > "{0s}/held"
    \\while [ ! -e "{0s}/release" ] && [ -e "{0s}/held" ]; do sleep 0.01; done
    \\cat
    \\
;

const Machine = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    session: *Session,
    /// The test's folder, as its shell spells it.
    base: []const u8,

    /// Git reads `zz.hold` last and is held there.
    fn init() !Machine {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const base = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
        const root = try std.fs.path.join(arena, &.{ base, "game" });
        var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
        project.deinit();
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, base, '\\', '/');
        try tmp.dir.writeFile(io, .{ .sub_path = "hold.sh", .data = try std.fmt.allocPrint(arena, hold_script, .{base}) });
        try tmp.dir.writeFile(io, .{ .sub_path = "game/.gitattributes", .data = "*.hold filter=hold\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "game/zz.hold", .data = "the last one\n" });
        var runner: git_mod.Runner = .{ .io = io, .root = root };
        if (!(runner.succeeds(arena, &.{ "init", "-q" }) catch false)) return error.SkipZigTest;
        _ = try runner.output(arena, &.{ "config", "filter.hold.clean", try std.fmt.allocPrint(arena, "sh '{s}/hold.sh'", .{base}) });
        return .{ .tmp = tmp, .arena_state = arena_state, .session = try Session.open(allocator, io, root), .base = base };
    }

    fn deinit(self: *Machine) void {
        // Stops a git that is still held, on every path.
        self.session.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn holding(self: *Machine) bool {
        self.tmp.dir.access(io, "held", .{}) catch return false;
        return true;
    }

    fn letGo(self: *Machine) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "release", .data = "" });
    }

    /// Frame after frame until `done` says so.
    fn pumpUntil(self: *Machine, what: []const u8, context: anytype, comptime done: fn (@TypeOf(context)) bool) void {
        var patience: Patience = .start(io, what);
        while (!done(context)) {
            _ = patience.due();
            _ = self.session.pump();
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
    }

    fn waiting(self: *Machine) bool {
        return self.session.history_start.waiting.items.len == 1;
    }

    fn ended(self: *Machine) bool {
        return !self.session.history_start.busy();
    }

    /// What the checkpoints are called, newest first.
    fn subjects(self: *Machine) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = io, .root = self.session.project.root };
        return runner.output(self.arena_state.allocator(), &.{ "log", "--all", "--format=%s" });
    }
};

/// Lets a git go that is held, once nobody waits for it any longer or `after_ms` is
/// over: a test of what must not wait for ever ends all the same.
const Release = struct {
    machine: *Machine,
    after_ms: u32,
    over: std.atomic.Value(bool) = .init(false),

    fn main(self: *Release) void {
        const began: std.Io.Timestamp = .now(io, .awake);
        while (!self.over.load(.acquire) and began.durationTo(.now(io, .awake)).toMilliseconds() < self.after_ms) std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        self.machine.letGo() catch {};
    }
};

test "a checkpoint whose commit waits for a program that nobody answers is given up in the editor, and the next one holds its files" {
    const usual = checkpoint_ops.commit_patience_ms;
    checkpoint_ops.commit_patience_ms = 1500;
    defer checkpoint_ops.commit_patience_ms = usual;
    var machine = try Machine.init();
    defer machine.deinit();
    const arena = machine.arena_state.allocator();
    // Only the commit is held here, and no `git add`.
    try machine.tmp.dir.deleteFile(io, "game/zz.hold");
    Session.freeCheckpointResult(allocator, try machine.session.ops().startHistory(allocator));
    // The hook holds git where a signing program that asks for a password does.
    try machine.tmp.dir.createDirPath(io, "game/.git/hooks");
    try machine.tmp.dir.writeFile(io, .{ .sub_path = "game/.git/hooks/pre-commit", .data = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\[ -e "{0s}/lock" ] && : > "{0s}/game/.git/index.lock"
        \\exec sh "{0s}/hold.sh" < /dev/null
        \\
    , .{machine.base}) });
    if (builtin.os.tag != .windows) {
        const hook = try machine.tmp.dir.openFile(io, "game/.git/hooks/pre-commit", .{});
        defer hook.close(io);
        try hook.setPermissions(io, .fromMode(0o755));
    }

    // A host that draws frames.
    _ = machine.session.pump();
    try machine.session.project.writeFile("scripts/spin.lua", "-- mine\n");
    // The second time another git has the index locked, the hook's or somebody's own. It is
    // still at work, and a second one beside it could leave an empty index behind.
    for ([_]bool{ false, true }) |locked| {
        errdefer std.debug.print("with the index locked: {}\n", .{locked});
        if (locked) {
            try machine.tmp.dir.deleteFile(io, "release");
            try machine.tmp.dir.writeFile(io, .{ .sub_path = "lock", .data = "" });
        }
        var release: Release = .{ .machine = &machine, .after_ms = 30_000 };
        const thread = try std.Thread.spawn(.{}, Release.main, .{&release});
        const made = machine.session.ops().checkpoint(allocator, .{ .summary = "spin" });
        release.over.store(true, .release);
        thread.join();
        if (made) |result| {
            Session.freeCheckpointResult(allocator, result);
            return error.WaitedForTheProgram;
        } else |err| try expectEqual(error.GitFailed, err);
        try expectError(error.FileNotFound, machine.tmp.dir.access(io, "game/.git/HEAD.lock", .{}));
        // Whoever has it takes it away.
        if (locked) try machine.tmp.dir.deleteFile(io, "game/.git/index.lock") else try expectError(error.FileNotFound, machine.tmp.dir.access(io, "game/.git/index.lock", .{}));
    }
    try machine.tmp.dir.deleteFile(io, "lock");
    try expect(std.mem.indexOf(u8, try machine.subjects(), "spin") == null);

    // Somebody answers now: git was left as it can be used.
    try machine.session.project.writeFile("scripts/jump.lua", "-- mine too\n");
    const next = try machine.session.ops().checkpoint(allocator, .{ .summary = "jump" });
    defer Session.freeCheckpointResult(allocator, next);
    try expectEqual(@as(u32, 2), next.files_changed);

    // A command in a terminal waits as long as it takes.
    try machine.tmp.dir.deleteFile(io, "release");
    machine.session.history_start.host_steps = false;
    try machine.session.project.writeFile("scripts/run.lua", "-- and this\n");
    var release: Release = .{ .machine = &machine, .after_ms = 3000 };
    const thread = try std.Thread.spawn(.{}, Release.main, .{&release});
    defer thread.join();
    const waited = try machine.session.ops().checkpoint(allocator, .{ .summary = "run" });
    defer Session.freeCheckpointResult(allocator, waited);
    try expectEqual(@as(u32, 1), waited.files_changed);
}

/// The agent, on a thread of its own as the MCP listener is.
const Agent = struct {
    ops: api.Ops,
    asks: enum { start_history, checkpoint, remove_file },
    result: api.HistoryError!api.CheckpointResult = error.NotSupported,
    removed: api.Error!api.RemovedFile = error.NotSupported,
    finished: std.atomic.Value(bool) = .init(false),

    fn main(self: *Agent) void {
        switch (self.asks) {
            .start_history => self.result = self.ops.startHistory(allocator),
            .checkpoint => self.result = self.ops.checkpoint(allocator, .{ .summary = "spin" }),
            .remove_file => self.removed = self.ops.removeFile(allocator, .{ .path = "scripts/old.lua" }),
        }
        self.finished.store(true, .release);
    }

    fn done(self: *Agent) bool {
        return self.finished.load(.acquire);
    }
};

test "the editor's frames go on while a history begins, and no checkpoint and no Undo happens before it is there" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    _ = session.pump();
    try expect(try history_background.start(session));
    machine.pumpUntil("the filter to hold git", &machine, Machine.holding);
    for (0..30) |_| _ = session.pump();
    try expect(session.history_start.busy());

    // Git has read this one already.
    try machine.tmp.dir.createDirPath(io, "game/scripts");
    try machine.tmp.dir.writeFile(io, .{ .sub_path = "game/scripts/spin.lua", .data = "-- while it began\n" });
    const none = try session.ops().checkpoint(allocator, .{ .summary = "too early" });
    defer Session.freeCheckpointResult(allocator, none);
    try expectEqualStrings("", none.commit);
    try expectError(error.NotAnAgentCheckpoint, session.undoLastCheckpoint(allocator));
    try expectError(error.NotAnUndo, session.redoLastUndo(allocator));

    // The agent's waits, and then holds what changed meanwhile.
    var agent: Agent = .{ .ops = session.threadSafeOps(), .asks = .checkpoint };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    machine.pumpUntil("the agent's checkpoint to wait", &machine, Machine.waiting);
    try expect(!agent.done());
    try machine.letGo();
    machine.pumpUntil("the agent's checkpoint", &agent, Agent.done);
    thread.join();
    const later = try agent.result;
    defer Session.freeCheckpointResult(allocator, later);
    try expectEqual(@as(u32, 1), later.files_changed);
    try expect((try session.history_start.takeNews().?).files > 0);
    try expect(session.history_start.takeNews() == null);
    try expectEqualStrings("agent: spin\n" ++ history_ops.first_checkpoint, try machine.subjects());
}

test "an agent's start_history is answered once the history is there, and one that asks meanwhile hears that there is one" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    _ = session.pump();
    var agents: [2]Agent = @splat(.{ .ops = session.threadSafeOps(), .asks = .start_history });
    var threads: [2]std.Thread = undefined;
    threads[0] = try std.Thread.spawn(.{}, Agent.main, .{&agents[0]});
    machine.pumpUntil("the filter to hold git", &machine, Machine.holding);
    threads[1] = try std.Thread.spawn(.{}, Agent.main, .{&agents[1]});
    machine.pumpUntil("the second one to wait", &machine, Machine.waiting);
    try expect(!agents[0].done() and !agents[1].done());
    try machine.letGo();
    for (&agents, threads) |*agent, thread| {
        machine.pumpUntil("both to be answered", agent, Agent.done);
        thread.join();
    }
    const first = try agents[0].result;
    defer Session.freeCheckpointResult(allocator, first);
    try expect(first.commit.len > 0 and first.files_changed > 0);
    const second = try agents[1].result;
    defer Session.freeCheckpointResult(allocator, second);
    try expectEqualStrings("", second.commit);
    // The chat's button did not ask.
    try expect(session.history_start.takeNews() == null);
    try expectEqualStrings(history_ops.first_checkpoint, try machine.subjects());
}

test "a file is taken out only once the history that begins has it: the agent's call waits, the person's is refused" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    _ = session.pump();
    try session.project.writeFile("scripts/old.lua", "-- nothing uses it\n");
    try expect(try history_background.start(session));
    machine.pumpUntil("the filter to hold git", &machine, Machine.holding);
    var refused = try session.ops().removeFile(allocator, .{ .path = "scripts/old.lua" });
    defer refused.deinit();
    try expect(std.mem.indexOf(u8, refused.refused, "only beginning") != null);

    var agent: Agent = .{ .ops = session.threadSafeOps(), .asks = .remove_file };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    const Both = struct {
        machine: *Machine,
        agent: *Agent,

        fn settled(self: *@This()) bool {
            return self.machine.waiting() or self.agent.done();
        }
    };
    var both: Both = .{ .machine = &machine, .agent = &agent };
    machine.pumpUntil("the agent's call to wait", &both, Both.settled);
    const waits = !agent.done();
    try machine.tmp.dir.access(io, "game/scripts/old.lua", .{});
    try machine.letGo();
    machine.pumpUntil("the agent's call", &agent, Agent.done);
    thread.join();
    var removed = try agent.removed;
    defer removed.deinit();
    try expectEqualStrings("", removed.refused);
    try expect(waits);
    try expectError(error.FileNotFound, machine.tmp.dir.access(io, "game/scripts/old.lua", .{}));
    try expectEqualStrings(history_ops.first_checkpoint, try machine.subjects());
    var runner: git_mod.Runner = .{ .io = io, .root = session.project.root };
    try expectEqualStrings("-- nothing uses it", try runner.output(machine.arena_state.allocator(), &.{ "show", "HEAD:scripts/old.lua" }));
}

test "Stop while a history begins lets go of the agent's call that waits: its file is still there afterwards, and the history begins" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    _ = session.pump();
    try session.project.writeFile("scripts/old.lua", "-- nothing uses it\n");
    try expect(try history_background.start(session));
    machine.pumpUntil("the filter to hold git", &machine, Machine.holding);
    var agent: Agent = .{ .ops = session.threadSafeOps(), .asks = .remove_file };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    machine.pumpUntil("the agent's call to wait", &machine, Machine.waiting);
    session.stopAgentsWork();
    const let_go = session.history_start.waiting.items.len == 0;
    try expect(session.history_start.busy());
    try machine.letGo();
    machine.pumpUntil("the agent's call to be answered", &agent, Agent.done);
    thread.join();
    machine.pumpUntil("the history", &machine, Machine.ended);
    if (agent.removed) |removed| {
        var answer = removed;
        answer.deinit();
    } else |err| try expectEqual(error.NotSupported, err);
    try expect(let_go);
    try machine.tmp.dir.access(io, "game/scripts/old.lua", .{});
    try expect((try session.history_start.takeNews().?).files > 0);
}

test "closing while a history begins stops git, fails the call that waits and leaves the project without a history" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    _ = session.pump();
    var agent: Agent = .{ .ops = session.threadSafeOps(), .asks = .start_history };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    machine.pumpUntil("the filter to hold git", &machine, Machine.holding);
    // Nobody lets go of it: only its end does.
    session.mailbox.close();
    thread.join();
    try expectError(error.NotSupported, agent.result);
    try expect(machine.ended());
    try expectError(error.FileNotFound, machine.tmp.dir.access(io, "game/.git/index.lock", .{}));
    try expectEqualStrings("", try machine.subjects());
    try machine.tmp.dir.access(io, "game/zz.hold", .{});
}

test "a history that could not begin off the frame says so once, and the next try is a new one" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    try machine.letGo();
    _ = session.pump();
    try session.project.writeFile(".gitignore", "*\n");
    try expect(try history_background.start(session));
    machine.pumpUntil("git to say no", &machine, Machine.ended);
    try expectError(error.GitFailed, session.history_start.takeNews().?);
    try session.project.writeFile(".gitignore", "*.log\n");
    try expect(try history_background.start(session));
    machine.pumpUntil("the history", &machine, Machine.ended);
    try expect((try session.history_start.takeNews().?).files > 0);
    // Now there is one.
    try expect(!try history_background.start(session));
}

test "a commit that is there is a checkpoint, also when the hook behind it has no end" {
    const usual = checkpoint_ops.commit_patience_ms;
    checkpoint_ops.commit_patience_ms = 1500;
    defer checkpoint_ops.commit_patience_ms = usual;
    var machine = try Machine.init();
    defer machine.deinit();
    const arena = machine.arena_state.allocator();
    try machine.tmp.dir.deleteFile(io, "game/zz.hold");
    Session.freeCheckpointResult(allocator, try machine.session.ops().startHistory(allocator));
    try machine.tmp.dir.createDirPath(io, "game/.git/hooks");
    try machine.tmp.dir.writeFile(io, .{ .sub_path = "game/.git/hooks/post-commit", .data = try std.fmt.allocPrint(arena, "#!/bin/sh\nexec sh \"{s}/hold.sh\" < /dev/null\n", .{machine.base}) });
    if (builtin.os.tag != .windows) {
        const hook = try machine.tmp.dir.openFile(io, "game/.git/hooks/post-commit", .{});
        defer hook.close(io);
        try hook.setPermissions(io, .fromMode(0o755));
    }
    _ = machine.session.pump();
    try machine.session.project.writeFile("scripts/spin.lua", "-- mine\n");
    var release: Release = .{ .machine = &machine, .after_ms = 30_000 };
    const thread = try std.Thread.spawn(.{}, Release.main, .{&release});
    const made = machine.session.ops().checkpoint(allocator, .{ .summary = "spin" });
    release.over.store(true, .release);
    thread.join();
    const result = try made;
    defer Session.freeCheckpointResult(allocator, result);
    try expectEqual(@as(u32, 1), result.files_changed);
    var runner: git_mod.Runner = .{ .io = io, .root = machine.session.project.root };
    try expectEqualStrings(std.mem.trimEnd(u8, try runner.output(arena, &.{ "log", "-1", "--format=%H", "--grep=spin" }), "\n"), result.commit);
    // The hook was there, and git had to be ended.
    try expect(machine.holding());
}
