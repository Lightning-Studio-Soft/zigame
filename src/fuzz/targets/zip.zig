//! Fuzz target: a kit's ZIP archive (`assets/zip_reader.zig`) — what `import_assets`
//! and `fetch_asset` unpack, a stranger's file. Every entry the reader lists is
//! read, and every name it lets through must be one the reader's own rule
//! accepts: a name that could leave the folder never reaches the importer.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const zip = @import("../../assets/zip_reader.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A kit's ZIP archive, read the way `import_assets` reads it.
pub const target = Target{
    .name = "zip",
    .format = .binary,
    .run = runZip,
    .dictionary = &.{ "PK\x03\x04", "PK\x01\x02", "PK\x05\x06", "../", "..\\", "/", "C:", "\x00", "Textures/", "colormap.png", ".glb" },
};

/// Small enough that a hostile size claim fails fast instead of allocating.
const limits = zip.Limits{ .max_entries = 4096, .max_entry_bytes = 4 * 1024 * 1024, .max_total_bytes = 64 * 1024 * 1024 };

fn runZip(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = zip.Diag{};
    var archive = try zip.Archive.open(allocator, input, limits, &diag);
    defer archive.deinit();
    for (archive.entries, 0..) |entry, index| {
        if (zip.refusedName(entry.name)) |why| {
            std.debug.print("\nfuzz oracle: the zip reader listed \"{s}\", which {s}\n", .{ entry.name, why });
            return error.FuzzOracle;
        }
        const bytes = archive.read(allocator, index, limits) catch continue;
        defer allocator.free(bytes);
        if (bytes.len != entry.uncompressed_size) {
            std.debug.print("\nfuzz oracle: \"{s}\" read {d} bytes of the {d} it declared\n", .{ entry.name, bytes.len, entry.uncompressed_size });
            return error.FuzzOracle;
        }
    }
}
