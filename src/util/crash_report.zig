//! **Opt-in crash reports** (Phase 16, "Accessibility and privacy";
//! docs/PRIVACY.md).
//!
//! Off by default. When the person turns it on (Settings → Privacy,
//! `editor.json` → `crash_reports`), a crash of the EDITOR writes one plain-text
//! file into a folder on their own machine — `%APPDATA%\zigame\crash-reports\`
//! on Windows, `$XDG_CONFIG_HOME/zigame/crash-reports/` (else
//! `~/.config/zigame/crash-reports/`) elsewhere — for them to read and, if they
//! choose, send. **Nothing is uploaded, by this or by anything else in the
//! engine.**
//!
//! What a report holds, and nothing else:
//!
//!  - the engine version and the OS (name, version, CPU architecture);
//!  - when (UTC);
//!  - the panic message — the engine's own text — or the signal the process
//!    died of;
//!  - the stack: the ENGINE's functions, source files and lines at the moment
//!    of the crash. After a fatal signal in a release build: the addresses of
//!    those, and the names of the system's libraries the crash was in.
//!
//! What it never holds: anything from the project. No scene, script or asset
//! content is ever handed to this file — it is given the message and the
//! stack and nothing else — and before a byte is written, the open project's
//! folder and the person's home folder are replaced by `<project>` and `~`
//! wherever they appear (either slash, any case), so even a message that
//! happened to name a file cannot say where the project lives.
//!
//! The hooks are `onPanic`, called by the binary's root panic handler and its
//! segfault handler (`src/main.zig`) before the default ones print to stderr
//! and abort, and `onFault`, called by a release build's handler of fatal
//! signals (`fatal_signal.zig`). Neither allocates — every buffer is static —
//! and a crash while a report is being written writes no second one.
//!
//! A packaged game and every other `zigame` command never enable it: the switch
//! lives in the editor's settings, and only the editor's frame loop calls
//! `configure`.
const std = @import("std");
const builtin = @import("builtin");
const engine_version = @import("../project/manifest.zig").engine_version;
const secret_words = @import("secret_words.zig");

/// The folder under the per-user config directory the reports go in.
pub const folder_name = "crash-reports";
/// Longest path this module keeps (a folder, a project root, a home).
pub const max_path_bytes = 1024;
/// Room for the symbolised stack; a deeper one is cut off, and says so.
pub const max_stack_bytes = 48 * 1024;
/// Room for the whole report.
pub const max_report_bytes = max_stack_bytes + 8 * 1024;

