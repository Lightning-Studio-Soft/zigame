//! Fuzz target: the launcher's PE header (`package/pe_subsystem.zig`) — the
//! patch `zigame build` makes to every Windows launcher it ships, over any
//! bytes. A pinned runtime is checked by hash before it gets here, but the
//! patch must still be safe on whatever a file says about its own offsets.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const pe_subsystem = @import("../../package/pe_subsystem.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// The PE subsystem patch (`package/pe_subsystem.zig`): what it does to a
/// launcher's first bytes, and that it never reads past them.
pub const target = Target{
    .name = "pe_header",
    .format = .binary,
    .run = runPeHeader,
    .max_input_bytes = pe_subsystem.max_header_bytes,
    .dictionary = &.{ "MZ", "PE\x00\x00", "\x0b\x01", "\x0b\x02", "\x03\x00", "\x02\x00", "\xf0\x00", "\xff\xff\xff\xff" },
};

/// The properties: a refusal changes no byte; an acceptance changes at most
/// the field's two bytes, leaves it saying GUI, and a second patch is a no-op.
fn runPeHeader(allocator: Allocator, input: []const u8) anyerror!void {
    const head = try allocator.dupe(u8, input[0..@min(input.len, pe_subsystem.max_header_bytes)]);
    defer allocator.free(head);
    const before = pe_subsystem.makeGui(head) catch |err| {
        if (!std.mem.eql(u8, head, input[0..head.len])) return common.oracle("a refused header was written to", head, input);
        return err;
    };
    const field = try pe_subsystem.locate(head);
    if (field.value != pe_subsystem.windows_gui) return common.oracle("a patched header does not say GUI", head, input);
    if (before != pe_subsystem.windows_console and before != pe_subsystem.windows_gui) return common.oracle("a subsystem other than console or GUI was accepted", head, input);
    for (head, 0..) |byte, index| {
        if (index == field.offset or index == field.offset + 1) continue;
        if (byte != input[index]) return common.oracle("the patch changed a byte outside the subsystem field", head, input);
    }
    const again = try allocator.dupe(u8, head);
    defer allocator.free(again);
    _ = try pe_subsystem.makeGui(again);
    if (!std.mem.eql(u8, again, head)) return common.oracle("a second patch changed the header", again, head);
}
