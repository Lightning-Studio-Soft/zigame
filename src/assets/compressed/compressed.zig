//! Reading compressed glTF models at import, never at run time.
pub const budget = @import("budget.zig");
pub const draco = @import("draco.zig");
pub const meshopt = @import("meshopt.zig");
pub const ktx2 = @import("ktx2.zig");
pub const webp = @import("webp.zig");
pub const convert = @import("convert.zig");
pub const at_import = @import("at_import.zig");

test {
    _ = budget;
    _ = draco;
    _ = meshopt;
    _ = ktx2;
    _ = webp;
    _ = convert;
    _ = at_import;
}