/// A path kept in static storage, so the panic handler never allocates.
const Held = struct {
    bytes: [max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn set(self: *Held, value: ?[]const u8) void {
        const text = value orelse "";
        const length = @min(text.len, self.bytes.len);
        @memcpy(self.bytes[0..length], text[0..length]);
        self.len = length;
    }

    fn slice(self: *const Held) []const u8 {
        return self.bytes[0..self.len];
    }
};

var enabled = std.atomic.Value(bool).init(false);
/// Set by the first report; a crash inside the report writer writes nothing.
var writing = std.atomic.Value(bool).init(false);
/// When the fatal signal being reported came, so its second, fuller report
/// replaces the first.
var fault_millis: ?i64 = null;
var panicking = std.atomic.Value(bool).init(false);
var directory: Held = .{};
var project_root: Held = .{};
var home: Held = .{};
var stack_storage: [max_stack_bytes]u8 = undefined;
var report_storage: [max_report_bytes]u8 = undefined;

/// What the editor hands over, every frame (it is cheap: four copies).
pub const Configuration = struct {
    /// The person's switch. False unless they turned it on.
    enabled: bool = false,
    /// Where reports go: `<config dir>/crash-reports`. Null writes nothing.
    directory: ?[]const u8 = null,
    /// The open project's folder, replaced by `<project>` in every report.
    project_root: ?[]const u8 = null,
    /// The person's home folder, replaced by `~`.
    home: ?[]const u8 = null,
};

/// Install what the next crash will be reported with.
pub fn configure(configuration: Configuration) void {
    directory.set(configuration.directory);
    project_root.set(configuration.project_root);
    home.set(configuration.home);
    enabled.store(configuration.enabled, .release);
}

/// Whether a crash would be reported now.
pub fn isEnabled() bool {
    return enabled.load(.acquire);
}

/// The folder reports go in, or "" before the editor said.
pub fn folder() []const u8 {
    return directory.slice();
}

/// `<config dir>/crash-reports`, or null when the machine names no config
/// directory. `config_dir` is `editor/user_paths.configDir`'s answer. Caller
/// frees.
pub fn folderIn(allocator: std.mem.Allocator, config_dir: ?[]const u8) ?[]u8 {
    const root = config_dir orelse return null;
    return std.fs.path.join(allocator, &.{ root, folder_name }) catch null;
}

/// Everything a report says.
pub const Facts = struct {
    message: []const u8,
    engine_version: []const u8 = engine_version,
    /// "windows 10.0.26200 x86_64".
    os: []const u8,
    /// "2026-09-26T12:34:56Z".
    when: []const u8,
    /// The symbolised stack, as `std.debug` prints it.
    stack: []const u8,
};

/// One string replaced before anything is written.
pub const Scrub = struct { find: []const u8, replace: []const u8 };

/// **Write a report.** Pure: facts in, text out, with every `scrubs` string
/// replaced wherever it appears — compared with either slash and in any case,
/// because Windows spells one folder `C:\Users\Ann\game`, `c:/users/ann/game`
/// and everything between.
pub fn writeReport(writer: *std.Io.Writer, facts: Facts, scrubs: []const Scrub) std.Io.Writer.Error!void {
    try writer.writeAll("zigame crash report\n");
    try writer.writeAll("Written on this computer because crash reports are turned on (Settings > Privacy).\n");
    try writer.writeAll("Nothing was sent anywhere. It holds the engine's version, the OS, the time, the crash's message\n");
    try writer.writeAll("and the engine's stack; the project's folder and your home folder are replaced by <project> and ~.\n\n");
    try writer.print("engine: {s}\n", .{facts.engine_version});
    try writer.print("os: {s}\n", .{facts.os});
    try writer.print("when: {s}\n", .{facts.when});
    try writer.writeAll("message: ");
    try writeScrubbed(writer, facts.message, scrubs);
    try writer.writeAll("\n\nstack:\n");
    try writeScrubbed(writer, facts.stack, scrubs);
    if (facts.stack.len == 0 or facts.stack[facts.stack.len - 1] != '\n') try writer.writeByte('\n');
}

/// `text` with every scrub replaced; the longest match wins at each position. A secret of
/// the person's accounts is stars.
pub fn writeScrubbed(writer: *std.Io.Writer, text: []const u8, scrubs: []const Scrub) std.Io.Writer.Error!void {
    var index: usize = 0;
    outer: while (index < text.len) {
        var best: ?Scrub = null;
        for (scrubs) |scrub| {
            if (scrub.find.len == 0 or scrub.find.len > text.len - index) continue;
            if (!samePath(text[index..][0..scrub.find.len], scrub.find)) continue;
            if (best == null or scrub.find.len > best.?.find.len) best = scrub;
        }
        if (best) |found| {
            try writer.writeAll(found.replace);
            index += found.find.len;
            continue :outer;
        }
        const secret = secret_words.startOf(text[index..]);
        if (secret > 0) {
            try writer.splatByteAll('*', secret);
            index += secret;
            continue :outer;
        }
        try writer.writeByte(text[index]);
        index += 1;
    }
}

/// Two spellings of one path: `/` and `\` are the same character, and so are
/// the two cases of an ASCII letter.
fn samePath(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const slash_a = a == '/' or a == '\\';
        const slash_b = b == '/' or b == '\\';
        if (slash_a or slash_b) {
            if (slash_a != slash_b) return false;
            continue;
        }
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

/// The scrubs for the paths `configure` was given, longest first so a project
/// inside the home folder becomes `<project>` rather than `~/games/…`.
fn scrubsNow(out: *[2]Scrub) []const Scrub {
    var count: usize = 0;
    const root = trimSlashes(project_root.slice());
    const user = trimSlashes(home.slice());
    if (root.len > 0) {
        out[count] = .{ .find = root, .replace = "<project>" };
        count += 1;
    }
    if (user.len > 0) {
        out[count] = .{ .find = user, .replace = "~" };
        count += 1;
    }
    return out[0..count];
}

fn trimSlashes(path: []const u8) []const u8 {
    return std.mem.trimEnd(u8, path, "/\\");
}

/// `crash-20260926-123456-789.txt` for `millis` since the epoch.
pub fn fileName(buffer: []u8, millis: i64) []const u8 {
    const stamp = Stamp.of(millis);
    return std.fmt.bufPrint(buffer, "crash-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{d:0>3}.txt", .{
        stamp.year, stamp.month, stamp.day, stamp.hour, stamp.minute, stamp.second, stamp.millisecond,
    }) catch buffer[0..0];
}

/// `2026-09-26T12:34:56Z` for `millis` since the epoch.
pub fn isoTime(buffer: []u8, millis: i64) []const u8 {
    const stamp = Stamp.of(millis);
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        stamp.year, stamp.month, stamp.day, stamp.hour, stamp.minute, stamp.second,
    }) catch buffer[0..0];
}

