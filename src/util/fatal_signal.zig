//! **A release build that dies of a bad memory access says so**
//! (docs/PRIVACY.md → "Crash reports", docs/PACKAGING.md → "What a crash
//! loses"). The standard library has a segfault handler in the safe builds
//! only, so a ReleaseFast editor, player or server was gone without a word
//! (2026-12-12: the editor died mid-turn and left an empty log).
//!
//! `install` puts a handler on the fatal signals (SIGSEGV, SIGBUS, SIGILL,
//! SIGFPE, SIGTRAP, SIGABRT), or Windows' unhandled exception filter. It
//! prints what happened and the stack on stderr, writes the crash report when
//! the person turned reports on (`crash_report.onFault`), puts back the
//! handler that was there and lets the process die of the same signal, with
//! the exit status and the core dump it would have had.
//!
//! **Nothing here allocates or takes a lock**: the thread may have crashed
//! inside the allocator, or holding any lock there is. Every buffer is static,
//! and everything asked of the system is a plain system call. So no function
//! names: looking those up reads the debug information into memory. An address
//! in zigame is written as `addr2line -f -i -e zigame <address>` takes it. The
//! safe builds keep the standard library's handler, which does name them.

const std = @import("std");
const builtin = @import("builtin");
const crash_report = @import("crash_report.zig");
const engine_version = @import("../project/manifest.zig").engine_version;

const posix = std.posix;
const windows = std.os.windows;
const native_os = builtin.os.tag;

/// Whether this platform has signals to handle.
const has_signals = switch (native_os) {
    .linux => true,
    else => native_os.isDarwin(),
};

/// Most calls one trace lists.
const max_frames = 48;
/// How much of the stack is searched for calls the walk could not follow, and
/// the most of them listed.
const max_searched_words = 8 * 1024;
const max_found = 12;

pub const fatal_signals = if (has_signals) [_]posix.SIG{ .SEGV, .BUS, .ILL, .FPE, .TRAP, .ABRT } else {};

/// The signals taken over and the actions they had, put back before the
/// process dies.
var taken: [8]posix.SIG = undefined;
var previous: [8]posix.Sigaction = undefined;
var taken_count: usize = 0;
var previous_filter: ?ExceptionFilter = null;

/// Where zigame's own code is loaded, and how far from where it was linked.
var own_image: Image = .{};
const Image = struct { start: usize = 0, end: usize = 0, slide: usize = 0 };

/// One thread reports; another that crashes meanwhile waits for it.
var reporting = std.atomic.Value(enum(u8) { no, now, done }).init(.no);

// What the reporting thread writes with.
var addresses: [max_frames]usize = undefined;
var stack_text: [8 * 1024]u8 = undefined;
var message_text: [128]u8 = undefined;
var maps_text: [8 * 1024]u8 = undefined;
/// The pipe `readWords` reads memory through.
var probe: ?[2]posix.fd_t = null;

/// What stopped the process, and the registers it had then.
const Fault = struct {
    message: []const u8,
    registers: ?std.debug.CpuContextPtr = null,
};

/// Handle the fatal signals from here on, where the standard library does not.
/// Once, first thing in `main`.
pub fn install() void {
    if (std.options.enable_segfault_handler) return;
    if (native_os == .windows) {
        findImage();
        previous_filter = SetUnhandledExceptionFilter(onException);
    } else if (has_signals) {
        installOn(&fatal_signals);
    }
}

/// `install` for `signals`, whoever else handles them. Tests take one that
/// kills nobody.
pub fn installOn(signals: []const posix.SIG) void {
    findImage();
    const action: posix.Sigaction = .{
        .handler = .{ .sigaction = onSignal },
        // None of them interrupts the handler: a fault inside it then kills
        // the process at once instead of starting a second report.
        .mask = mask: {
            var mask = posix.sigemptyset();
            for (signals) |signal| posix.sigaddset(&mask, signal);
            break :mask mask;
        },
        // On the alternate stack every Zig thread has (`std.Thread`), so a
        // stack that overflowed still gets its report.
        .flags = posix.SA.SIGINFO | posix.SA.ONSTACK,
    };
    taken_count = @min(signals.len, taken.len);
    for (signals[0..taken_count], 0..) |signal, index| {
        taken[index] = signal;
        posix.sigaction(signal, &action, &previous[index]);
    }
}

/// `address` as zigame was linked: what a report says for one of its own.
pub fn asLinked(address: usize) usize {
    return address -% own_image.slide;
}

