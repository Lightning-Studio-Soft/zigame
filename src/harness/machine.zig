//! **Which machine a perf number was measured on** (docs/TESTING.md).
//!
//! A frame time is a property of the machine that measured it: the platformer
//! at 1.7 ms a frame on this workstation is 6.5 ms on a shared CI runner, and
//! a baseline carried from one to the other answers "80 % faster" or "300 %
//! slower" with a straight face. So every baseline written since Phase 19
//! carries the identity of the machine and the build that recorded it, and a
//! compare reads it before it reads a single number (`bench.judge`): the same
//! machine compares everything; another CPU, OS or core count — or another
//! GPU or driver, when the scenario rendered — gates the COUNTS only and
//! prints the clock; another build mode refuses outright, because a Debug
//! frame is several times a release one and even the allocation count moves.
//!
//! Detection is plain core code with no C dependency: the CPU's own brand
//! string (`cpuid` on x86), the OS's version call, the core count. The GPU
//! and its driver are the HOST's to say (a headless bench never opens a
//! device of its own): `ops.Session.host_gpu`, filled by `zigame bench` from
//! the adapter wgpu picks. Left empty, the identity says so — `""` is
//! "unknown", and two unknowns are the same.
const std = @import("std");
const builtin = @import("builtin");
const version = @import("../version.zig");

/// Longest text a field keeps (a CPU brand string is at most 48 bytes, a
/// wgpu adapter name and driver description well under this).
pub const text_capacity = 128;

/// A short string in a fixed buffer of `capacity` bytes, so an `Identity`
/// (and a baseline's header) is a plain value that allocates nothing and
/// copies freely.
pub fn FixedText(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Length = std.math.IntFittingRange(0, capacity);

        bytes: [capacity]u8 = @splat(0),
        len: Length = 0,

        /// `value` with surrounding whitespace (and anything after a NUL)
        /// trimmed, cut to `capacity` on a UTF-8 boundary.
        pub fn init(value: []const u8) Self {
            var result = Self{};
            result.set(value);
            return result;
        }

        pub fn set(self: *Self, value: []const u8) void {
            const until_nul = if (std.mem.indexOfScalar(u8, value, 0)) |end| value[0..end] else value;
            const trimmed = std.mem.trim(u8, until_nul, " \t\r\n");
            var length = @min(trimmed.len, capacity);
            // Never cut a multi-byte character in half.
            while (length > 0 and length < trimmed.len and (trimmed[length] & 0xC0) == 0x80) length -= 1;
            self.bytes = @splat(0);
            @memcpy(self.bytes[0..length], trimmed[0..length]);
            self.len = @intCast(length);
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(self: *const Self, other: *const Self) bool {
            return std.mem.eql(u8, self.slice(), other.slice());
        }
    };
}

/// One identity field's text.
pub const Text = FixedText(text_capacity);

/// One field of an `Identity`, in the order a report lists them.
pub const Field = enum {
    engine,
    build,
    os,
    cpu,
    cores,
    gpu,
    driver,

    pub fn name(self: Field) []const u8 {
        return @tagName(self);
    }
};

/// The machine and the build a measurement came from.
pub const Identity = struct {
    /// `src/version.zig`'s engine version.
    engine: Text = .{},
    /// The build mode of the measuring binary: `Debug`, `ReleaseSafe`,
    /// `ReleaseFast`, `ReleaseSmall`.
    build: Text = .{},
    /// The operating system and its version (`Windows 10.0.26200`,
    /// `Linux 6.8.0-45-generic`).
    os: Text = .{},
    /// The CPU's brand string (`13th Gen Intel(R) Core(TM) i9-13900K`).
    cpu: Text = .{},
    /// Logical processors.
    cores: u32 = 0,
    /// The GPU adapter the host renders on (`NVIDIA GeForce RTX 4080`); empty
    /// when the host did not say (no GPU, or a host with no device).
    gpu: Text = .{},
    /// Its driver and backend as wgpu describes them; empty when unknown.
    driver: Text = .{},

    /// The text of `field` (`cores` has none: compare it with `==`).
    pub fn text(self: *const Identity, field: Field) ?*const Text {
        return switch (field) {
            .engine => &self.engine,
            .build => &self.build,
            .os => &self.os,
            .cpu => &self.cpu,
            .gpu => &self.gpu,
            .driver => &self.driver,
            .cores => null,
        };
    }

    /// Record the GPU the host renders on.
    pub fn setGpu(self: *Identity, name: []const u8, driver: []const u8) void {
        self.gpu.set(name);
        self.driver.set(driver);
    }

    /// Whether `field` differs between the two.
    pub fn differs(self: *const Identity, other: *const Identity, field: Field) bool {
        if (field == .cores) return self.cores != other.cores;
        return !self.text(field).?.eql(other.text(field).?);
    }

    /// Every field that differs.
    pub fn differences(self: *const Identity, other: *const Identity) std.EnumSet(Field) {
        var result: std.EnumSet(Field) = .empty;
        inline for (@typeInfo(Field).@"enum".field_names) |field_name| {
            const field = @field(Field, field_name);
            if (self.differs(other, field)) result.insert(field);
        }
        return result;
    }
};

