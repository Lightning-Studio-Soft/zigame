//! **A packaged Windows launcher is a GUI program** (docs/PACKAGING.md -> "The
//! launcher is a GUI program").
//!
//! The `zigame` executable is the CLI, so it is linked as a console program
//! (PE subsystem 3, `WINDOWS_CUI`), and Windows gives a console program a
//! console window of its own whenever its parent has none: a double-click in
//! Explorer, the Start menu, the itch app. Every player of a packaged game
//! saw a black window beside the game (the clean-machine gate, 2026-09-27).
//! `zigame build` therefore flips the copy it ships to subsystem 2
//! (`WINDOWS_GUI`) — the same two bytes `editbin /SUBSYSTEM:WINDOWS` writes —
//! before the payload is appended and before anything is signed.
//! The entry point does not change: the process still starts in the same
//! `main`, it is only not handed a console. A GUI program still gets whatever
//! standard handles its parent passes (a pipe from a test or CI), so
//! `--headless --seconds N` keeps printing where someone reads it.
//!
//! Everything here is a pure function over the file's first bytes, safe on
//! any input: every offset the file supplies is checked with
//! `util/span.zig`'s `fits` before it is read (the fuzz target `pe_header`
//! holds it to that). The optional header's `CheckSum` is left alone: Windows
//! checks it only for drivers and boot-time DLLs, the engine's is 0, and a
//! single file's payload changes the file after it anyway. (Signing sets it;
//! `pe_signature.zig` puts the 0 back.)
const std = @import("std");
const span = @import("../util/span.zig");

/// `IMAGE_SUBSYSTEM_WINDOWS_GUI`: Windows gives the program no console.
pub const windows_gui: u16 = 2;

/// `IMAGE_SUBSYSTEM_WINDOWS_CUI`: Windows gives the program a console window
/// whenever its parent has none — what every `zigame` binary is linked as.
pub const windows_console: u16 = 3;

/// The most of a file's start `makeFileGui` reads: one page. A linker writes
/// the PE header in the first kilobyte (`e_lfanew` is 0x78 in `zigame.exe`);
/// a header that ends further in than this is refused as truncated.
pub const max_header_bytes: usize = 4096;

/// `e_lfanew`: where the DOS header says the PE signature is.
const lfanew_offset: usize = 0x3C;
/// `PE\0\0` (4) plus the COFF file header (20): the optional header follows.
const signature_and_coff_len: usize = 4 + 20;
/// `SizeOfOptionalHeader` within the COFF header (after the signature).
const optional_size_offset: usize = 4 + 16;
/// `Subsystem` within the optional header: the same place in PE32 and PE32+.
const subsystem_offset: usize = 68;

/// `IMAGE_NT_OPTIONAL_HDR32_MAGIC` and `IMAGE_NT_OPTIONAL_HDR64_MAGIC`.
const pe32_magic: u16 = 0x10B;
const pe32_plus_magic: u16 = 0x20B;

pub const Error = error{
    /// No `MZ`, no `PE\0\0` where the DOS header points, or an optional header
    /// that is neither PE32 nor PE32+: not a Windows program at all.
    NotAWindowsProgram,
    /// The headers put the subsystem field past the bytes there are (or past
    /// `max_header_bytes`): a file cut short, or not one this reader trusts.
    HeaderTruncated,
    /// A subsystem that is neither a console nor a GUI program (a driver, an
    /// EFI application …): not something a player double-clicks.
    UnsupportedSubsystem,
};

/// Where a PE's `Subsystem` field is, and what it says.
pub const Field = struct {
    /// Byte offset of the little-endian `u16` in the file.
    offset: usize,
    value: u16,
    /// Where the optional header starts, whose field it is.
    optional_header: usize,
};

