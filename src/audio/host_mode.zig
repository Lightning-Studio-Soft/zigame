//! **Which audio mode a host opens** (docs/AUDIO.md → "Devices"): the one
//! decision between "a game you play makes sound" and "no test ever touches
//! sound hardware".
//!
//! A host says what KIND of host it is and this file answers with a `Mode`:
//!
//! | host | `ZIGAME_AUDIO` unset | `device` | `null` | `none` / `off` |
//! | --- | --- | --- | --- | --- |
//! | `window` (a game window, a packaged game, the editor, `zigame sound`) | `device` | `device` | `null_backend` | `no_device` |
//! | `headless` (everything else) | `no_device` | `device` | `null_backend` | `no_device` |
//! | **any host, in a test build** | `no_device` | `no_device` | `no_device` | `no_device` |
//!
//! Pure over its inputs — the host, the variable's text and whether this is a
//! test build — so the whole table is tested without a sound card; the two
//! impure pieces are `environment()` (reads the variable) and `startOrSilent`'s
//! caller (opens the device). A device that will not open (no sound card —
//! miniaudio then lands on its `null` backend, `opened` — or every backend
//! refusing) is not a failed start: `startOrSilent` logs one line and the
//! session carries on with the silent `no_device` engine.
const std = @import("std");
const builtin = @import("builtin");
const Mode = @import("engine.zig").Mode;
const log = @import("../util/log.zig").scoped(.audio);

/// What kind of host is opening a session, as far as sound is concerned.
pub const Host = enum {
    /// A person is in front of it: `zigame run`'s window, a packaged game
    /// (the same host), the editor, and `zigame sound` (whose only job is to
    /// be heard). Opens the platform's device.
    window,
    /// Nobody is listening: `run --headless`, `run --replay`, `test`, `bench`,
    /// `screenshot`, `mcp`, `check`, `replay`, the browser module and every
    /// other caller of plain `Session.open`. Opens nothing.
    headless,
};

/// The environment variable that overrides the host's choice, in either
/// direction.
pub const env_name = "ZIGAME_AUDIO";

/// What `ZIGAME_AUDIO` can ask for.
pub const Override = enum {
    /// `device`: the platform's device, even in a headless host.
    device,
    /// `null`: miniaudio's `null` backend — an audio thread, no hardware.
    null_backend,
    /// `none` or `off`: silence, even in a window.
    none,
};

/// Whether the decision is being made in a test build. A parameter rather
/// than a read of `builtin.is_test` so the table's non-test half can be
/// tested at all.
pub const Build = enum {
    /// A real program: the table applies.
    program,
    /// A test binary: never a device, whatever anyone asks.
    test_build,
};

/// This binary's build.
pub const this_build: Build = if (builtin.is_test) .test_build else .program;

/// `ZIGAME_AUDIO`'s value, read as an override. Null when it is unset, empty,
/// or a word it does not know (`isUnknown` says which, for the warning).
pub fn parseOverride(value: ?[]const u8) ?Override {
    const text = value orelse return null;
    if (std.mem.eql(u8, text, "device")) return .device;
    if (std.mem.eql(u8, text, "null")) return .null_backend;
    if (std.mem.eql(u8, text, "none") or std.mem.eql(u8, text, "off")) return .none;
    return null;
}

/// True when `ZIGAME_AUDIO` is set to something `parseOverride` does not
/// know — worth one warning, since it is then ignored.
pub fn isUnknown(value: ?[]const u8) bool {
    const text = value orelse return false;
    return text.len != 0 and parseOverride(text) == null;
}

/// **The table**, for an explicit build. `choose` is this with the binary's
/// own build.
pub fn chooseIn(build: Build, host: Host, env: ?[]const u8) Mode {
    if (build == .test_build) return .no_device;
    if (parseOverride(env)) |requested| return switch (requested) {
        .device => .device,
        .null_backend => .null_backend,
        .none => .no_device,
    };
    return switch (host) {
        .window => .device,
        .headless => .no_device,
    };
}

/// The mode `host` opens in this binary, given `ZIGAME_AUDIO`'s text
/// (`environment()`, or null).
pub fn choose(host: Host, env: ?[]const u8) Mode {
    return chooseIn(this_build, host, env);
}

/// The floor a test build puts under a mode a caller passes DIRECTLY: never
/// the platform's device. `null_backend` opens no hardware, so a test that
/// asks for it by name gets it.
pub fn permittedIn(build: Build, mode: Mode) Mode {
    if (build == .test_build and mode == .device) return .no_device;
    return mode;
}

/// `permittedIn` for this binary.
pub fn permitted(mode: Mode) Mode {
    return permittedIn(this_build, mode);
}

/// `ZIGAME_AUDIO` as this process sees it, or null when unset.
pub fn environment() ?[]const u8 {
    const value = std.c.getenv(env_name) orelse return null;
    return std.mem.span(value);
}

/// **Start the mixer, or carry on silent.** `starter.start(mode)` makes the
/// engine; when the mode asked for is a device (real or `null`) and it will
/// not open — miniaudio refused it (`AudioInitFailed`), or only its null
/// backend answered (`NoDevice`, see `opened`) — one warning says so and the
/// silent `no_device` engine is started instead: a game on a machine with no
/// sound card still plays. An error only when even that fails (miniaudio
/// itself would not start), which the caller logs as it always has.
///
/// `starter` is any value with `fn start(self, Mode) StartError!*Engine`; the
/// Session hands it one over `AudioEngine.create` (which checks `opened`), a
/// test one that refuses the device.
pub fn startOrSilent(comptime Engine: type, requested: Mode, starter: anytype) StartError!*Engine {
    return starter.start(requested) catch |err| {
        if (requested == .no_device) return err;
        switch (err) {
            error.AudioInitFailed, error.NoDevice => {},
            else => return err,
        }
        log.warn("audio: the {s} did not open ({s}); this session is silent", .{ describe(requested), reason(err) });
        return starter.start(.no_device);
    };
}

fn reason(err: StartError) []const u8 {
    return switch (err) {
        error.NoDevice => "no sound device answered, only miniaudio's null backend",
        else => "miniaudio could not start it",
    };
}

/// What starting an engine can fail with: `AudioEngine.InitError`'s set, and
/// `NoDevice` — the device mode came up, but only on miniaudio's `null`
/// backend (`opened`).
pub const StartError = error{ OutOfMemory, AudioInitFailed, LayoutMismatch, NoDevice };

/// Whether an engine started in `requested` reached what was asked for, by
/// the backend it reports (`AudioEngine.backendName`). miniaudio's device
/// mode tries every backend the platform has and ENDS on its `null` one, so a
/// machine with no sound card "opens a device" that is an audio thread with
/// nowhere to send the mix (measured: a Linux container logs `audio: device,
/// 48000 Hz, 2 ch, backend Null`). That is a device that did not open.
pub fn opened(requested: Mode, backend: []const u8) bool {
    return !(requested == .device and std.mem.eql(u8, backend, "Null"));
}

fn describe(mode: Mode) []const u8 {
    return switch (mode) {
        .device => "sound device",
        .null_backend => "null audio backend",
        .no_device => "no-device mixer",
    };
}

test {
    _ = @import("host_mode_tests.zig");
}
