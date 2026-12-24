//! **The system's own voice** (docs/CONTROLS.md → "Read aloud"), for the hosts
//! that open a window: the speech every Windows has, macOS' `say`, and on
//! Linux the speech dispatcher its screen readers use (`spd-say`), or eSpeak.
//! It is the voice, the language and the speed the person chose there.
//!
//! **Never part of a Session**, which the browser build compiles and which
//! starts no programs: a host hands it over with `Session.setVoice`. Nothing
//! is looked for or started before there is something to say, and a machine
//! without a voice is one line of the log.
//!
//! Nothing here waits: a program is started, asked whether it is done, or
//! ended. The words are its last argument, behind a space, so no line of a
//! game is ever taken for an option; no shell is involved.
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("../util/child_run.zig");
const letters = @import("../util/letters.zig");
const log = @import("../util/log.zig").scoped(.voice);
const program_path = @import("../util/program_path.zig");
const voice_mod = @import("../runtime/voice.zig");

const Allocator = std.mem.Allocator;
const When = voice_mod.When;
const is_windows = builtin.os.tag == .windows;

/// A program that says its last argument.
pub const Program = struct {
    /// Looked for along `PATH`, unless it is a whole path.
    name: []const u8,
    /// What goes before the words.
    arguments: []const []const u8 = &.{},
    /// What makes it be quiet, for one that hands the words to a service: that
    /// goes on when the program is ended.
    quiet: []const []const u8 = &.{},
};

/// What this system may have, the best first.
pub const programs: []const Program = switch (builtin.os.tag) {
    .macos => &.{.{ .name = "/usr/bin/say" }},
    .linux, .freebsd, .netbsd, .openbsd => &.{
        // `--wait`, so that what comes after can wait for it; `text`, so that a
        // new line cuts the last one short.
        .{ .name = "spd-say", .arguments = &.{ "--application-name", "zigame", "--priority", "text", "--wait" }, .quiet = &.{"--cancel"} },
        .{ .name = "espeak-ng" },
        .{ .name = "espeak" },
    },
    else => &.{},
};

pub const SystemVoice = struct {
    speaker: if (is_windows) Sapi else Spoken,

    pub fn init(allocator: Allocator, io: std.Io) SystemVoice {
        return .{ .speaker = if (is_windows) .{} else .{ .allocator = allocator, .io = io } };
    }

    /// Quiet, and everything it started is over.
    pub fn deinit(self: *SystemVoice) void {
        self.speaker.deinit();
    }

    /// What a host gives its session. It is where it was made: `self` must
    /// not move.
    pub fn voice(self: *SystemVoice) voice_mod.Voice {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = voice_mod.Voice.VTable{ .say = sayFn, .stop = stopFn, .pump = pumpFn };

    fn from(ctx: *anyopaque) *SystemVoice {
        return @ptrCast(@alignCast(ctx));
    }

    fn sayFn(ctx: *anyopaque, words: []const u8, when: When) void {
        from(ctx).speaker.say(words, when);
    }

    fn stopFn(ctx: *anyopaque) void {
        from(ctx).speaker.stop();
    }

    fn pumpFn(ctx: *anyopaque) void {
        from(ctx).speaker.pump();
    }
};

/// **What waits for its turn**, on every system: the newest few lines, the
/// oldest first.
pub const Waiting = struct {
    lines: [most]Line = undefined,
    count: usize = 0,

    /// What is said after more than this is no news any more.
    pub const most = 4;

    pub const Line = struct {
        words: [voice_mod.max_words]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const Line) []const u8 {
            return self.words[0..self.len];
        }
    };

    /// One more. The oldest gives way when there are enough.
    fn add(self: *Waiting, words: []const u8) void {
        if (self.count == most) _ = self.next();
        const last = &self.lines[self.count];
        const kept = letters.whole(words, last.words.len);
        @memcpy(last.words[0..kept.len], kept);
        last.len = kept.len;
        self.count += 1;
    }

    fn next(self: *Waiting) ?Line {
        if (self.count == 0) return null;
        const first = self.lines[0];
        self.count -= 1;
        std.mem.copyForwards(Line, self.lines[0..self.count], self.lines[1..][0..self.count]);
        return first;
    }

    fn clear(self: *Waiting) void {
        self.count = 0;
    }
};