/// Find the `Subsystem` field of the PE whose first bytes are `head`.
pub fn locate(head: []const u8) Error!Field {
    if (head.len < 2 or head[0] != 'M' or head[1] != 'Z') return Error.NotAWindowsProgram;
    if (!span.fits(usize, lfanew_offset, 4, head.len)) return Error.HeaderTruncated;
    const pe: usize = std.mem.readInt(u32, head[lfanew_offset..][0..4], .little);
    if (!span.fits(usize, pe, signature_and_coff_len + 2, head.len)) return Error.HeaderTruncated;
    if (!std.mem.eql(u8, head[pe..][0..4], "PE\x00\x00")) return Error.NotAWindowsProgram;
    const optional = pe + signature_and_coff_len;
    const magic = std.mem.readInt(u16, head[optional..][0..2], .little);
    if (magic != pe32_magic and magic != pe32_plus_magic) return Error.NotAWindowsProgram;
    // The field must lie inside the optional header the file itself declares,
    // and inside the bytes there are.
    const optional_size = std.mem.readInt(u16, head[pe + optional_size_offset ..][0..2], .little);
    if (optional_size < subsystem_offset + 2) return Error.HeaderTruncated;
    if (!span.fits(usize, optional, subsystem_offset + 2, head.len)) return Error.HeaderTruncated;
    const offset = optional + subsystem_offset;
    return .{ .offset = offset, .value = std.mem.readInt(u16, head[offset..][0..2], .little), .optional_header = optional };
}

/// The field of a PE that can be made a GUI program: a console or a GUI
/// program's; anything else is `UnsupportedSubsystem`.
pub fn check(head: []const u8) Error!Field {
    const field = try locate(head);
    if (field.value != windows_console and field.value != windows_gui) return Error.UnsupportedSubsystem;
    return field;
}

/// Make the PE held in `head` a GUI program: a console program (3) becomes 2,
/// a GUI program stays one, anything else is refused and nothing is written.
/// Only the field's two bytes ever change. Returns the value it had.
pub fn makeGui(head: []u8) Error!u16 {
    const field = try check(head);
    if (field.value == windows_console) std.mem.writeInt(u16, head[field.offset..][0..2], windows_gui, .little);
    return field.value;
}

/// One sentence per refusal, for `zigame build`'s report.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        Error.NotAWindowsProgram => "the launcher is not a Windows program (no MZ/PE header), so it cannot be made a windowed game",
        Error.HeaderTruncated => "the launcher's PE header is cut short (or ends further in than 4 KB), so its subsystem cannot be set",
        Error.UnsupportedSubsystem => "the launcher is neither a console nor a GUI program (a driver or an EFI image?), so it is not shipped as a game",
    };
}

/// `makeGui` on a file in place: reads at most `max_header_bytes` of its
/// start and writes back only the field, and only when it changes. Returns
/// the value it had.
pub fn makeFileGui(io: std.Io, path: []const u8) !u16 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var head: [max_header_bytes]u8 = undefined;
    const read = try file.readPositionalAll(io, &head, 0);
    const before = try makeGui(head[0..read]);
    if (before != windows_gui) {
        const field = try locate(head[0..read]);
        try file.writePositionalAll(io, head[field.offset..][0..2], field.offset);
    }
    return before;
}

/// The `Subsystem` of the PE at `path` (what a test or a check reads back).
pub fn readFile(io: std.Io, path: []const u8) !u16 {
    return (try fieldOfFile(io, path, locate)).value;
}

/// `check` on a file: its subsystem when it can be made a GUI program. What
/// `zigame build` asks of a launcher before it writes anything.
pub fn checkFile(io: std.Io, path: []const u8) !u16 {
    return (try fieldOfFile(io, path, check)).value;
}

fn fieldOfFile(io: std.Io, path: []const u8, comptime read_field: fn ([]const u8) Error!Field) !Field {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var head: [max_header_bytes]u8 = undefined;
    const read = try file.readPositionalAll(io, &head, 0);
    return read_field(head[0..read]);
}
