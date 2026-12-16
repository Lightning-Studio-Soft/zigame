//! The audio chooser's table (`host_mode.zig`, docs/AUDIO.md → "Devices"):
//! a window plays sound, everything headless stays silent, `ZIGAME_AUDIO`
//! overrides both ways, and a test build never gets the platform's device.
const std = @import("std");
const host_mode = @import("host_mode.zig");
const Mode = @import("engine.zig").Mode;

const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

test "a window host opens the platform device and a headless host opens nothing" {
    try expectEqual(Mode.device, host_mode.chooseIn(.program, .window, null));
    try expectEqual(Mode.no_device, host_mode.chooseIn(.program, .headless, null));
    // An empty variable is the same as none set: the host decides.
    try expectEqual(Mode.device, host_mode.chooseIn(.program, .window, ""));
    try expectEqual(Mode.no_device, host_mode.chooseIn(.program, .headless, ""));
}

test "ZIGAME_AUDIO overrides the host in both directions" {
    for ([_]host_mode.Host{ .window, .headless }) |host| {
        try expectEqual(Mode.device, host_mode.chooseIn(.program, host, "device"));
        try expectEqual(Mode.null_backend, host_mode.chooseIn(.program, host, "null"));
        // `none` and `off` mute a run, even a game window.
        try expectEqual(Mode.no_device, host_mode.chooseIn(.program, host, "none"));
        try expectEqual(Mode.no_device, host_mode.chooseIn(.program, host, "off"));
    }
}

test "an unknown ZIGAME_AUDIO is ignored: the host decides, and it is flagged" {
    try expectEqual(Mode.device, host_mode.chooseIn(.program, .window, "loud"));
    try expectEqual(Mode.no_device, host_mode.chooseIn(.program, .headless, "loud"));
    // Case matters, like every other value the engine reads.
    try expectEqual(Mode.device, host_mode.chooseIn(.program, .window, "NONE"));
    try expect(host_mode.isUnknown("loud"));
    try expect(host_mode.isUnknown("NONE"));
    try expect(!host_mode.isUnknown(null));
    try expect(!host_mode.isUnknown(""));
    try expect(!host_mode.isUnknown("off"));
    try expectEqual(@as(?host_mode.Override, .none), host_mode.parseOverride("off"));
    try expectEqual(@as(?host_mode.Override, null), host_mode.parseOverride("loud"));
}

test "a test build never opens a device, whatever the host or the variable says" {
    for ([_]host_mode.Host{ .window, .headless }) |host| {
        for ([_]?[]const u8{ null, "", "device", "null", "none", "off", "loud" }) |env| {
            try expectEqual(Mode.no_device, host_mode.chooseIn(.test_build, host, env));
        }
    }
    // …and THIS binary is one, so the chooser every host calls says the same.
    try expectEqual(host_mode.Build.test_build, host_mode.this_build);
    try expectEqual(Mode.no_device, host_mode.choose(.window, "device"));
}

test "a mode passed directly: a test build lowers the device, keeps the null backend" {
    try expectEqual(Mode.no_device, host_mode.permittedIn(.test_build, .device));
    // The null backend opens no hardware, so a test that names it gets it.
    try expectEqual(Mode.null_backend, host_mode.permittedIn(.test_build, .null_backend));
    try expectEqual(Mode.no_device, host_mode.permittedIn(.test_build, .no_device));
    for ([_]Mode{ .device, .null_backend, .no_device }) |mode| {
        try expectEqual(mode, host_mode.permittedIn(.program, mode));
    }
    try expectEqual(Mode.no_device, host_mode.permitted(.device));
}

/// An engine stand-in: records which modes were tried and refuses the ones it
/// is told to, exactly as `AudioEngine.create` refuses a device that is not
/// there (`AudioInitFailed`).
const FakeStarter = struct {
    refuse: []const Mode,
    failure: host_mode.StartError = error.AudioInitFailed,
    tried: *std.ArrayList(Mode),
    engine: *FakeEngine,

    const FakeEngine = struct { mode: Mode = .no_device };

    pub fn start(self: FakeStarter, mode: Mode) host_mode.StartError!*FakeEngine {
        self.tried.append(std.testing.allocator, mode) catch return error.OutOfMemory;
        for (self.refuse) |refused| {
            if (refused == mode) return self.failure;
        }
        self.engine.mode = mode;
        return self.engine;
    }
};

