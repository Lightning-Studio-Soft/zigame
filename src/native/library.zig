//! Load, look into and unload a shared library: the one
//! OS-specific corner of the native tier. `std.DynLib` covers the POSIX
//! targets; this Zig pin dropped its Windows branch, so Windows declares the
//! three kernel32 calls itself (the pattern `package/windows_resources.zig`
//! uses). The browser has no libraries at all (`supported` is false there).
const std = @import("std");
const builtin = @import("builtin");

/// Whether this target can load a library at run time.
pub const supported = switch (builtin.os.tag) {
    .windows, .linux, .macos, .freebsd, .netbsd, .openbsd => true,
    else => false,
};

/// The file name a library is written under on `os`: what `zig build-lib
/// -dynamic` is told to emit, and what a bundle carries.
pub fn fileName(os: std.Target.Os.Tag) []const u8 {
    return switch (os) {
        .windows => "zigame-native.dll",
        .macos => "libzigame-native.dylib",
        else => "libzigame-native.so",
    };
}

/// This machine's `fileName`.
pub const host_file_name = fileName(builtin.os.tag);

/// The kernel32 calls Windows needs (public for `library_tests.zig`).
pub const windows = struct {
    pub const Handle = *opaque {};
    pub extern "kernel32" fn LoadLibraryW(path: [*:0]const u16) callconv(.winapi) ?Handle;
    pub extern "kernel32" fn GetProcAddress(module: Handle, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn FreeLibrary(module: Handle) callconv(.winapi) i32;
    pub extern "kernel32" fn GetThreadErrorMode() callconv(.winapi) u32;
    pub extern "kernel32" fn SetThreadErrorMode(new_mode: u32, old_mode: ?*u32) callconv(.winapi) i32;
    /// The loader's hard-error box ("Bad Image", a missing DLL) is reported to
    /// the caller as a failed load instead.
    pub const sem_fail_critical_errors: u32 = 0x0001;
    /// No "cannot find the file" box either.
    pub const sem_no_open_file_error_box: u32 = 0x8000;
};

const Inner = if (builtin.os.tag == .windows) windows.Handle else if (supported) std.DynLib else void;

pub const OpenError = error{
    /// The OS would not load it (missing, not a library, the wrong
    /// architecture, a dependency missing).
    LoadFailed,
    /// This target cannot load libraries (the browser).
    Unsupported,
    NameTooLong,
};

/// One loaded library. Unload with `close`; nothing it handed out may be used
/// afterwards (its code and data are gone).
pub const Library = struct {
    inner: Inner,

    /// Load the library at `path` (absolute, or relative to the working
    /// directory). Trusts the file: loading runs its initialisers.
    pub fn open(path: []const u8) OpenError!Library {
        if (comptime !supported) return error.Unsupported;
        if (comptime builtin.os.tag == .windows) {
            return openWith(path, windows.LoadLibraryW);
        } else {
            return .{ .inner = std.DynLib.open(path) catch return error.LoadFailed };
        }
    }

    /// Windows: load through `load` with this thread's system error boxes off
    /// for the call, so a file that is not a library for this machine comes
    /// back as `LoadFailed` instead of a "Bad Image" message box that blocks
    /// the process until someone clicks it; the thread's mode is put back.
    /// `open` passes `LoadLibraryW`; a test passes a stand-in.
    pub fn openWith(path: []const u8, load: *const fn ([*:0]const u16) callconv(.winapi) ?windows.Handle) OpenError!Library {
        if (comptime builtin.os.tag != .windows) return error.Unsupported;
        // Windows' own longest path, in UTF-16 units.
        var wide: [32767:0]u16 = undefined;
        const len = std.unicode.wtf8ToWtf16Le(&wide, path) catch return error.NameTooLong;
        if (len >= wide.len) return error.NameTooLong;
        wide[len] = 0;
        var previous: u32 = 0;
        const quiet = windows.SetThreadErrorMode(windows.GetThreadErrorMode() | windows.sem_fail_critical_errors | windows.sem_no_open_file_error_box, &previous) != 0;
        defer if (quiet) {
            _ = windows.SetThreadErrorMode(previous, null);
        };
        const handle = load(wide[0..len :0]) orelse return error.LoadFailed;
        return .{ .inner = handle };
    }

    /// The exported symbol `name` as a `T` (a function pointer), or null.
    pub fn lookup(self: *Library, comptime T: type, name: [:0]const u8) ?T {
        if (comptime !supported) return null;
        if (comptime builtin.os.tag == .windows) {
            const address = windows.GetProcAddress(self.inner, name.ptr) orelse return null;
            return @ptrCast(@alignCast(address));
        } else {
            return self.inner.lookup(T, name);
        }
    }

    /// Unload it.
    pub fn close(self: *Library) void {
        if (comptime !supported) return;
        if (comptime builtin.os.tag == .windows) {
            _ = windows.FreeLibrary(self.inner);
        } else {
            self.inner.close();
        }
        self.* = undefined;
    }
};

test {
    _ = @import("library_tests.zig");
}