fn onSignal(signal: posix.SIG, info: *const posix.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    // A panic already said what went wrong, then aborted.
    if ((signal == .ABRT and crash_report.panicked()) or !claim()) {
        waitForReport();
    } else {
        const registers = std.debug.cpu_context.fromPosixSignalContext(context);
        report(.{ .message = describe(signal, info), .registers = if (registers) |*each| each else null });
    }
    for (taken[0..taken_count], previous[0..taken_count]) |each, *action| posix.sigaction(each, action, null);
    // Back to the instruction that faulted, which faults again, with the old
    // action: the core dump is the one there would have been. A signal that
    // was sent, or that a trap raised, does not come again by itself: it is
    // sent on, and delivered as this handler returns.
    if (!isFault(signal, info)) posix.raise(signal) catch {};
}

/// Whether the processor raised `signal` on an instruction it would stop at
/// again.
fn isFault(signal: posix.SIG, info: *const posix.siginfo_t) bool {
    switch (signal) {
        .SEGV, .BUS, .ILL, .FPE => {},
        else => return false,
    }
    // Sent by a process: 0 or less on Linux (`SI_USER`), 0x10001 and up on
    // macOS.
    return info.code > 0 and info.code < 0x10000;
}

/// "Segmentation fault at address 0x10 (signal 11)".
fn describe(signal: posix.SIG, info: *const posix.siginfo_t) []const u8 {
    const name = switch (signal) {
        .SEGV => "Segmentation fault",
        .BUS => "Bus error",
        .ILL => "Illegal instruction",
        .FPE => "Arithmetic exception",
        .TRAP => "Trap",
        .ABRT => "Abort",
        else => "Signal",
    };
    const number = @backingInt(signal);
    // The processor names no address for one outside the address space
    // (`SI_KERNEL`, 0x80 on Linux).
    if (isFault(signal, info) and !(native_os == .linux and info.code == 0x80)) {
        const address = if (native_os == .linux) @intFromPtr(info.fields.sigfault.addr) else @intFromPtr(info.addr);
        return std.fmt.bufPrint(&message_text, "{s} at address 0x{x} (signal {d})", .{ name, address, number }) catch name;
    }
    return std.fmt.bufPrint(&message_text, "{s} (signal {d})", .{ name, number }) catch name;
}

const ExceptionFilter = *const fn (*windows.EXCEPTION_POINTERS) callconv(.winapi) c_long;
extern "kernel32" fn SetUnhandledExceptionFilter(filter: ?ExceptionFilter) callconv(.winapi) ?ExceptionFilter;

/// Windows: an exception no code of the process handles. What follows it is
/// Windows' own (the error report, the exit code).
pub fn onException(pointers: *windows.EXCEPTION_POINTERS) callconv(.winapi) c_long {
    const record = pointers.ExceptionRecord;
    const name = switch (record.ExceptionCode) {
        windows.EXCEPTION_ACCESS_VIOLATION => "Segmentation fault",
        windows.EXCEPTION_DATATYPE_MISALIGNMENT => "Unaligned memory access",
        windows.EXCEPTION_ILLEGAL_INSTRUCTION => "Illegal instruction",
        windows.EXCEPTION_STACK_OVERFLOW => "Stack overflow",
        else => "Unhandled exception",
    };
    if (record.ExceptionCode == windows.EXCEPTION_STACK_OVERFLOW) {
        // There is no other stack to write a report from here, and not enough
        // of this one.
        say("zigame " ++ engine_version ++ ": Stack overflow\n");
    } else if (!claim()) {
        waitForReport();
    } else {
        const registers = std.debug.cpu_context.fromWindowsContext(pointers.ContextRecord);
        report(.{
            .message = if (record.ExceptionCode == windows.EXCEPTION_ACCESS_VIOLATION)
                std.fmt.bufPrint(&message_text, "{s} at address 0x{x} (exception 0x{x})", .{ name, record.ExceptionInformation[1], record.ExceptionCode }) catch name
            else
                std.fmt.bufPrint(&message_text, "{s} (exception 0x{x})", .{ name, record.ExceptionCode }) catch name,
            .registers = &registers,
        });
    }
    return if (previous_filter) |filter| filter(pointers) else windows.EXCEPTION_CONTINUE_SEARCH;
}