/// **A voice made of programs**: one runs at a time, and what waits is started
/// when it is done.
pub const Spoken = struct {
    allocator: Allocator,
    io: std.Io,
    /// Another list than the system's, and another `PATH`: a test's.
    known: []const Program = programs,
    path_value: ?[]const u8 = null,

    /// The one that was found, and where; null before it was looked for, and
    /// on a machine with none.
    program: ?*const Program = null,
    path: []u8 = &.{},
    looked: bool = false,
    child: ?std.process.Child = null,
    waiting: Waiting = .{},

    pub fn deinit(self: *Spoken) void {
        self.stop();
        // The word to be quiet is a program too.
        if (self.child) |*child| _ = child.wait(self.io) catch child.kill(self.io);
        self.child = null;
        if (self.path.len > 0) self.allocator.free(self.path);
        self.path = &.{};
        self.program = null;
        self.looked = false;
    }

    pub fn say(self: *Spoken, words: []const u8, when: When) void {
        if (words.len == 0 or !self.find()) return;
        if (when == .now) {
            self.waiting.clear();
            self.end();
        } else if (self.isSpeaking() or self.waiting.count > 0) return self.waiting.add(words);
        self.start(self.program.?.arguments, words);
    }

    pub fn stop(self: *Spoken) void {
        self.waiting.clear();
        const was_speaking = self.isSpeaking();
        self.end();
        const program = self.program orelse return;
        if (was_speaking and program.quiet.len > 0) self.start(program.quiet, "");
    }

    pub fn pump(self: *Spoken) void {
        if (self.isSpeaking()) return;
        const line = self.waiting.next() orelse return;
        self.start(self.program.?.arguments, line.slice());
    }

    /// Whether the last program is still at it. One that is done is let go.
    pub fn isSpeaking(self: *Spoken) bool {
        const child = if (self.child) |*running| running else return false;
        const pid = child.id orelse return false;
        if (comptime is_windows) return false;
        const answer = std.c.waitpid(pid, null, std.c.W.NOHANG);
        if (answer == 0) return true;
        // Asked and answered: there is nobody left to wait for, and its three
        // streams were nowhere.
        self.child = null;
        return false;
    }

    fn end(self: *Spoken) void {
        if (!self.isSpeaking()) return;
        self.child.?.kill(self.io);
        self.child = null;
    }

    fn start(self: *Spoken, arguments: []const []const u8, words: []const u8) void {
        var argv: [12][]const u8 = undefined;
        argv[0] = self.path;
        var count: usize = 1;
        for (arguments) |argument| {
            argv[count] = argument;
            count += 1;
        }
        var spaced: [voice_mod.max_words + 1]u8 = undefined;
        if (words.len > 0) {
            spaced[0] = ' ';
            const kept = letters.whole(words, voice_mod.max_words);
            @memcpy(spaced[1..][0..kept.len], kept);
            argv[count] = spaced[0 .. kept.len + 1];
            count += 1;
        }
        self.child = child_run.start(self.io, .{
            .argv = argv[0..count],
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
        }) catch |err| {
            log.warn("menus are not read aloud: {s} did not start ({s})", .{ self.path, @errorName(err) });
            // Not tried again for every line of a menu.
            self.program = null;
            return;
        };
    }

    /// Looked for once, the first time there is something to say.
    fn find(self: *Spoken) bool {
        if (self.looked) return self.program != null;
        self.looked = true;
        for (self.known) |*program| {
            const found = if (self.path_value) |path|
                program_path.findIn(self.allocator, self.io, program.name, path, null)
            else
                program_path.find(self.allocator, self.io, program.name);
            self.path = (found catch null) orelse continue;
            self.program = program;
            return true;
        }
        log.warn("menus are not read aloud: this system has no voice that a game can use (on Linux: speech-dispatcher's spd-say, or eSpeak)", .{});
        return false;
    }
};

