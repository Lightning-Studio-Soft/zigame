//! **The handover** (docs/PACKAGING.md → "The updater window"): the updater
//! window stays until the editor it started has its own window up, so there is
//! never a moment with neither.
//!
//! The window's process makes a ticket, `<work>/editors/<token>.start`, empty,
//! and starts the program with `env_name=<token>`. That editor takes the ticket
//! when its `Edge.begin` lets the window open: it locks the file and writes
//! `taken`. After its first frame is on the screen it writes `shown`, lets go
//! and deletes the file. The window reads the ticket (`check`) only while it
//! holds the lock itself, so a ticket it can lock that says `taken` belongs to
//! an editor that ended before it showed anything: it closed or crashed at
//! start. One that never says `shown` within `wait_seconds` is reported too;
//! the window keeps looking, and closes if it shows after all.
const std = @import("std");
const engine = @import("update_engine.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Install = engine.Install;

/// The variable that hands the ticket to the program started.
pub const env_name = "ZIGAME_UPDATE_SHOWN";
/// How long the window waits for the new editor's window before it says it
/// has not opened (and keeps waiting). An editor's first frame takes a few
/// seconds; a slow disk or a first shader compile, many more.
pub const wait_seconds: i64 = 120;
/// Random bytes in a token; it is their hex.
const token_bytes = 16;
pub const token_len = token_bytes * 2;
pub const Token = [token_len]u8;
const suffix = ".start";

/// What a ticket's file holds.
const taken_mark = "taken";
const shown_mark = "shown";

/// Where the program the window started is.
pub const State = enum {
    /// Not started far enough to take the ticket yet.
    waiting,
    /// Its window is about to open (it holds the ticket).
    opening,
    /// Its first frame is on the screen.
    shown,
    /// It took the ticket and ended without showing a frame.
    exited,
};

/// A token read from the environment: 32 lowercase hex digits, or null.
pub fn parseToken(text: []const u8) ?Token {
    if (text.len != token_len) return null;
    for (text) |char| switch (char) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return text[0..token_len].*;
}

fn ticketPath(allocator: Allocator, install: *const Install, token: *const Token) ![]u8 {
    var name: [token_len + suffix.len]u8 = undefined;
    @memcpy(name[0..token_len], token);
    @memcpy(name[token_len..], suffix);
    return install.workPath(allocator, engine.editors_dir_name ++ std.fs.path.sep_str ++ name);
}

/// The window's side: the ticket it hands the program it starts.
pub const Ticket = struct {
    token: Token,
    path: []u8,

    /// A new, empty ticket in the install's `editors/` folder.
    pub fn create(allocator: Allocator, io: std.Io, install: *const Install) !Ticket {
        const folder = try install.workPath(allocator, engine.editors_dir_name);
        defer allocator.free(folder);
        try engine.ensurePrivate(io, install.work);
        try engine.ensurePrivate(io, folder);
        var random: [token_bytes]u8 = undefined;
        io.random(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        const path = try ticketPath(allocator, install, &token);
        errdefer allocator.free(path);
        var file = try Dir.cwd().createFile(io, path, .{ .exclusive = true });
        file.close(io);
        return .{ .token = token, .path = path };
    }

    /// Where the program is now. Reads the ticket only under its lock.
    pub fn check(self: *const Ticket, allocator: Allocator, io: std.Io) State {
        _ = allocator;
        var file = Dir.cwd().openFile(io, self.path, .{ .mode = .read_only }) catch |err| return switch (err) {
            // The editor deletes it once it has shown.
            error.FileNotFound => .shown,
            else => .waiting,
        };
        defer file.close(io);
        const locked = file.tryLock(io, .exclusive) catch return .waiting;
        if (!locked) return .opening;
        defer file.unlock(io);
        var buffer: [16]u8 = undefined;
        const length = file.readPositionalAll(io, &buffer, 0) catch return .waiting;
        const text = buffer[0..length];
        if (std.mem.eql(u8, text, shown_mark)) return .shown;
        if (std.mem.eql(u8, text, taken_mark)) return .exited;
        return .waiting;
    }

    /// Delete the ticket (shown or given up on) and free it.
    pub fn deinit(self: *Ticket, allocator: Allocator, io: std.Io) void {
        Dir.cwd().deleteFile(io, self.path) catch {};
        allocator.free(self.path);
        self.* = undefined;
    }
};

/// The new editor's side: the ticket it holds from `Edge.begin` until its
/// first frame is on the screen.
pub const Taken = struct {
    file: std.Io.File,
    path: []u8,

    /// Take the ticket `token` names: null when there is none (it was not made
    /// for this install, or the window gave up and deleted it) or another
    /// process holds it.
    pub fn take(allocator: Allocator, io: std.Io, install: *const Install, token: *const Token) ?Taken {
        const path = ticketPath(allocator, install, token) catch return null;
        var file = Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch {
            allocator.free(path);
            return null;
        };
        const locked = file.tryLock(io, .exclusive) catch false;
        if (!locked or !writeMark(io, file, taken_mark)) {
            file.close(io);
            allocator.free(path);
            return null;
        }
        return .{ .file = file, .path = path };
    }

    /// The first frame is on the screen: say so, let go and delete the ticket.
    pub fn shown(self: *Taken, allocator: Allocator, io: std.Io) void {
        _ = writeMark(io, self.file, shown_mark);
        self.file.close(io);
        Dir.cwd().deleteFile(io, self.path) catch {};
        allocator.free(self.path);
        self.* = undefined;
    }

    /// Let go without having shown anything (the editor is ending): the
    /// window reads `taken` and says so.
    pub fn release(self: *Taken, allocator: Allocator, io: std.Io) void {
        self.file.close(io);
        allocator.free(self.path);
        self.* = undefined;
    }
};

fn writeMark(io: std.Io, file: std.Io.File, mark: []const u8) bool {
    file.writePositionalAll(io, mark, 0) catch return false;
    file.setLength(io, mark.len) catch return false;
    return true;
}

/// What the window does with what `check` read after `elapsed` seconds.
pub const Verdict = enum {
    keep_waiting,
    /// The new editor's window is up: close.
    shown,
    /// It ended at start: say so.
    exited,
    /// Not shown after `wait_seconds`: say so, and keep looking.
    too_long,
};

pub fn verdict(state: State, elapsed_seconds: i64) Verdict {
    return switch (state) {
        .shown => .shown,
        .exited => .exited,
        .waiting, .opening => if (elapsed_seconds >= wait_seconds) .too_long else .keep_waiting,
    };
}

test {
    _ = @import("update_engine_handover_tests.zig");
}
