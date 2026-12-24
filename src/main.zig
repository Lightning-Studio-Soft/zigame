//! The `zigame` binary: `zigame <command>` (see `cli/args.zig`), `zigame editor`
//! for the shell, `zigame mcp` to serve a project to a terminal agent. One
//! executable, thin over the ops layer (docs/ARCHITECTURE.md "Target layout").
const std = @import("std");
const zigame = @import("engine.zig");
const console_log = @import("package/console_log.zig");
const web = @import("package/web.zig");
const web_faces = @import("web/faces.zig");
const fbx = @import("assets/fbx.zig");
const model_convert = @import("assets/model_convert.zig");
const crash_report = @import("util/crash_report.zig");
const fatal_signal = @import("util/fatal_signal.zig");
const open_file_limit = @import("util/open_file_limit.zig");

/// Route `std.log` through the ring buffer the `logs` op and the log drawer
/// read, as well as stderr — where a runtime level decides what is worth
/// printing, so a packaged game stays quiet (`package/console_log.zig`).
pub const std_options: std.Options = .{ .logFn = console_log.logFn };

/// **Every panic goes past the opt-in crash report first** (docs/PRIVACY.md):
/// when the person turned reports on in the editor, one local file is written
/// (`util/crash_report.zig` — the message, the stack, the engine version and
/// the OS, the project's folder scrubbed out); then the default handler prints
/// and aborts exactly as before. Off — the default, and always outside the
/// editor — it is one atomic load.
pub const panic = std.debug.FullPanic(crashPanic);

fn crashPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = crash_report.onPanic(message, first_trace_address orelse @returnAddress(), null);
    std.debug.defaultPanic(message, first_trace_address);
}

/// The same for a segfault (an access violation on Windows), which the
/// standard library routes here in safe builds instead of through `panic`. In
/// a release build nothing does: `fatal_signal.install` in `main`.
pub const debug = struct {
    pub fn handleSegfault(address: ?usize, name: []const u8, context: ?std.debug.CpuContextPtr) noreturn {
        var buffer: [128]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{s} at address 0x{x}", .{ name, address orelse 0 }) catch name;
        _ = crash_report.onPanic(message, null, context);
        std.debug.defaultHandleSegfault(address, name, context);
    }
};

/// Whether this binary carries the Tracy profiler client (`zig build
/// -Dtracy=true`): what turns `util/trace.zig`'s zones on, for this executable
/// and nothing else (docs/TESTING.md).
pub const zigame_tracy = @import("trace_options").tracy;

/// Whether this is a released zigame (`zig build -Drelease=true`, which the
/// release workflow passes): one that starts the version a project names
/// (`package/engine_store_start.zig`).
pub const zigame_released = @import("release_options").released;

pub fn main(init: std.process.Init) u8 {
    // The first thing: where `zigame run`'s startup timeline starts.
    zigame.runtime.startup.process_started_ns = std.Io.Timestamp.now(init.io, .awake).nanoseconds;
    fatal_signal.install();
    open_file_limit.raise();
    // The faces a web build's page paints its screens with are the design system's, which
    // the core layer cannot reach: hand them over before any command runs (docs/WEB.md).
    web.setDefaultFonts(&web_faces.files);
    // FBX and OBJ become a .glb on import. Their reader is C the core layer, the browser and
    // zigame-server never link, so it is handed over too (docs/ASSETS.md -> "FBX and OBJ").
    model_convert.install(fbx.convert);
    // Opened from Finder, the Dock or a desktop file, zigame has launchd's PATH and no shell
    // profile: Homebrew's, nvm's and the home installers' folders join it, for the agent CLI
    // and every child (util/program_path.zig, docs/PACKAGING.md -> "The editor's downloads").
    zigame.util.program_path.widenForLaunch(init);
    return zigame.cli.run(init);
}
