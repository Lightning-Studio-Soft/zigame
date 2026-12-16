//! **A project the person has not trusted** (docs/PRIVACY.md → "Trusting a
//! project"). The editor opens every folder with `OpenOptions.trusted =
//! false` and asks its trust card before anything of the project's own code
//! runs; while the Session is untrusted —
//!
//! - its Zig code (`src/`) is neither built nor loaded, and neither is a
//!   prebuilt `.native/` library: `openWith` opens the native tier `.off`,
//!   and `build_native` answers `untrusted_native_sentence` instead of
//!   building (`native_ops.opBuildNative`);
//! - its project tools (`tools/*.lua`) are neither listed nor run, and
//!   the files are never even read (`project_tool_ops`): `list_project_tools`
//!   answers one problem, `untrusted_tools_sentence`, and a call refuses with
//!   it.
//!
//! Scripts and play tests still run: they are in the Lua sandbox (no files,
//! no processes, no network) whatever the trust. Every other host — `zigame
//! run`, `check`, `mcp`, `native`, `tool` — is a person's own command in a
//! folder they named and opens trusted, which is `OpenOptions`' default.
//!
//! `trust` is the card's **Trust this project**: the Session becomes trusted
//! and does THEN what opening it would have done — builds and loads the
//! native code — and opens the start scene when it could not open without it.
const std = @import("std");
const native_ops = @import("native_ops.zig");
const Session = @import("ops.zig").Session;

const log = @import("../util/log.zig").scoped(.ops);

/// What `build_native` answers in an untrusted Session: the reason, and the
/// one way out, which is the person's.
pub const untrusted_native_sentence = "This project is not trusted on this machine, so its Zig code (src/) is never built or loaded. Only the person can trust it: \"Trust this project\" on the card the chat shows when the project opens.";

/// What `list_project_tools` and `call_project_tool` answer in an untrusted
/// Session.
pub const untrusted_tools_sentence = "This project is not trusted on this machine, so its project tools (tools/*.lua) are neither listed nor run. Only the person can trust it: \"Trust this project\" on the card the chat shows when the project opens.";

/// The folder the refusal names as the problem's file.
pub const tools_folder = "tools/";

/// **Trust this project**: from now on the Session runs the project's own
/// code, starting with what opening it would have done.
pub fn trust(session: *Session) void {
    if (session.trusted) return;
    session.trusted = true;
    log.info("{s}: trusted; its native code and project tools run from now on", .{session.project.root});
    const had_scene = session.scene_path != null;
    if (session.native == null) {
        session.native = native_ops.open(session, .build, null);
    } else {
        // A `src/root.zig` that appeared while untrusted left a `Native` that
        // has built nothing (`native_ops.onSourceChanged`).
        const built = native_ops.opBuildNative(session, session.allocator, .{}) catch |err| {
            log.warn("native code not built on trust: {s}", .{@errorName(err)});
            return;
        };
        native_ops.freeResult(session.allocator, built);
    }
    // The start scene could not open without the components it names; now
    // that they are registered it can. A scene that DID open is left alone:
    // the person may have changed it while the card waited.
    const native = session.native orelse return;
    if (had_scene or native.components().len == 0) return;
    session.loadDefaultScene() catch |err| {
        log.warn("start scene not opened after trusting: {s}", .{@errorName(err)});
    };
}

test {
    _ = @import("trust_ops_tests.zig");
}