/// **Windows' speech** (`ISpVoice`), in this process: it speaks on a thread of
/// its own, and is told one line at a time. It would keep every line it is
/// told, however old.
pub const Sapi = struct {
    voice: ?*Voice = null,
    waiting: Waiting = .{},
    looked: bool = false,
    /// It took a line. Until then it answers that it is about to begin.
    told: bool = false,
    /// The thread's COM is ours to give back.
    began: bool = false,

    const windows = std.os.windows;
    const Result = i32;
    /// How the system calls and is called; a test's stand-in anywhere else.
    pub const calls: std.lang.CallingConvention = if (is_windows) .winapi else .c;

    /// The interface, in the order of the system's header (`sapi.h`).
    pub const Voice = extern struct {
        table: *const Table,

        pub const Table = extern struct {
            query_interface: *const anyopaque,
            add_ref: *const anyopaque,
            release: *const fn (*Voice) callconv(calls) u32,
            /// Seven of its notifications, three of its events, and its own
            /// seven before `Speak`.
            others: [7 + 3 + 7]*const anyopaque,
            speak: *const fn (*Voice, ?[*:0]const u16, u32, ?*u32) callconv(calls) Result,
            speak_stream: *const anyopaque,
            get_status: *const fn (*Voice, *Status, ?*?[*:0]u16) callconv(calls) Result,
        };
        comptime {
            std.debug.assert(@offsetOf(Table, "speak") == 20 * @sizeOf(usize));
            std.debug.assert(@offsetOf(Table, "get_status") == 22 * @sizeOf(usize));
        }
    };

    /// How far it is (`SPVOICESTATUS`).
    pub const Status = extern struct {
        stream: u32 = 0,
        last_stream: u32 = 0,
        last_result: Result = 0,
        /// 0 before it begins, `speaking`, or `done`.
        state: u32 = 0,
        word: [2]u32 = @splat(0),
        sentence: [2]u32 = @splat(0),
        bookmark: i32 = 0,
        phoneme: u16 = 0,
        mouth: u32 = 0,
        reserved: [2]u32 = @splat(0),

        /// SPRS_DONE, SPRS_IS_SPEAKING.
        pub const done: u32 = 1;
        pub const speaking: u32 = 2;

        comptime {
            std.debug.assert(@sizeOf(Status) == 13 * 4);
        }
    };

    const class_id = "{96749377-3391-11D2-9EE3-00C04F797396}";
    const interface_id = "{6C44DF74-72B9-4992-A1EC-EF996E0422D4}";
    /// COINIT_APARTMENTTHREADED, what a thread with a window has.
    const apartment: u32 = 2;
    /// CLSCTX_ALL.
    const anywhere: u32 = 23;
    /// SPF_ASYNC, SPF_PURGEBEFORESPEAK, SPF_IS_NOT_XML.
    const and_go_on: u32 = 1;
    const cut_short: u32 = 2;
    const plain_words: u32 = 16;

    extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, model: u32) callconv(.winapi) Result;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;
    extern "ole32" fn CoCreateInstance(class: *const windows.GUID, outer: ?*anyopaque, context: u32, interface: *const windows.GUID, out: *?*Voice) callconv(.winapi) Result;

    pub fn deinit(self: *Sapi) void {
        if (self.voice) |voice| {
            self.stop();
            _ = voice.table.release(voice);
        }
        if (comptime is_windows) if (self.began) CoUninitialize();
        self.* = .{};
    }

    pub fn say(self: *Sapi, words: []const u8, when: When) void {
        const voice = self.find() orelse return;
        if (when == .now) self.waiting.clear() else if (self.waiting.count > 0 or self.isSpeaking(voice)) return self.waiting.add(words);
        self.tell(voice, words, when);
    }

    pub fn stop(self: *Sapi) void {
        self.waiting.clear();
        const voice = self.voice orelse return;
        _ = voice.table.speak(voice, null, and_go_on | cut_short, null);
    }

    pub fn pump(self: *Sapi) void {
        const voice = self.voice orelse return;
        if (self.waiting.count == 0 or self.isSpeaking(voice)) return;
        const line = self.waiting.next() orelse return;
        self.tell(voice, line.slice(), .after);
    }

    fn tell(self: *Sapi, voice: *Voice, words: []const u8, when: When) void {
        var wide: [voice_mod.max_words:0]u16 = undefined;
        const length = std.unicode.utf8ToUtf16Le(&wide, letters.whole(words, voice_mod.max_words)) catch return;
        wide[length] = 0;
        const flags = and_go_on | plain_words | if (when == .now) cut_short else 0;
        const result = voice.table.speak(voice, wide[0..length :0].ptr, flags, null);
        if (result < 0) return log.debug("a line was not said (0x{x})", .{@as(u32, @bitCast(result))});
        self.told = true;
    }

    /// Whether it is at what it was told, or about to begin. One that gives no
    /// answer is not waited for.
    fn isSpeaking(self: *const Sapi, voice: *Voice) bool {
        if (!self.told) return false;
        var status: Status = .{};
        return voice.table.get_status(voice, &status, null) >= 0 and status.state & Status.done == 0;
    }

    fn find(self: *Sapi) ?*Voice {
        if (self.looked) return self.voice;
        self.looked = true;
        if (comptime !is_windows) return null;
        self.began = CoInitializeEx(null, apartment) >= 0;
        const class = comptime windows.GUID.parse(class_id);
        const interface = comptime windows.GUID.parse(interface_id);
        const result = CoCreateInstance(&class, null, anywhere, &interface, &self.voice);
        if (result < 0 or self.voice == null) {
            self.voice = null;
            log.warn("menus are not read aloud: Windows gave no voice (0x{x})", .{@as(u32, @bitCast(result))});
        }
        return self.voice;
    }
};

test {
    _ = @import("system_voice_tests.zig");
}
