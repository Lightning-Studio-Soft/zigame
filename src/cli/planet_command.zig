//! **`zigame planet <dir> dig|fill|smooth <id>`**: the command-line door of
//! `edit_planet` (docs/PROCGEN.md → "Edits"). Core tier on purpose, like
//! `lua_command.zig`: `game_commands.zig` opens the session and hands its `api.Ops`
//! here, so what a person or a build script is told is tested in the fast
//! `zig build test`.
//!
//! The process ends with the edit, so one that was not saved is lost: it says why and
//! exits 1.
const std = @import("std");
const api = @import("../ops/api.zig");

const Writer = std.Io.Writer;

/// Edited and saved.
pub const exit_ok: u8 = 0;
/// Not saved; the reason is printed.
pub const exit_failure: u8 = 1;

/// Make the edit and say what it did. An error is the op's own refusal, or a terminal
/// that is gone.
pub fn edit(ops: api.Ops, request: api.EditPlanetRequest, json: bool, out: *Writer) (api.Error || Writer.Error)!u8 {
    const result = try ops.editPlanet(request);
    const at = request.center;
    if (json) {
        try out.print("{{\"chunks\":{d},\"ms\":{d:.2},\"edits\":{d},\"saved\":{},\"edits_path\":{f}", .{ result.chunks, result.ms, result.edits, result.saved, std.json.fmt(result.getEditsPath(), .{}) });
        if (!result.saved) try out.print(",\"problem\":{f}", .{std.json.fmt(result.getProblem(), .{})});
        try out.writeAll("}\n");
    } else if (result.saved) {
        try out.print("{s} at ({d:.1}, {d:.1}, {d:.1}) r {d:.2} on {d}: {d} chunk(s) remeshed in {d:.1} ms; {d} edit(s) in {s} (saved)\n", .{
            @tagName(request.op), at[0],                 at[1],         at[2],
            request.radius,       request.entity,        result.chunks, result.ms,
            result.edits,         result.getEditsPath(),
        });
    } else {
        try out.print("zigame: the {s} at ({d:.1}, {d:.1}, {d:.1}) on {d} was not saved: {s}\n", .{ @tagName(request.op), at[0], at[1], at[2], request.entity, result.getProblem() });
    }
    return if (result.saved) exit_ok else exit_failure;
}

test {
    _ = @import("planet_command_tests.zig");
}