/// Whether this thread is the one to report, and gets to use what the report
/// is written with.
fn claim() bool {
    return reporting.cmpxchgStrong(.no, .now, .acq_rel, .acquire) == null;
}

/// Say it in the crash report and on stderr: first where it stopped, then the
/// calls that led there, so a stack that cannot be walked loses only itself.
fn report(fault: Fault) void {
    const io = std.Options.debug_io;
    // So that this thread's file calls are not answered "canceled".
    io.vtable.crashHandler(io.userdata);
    defer reporting.store(.done, .release);

    var stack: std.Io.Writer = .fixed(&stack_text);
    if (fault.registers) |registers| writeFrame(&stack, registers.getPc());
    const first = stack.end;
    _ = crash_report.onFault(fault.message, stack.buffered());
    say("zigame " ++ engine_version ++ ": ");
    say(fault.message);
    say("\n");
    say(stack.buffered());

    writeCalls(&stack, fault.registers orelse return);
    _ = crash_report.onFault(fault.message, stack.buffered());
    say(stack.buffered()[first..]);
}

/// The calls that led to where `registers` are, a line each.
pub fn writeCalls(writer: *std.Io.Writer, registers: std.debug.CpuContextPtr) void {
    const calls = walk(registers);
    for (calls) |address| writeFrame(writer, address);
    if (has_signals) search(writer, registers, calls);
}

/// Until the thread that is reporting has finished; two seconds at most.
fn waitForReport() void {
    const io = std.Options.debug_io;
    for (0..200) |_| {
        if (reporting.load(.acquire) != .now) return;
        io.sleep(.fromMilliseconds(10), .awake) catch return;
    }
}

/// `text` on stderr, as far as whoever reads it keeps up: a full pipe nobody
/// reads must not keep the process from dying.
fn say(text: []const u8) void {
    if (!has_signals) return std.Io.File.stderr().writeStreamingAll(std.Options.debug_io, text) catch {};
    var rest = text;
    while (rest.len > 0) {
        var ready = [1]posix.pollfd{.{ .fd = posix.STDERR_FILENO, .events = posix.POLL.OUT, .revents = 0 }};
        if (posix.system.poll(&ready, 1, 100) != 1) return;
        const written = posix.system.write(posix.STDERR_FILENO, rest.ptr, @min(rest.len, 512));
        if (posix.errno(written) != .SUCCESS) return;
        rest = rest[@intCast(written)..];
    }
}

/// The calls that led to where `registers` are, innermost first: each is an
/// address inside the call, one less than where it returns to, which may be
/// another line.
fn walk(registers: std.debug.CpuContextPtr) []const usize {
    if (native_os == .windows) {
        // The unwind tables, through the two ntdll calls that brought the
        // exception here.
        const trace = std.debug.captureCurrentStackTrace(.{ .context = registers, .allow_unsafe_unwind = true }, &addresses);
        for (trace.return_addresses) |*address| address.* -|= 1;
        // Its first is the instruction itself, which is written already.
        return trace.return_addresses[@min(1, trace.return_addresses.len)..];
    }
    var count: usize = 0;
    // A call of a bad function pointer: there is no function here, and who
    // called it is where the call left its return address.
    if (readWords(registers.getPc()) == null) {
        const caller = switch (builtin.cpu.arch) {
            .x86_64 => if (readWords(stackPointer(registers))) |words| words[0] else 0,
            .aarch64 => registers.x[30],
            else => 0,
        };
        if (returnsFromCall(caller)) {
            addresses[0] = caller - 1;
            count = 1;
        }
    }
    var frame = registers.getFp();
    while (count < addresses.len and frame != 0 and frame % @alignOf(usize) == 0) {
        // The caller's frame pointer, then the address to return to.
        const words = readWords(frame) orelse break;
        if (words[1] == 0) break;
        addresses[count] = words[1] - 1;
        count += 1;
        // The stack grows down: a caller's frame is above.
        if (words[0] <= frame) break;
        frame = words[0];
    }
    return addresses[0..count];
}

