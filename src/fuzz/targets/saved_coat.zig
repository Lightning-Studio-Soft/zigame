//! Fuzz target: the changed fur in a saved game (`fur/pack.zig` through
//! `fur/codec.zig`), which is anybody's file. The input is what stands behind
//! the sum that guards it: the head, and the values as they are once inflated.
//! What is read is written again and read back: the same squares.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const codec = @import("../../fur/codec.zig");
const pack = @import("../../fur/pack.zig");

const Allocator = std.mem.Allocator;
const base64 = std.base64.standard;

/// The `fur` of an entity in a save, before it is deflated.
pub const target = fuzz.Target{
    .name = "saved_coat",
    .format = .binary,
    .run = run,
    .dictionary = &.{ pack.magic, "\x10\x00\x10\x00", "\x00\x10\x00\x10", "\x01\x00\x00\x00", "\xff\xff\xff\xff", "\x0f\x0f\x0f\x0f" },
};

fn run(allocator: Allocator, input: []const u8) anyerror!void {
    const head = pack.Head.read(input) orelse return error.Malformed;
    var data: std.Io.Writer.Allocating = .init(allocator);
    defer data.deinit();
    try data.writer.writeAll(input[0..pack.header]);
    var rest = input[pack.header..];
    while (true) {
        const len: u16 = @intCast(@min(rest.len, 0xffff));
        try data.writer.writeByte(@intFromBool(len == rest.len));
        try data.writer.writeInt(u16, len, .little);
        try data.writer.writeInt(u16, ~len, .little);
        try data.writer.writeAll(rest[0..len]);
        rest = rest[len..];
        if (rest.len == 0) break;
    }
    try data.writer.writeInt(u32, std.hash.Adler32.hash(input), .little);

    const text = try allocator.alloc(u8, base64.Encoder.calcSize(data.written().len));
    defer allocator.free(text);
    _ = base64.Encoder.encode(text, data.written());
    // As much as the target may hold.
    const room = 8 * 1024 * 1024;
    var budget: usize = room;
    var coat = try codec.decode(allocator, text, head.key, &budget);
    defer coat.deinit(allocator);
    if (room - budget != codec.unpackedBytes(text)) return error.FuzzOracle;

    const written = try codec.encode(allocator, &coat);
    defer allocator.free(written);
    budget = room;
    var again = codec.decode(allocator, written, head.key, &budget) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("saved_coat: the engine does not read the coat it wrote", written, err);
    };
    defer again.deinit(allocator);
    const first = try codec.snapshot(allocator, &coat);
    defer allocator.free(first);
    const second = try codec.snapshot(allocator, &again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("saved_coat: a coat that was written again is another one", first, second);
}