test "a device that will not open leaves the session silent, never without a mixer" {
    var tried: std.ArrayList(Mode) = .empty;
    defer tried.deinit(std.testing.allocator);
    var engine: FakeStarter.FakeEngine = .{};
    const starter = FakeStarter{ .refuse = &.{.device}, .tried = &tried, .engine = &engine };

    const started = try host_mode.startOrSilent(FakeStarter.FakeEngine, .device, starter);
    try expectEqual(Mode.no_device, started.mode);
    try std.testing.expectEqualSlices(Mode, &.{ .device, .no_device }, tried.items);

    // The null backend's thread is a device too: the same fallback.
    tried.clearRetainingCapacity();
    const null_started = try host_mode.startOrSilent(FakeStarter.FakeEngine, .null_backend, FakeStarter{ .refuse = &.{.null_backend}, .tried = &tried, .engine = &engine });
    try expectEqual(Mode.no_device, null_started.mode);
}

test "a device that opens is kept, and a mixer that cannot start at all is the caller's error" {
    var tried: std.ArrayList(Mode) = .empty;
    defer tried.deinit(std.testing.allocator);
    var engine: FakeStarter.FakeEngine = .{};

    const started = try host_mode.startOrSilent(FakeStarter.FakeEngine, .device, FakeStarter{ .refuse = &.{}, .tried = &tried, .engine = &engine });
    try expectEqual(Mode.device, started.mode);
    try std.testing.expectEqualSlices(Mode, &.{.device}, tried.items);

    // `no_device` has nothing quieter to fall back to: its failure is returned.
    tried.clearRetainingCapacity();
    try std.testing.expectError(error.AudioInitFailed, host_mode.startOrSilent(FakeStarter.FakeEngine, .no_device, FakeStarter{ .refuse = &.{.no_device}, .tried = &tried, .engine = &engine }));
    try std.testing.expectEqualSlices(Mode, &.{.no_device}, tried.items);

    // A broken miniaudio build (the layout check) is not "no sound card": no retry.
    tried.clearRetainingCapacity();
    try std.testing.expectError(error.LayoutMismatch, host_mode.startOrSilent(FakeStarter.FakeEngine, .device, FakeStarter{ .refuse = &.{ .device, .no_device }, .failure = error.LayoutMismatch, .tried = &tried, .engine = &engine }));
    try std.testing.expectEqualSlices(Mode, &.{.device}, tried.items);
}

test "a device that only reached miniaudio's null backend did not open" {
    // miniaudio's device mode tries every backend the platform has and ends
    // on `null`: a Linux container with no sound card logged "audio: device,
    // 48000 Hz, 2 ch, backend Null" (2026-09-25). That is not a sound device.
    try expect(!host_mode.opened(.device, "Null"));
    try expect(host_mode.opened(.device, "WASAPI"));
    try expect(host_mode.opened(.device, "PulseAudio"));
    try expect(host_mode.opened(.device, "Core Audio"));
    // Asking for the null backend by name and getting it is what was asked.
    try expect(host_mode.opened(.null_backend, "Null"));
    try expect(host_mode.opened(.no_device, "<none>"));
}

test "a device that came up only on the null backend leaves the session silent too" {
    var tried: std.ArrayList(Mode) = .empty;
    defer tried.deinit(std.testing.allocator);
    var engine: FakeStarter.FakeEngine = .{};
    const started = try host_mode.startOrSilent(FakeStarter.FakeEngine, .device, FakeStarter{
        .refuse = &.{.device},
        .failure = error.NoDevice,
        .tried = &tried,
        .engine = &engine,
    });
    try expectEqual(Mode.no_device, started.mode);
    try std.testing.expectEqualSlices(Mode, &.{ .device, .no_device }, tried.items);
}
