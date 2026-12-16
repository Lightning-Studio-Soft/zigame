//! Which machine a perf number came from (`machine.zig`).
const std = @import("std");
const builtin = @import("builtin");
const machine = @import("machine.zig");
const version = @import("../version.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "this process knows its engine, its build mode, its OS, its CPU and its cores" {
    const identity = machine.detect();
    try expectEqualStrings(version.engine, identity.engine.slice());
    try expectEqualStrings(machine.buildName(builtin.mode), identity.build.slice());
    try expect(identity.os.len > 0);
    try expect(identity.cpu.len > 0);
    try expect(identity.cores >= 1);
    // The GPU is the host's to say; detection never guesses one.
    try expectEqual(@as(usize, 0), identity.gpu.slice().len);
    try expectEqual(@as(usize, 0), identity.driver.slice().len);
    if (builtin.os.tag == .windows) try expect(std.mem.startsWith(u8, identity.os.slice(), "Windows "));
}

test "the CPU is its brand string on x86, not the compiler's model name" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const identity = machine.detect();
    // A brand string names a vendor; `builtin.cpu.model.name` is a
    // micro-architecture ("raptorlake") and would make two different CPUs of
    // one generation look like the same machine.
    const cpu = identity.cpu.slice();
    const branded = std.mem.indexOf(u8, cpu, "Intel") != null or std.mem.indexOf(u8, cpu, "AMD") != null or
        std.mem.indexOf(u8, cpu, "Virtual") != null or std.mem.indexOf(u8, cpu, "QEMU") != null;
    try expect(branded or !std.mem.eql(u8, cpu, builtin.cpu.model.name));
}

test "every build mode has the name -Doptimize spells" {
    try expectEqualStrings("Debug", machine.buildName(.debug));
    try expectEqualStrings("ReleaseSafe", machine.buildName(.safe));
    try expectEqualStrings("ReleaseFast", machine.buildName(.fast));
    try expectEqualStrings("ReleaseSmall", machine.buildName(.small));
}

test "a text is trimmed, stops at a NUL and is cut on a character boundary" {
    try expectEqualStrings("RTX 4080", machine.Text.init("  RTX 4080\r\n").slice());
    try expectEqualStrings("Intel", machine.Text.init("Intel\x00garbage").slice());
    const Tiny = machine.FixedText(4);
    // "aé" is 3 bytes; "aéé" is 5 and must not end in half an é.
    try expectEqualStrings("a\xc3\xa9", Tiny.init("a\xc3\xa9\xc3\xa9").slice());
    try expectEqualStrings("abcd", Tiny.init("abcdef").slice());
}

test "differences name exactly the fields that differ, cores included" {
    var here = machine.detect();
    here.setGpu("NVIDIA GeForce RTX 4080", "Vulkan 581.57");
    var there = here;
    try expectEqual(@as(usize, 0), here.differences(&there).count());

    // A name no machine has: CI's Linux runner IS an "AMD EPYC 7763 64-Core
    // Processor", the name this test used until its first run there.
    there.cpu.set("zigame test CPU, not a real one");
    there.cores = here.cores + 2;
    there.driver.set("Vulkan 582.10");
    const found = here.differences(&there);
    try expectEqual(@as(usize, 3), found.count());
    try expect(found.contains(.cpu));
    try expect(found.contains(.cores));
    try expect(found.contains(.driver));
    try expect(!found.contains(.gpu));
    // Two unknown GPUs are the same GPU; a known one is not an unknown one.
    var unknown = here;
    unknown.setGpu("", "");
    var also_unknown = unknown;
    try expect(!unknown.differs(&also_unknown, .gpu));
    try expect(unknown.differs(&here, .gpu));
}
