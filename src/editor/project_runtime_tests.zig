//! The editor's half of "a game you play makes sound" (docs/AUDIO.md →
//! "Devices"): the session `ProjectRuntime.start` opens is a window host's.
//! Tested at the decision seam, not on a device — a test build never opens
//! one, whatever it is told (`src/ops/audio_host_tests.zig`).
const std = @import("std");
const project_runtime = @import("project_runtime.zig");
const audio = @import("../audio/audio.zig");

test "the editor opens its session as a window host, so the preview's game makes sound" {
    try std.testing.expectEqual(audio.host_mode.Host.window, project_runtime.session_options.audio_host);
    // No mode forced by name: `ZIGAME_AUDIO` still gets its say.
    try std.testing.expectEqual(@as(?audio.Mode, null), project_runtime.session_options.audio);
    // …which, in a real build with the variable unset, is the platform's device.
    try std.testing.expectEqual(audio.Mode.device, audio.host_mode.chooseIn(.program, project_runtime.session_options.audio_host, null));
}

test "the editor's preview loads assets in the background, so a big scene never freezes the window" {
    // docs/ASSETS.md -> "Loading in the background": the pane test harness and
    // every readback stay synchronous; the window the person sits at does not.
    try std.testing.expectEqual(@import("../assets/cache.zig").Loading.background, project_runtime.preview_asset_loading);
}

test "the editor opens its session untrusted, so nothing of the project's runs before the trust card" {
    // docs/PRIVACY.md -> "Trusting a project": `start` asks the card first and
    // trusts the Session only for a folder this person already trusted.
    try std.testing.expect(!project_runtime.session_options.trusted);
    // Every other host is a person's own command and opens trusted.
    try std.testing.expect((@import("../ops/ops.zig").Session.OpenOptions{}).trusted);
}
