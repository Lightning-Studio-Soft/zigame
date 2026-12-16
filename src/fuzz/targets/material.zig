//! Fuzz target: `assets/materials/*.json` — a `Material` component in a file
//! (`assets/material_file.zig`). What loads is encoded and read again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const material_file = @import("../../assets/material_file.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `assets/materials/*.json`, a `Material` component in a file.
pub const target = Target{
    .name = "material",
    .format = .json,
    .run = runMaterial,
    .dictionary = &common.component_dictionary,
};

fn runMaterial(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = material_file.Diag{};
    const material = try material_file.parse(allocator, input, &diag);
    const first = try material_file.encode(allocator, material);
    defer allocator.free(first);
    const again = material_file.parse(allocator, first, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("material: the engine does not read the material file it wrote", first, err);
    };
    const second = try material_file.encode(allocator, again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("material: re-encoding wrote different bytes", first, second);
}
