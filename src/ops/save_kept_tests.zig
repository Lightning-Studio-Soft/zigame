//! **A game that can't be saved keeps the save it had**, and its script hears why.
const std = @import("std");
const builtin = @import("builtin");
const save = @import("../save/save.zig");
const save_ops = @import("save_ops.zig");
const Game = @import("save_on_load_tests.zig").Game;
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Saves in every frame in which the lamp is on, and writes down what came of it, in few words: a variable keeps no more.
const saver =
    \\function on_update(self)
    \\  if not zigame.vars.get("lamp") then return end
    \\  self.state.long = string.rep("x", zigame.vars.get("coins"))
    \\  local landed, why = zigame.save.write("slot")
    \\  local word = why and (why:find("more than 8 MiB", 1, true) and "too large" or why:find("disk is full", 1, true) and "full disk" or why:find("another program has the save open", 1, true) and "held" or why) or "nothing"
    \\  zigame.vars.set("hero", tostring(landed) .. ", " .. word)
    \\end
;

const Slot = struct {
    game: Game,

    fn start() !Slot {
        return .{ .game = try Game.start(saver, "scenes/main.json") };
    }

    fn save(self: *Slot, long: f64) ![]const u8 {
        const world = &self.game.session.world;
        _ = components.variables_mod.setNumber(world, "coins", long).?;
        _ = components.variables_mod.setFlag(world, "lamp", true).?;
        self.game.frames(1);
        _ = components.variables_mod.setFlag(world, "lamp", false).?;
        try self.game.noErrors();
        return self.game.arena.allocator().dupe(u8, components.variables_mod.tableConst(world).?.get("hero").?.getText());
    }

    /// How many files there are where the saves are.
    fn count(self: *Slot) !usize {
        const path = try save_ops.saveFilePath(self.game.session, self.game.arena.allocator(), "slot.json");
        var dir = try Dir.cwd().openDir(io, std.fs.path.dirname(path).?, .{ .iterate = true });
        defer dir.close(io);
        var found: usize = 0;
        var iterator = dir.iterate();
        while (try iterator.next(io)) |_| found += 1;
        return found;
    }

    fn file(self: *Slot) ![]const u8 {
        const arena = self.game.arena.allocator();
        return Dir.cwd().readFileAlloc(io, try save_ops.saveFilePath(self.game.session, arena, "slot.json"), arena, .limited(larger));
    }
};
/// Also one that should not be there.
const larger = 2 * save.max_bytes;

test "save: a game too large to be loaded again is not saved over the one before, and the script hears why" {
    var slot = try Slot.start();
    defer slot.game.deinit();
    try expectEqualStrings("true, nothing", try slot.save(10));
    const kept = try slot.file();
    // The state alone has room, and the rest of the game takes it past the limit.
    try expectEqualStrings("false, too large", try slot.save(save.max_plain_bytes - 300));
    try expectEqualStrings(kept, try slot.file());
    try slot.game.session.ops().loadGame("slot");
    // One that has room is loaded again, right up to there.
    try expectEqualStrings("true, nothing", try slot.save(save.max_plain_bytes - 60_000));
    try slot.game.session.ops().loadGame("slot");
}

/// The test's own `Io`, but for a disk that has room for so many bytes more.
const SmallDisk = struct {
    vtable: std.Io.VTable,

    var room: usize = 0;

    fn init(bytes: usize) SmallDisk {
        room = bytes;
        var vtable = io.vtable.*;
        vtable.operate = operate;
        vtable.fileWritePositional = writeAt;
        return .{ .vtable = vtable };
    }

    fn ioOf(self: *const SmallDisk) std.Io {
        return .{ .userdata = io.userdata, .vtable = &self.vtable };
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation != .file_write_streaming) return io.vtable.operate(userdata, operation);
        if (room == 0) return .{ .file_write_streaming = error.NoSpaceLeft };
        var asked = operation;
        const some = asked.file_write_streaming.data[0];
        const part = [1][]const u8{some[0..@min(some.len, room)]};
        asked.file_write_streaming.data = &part;
        asked.file_write_streaming.splat = 1;
        const result = try io.vtable.operate(userdata, asked);
        room -= result.file_write_streaming catch 0;
        return result;
    }

    fn writeAt(_: ?*anyopaque, _: std.Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) std.Io.File.WritePositionalError!usize {
        return error.NoSpaceLeft;
    }
};

test "save: a disk that fills up while a game is saved leaves the save before, and the script hears why" {
    var slot = try Slot.start();
    defer slot.game.deinit();
    try expectEqualStrings("true, nothing", try slot.save(10));
    const kept = try slot.file();
    const session = slot.game.session;
    const own = session.io;
    for ([_]usize{ 0, 1, 700 }) |room| {
        const disk = SmallDisk.init(room);
        session.io = disk.ioOf();
        defer session.io = own;
        try expectEqualStrings("false, full disk", try slot.save(5000));
        try expectEqualStrings(kept, try slot.file());
    }
    // Nor is there anything of it left.
    try std.testing.expectEqual(1, try slot.count());
    try session.ops().loadGame("slot");
    try expectEqualStrings("true, nothing", try slot.save(5000));
}