const Stamp = struct {
    year: u32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
    millisecond: u32,

    fn of(millis: i64) Stamp {
        const clamped: i64 = @max(0, millis);
        const seconds: u64 = @intCast(@divFloor(clamped, 1000));
        const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
        const year_day = epoch_seconds.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day_seconds = epoch_seconds.getDaySeconds();
        return .{
            .year = year_day.year,
            .month = month_day.month.numeric(),
            .day = month_day.day_index + 1,
            .hour = day_seconds.getHoursIntoDay(),
            .minute = day_seconds.getMinutesIntoHour(),
            .second = day_seconds.getSecondsIntoMinute(),
            .millisecond = @intCast(@mod(clamped, 1000)),
        };
    }
};

/// "windows 10.0.26200 x86_64" — the OS by name, its version where the
/// platform answers cheaply, and the CPU architecture.
pub fn describeOs(buffer: []u8) []const u8 {
    const arch = @tagName(builtin.cpu.arch);
    if (builtin.os.tag == .windows) {
        var info: std.os.windows.RTL_OSVERSIONINFOW = undefined;
        info.dwOSVersionInfoSize = @sizeOf(std.os.windows.RTL_OSVERSIONINFOW);
        if (std.os.windows.ntdll.RtlGetVersion(&info) == .SUCCESS) {
            return std.fmt.bufPrint(buffer, "windows {d}.{d}.{d} {s}", .{ info.dwMajorVersion, info.dwMinorVersion, info.dwBuildNumber, arch }) catch "windows";
        }
    }
    return std.fmt.bufPrint(buffer, "{s} {s}", .{ @tagName(builtin.os.tag), arch }) catch @tagName(builtin.os.tag);
}

/// **The panic hook.** Writes one report when crash reports are on and a
/// folder is known, then returns so the default handler can print and abort.
/// Never allocates, never panics, and writes nothing if it is re-entered (a
/// crash while a report is being written). `context` is the CPU state a
/// segfault handler has; a panic passes null.
///
/// Answers the path of the file written, or null.
pub fn onPanic(message: []const u8, first_trace_address: ?usize, context: ?std.debug.CpuContextPtr) ?[]const u8 {
    panicking.store(true, .release);
    if (!isEnabled()) return null;
    if (directory.len == 0) return null;
    if (writing.swap(true, .acq_rel)) return null;

    var stack_writer: std.Io.Writer = .fixed(&stack_storage);
    std.debug.writeCurrentStackTrace(.{
        .first_address = first_trace_address,
        .context = context,
        .allow_unsafe_unwind = context != null,
    }, .{ .writer = &stack_writer, .mode = .no_color }) catch {};
    return write(message, stack_writer.buffered(), now());
}

/// **The fatal signals' hook** (`fatal_signal.zig`): `onPanic` with a stack
/// the caller wrote, which takes no lock either. Called again it replaces its
/// own report: the first says where it crashed, in case finding the rest of
/// the stack fails.
pub fn onFault(message: []const u8, stack: []const u8) ?[]const u8 {
    if (!isEnabled()) return null;
    if (directory.len == 0) return null;
    if (fault_millis == null) {
        if (writing.swap(true, .acq_rel)) return null;
        fault_millis = now();
    }
    return write(message, stack, fault_millis.?);
}

/// Whether a panic has started, reported or not: the abort it ends in is not
/// another crash.
pub fn panicked() bool {
    return panicking.load(.acquire);
}

/// Whether `path` is in the open project's folder.
pub fn inProject(path: []const u8) bool {
    const root = trimSlashes(project_root.slice());
    return root.len > 0 and path.len > root.len and samePath(path[0..root.len], root) and (path[root.len] == '/' or path[root.len] == '\\');
}

fn now() i64 {
    return @intCast(std.Io.Timestamp.now(std.Options.debug_io, .real).toMilliseconds());
}