/// Code built without frame pointers (a graphics driver, the C library) breaks
/// the walk, or hides a call from it. What the stack still holds is zigame's
/// own return addresses, from the innermost out, along with some of calls that
/// had already returned.
fn search(writer: *std.Io.Writer, registers: std.debug.CpuContextPtr, walked: []const usize) void {
    var found: usize = 0;
    // On arm64 a function that calls no other keeps no frame: who called it is in
    // the link register, and neither on the stack nor in the walk.
    if (builtin.cpu.arch == .aarch64) writeFound(writer, registers.x[30], walked, &found);
    var at = std.mem.alignForward(usize, stackPointer(registers), @sizeOf(usize));
    for (0..max_searched_words / 2) |_| {
        const words = readWords(at) orelse return;
        at +%= @sizeOf(@TypeOf(words));
        for (words) |word| {
            writeFound(writer, word, walked, &found);
            if (found == max_found) return;
        }
    }
}

/// A line for `word`, if it is where a call in zigame returns to and the walk lacks it.
fn writeFound(writer: *std.Io.Writer, word: usize, walked: []const usize, found: *usize) void {
    if (!returnsFromCall(word) or std.mem.findScalar(usize, walked, word - 1) != null) return;
    if (found.* == 0) writer.writeAll("also on the stack (some of these calls had returned):\n") catch {};
    writeFrame(writer, word - 1);
    found.* += 1;
}

fn stackPointer(registers: std.debug.CpuContextPtr) usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => registers.gprs.get(.rsp),
        .aarch64 => registers.sp,
        else => 0,
    };
}

/// Whether `address` is in zigame, just after a call instruction.
fn returnsFromCall(address: usize) bool {
    if (address < own_image.start + 8 or address >= own_image.end) return false;
    const words = readWords(address - 8) orelse return false;
    const code = std.mem.asBytes(&words)[0..8];
    switch (builtin.cpu.arch) {
        .x86_64 => {
            // `call rel32`, or `call` through a register or memory (FF /2),
            // which is two to seven bytes long.
            if (code[3] == 0xe8) return true;
            for ([_]usize{ 2, 3, 4, 6, 7 }) |length| {
                if (code[8 - length] == 0xff and (code[9 - length] >> 3) & 7 == 2) return true;
            }
            return false;
        },
        .aarch64 => {
            const instruction = std.mem.readInt(u32, code[4..8], .little);
            return instruction >> 26 == 0b100101 or instruction & 0xfffffc1f == 0xd63f0000;
        },
        else => return false,
    }
}

/// Two words of memory that may not be there: the kernel copies them through
/// a pipe, and answers "bad address" where a load would fault.
fn readWords(address: usize) ?[2]usize {
    if (!has_signals) return null;
    const ends = probe orelse open: {
        var ends: [2]posix.fd_t = undefined;
        if (posix.errno(posix.system.pipe(&ends)) != .SUCCESS) return null;
        probe = ends;
        break :open ends;
    };
    var words: [2]usize = undefined;
    const size = @sizeOf(@TypeOf(words));
    const written = posix.system.write(ends[1], @ptrFromInt(address), size);
    if (posix.errno(written) != .SUCCESS) return null;
    // Less than asked for is the end of what is mapped, and still in the pipe.
    const read = posix.system.read(ends[0], @ptrCast(&words), size);
    if (posix.errno(read) != .SUCCESS or read != size) return null;
    return words;
}

/// One line of the stack: the address as the file it is in was linked, and
/// that file's name ("zigame" for this program, whatever it was renamed to;
/// never the name of the project's own code, docs/PRIVACY.md).
fn writeFrame(writer: *std.Io.Writer, address: usize) void {
    if (address >= own_image.start and address < own_image.end) {
        writer.print("0x{x} in zigame\n", .{asLinked(address)}) catch {};
    } else if (native_os == .linux) {
        if (moduleOf(address)) |module| {
            writer.print("0x{x} in {s}\n", .{ address - module.start, if (module.project) "the project's own code" else module.name }) catch {};
        } else {
            writer.print("0x{x} in no file\n", .{address}) catch {};
        }
    } else {
        writer.print("0x{x} outside zigame\n", .{address}) catch {};
    }
}

/// The file mapped at `address` and where its first part starts, from the
/// kernel's own list.
const Module = struct { start: usize, name: []const u8, project: bool };