/// A file as another program has it open on Windows: what others may do with it meanwhile is what it `shares`.
const Held = struct {
    handle: HANDLE,

    const HANDLE = std.os.windows.HANDLE;
    const generic_read: u32 = 0x8000_0000;
    const open_existing: u32 = 3;
    const share_read: u32 = 1;
    const share_write: u32 = 2;

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;

    fn open(path: []const u8, shares: u32) !Held {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
        defer allocator.free(wide);
        const handle = CreateFileW(wide.ptr, generic_read, shares, null, open_existing, 0, null);
        return if (handle == std.os.windows.INVALID_HANDLE_VALUE) error.NotOpened else .{ .handle = handle };
    }

    fn close(self: Held) void {
        std.os.windows.CloseHandle(self.handle);
    }
};

test "save: one that another program has open is written where it may be, and else stays, and the script hears why" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // Nobody can elsewhere.
    var slot = try Slot.start();
    defer slot.game.deinit();
    try expectEqualStrings("true, nothing", try slot.save(10));
    const path = try save_ops.saveFilePath(slot.game.session, slot.game.arena.allocator(), "slot.json");
    // One that may be written and not replaced.
    {
        const held = try Held.open(path, Held.share_read | Held.share_write);
        defer held.close();
        try expectEqualStrings("true, nothing", try slot.save(30));
        try std.testing.expectEqual(1, try slot.count());
    }
    try slot.game.session.ops().loadGame("slot");
    const kept = try slot.file();
    for ([_]u32{ 0, Held.share_read }) |shares| {
        {
            const held = try Held.open(path, shares);
            defer held.close();
            try expectEqualStrings("false, held", try slot.save(20));
        }
        try expectEqualStrings(kept, try slot.file());
        try std.testing.expectEqual(1, try slot.count());
    }
    try expectEqualStrings("true, nothing", try slot.save(40));
}

/// The test's own `Io`, and how often a file was read through it.
const Reads = struct {
    vtable: std.Io.VTable,

    var count: usize = 0;

    fn init() Reads {
        count = 0;
        var vtable = io.vtable.*;
        vtable.operate = operate;
        vtable.fileReadPositional = readAt;
        return .{ .vtable = vtable };
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        count += @intFromBool(operation == .file_read_streaming);
        return io.vtable.operate(userdata, operation);
    }

    fn readAt(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        count += 1;
        return io.vtable.fileReadPositional(userdata, file, data, offset);
    }
};

test "save: a script's list of the slots reads none of the saves" {
    var slot = try Slot.start();
    defer slot.game.deinit();
    try expectEqualStrings("true, nothing", try slot.save(10));
    const session = slot.game.session;
    const own = session.io;
    const reads = Reads.init();
    session.io = .{ .userdata = own.userdata, .vtable = &reads.vtable };
    defer session.io = own;
    try std.testing.expectEqual(1, save_ops.scriptSaveCount(session));
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("slot", save_ops.scriptSaveSlotAt(session, 0, &buffer));
    try expectEqualStrings("", save_ops.scriptSaveSlotAt(session, 1, &buffer));
    try std.testing.expectEqual(0, Reads.count);
    // The list that says what is in each has to.
    save_ops.freeSaveList(allocator, try session.ops().listSaves(allocator));
    try expect(Reads.count > 0);
}

test "save: what a save that was cut off left behind is no slot, and the next save takes it away" {
    var slot = try Slot.start();
    defer slot.game.deinit();
    const session = slot.game.session;
    const arena = slot.game.arena.allocator();
    try expectEqualStrings("true, nothing", try slot.save(10));
    // A file as the standard library names it while it is written, and three that are somebody's.
    const now = std.Io.Timestamp.now(io, .real);
    const names = [_][]const u8{ "00c1f2ab34567890", "10c1f2ab34567890", "my-notes", "20c1f2ab3456789G" };
    for (names, [_]i64{ 3600, 0, 3600, 3600 }) |name, seconds| {
        const path = try save_ops.saveFilePath(session, arena, name);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"zigame_save\": 1, \"enti" });
        var file = try Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = now.subDuration(.fromSeconds(seconds)) } });
    }
    const list = try session.ops().listSaves(allocator);
    defer save_ops.freeSaveList(allocator, list);
    try std.testing.expectEqual(1, list.len);
    try expectEqualStrings("slot", list[0].slot);
    try std.testing.expectError(error.NotFound, session.ops().loadGame("00c1f2ab34567890"));

    try expectEqualStrings("true, nothing", try slot.save(20));
    for (names, [_]bool{ false, true, true, true }) |name, stays| {
        const there = if (Dir.cwd().access(io, try save_ops.saveFilePath(session, arena, name), .{})) |_| true else |_| false;
        try std.testing.expectEqual(stays, there);
    }
}