/// The report's file, named after `millis`; its path, or null.
fn write(message: []const u8, stack: []const u8, millis: i64) ?[]const u8 {
    const io = std.Options.debug_io;
    var os_buffer: [96]u8 = undefined;
    var when_buffer: [32]u8 = undefined;
    var scrub_buffer: [2]Scrub = undefined;
    var report_writer: std.Io.Writer = .fixed(&report_storage);
    writeReport(&report_writer, .{
        .message = message,
        .os = describeOs(&os_buffer),
        .when = isoTime(&when_buffer, millis),
        .stack = stack,
    }, scrubsNow(&scrub_buffer)) catch {};

    const dir = std.Io.Dir.cwd();
    dir.createDirPath(io, directory.slice()) catch return null;
    var name_buffer: [48]u8 = undefined;
    const name = fileName(&name_buffer, millis);
    var path_buffer: [max_path_bytes + 64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}{s}{s}", .{ directory.slice(), std.fs.path.sep_str, name }) catch return null;
    dir.writeFile(io, .{ .sub_path = path, .data = report_writer.buffered() }) catch return null;
    last_path.set(path);
    return last_path.slice();
}

/// Where the last report went (for the test that reads it back).
var last_path: Held = .{};

/// **A note about something the editor survived** (`gpu/gpu_errors.zig`: a
/// GPU error it dropped a frame for, a lost device): `<kind>-<UTC time>.txt`
/// beside the reports, with a report's header and scrubs, and the message
/// where a report has its stack. Only when crash reports are on; allocates
/// nothing. Answers the path, or null.
pub fn writeNote(kind: []const u8, message: []const u8) ?[]const u8 {
    if (!isEnabled()) return null;
    if (directory.len == 0) return null;
    if (noting.swap(true, .acq_rel)) return null;
    defer noting.store(false, .release);
    const io = std.Options.debug_io;
    const millis = now();
    var os_buffer: [96]u8 = undefined;
    var when_buffer: [32]u8 = undefined;
    var scrub_buffer: [2]Scrub = undefined;
    const scrubs = scrubsNow(&scrub_buffer);
    var writer: std.Io.Writer = .fixed(&note_storage);
    writeNoteText(&writer, kind, message, describeOs(&os_buffer), isoTime(&when_buffer, millis), scrubs) catch {};

    const dir = std.Io.Dir.cwd();
    dir.createDirPath(io, directory.slice()) catch return null;
    var name_buffer: [48]u8 = undefined;
    // `crash-20260926-123456-789.txt` without its `crash`.
    const stamp = fileName(&name_buffer, millis)["crash".len..];
    var path_buffer: [max_path_bytes + 96]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}{s}{s}{s}", .{ directory.slice(), std.fs.path.sep_str, kind, stamp }) catch return null;
    dir.writeFile(io, .{ .sub_path = path, .data = writer.buffered() }) catch return null;
    note_path.set(path);
    return note_path.slice();
}

fn writeNoteText(writer: *std.Io.Writer, kind: []const u8, message: []const u8, os: []const u8, when: []const u8, scrubs: []const Scrub) std.Io.Writer.Error!void {
    try writer.writeAll("zigame note\n");
    try writer.writeAll("Written on this computer because crash reports are turned on (Settings > Privacy).\n");
    try writer.writeAll("Nothing was sent anywhere. The editor kept running; this is what went wrong, in the engine's words.\n");
    try writer.writeAll("The project's folder and your home folder are replaced by <project> and ~.\n\n");
    try writer.print("engine: {s}\n", .{engine_version});
    try writer.print("os: {s}\n", .{os});
    try writer.print("when: {s}\n", .{when});
    try writer.print("what: {s}\n", .{kind});
    try writer.writeAll("message: ");
    try writeScrubbed(writer, message, scrubs);
    try writer.writeByte('\n');
}

var note_storage: [8 * 1024]u8 = undefined;
var note_path: Held = .{};
/// Set while a note is written; a second one at the same time is skipped.
var noting = std.atomic.Value(bool).init(false);

/// Put the module back to the state a fresh process starts in: off, no
/// folder, ready to report. Only a test needs this — a real crash never
/// returns to report twice.
pub fn resetForTest() void {
    configure(.{});
    writing.store(false, .release);
    panicking.store(false, .release);
    fault_millis = null;
    last_path.set(null);
}

test {
    _ = @import("crash_report_tests.zig");
}
