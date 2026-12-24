//! **A packaged game's start, before its window opens** (docs/PACKAGING.md ->
//! "The launcher rule", "When a game cannot start"): the single file unpacked,
//! or the folder's launch file found — and when that fails, the player is
//! TOLD.
//!
//! A Windows launcher is a GUI program (`pe_subsystem.zig`), so a
//! double-clicked game has no console to print into; a failure that only went
//! to stdout was a game that silently never opened. Every refusal here is
//! therefore two things (`Teller.refuse`): one line on stdout — a terminal, CI
//! or a test's pipe still reads it — and, unless the run is `--headless`, one
//! message box titled with the game's name (`Notice`). Nobody watches a
//! headless run, and a modal box there would hang it.
//!
//! The box is a seam: `message_box` is `MessageBoxW` on Windows and nothing
//! elsewhere, and nothing at all in a test build, whatever path reaches it;
//! tests hand a `Recorder`. Core tier: part of `zig build test`.
const std = @import("std");
const builtin = @import("builtin");
const single_file = @import("single_file.zig");
const launch = @import("launch.zig");
const name_mod = @import("name.zig");
const manifest_mod = @import("../project/manifest.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Where a start-up failure is shown to a person.
pub const Notice = struct {
    context: ?*anyopaque = null,
    showFn: *const fn (context: ?*anyopaque, title: []const u8, message: []const u8) void,

    /// Show `message` under `title` (both UTF-8).
    pub fn show(self: Notice, title: []const u8, message: []const u8) void {
        self.showFn(self.context, title, message);
    }
};

/// The real box: `MessageBoxW` with the error icon on Windows, nothing on any
/// other system (a Linux or macOS player starts from a terminal or a desktop
/// entry that shows the output) — and nothing in a test build, ever.
pub const message_box: Notice = .{ .showFn = showMessageBox };

/// The same with the information icon, for a game that starts (`Teller.tell`).
pub const note_box: Notice = .{ .showFn = showNoteBox };

/// Longest title and message the box converts (UTF-16 code units); longer
/// text is cut, never refused.
const max_title_units = 128;
const max_message_units = 2048;

const mb_iconerror: u32 = 0x10;
const mb_iconinformation: u32 = 0x40;

fn showMessageBox(_: ?*anyopaque, title: []const u8, message: []const u8) void {
    showBox(title, message, mb_iconerror);
}

fn showNoteBox(_: ?*anyopaque, title: []const u8, message: []const u8) void {
    showBox(title, message, mb_iconinformation);
}

fn showBox(title: []const u8, message: []const u8, icon: u32) void {
    if (builtin.is_test) return;
    if (builtin.os.tag != .windows) return;
    var title_wide: [max_title_units:0]u16 = undefined;
    var message_wide: [max_message_units:0]u16 = undefined;
    const title_len = toWide(&title_wide, title);
    title_wide[title_len] = 0;
    const message_len = toWide(&message_wide, message);
    message_wide[message_len] = 0;
    const mb_setforeground: u32 = 0x10000;
    _ = user32.MessageBoxW(null, &message_wide, &title_wide, icon | mb_setforeground);
}

const user32 = struct {
    extern "user32" fn MessageBoxW(owner: ?*anyopaque, text: [*:0]const u16, caption: [*:0]const u16, kind: u32) callconv(.winapi) i32;
};

/// UTF-8 into `out` as UTF-16, cut at `out.len`; a byte that is not UTF-8
/// becomes `?` (a title comes from a file). Returns the units written.
pub fn toWide(out: []u16, text: []const u8) usize {
    var written: usize = 0;
    var view = std.unicode.Utf8View.init(text) catch {
        for (text) |byte| {
            if (written == out.len) break;
            out[written] = if (byte < 0x80) byte else '?';
            written += 1;
        }
        return written;
    };
    var points = view.iterator();
    while (points.nextCodepoint()) |point| {
        if (point < 0x10000) {
            if (written + 1 > out.len) break;
            out[written] = @intCast(point);
            written += 1;
        } else {
            if (written + 2 > out.len) break;
            const high: u16 = @intCast(0xD800 + ((point - 0x10000) >> 10));
            const low: u16 = @intCast(0xDC00 + ((point - 0x10000) & 0x3FF));
            out[written] = high;
            out[written + 1] = low;
            written += 2;
        }
    }
    return written;
}

/// A `Notice` that remembers instead of showing: what a test hands the
/// launcher (a test never shows a real box).
pub const Recorder = struct {
    /// Boxes shown.
    count: usize = 0,
    title_buffer: [256]u8 = undefined,
    title_len: usize = 0,
    message_buffer: [1024]u8 = undefined,
    message_len: usize = 0,

    pub fn notice(self: *Recorder) Notice {
        return .{ .context = self, .showFn = record };
    }

    /// The last box's title.
    pub fn title(self: *const Recorder) []const u8 {
        return self.title_buffer[0..self.title_len];
    }

    /// The last box's message.
    pub fn message(self: *const Recorder) []const u8 {
        return self.message_buffer[0..self.message_len];
    }

    fn record(context: ?*anyopaque, shown_title: []const u8, shown_message: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.count += 1;
        self.title_len = @min(shown_title.len, self.title_buffer.len);
        @memcpy(self.title_buffer[0..self.title_len], shown_title[0..self.title_len]);
        self.message_len = @min(shown_message.len, self.message_buffer.len);
        @memcpy(self.message_buffer[0..self.message_len], shown_message[0..self.message_len]);
    }
};

/// How a refusal, or a note, reaches the player: a line on `out`, and a box when a
/// person is watching.
pub const Teller = struct {
    out: *Writer,
    notice: Notice = message_box,
    note: Notice = note_box,
    /// A person is watching (no `--headless`): show the box too.
    interactive: bool,

    /// Longest message a refusal formats; longer is cut.
    pub const max_message_bytes = 1024;

    /// Say why the game does not start: `<title>: <message>` on `out` (flushed
    /// at once — the process is about to exit), then the box titled `title`.
    /// Never fails: a GUI launcher's stdout may be no handle at all.
    pub fn refuse(self: Teller, title: []const u8, comptime format: []const u8, args: anytype) void {
        self.say(self.notice, title, format, args);
    }

    /// Say something a player should know of a game that starts all the same, the
    /// same way.
    pub fn tell(self: Teller, title: []const u8, comptime format: []const u8, args: anytype) void {
        self.say(self.note, title, format, args);
    }

    fn say(self: Teller, box: Notice, title: []const u8, comptime format: []const u8, args: anytype) void {
        var buffer: [max_message_bytes]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch buffer[0..];
        self.out.print("{s}: {s}\n", .{ title, text }) catch {};
        self.out.flush() catch {};
        if (self.interactive) box.show(title, text);
    }
};

/// The name a single file's refusal goes under: its own file name, through the
/// name rule and without `.exe` — the same name its unpack folder gets, since
/// the launch file inside a damaged payload cannot be read.
pub fn exeTitle(buffer: *[name_mod.max_len]u8, exe_path: []const u8) []const u8 {
    const base = std.fs.path.basename(exe_path);
    const extension = std.fs.path.extension(base);
    const stem = if (std.ascii.eqlIgnoreCase(extension, ".exe")) base[0 .. base.len - extension.len] else base;
    const sanitised = name_mod.sanitize(buffer, stem);
    return if (sanitised.len > 0) sanitised else "zigame";
}

/// What the start decided.
pub const Start = union(enum) {
    /// No payload and no launch file: the plain engine, which carries on as
    /// the CLI and the editor.
    engine,
    /// Play this.
    play: Play,
    /// The game cannot start and the player was told (exit 1).
    refused,
};

/// A game ready to play: its launch file, and the unpacked folder that holds
/// it (a single file) — the folder's in-use lock is held until `deinit`.
pub const Play = struct {
    found: launch.Found,
    unpacked: ?single_file.Prepared,

    pub fn deinit(self: *Play, allocator: Allocator) void {
        self.found.deinit(allocator);
        if (self.unpacked) |*prepared| prepared.deinit();
        self.* = undefined;
    }

    /// The window's caption, which is the game's name.
    pub fn title(self: *const Play) []const u8 {
        return self.found.config().title;
    }
};

pub const StartOptions = struct {
    allocator: Allocator,
    io: std.Io,
    teller: Teller,
    /// This start put an update in the program's place, so it is a game's,
    /// whatever its file says now.
    updated: bool = false,
    /// The executable that started; null is the running one.
    exe_path: ?[]const u8 = null,
    /// Where a single file unpacks; null is this machine's data directory.
    /// Tests pass a sandbox (never the person's real `%LOCALAPPDATA%`), with
    /// an `exe_path`: the running executable always unpacks into the real one.
    games: ?[]const u8 = null,
};

/// **The launcher rule** (docs/PACKAGING.md), in its order: a payload appended
/// to this executable is unpacked and played; else a `zigame-launch.json` next
/// to it is played; else it is the engine. A single file prefers its own
/// payload: what it carries is what it is. Every way this cannot go on — a
/// damaged or cut-short single file, one that will not unpack or cannot be
/// read, a launch file that is not ours, one naming a folder that is not there
/// — is refused through `options.teller` and never falls through to the editor.
pub fn start(options: StartOptions) !Start {
    const allocator = options.allocator;
    const io = options.io;
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path: ?[]const u8 = options.exe_path orelse blk: {
        const length = std.process.executablePath(io, &exe_buffer) catch break :blk null;
        break :blk exe_buffer[0..length];
    };
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const exe_name = if (exe_path) |path| exeTitle(&name_buffer, path) else "zigame";

    var damage: single_file.Damage = undefined;
    var unreadable = false;
    var unpacked = (if (options.exe_path) |path|
        single_file.launchIn(allocator, io, path, options.games, &damage)
    else
        single_file.prepareSelf(allocator, io, &damage)) catch |err| blk: {
        switch (err) {
            // A folder's launcher needs no more than its launch file.
            error.ProgramUnreadable => {
                unreadable = true;
                break :blk null;
            },
            error.GameFileDamaged => options.teller.refuse(exe_name, "{s}", .{damage.describe()}),
            else => options.teller.refuse(exe_name, "This game could not be unpacked before it starts ({s}).", .{@errorName(err)}),
        }
        return .refused;
    };
    // Released on every way out but `.play`, which hands it over.
    var handed_over = false;
    defer if (!handed_over) {
        if (unpacked) |*held| held.deinit();
    };

    const maybe = (if (unpacked) |held|
        launch.findIn(allocator, io, held.dir)
    else if (options.exe_path) |path|
        launch.findNear(allocator, io, std.fs.path.dirname(path) orelse ".")
    else
        launch.findNextToExe(allocator, io)) catch |err| {
        if (unpacked) |*held| return refuseUnpacked(held, options, exe_name);
        options.teller.refuse(exe_name, "This game's {s} cannot be used ({s}). Download the game again.", .{ launch.file_name, @errorName(err) });
        return .refused;
    };
    var found = maybe orelse {
        // One that was unpacked is a game, whatever has taken its launch file since.
        if (unpacked) |*held| return refuseUnpacked(held, options, exe_name);
        if (!options.updated and (!unreadable or isEngine(exe_name))) return .engine;
        options.teller.refuse(exe_name, "This game's file cannot be used. Another program, such as a virus scanner, may still be looking at it: start the game again in a minute, and if that does not help, download it again.", .{});
        return .refused;
    };

    // The folder the launch file names must be a project: a game whose files
    // were left behind says so rather than failing somewhere inside a loader.
    if (!hasProject(allocator, io, found.project_dir)) {
        defer found.deinit(allocator);
        if (unpacked) |*held| return refuseUnpacked(held, options, titleOf(&found, exe_name));
        options.teller.refuse(titleOf(&found, exe_name), "This game's files are missing: {s} names {s}, which is not there. Keep the game's files together, or download it again.", .{ launch.file_name, found.project_dir });
        return .refused;
    }
    handed_over = true;
    return .{ .play = .{ .found = found, .unpacked = unpacked } };
}

/// **A one-file game plays from the folder it unpacked**, and something in there
/// is gone or damaged. Neither a wait nor a new download mends that, for both
/// come to the same folder: the next start unpacks it again.
fn refuseUnpacked(held: *const single_file.Prepared, options: StartOptions, title: []const u8) Start {
    held.unpackAgain(options.io);
    options.teller.refuse(title, "Some of this game's unpacked files are missing or damaged. Another program, such as a virus scanner, may have taken them. Start the game again: it unpacks them once more.", .{});
    return .refused;
}

/// Whether a program is the engine by its file's name (`zigame`, `zigame-1.1.0`),
/// where the file itself cannot be asked. A game's has the name of the game.
fn isEngine(exe_name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(exe_name, "zigame");
}

/// The launch file's title, else the executable's name.
fn titleOf(found: *const launch.Found, fallback: []const u8) []const u8 {
    const title = found.config().title;
    return if (title.len > 0) title else fallback;
}

fn hasProject(allocator: Allocator, io: std.Io, project_dir: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ project_dir, manifest_mod.file_name }) catch return true;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
