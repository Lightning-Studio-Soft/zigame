//! Fuzz target: `assets/<file>.import.json`, the per-asset import sidecar
//! (`assets/import_settings.zig`). What loads is encoded and read again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const import_settings = @import("../../assets/import_settings.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `assets/<file>.import.json`, the per-asset import sidecar.
pub const target = Target{
    .name = "import_sidecar",
    .format = .json,
    .run = runImportSidecar,
    .dictionary = &.{ "color_space", "filter", "mipmaps", "compress", "sprite_sheet", "scale", "up_axis", "merge", "detail_levels", "loop_start", "loop_end", "normalize", "columns", "rows", "auto", "none", "srgb", "linear", "nearest", "z", "y" },
};

fn runImportSidecar(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = import_settings.Diag{};
    const settings = try import_settings.parse(allocator, input, &diag);
    const first = try import_settings.encode(allocator, settings) orelse return;
    defer allocator.free(first);
    const again = import_settings.parse(allocator, first, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("import sidecar: the engine does not read the sidecar it wrote", first, err);
    };
    const second = try import_settings.encode(allocator, again) orelse return common.oracle("import sidecar: re-read as the defaults", first, "");
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("import sidecar: re-encoding wrote different bytes", first, second);
}
