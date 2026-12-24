//! **The stand-in**: a program that a test starts where the engine starts one
//! that is not zigame's own, such as an older zigame. It does the one thing its
//! first argument says (`behaviours`), alike on every system, so that no test
//! needs a shell. Built with the tests (`build.zig`); `util/stand_in_testing.zig`
//! says where it is.
const std = @import("std");
const builtin = @import("builtin");
const exit_code = @import("exit_code");

const Io = std.Io;

/// How long one that only holds its output does so, unless it is ended: longer
/// than a test may take to see that it was.
const hold_seconds = 20;
/// The same for one that is told to go on for ever.
const forever_seconds = 600;

const behaviours = .{
    .pair = pair,
    .hold = hold,
    .talk = talk,
    .leaver = leaver,
    .until_told = untilTold,
    .answer = answer,
    .print = print,
    .forever = forever,
    .lives_on = livesOn,
    .ends = ends,
    .stands_for = standsFor,
};

pub fn main(init: std.process.Init) !u8 {
    const words = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (words.len > 1) words[1] else "";
    inline for (comptime std.meta.fieldNames(@TypeOf(behaviours))) |name| {
        if (std.mem.eql(u8, first, name)) return @field(behaviours, name)(init, words);
    }
    return saveAGame(init, words);
}

/// Starts another one that holds the output it has too, holds it itself, and
/// says so if nobody ended it.
fn pair(init: std.process.Init, words: []const [:0]const u8) !u8 {
    var other = try std.process.spawn(init.io, .{ .argv = &.{ words[0], "hold" }, .stdin = .ignore });
    try Io.sleep(init.io, .fromSeconds(hold_seconds), .awake);
    try say(init.io, .stdout(), "survived\n");
    _ = try other.wait(init.io);
    return 0;
}

/// Says that it runs, and holds its output.
fn hold(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = words;
    try say(init.io, .stdout(), "started\n");
    try Io.sleep(init.io, .fromSeconds(hold_seconds), .awake);
    return 0;
}

/// Says more and more, and waits for somebody to read it, until it is ended.
fn talk(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = words;
    const ending = try std.Thread.spawn(.{}, endLater, .{init.io});
    ending.detach();
    const more: [4096]u8 = @splat('.');
    while (true) try say(init.io, .stdout(), &more);
}

fn endLater(io: Io) void {
    Io.sleep(io, .fromSeconds(hold_seconds), .awake) catch {};
    std.process.exit(0);
}

/// Starts another one that has its input and output too and waits to be told
/// (`until_told`), and says so if nobody ended it.
fn leaver(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = try std.process.spawn(init.io, .{ .argv = &.{ words[0], "until_told" } });
    try Io.sleep(init.io, .fromSeconds(hold_seconds), .awake);
    try say(init.io, .stdout(), "survived\n");
    return 0;
}

/// Says that it runs, and once its input ends, that it lived until then.
fn untilTold(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = words;
    try say(init.io, .stdout(), "started\n");
    var buffer: [64]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(init.io, &buffer);
    _ = reader.interface.discardRemaining() catch {};
    try say(init.io, .stdout(), "lived on\n");
    return 0;
}

/// Says what it was given to read, and whether it holds a pipe that is not its
/// own; exits 7.
fn answer(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = words;
    var buffer: [256]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(init.io, &buffer);
    const line = reader.interface.takeDelimiter('\n') catch null orelse "";
    try say(init.io, .stdout(), try std.fmt.allocPrint(init.arena.allocator(), "read:{s}\n", .{line}));
    // Where the shell that ties a program to its starter keeps a pipe of its
    // own (`util/tied_child.zig`).
    if (builtin.os.tag != .windows) {
        const known = std.posix.system.fcntl(3, std.posix.F.GETFD, @as(usize, 0));
        if (std.posix.errno(known) == .SUCCESS) try say(init.io, .stdout(), "leaked\n");
    }
    return 7;
}

/// `print <lines> <text>`: the text that many times, every sixth to stderr too,
/// then a last line to each; exits 3.
fn print(init: std.process.Init, words: []const [:0]const u8) !u8 {
    const lines = try std.fmt.parseInt(usize, words[2], 10);
    var out_buffer: [64 << 10]u8 = undefined;
    var err_buffer: [64 << 10]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var err = Io.File.stderr().writerStreaming(init.io, &err_buffer);
    for (0..lines) |line| {
        try out.interface.print("{s}\n", .{words[3]});
        if (line % 6 == 0) try err.interface.print("{s}\n", .{words[3]});
    }
    try out.interface.writeAll("the answer\n");
    try err.interface.writeAll("it failed\n");
    try out.interface.flush();
    try err.interface.flush();
    return 3;
}

/// Makes the file `runs` in its folder, and goes on.
fn forever(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = words;
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "runs", .data = "" });
    try Io.sleep(init.io, .fromSeconds(forever_seconds), .awake);
    return 0;
}

/// Makes the file `runs` in its folder, and once somebody puts `go` there, says
/// `survived` in a file too.
fn livesOn(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = words;
    const here = Io.Dir.cwd();
    try here.writeFile(init.io, .{ .sub_path = "runs", .data = "" });
    for (0..forever_seconds * 20) |_| {
        try Io.sleep(init.io, .fromMilliseconds(50), .awake);
        here.access(init.io, "go", .{}) catch continue;
        try here.writeFile(init.io, .{ .sub_path = "survived", .data = "" });
        return 0;
    }
    return 0;
}

/// `ends <code>`: ends with that code, all 32 bits of it on Windows.
fn ends(init: std.process.Init, words: []const [:0]const u8) !u8 {
    _ = init;
    return exit_code.own(try std.fmt.parseInt(u32, words[2], 0));
}

/// `stands_for <code>`: starts another one that ends with that code, waits for
/// it, and ends as it did.
fn standsFor(init: std.process.Init, words: []const [:0]const u8) !u8 {
    var other = try std.process.spawn(init.io, .{ .argv = &.{ words[0], "ends", words[2] }, .stdin = .ignore });
    return exit_code.own(try exit_code.wait(init.io, &other));
}

/// `<any command> <project>`, as zigame is asked: a zigame that saves a game in
/// the project whatever it is asked, and answers nothing.
fn saveAGame(init: std.process.Init, words: []const [:0]const u8) !u8 {
    if (words.len < 3) return 2;
    const saves = try std.fs.path.join(init.arena.allocator(), &.{ words[2], "saves" });
    try Io.Dir.cwd().createDirPath(init.io, saves);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try std.fs.path.join(init.arena.allocator(), &.{ saves, "new.json" }), .data = "{}\n" });
    return 0;
}

fn say(io: Io, file: Io.File, words: []const u8) !void {
    try file.writeStreamingAll(io, words);
}
