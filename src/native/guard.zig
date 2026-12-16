//! The Zig side of `guard.c` (the rule (6)): run one native system so a
//! panic inside it comes back here as `false` instead of ending the process.
//!
//! The browser build has no library to load and no guard compiled (`build.zig`
//! leaves `guard.c` out of every wasm module), so there `call` is a plain call
//! and a panic traps the way any wasm panic does.
const builtin = @import("builtin");
const sdk = @import("sdk.zig");

/// Whether this build carries `guard.c`.
pub const available = !builtin.cpu.arch.isWasm();

/// A system's entry, as the library exports it.
pub const System = *const fn (context: *const sdk.RawContext) callconv(.c) void;

extern fn zigame_native_guarded_call(system: System, context: *const sdk.RawContext) c_int;
extern fn zigame_native_bail() void;

/// Run `system` with `context`; false when it bailed (a panic or a returned
/// error, reported through `Host.fail` before the jump).
pub fn call(system: System, context: *const sdk.RawContext) bool {
    if (comptime !available) {
        system(context);
        return true;
    }
    return zigame_native_guarded_call(system, context) == 0;
}

/// Cut the stack back to the innermost `call`. Returns only when there is none.
pub fn bail() void {
    if (comptime available) zigame_native_bail();
}