/// **This process's identity**: the engine, the build mode it was compiled
/// in, the OS, the CPU and its core count. The GPU is left empty — the host
/// fills it (`Identity.setGpu`) from the adapter it opened.
pub fn detect() Identity {
    var identity = Identity{};
    identity.engine.set(version.engine);
    identity.build.set(buildName(builtin.mode));
    var os_buffer: [text_capacity]u8 = undefined;
    identity.os.set(osName(&os_buffer));
    var cpu_buffer: [64]u8 = undefined;
    identity.cpu.set(cpuName(&cpu_buffer));
    identity.cores = coreCount();
    return identity;
}

/// The build mode as `zig build -Doptimize=` spells it.
pub fn buildName(mode: @TypeOf(builtin.mode)) []const u8 {
    return switch (mode) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

/// The OS and its version, written into `buffer`.
fn osName(buffer: []u8) []const u8 {
    switch (builtin.os.tag) {
        .windows => {
            var info: std.os.windows.RTL_OSVERSIONINFOW = undefined;
            info.dwOSVersionInfoSize = @sizeOf(@TypeOf(info));
            if (std.os.windows.ntdll.RtlGetVersion(&info) != .SUCCESS) return "Windows";
            return std.fmt.bufPrint(buffer, "Windows {d}.{d}.{d}", .{ info.dwMajorVersion, info.dwMinorVersion, info.dwBuildNumber }) catch "Windows";
        },
        .linux, .macos, .freebsd, .netbsd, .openbsd => {
            const names = std.posix.uname();
            const system = std.mem.sliceTo(&names.sysname, 0);
            const release = std.mem.sliceTo(&names.release, 0);
            return std.fmt.bufPrint(buffer, "{s} {s}", .{ system, release }) catch system;
        },
        else => return @tagName(builtin.os.tag),
    }
}

/// The CPU's brand string: `cpuid` leaves 0x80000002–4 on x86 (the same bytes
/// Windows' "Processor" line and Linux's `model name` show), the compiled
/// model's name anywhere else.
fn cpuName(buffer: *[64]u8) []const u8 {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => {
            if (cpuid(0x8000_0000).eax < 0x8000_0004) return builtin.cpu.model.name;
            var offset: usize = 0;
            for ([_]u32{ 0x8000_0002, 0x8000_0003, 0x8000_0004 }) |leaf| {
                const registers = cpuid(leaf);
                for ([_]u32{ registers.eax, registers.ebx, registers.ecx, registers.edx }) |register| {
                    std.mem.writeInt(u32, buffer[offset..][0..4], register, .little);
                    offset += 4;
                }
            }
            const name = std.mem.sliceTo(buffer[0..offset], 0);
            return if (std.mem.trim(u8, name, " ").len == 0) builtin.cpu.model.name else name;
        },
        else => return builtin.cpu.model.name,
    }
}

const Registers = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32) Registers {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (@as(u32, 0)),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

/// Logical processors, or 1 where the target has no threads to count.
fn coreCount() u32 {
    if (builtin.single_threaded) return 1;
    switch (builtin.os.tag) {
        .windows, .linux, .macos, .freebsd, .netbsd, .openbsd => {
            const count = std.Thread.getCpuCount() catch return 0;
            return std.math.cast(u32, count) orelse std.math.maxInt(u32);
        },
        else => return 1,
    }
}

test {
    _ = @import("machine_tests.zig");
}
