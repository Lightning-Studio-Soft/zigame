//! **Mesa's compiler for Radeons leaves out a wait** that an RDNA 3 card needs, and the tests ask
//! for it here (docs/TESTING.md -> "Pictures"). Without it such a card, with work from other
//! programs between its frames, now and then draws one in which a few pixels at the edge of a
//! shadow are another shade, and the next is right again: about one frame in a hundred with Mesa
//! 26.2.4 and 26.3.2, and none in thousands with it. A test that holds two pictures to each other
//! to the byte was red by chance. Only for tests: a game, a measurement and a picture somebody asks
//! for have the driver as it is.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("../util/log.zig").scoped(.gpu);

const name = "ACO_DEBUG";
const wanted = "force-waitdeps";

/// Before a device is made, whoever makes it: Mesa reads this then, and no other driver does.
/// What somebody set already stays.
pub fn ask() void {
    if (comptime !builtin.is_test or builtin.os.tag != .linux or !builtin.link_libc) return;
    setUnlessSet(name, wanted);
    const value = std.mem.span(std.c.getenv(name) orelse return);
    if (std.mem.find(u8, value, wanted) == null and !said) {
        said = true;
        log.warn("{s} is {s} already: on an RDNA 3 card a test of exact pictures may fail by chance", .{ name, value });
    }
}

var said = false;

/// Set a variable of this process, for a library in it, unless whoever started it has.
pub fn setUnlessSet(variable: [*:0]const u8, value: [*:0]const u8) void {
    if (setenv(variable, value, 0) != 0) log.warn("{s} could not be set", .{variable});
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
