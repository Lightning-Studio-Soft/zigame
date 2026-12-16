//! Fuzz target: `strings.json`, the table a game is translated by
//! (`ui/strings.zig`). What loads is written back out and read again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const strings = @import("../../ui/strings.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `strings.json`, the table a game is translated by.
pub const target = Target{
    .name = "strings",
    .format = .json,
    .run = runStrings,
};

fn runStrings(allocator: Allocator, input: []const u8) anyerror!void {
    var table = try strings.fromJson(allocator, input);
    defer table.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    strings.writeJson(&table, &out.writer) catch return error.OutOfMemory;
    var again = strings.fromJson(allocator, out.written()) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("strings: the engine does not read the table it wrote", out.written(), err);
    };
    defer again.deinit();
    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    strings.writeJson(&again, &second.writer) catch return error.OutOfMemory;
    if (!std.mem.eql(u8, out.written(), second.written())) return common.oracle("strings: re-writing the re-read table wrote different bytes", out.written(), second.written());
}