fn moduleOf(address: usize) ?Module {
    const linux = std.os.linux;
    const opened = linux.open("/proc/self/maps", .{ .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const file: linux.fd_t = @intCast(opened);
    defer _ = linux.close(file);

    // A library's parts follow each other and share its inode, the first at
    // its start.
    var start: usize = 0;
    var inode: u64 = 0;
    var held: usize = 0;
    while (true) {
        const read = linux.read(file, maps_text[held..].ptr, maps_text.len - held);
        if (linux.errno(read) != .SUCCESS or read == 0) return null;
        held += read;
        var rest: []const u8 = maps_text[0..held];
        while (std.mem.findScalar(u8, rest, '\n')) |end| {
            const mapping = Mapping.parse(rest[0..end]);
            rest = rest[end + 1 ..];
            const part = mapping orelse continue;
            if (part.inode != inode) {
                inode = part.inode;
                start = part.start;
            }
            if (address < part.start or address >= part.end) continue;
            if (part.path.len == 0) return null;
            return .{ .start = start, .name = std.fs.path.basename(part.path), .project = crash_report.inProject(part.path) };
        }
        // A line longer than the buffer names no file of ours.
        if (rest.len == maps_text.len) return null;
        @memmove(maps_text[0..rest.len], rest);
        held = rest.len;
    }
}

/// One line of `/proc/self/maps`:
/// `7f12a4000000-7f12a4021000 r-xp 00000000 103:02 1234   /usr/lib/libc.so.6`.
pub const Mapping = struct {
    start: usize,
    end: usize,
    inode: u64,
    /// "" for memory that is no file's.
    path: []const u8,

    pub fn parse(line: []const u8) ?Mapping {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const range = words.next() orelse return null;
        const dash = std.mem.findScalar(u8, range, '-') orelse return null;
        for (0..3) |_| _ = words.next() orelse return null;
        const inode = words.next() orelse return null;
        const path = words.rest();
        return .{
            .start = std.fmt.parseInt(usize, range[0..dash], 16) catch return null,
            .end = std.fmt.parseInt(usize, range[dash + 1 ..], 16) catch return null,
            .inode = std.fmt.parseInt(u64, inode, 10) catch return null,
            .path = if (std.mem.startsWith(u8, path, "/")) path else "",
        };
    }
};

/// Put everything back as it was before `install`. Only a test needs it.
pub fn resetForTest() void {
    if (has_signals) for (taken[0..taken_count], previous[0..taken_count]) |each, *action| posix.sigaction(each, action, null);
    taken_count = 0;
    if (probe) |ends| for (ends) |end| {
        _ = posix.system.close(end);
    };
    probe = null;
    reporting.store(.no, .release);
}

/// Find where this program is loaded, before anything is wrong: the answer does
/// not change.
pub fn findImage() void {
    own_image = findOwnImage();
}

fn findOwnImage() Image {
    switch (native_os) {
        .linux => {
            const headers = posix.getSelfPhdrs();
            var image: Image = .{ .start = std.math.maxInt(usize) };
            for (headers) |header| if (header.type == .PHDR) {
                image.slide = @intFromPtr(headers.ptr) -% @as(usize, @intCast(header.vaddr));
            };
            for (headers) |header| if (header.type == .LOAD) {
                const at = image.slide +% @as(usize, @intCast(header.vaddr));
                image.start = @min(image.start, at);
                image.end = @max(image.end, at + @as(usize, @intCast(header.memsz)));
            };
            return image;
        },
        .windows => {
            const base = @intFromPtr(windows.peb().ImageBaseAddress);
            // The PE header's offset is at 0x3c, the image's size 0x50 into it.
            const header: usize = @as(*align(1) const u32, @ptrFromInt(base + 0x3c)).*;
            const size = @as(*align(1) const u32, @ptrFromInt(base + header + 0x50)).*;
            return .{ .start = base, .end = base + size, .slide = base };
        },
        else => {
            if (!native_os.isDarwin()) return .{};
            const slide = std.c._dyld_get_image_vmaddr_slide(0);
            var image: Image = .{ .start = std.math.maxInt(usize), .slide = slide };
            const header = std.c._dyld_get_image_header(0) orelse return .{};
            var commands: std.macho.LoadCommandIterator = std.macho.LoadCommandIterator.init(
                @ptrCast(header),
                @as([*]const u8, @ptrCast(header))[@sizeOf(std.macho.mach_header_64)..][0..header.sizeofcmds],
            ) catch return .{};
            while (commands.next() catch null) |command| {
                const segment = command.cast(std.macho.segment_command_64) orelse continue;
                if (!std.mem.eql(u8, segment.segName(), "__TEXT")) continue;
                image.start = segment.vmaddr + slide;
                image.end = image.start + segment.vmsize;
            }
            return if (image.end == 0) .{} else image;
        },
    }
}

test {
    _ = @import("fatal_signal_tests.zig");
}
