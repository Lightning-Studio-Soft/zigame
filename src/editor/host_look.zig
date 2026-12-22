//! **Which system the editor looks like**:
//! what it draws differently on Windows, Linux and macOS because the
//! systems differ. On a Mac the primary modifier is written Cmd and the OS
//! draws the window's edge; on Windows an example path starts with a drive.
//!
//! The editor always looks like the system it runs on. A test build looks like
//! Linux on every machine, so one recorded picture (docs/TESTING.md →
//! "Pictures") stands for all of them, and a test that is about another
//! system's look sets `system` and puts it back. Only the LOOK goes through
//! here: which key is the primary modifier is the keyboard's
//! (`shortcuts.primary_is_command`) and never changes.
const std = @import("std");
const builtin = @import("builtin");

pub const System = enum { windows, linux, macos };

/// The system this build runs on. Anything that is neither Windows nor a Mac
/// looks like Linux.
pub const native: System = if (builtin.os.tag == .windows) .windows else if (builtin.os.tag.isDarwin()) .macos else .linux;

/// The system every test draws for.
pub const pictured: System = .linux;

/// The system the editor is drawn for.
pub var system: System = if (builtin.is_test) pictured else native;

/// Whether the OS draws the window's edge, corners and shadow itself.
pub fn framedByOs() bool {
    return system == .macos;
}

/// The primary modifier's name in a label: `Cmd` or `Ctrl`.
pub fn primary() []const u8 {
    return text("{primary}");
}

/// `template` with each `{primary}` written as this system's modifier.
pub fn text(comptime template: []const u8) []const u8 {
    return if (system == .macos) comptime swap(template, "Cmd") else comptime swap(template, "Ctrl");
}

/// An example of a project's folder, as this system writes a path.
pub fn examplePath() []const u8 {
    return if (system == .windows) "C:\\games\\MyGame" else "~/games/MyGame";
}

fn swap(comptime template: []const u8, comptime name: []const u8) []const u8 {
    comptime {
        // Room for a paragraph: the search alone fills a table of 256.
        @setEvalBranchQuota(20_000);
        var out: []const u8 = "";
        var rest = template;
        while (std.mem.indexOf(u8, rest, "{primary}")) |at| {
            out = out ++ rest[0..at] ++ name;
            rest = rest[at + "{primary}".len ..];
        }
        return out ++ rest;
    }
}

test {
    _ = @import("host_look_tests.zig");
}
