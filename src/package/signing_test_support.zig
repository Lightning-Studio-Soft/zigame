//! Test support for the single-file trailer and the signing hooks: a minimal
//! PE image, an Authenticode-shaped signature appended the way `signtool`
//! lays one out, and fake signing tools that record their argv.
//!
//! Nothing here runs a real signing tool or touches a certificate store: the
//! fakes are scripts written into a test's temp directory (the Windows `.cmd`
//! + `.ps1` pair of `editor/errors_for_humans_tests.zig`, a `/bin/sh` script
//! elsewhere).
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// Size of the minimal image's headers, and of its one section's raw data.
pub const pe_header_size: u32 = 0x200;
pub const pe_section_size: u32 = 0x200;

/// Where the minimal image keeps its fields (PE32+).
const pe_offset: u32 = 0x40;
/// Where the COFF file header starts (`PointerToSymbolTable` is 8 bytes in).
pub const coff_offset: u32 = pe_offset + 4;
const optional_offset: u32 = coff_offset + 20;
const optional_size: u16 = 240;
const data_directories_offset: u32 = optional_offset + 112;

/// File offset of the security data-directory entry (index 4): 8 bytes, the
/// certificate table's file offset then its size.
pub const security_entry_offset: u32 = data_directories_offset + 4 * 8;

/// `WIN_CERTIFICATE.wRevision` and `wCertificateType` for an Authenticode
/// signature (`WIN_CERT_REVISION_2_0`, `WIN_CERT_TYPE_PKCS_SIGNED_DATA`).
const cert_revision: u16 = 0x0200;
const cert_type_pkcs: u16 = 0x0002;

/// A 1 KB PE32+ image: an `MZ` header, `PE\0\0`, one `.text` section of raw
/// data. Enough for the questions the packager asks of a launcher (where do
/// its sections end, where is its certificate table); it does not run. Caller
/// frees.
pub fn minimalPe(allocator: Allocator) ![]u8 {
    const bytes = try allocator.alloc(u8, pe_header_size + pe_section_size);
    @memset(bytes, 0);
    bytes[0] = 'M';
    bytes[1] = 'Z';
    writeU32(bytes, 0x3C, pe_offset);
    @memcpy(bytes[pe_offset..][0..4], "PE\x00\x00");
    writeU16(bytes, coff_offset + 0, 0x8664); // Machine: x86-64
    writeU16(bytes, coff_offset + 2, 1); // NumberOfSections
    writeU16(bytes, coff_offset + 16, optional_size); // SizeOfOptionalHeader
    writeU16(bytes, coff_offset + 18, 0x22); // Characteristics: executable, large address aware
    writeU16(bytes, optional_offset + 0, 0x20B); // Magic: PE32+
    writeU32(bytes, optional_offset + 32, 0x1000); // SectionAlignment
    writeU32(bytes, optional_offset + 36, 0x200); // FileAlignment
    writeU32(bytes, optional_offset + 60, pe_header_size); // SizeOfHeaders
    writeU32(bytes, optional_offset + 108, 16); // NumberOfRvaAndSizes
    const section = optional_offset + optional_size;
    @memcpy(bytes[section..][0..5], ".text");
    writeU32(bytes, section + 8, 0x100); // VirtualSize
    writeU32(bytes, section + 12, 0x1000); // VirtualAddress
    writeU32(bytes, section + 16, pe_section_size); // SizeOfRawData
    writeU32(bytes, section + 20, pe_header_size); // PointerToRawData
    @memset(bytes[pe_header_size..], 0xCC);
    return bytes;
}

/// Size of `minimalElf`'s image: headers, then one section to byte 512.
pub const elf_image_size: usize = 512;

/// An ELF64 x86-64 executable image of 512 bytes (one LOAD segment, one
/// PROGBITS section, the section headers right after the program header the
/// way Zig's own linker places them), followed by `capacity` zero bytes — the
/// room Zig's incremental ELF linker leaves after the last section (hundreds
/// of kilobytes in a Debug build). Caller frees.
pub fn minimalElf(allocator: Allocator, capacity: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, elf_image_size + capacity);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], "\x7fELF\x02\x01\x01\x00");
    std.mem.writeInt(u16, bytes[0x10..0x12], 2, .little); // e_type: EXEC
    std.mem.writeInt(u16, bytes[0x12..0x14], 62, .little); // e_machine: x86-64
    std.mem.writeInt(u32, bytes[0x14..0x18], 1, .little); // e_version
    std.mem.writeInt(u64, bytes[0x20..0x28], 64, .little); // e_phoff
    std.mem.writeInt(u64, bytes[0x28..0x30], 120, .little); // e_shoff
    std.mem.writeInt(u16, bytes[0x34..0x36], 64, .little); // e_ehsize
    std.mem.writeInt(u16, bytes[0x36..0x38], 56, .little); // e_phentsize
    std.mem.writeInt(u16, bytes[0x38..0x3A], 1, .little); // e_phnum
    std.mem.writeInt(u16, bytes[0x3A..0x3C], 64, .little); // e_shentsize
    std.mem.writeInt(u16, bytes[0x3C..0x3E], 2, .little); // e_shnum
    // The LOAD segment: the whole image.
    std.mem.writeInt(u32, bytes[64..68], 1, .little); // p_type: LOAD
    std.mem.writeInt(u64, bytes[64 + 32 ..][0..8], elf_image_size, .little); // p_filesz
    std.mem.writeInt(u64, bytes[64 + 40 ..][0..8], elf_image_size, .little); // p_memsz
    // Section 1: PROGBITS from 256 to 512.
    const section = 120 + 64;
    std.mem.writeInt(u32, bytes[section + 4 ..][0..4], 1, .little); // sh_type: PROGBITS
    std.mem.writeInt(u64, bytes[section + 24 ..][0..8], 256, .little); // sh_offset
    std.mem.writeInt(u64, bytes[section + 32 ..][0..8], 256, .little); // sh_size
    @memset(bytes[256..elf_image_size], 0x90);
    return bytes;
}

/// Write `minimalPe` to `path`.
pub fn writeMinimalPe(allocator: Allocator, io: std.Io, path: []const u8) !void {
    const bytes = try minimalPe(allocator);
    defer allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

/// Sign `path` the way Authenticode lays a signature out, with a fake
/// PKCS#7 blob: zero-pad the file to 8 bytes, append a `WIN_CERTIFICATE`
/// (itself a multiple of 8), and point the PE's security data directory at
/// it, and set the checksum. The blob ENDS in bytes that look like a single-file trailer
/// (`"ZIGAMEPK"`), so a reader that only looks at the last 32 bytes of the
/// file is caught out rather than lucky.
///
/// Parses the PE with its own few lines rather than the packager's, so a
/// mistake there cannot hide behind the same mistake here.
pub fn appendAuthenticode(allocator: Allocator, io: std.Io, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const original = try cwd.readFileAlloc(io, path, allocator, .limited(1 << 30));
    defer allocator.free(original);
    const entry = try securityEntryOf(original);

    const padding = (8 - original.len % 8) % 8;
    const table_offset = original.len + padding;
    var blob: [1016]u8 = undefined;
    for (&blob, 0..) |*byte, index| byte.* = @truncate(index *% 31 +% 7);
    @memcpy(blob[blob.len - 32 ..][0..8], "ZIGAMEPK");
    const table_len = 8 + blob.len; // a multiple of 8
    std.debug.assert(table_len % 8 == 0);

    const signed = try allocator.alloc(u8, table_offset + table_len);
    defer allocator.free(signed);
    @memcpy(signed[0..original.len], original);
    @memset(signed[original.len..table_offset], 0);
    writeU32(signed, @intCast(table_offset), @intCast(table_len));
    writeU16(signed, @intCast(table_offset + 4), cert_revision);
    writeU16(signed, @intCast(table_offset + 6), cert_type_pkcs);
    @memcpy(signed[table_offset + 8 ..], &blob);
    writeU32(signed, entry, @intCast(table_offset));
    writeU32(signed, entry + 4, @intCast(table_len));
    // signtool writes the file's checksum; any number that is not 0 stands for it.
    writeU32(signed, checksumOf(original), 0x00C0FFEE);
    try cwd.writeFile(io, .{ .sub_path = path, .data = signed });
}

/// Where a PE held in memory keeps its checksum (PE32 and PE32+ alike).
pub fn checksumOf(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0x3C..][0..4], .little) + 24 + 64;
}

/// The security data-directory entry of a PE held in memory.
fn securityEntryOf(bytes: []const u8) !u32 {
    if (bytes.len < 0x40 or bytes[0] != 'M' or bytes[1] != 'Z') return error.NotAPe;
    const pe = std.mem.readInt(u32, bytes[0x3C..][0..4], .little);
    if (pe + 24 + 2 > bytes.len or !std.mem.eql(u8, bytes[pe..][0..4], "PE\x00\x00")) return error.NotAPe;
    const optional = pe + 24;
    const magic = std.mem.readInt(u16, bytes[optional..][0..2], .little);
    const directories: u32 = switch (magic) {
        0x10B => optional + 96,
        0x20B => optional + 112,
        else => return error.NotAPe,
    };
    return directories + 4 * 8;
}

fn writeU16(bytes: []u8, offset: u32, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn writeU32(bytes: []u8, offset: u32, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

// ─── Fake signing tools ──────────────────────────────────────────────────────

/// The tools a fake stands in for. `failing` is a `signtool` that refuses;
/// `untrusted` signs like `signtool` and fails `verify` the way a self-signed
/// certificate does.
pub const tool_names = [_][]const u8{ "signtool", "codesign", "xcrun", "ditto", "failing", "untrusted" };

/// Fake signing tools in a folder of their own: one script per tool, each
/// appending `<tool>\t<arg>\t<arg>…` to `log` and leaving behind what the real
/// tool would —
///
///   * `signtool` copies the file it was given to `snapshots/<n>.bin` (n is
///     the log's line count: what the file was AT SIGNING TIME) and then signs
///     it the way Authenticode lays a signature out (Windows only; the POSIX
///     fake only records — `signtool` is a Windows tool). `signtool verify`
///     answers "Successfully verified" for a file whose certificate table is
///     set and "No signature found" (exit 1) otherwise (POSIX: always
///     verified);
///   * `codesign` seals `<app>/Contents/_CodeSignature/CodeResources`;
///     `codesign --verify` answers "valid on disk" when that seal is there;
///   * `ditto` writes the zip it was asked for; `xcrun notarytool submit`
///     answers "status: Accepted", `xcrun notarytool history` answers that it
///     received the history, `xcrun stapler` answers nothing;
///   * `failing` prints signtool's "no certificates" error and exits 1;
///   * `untrusted` signs like `signtool`, and its `verify` prints signtool's
///     "not trusted by the trust provider" error and exits 1.
pub const FakeTools = struct {
    dir: []u8,
    log: []u8,
    snapshots: []u8,

    pub fn init(allocator: Allocator, io: std.Io, root: []const u8) !FakeTools {
        const dir = try std.fs.path.join(allocator, &.{ root, "fake-tools" });
        errdefer allocator.free(dir);
        const log = try std.fs.path.join(allocator, &.{ dir, "argv.log" });
        errdefer allocator.free(log);
        const snapshots = try std.fs.path.join(allocator, &.{ dir, "snapshots" });
        errdefer allocator.free(snapshots);
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, snapshots);
        try cwd.writeFile(io, .{ .sub_path = log, .data = "" });

        const template = if (is_windows) powershell_fake else shell_fake;
        const with_log = try std.mem.replaceOwned(u8, allocator, template, "@LOG@", log);
        defer allocator.free(with_log);
        const script = try std.mem.replaceOwned(u8, allocator, with_log, "@SNAPSHOTS@", snapshots);
        defer allocator.free(script);
        const script_path = try std.fs.path.join(allocator, &.{ dir, if (is_windows) "fake.ps1" else "fake.sh" });
        defer allocator.free(script_path);
        try cwd.writeFile(io, .{ .sub_path = script_path, .data = script });

        for (tool_names) |tool| {
            const wrapper_path = try toolPathIn(allocator, dir, tool);
            defer allocator.free(wrapper_path);
            const wrapper = if (is_windows)
                try std.fmt.allocPrint(allocator, "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0fake.ps1\" {s} %*\r\n", .{tool})
            else
                try std.fmt.allocPrint(allocator, "#!/bin/sh\nexec /bin/sh \"{s}\" {s} \"$@\"\n", .{ script_path, tool });
            defer allocator.free(wrapper);
            try cwd.writeFile(io, .{ .sub_path = wrapper_path, .data = wrapper, .flags = .{ .permissions = .executable_file } });
        }
        return .{ .dir = dir, .log = log, .snapshots = snapshots };
    }

    pub fn deinit(self: *FakeTools, allocator: Allocator) void {
        allocator.free(self.dir);
        allocator.free(self.log);
        allocator.free(self.snapshots);
        self.* = undefined;
    }

    /// The runnable path of one fake tool. Caller frees.
    pub fn path(self: *const FakeTools, allocator: Allocator, tool: []const u8) ![]u8 {
        return toolPathIn(allocator, self.dir, tool);
    }

    /// Every recorded call, oldest first, each split at its tabs (the tool's
    /// name first). Free with `freeCalls`.
    pub fn calls(self: *const FakeTools, allocator: Allocator, io: std.Io) ![][][]const u8 {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, self.log, allocator, .limited(1 << 20));
        defer allocator.free(text);
        var list: std.ArrayList([][]const u8) = .empty;
        errdefer freeCalls(allocator, list.items);
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            var fields: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (fields.items) |field| allocator.free(field);
                fields.deinit(allocator);
            }
            var parts = std.mem.splitScalar(u8, line, '\t');
            while (parts.next()) |part| try fields.append(allocator, try allocator.dupe(u8, part));
            try list.append(allocator, try fields.toOwnedSlice(allocator));
        }
        return list.toOwnedSlice(allocator);
    }

    /// The file `signtool` was given on its `index`-th call (1-based), as it
    /// was when signing started. Caller frees.
    pub fn snapshot(self: *const FakeTools, allocator: Allocator, index: usize) ![]u8 {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "{d}.bin", .{index});
        return std.fs.path.join(allocator, &.{ self.snapshots, name });
    }
};

/// Free what `FakeTools.calls` returned.
pub fn freeCalls(allocator: Allocator, calls: []const [][]const u8) void {
    for (calls) |call| {
        for (call) |field| allocator.free(field);
        allocator.free(call);
    }
    allocator.free(calls);
}

fn toolPathIn(allocator: Allocator, dir: []const u8, tool: []const u8) ![]u8 {
    const file_name = if (is_windows) try std.fmt.allocPrint(allocator, "{s}.cmd", .{tool}) else try allocator.dupe(u8, tool);
    defer allocator.free(file_name);
    return std.fs.path.join(allocator, &.{ dir, file_name });
}

/// The Windows fake. No function is called `Echo`: in PowerShell an alias
/// beats a function, and `echo` is `Write-Output`.
const powershell_fake =
    \\$tool = $args[0]
    \\$rest = @($args | Select-Object -Skip 1)
    \\$log = '@LOG@'
    \\[IO.File]::AppendAllText($log, ((@($tool) + $rest) -join "`t") + "`n")
    \\$last = ''
    \\if ($rest.Count -gt 0) { $last = [string]$rest[$rest.Count - 1] }
    \\if (($tool -eq 'signtool' -or $tool -eq 'untrusted') -and $rest.Count -gt 0 -and $rest[0] -eq 'verify') {
    \\  if ($tool -eq 'untrusted') {
    \\    [Console]::Error.WriteLine('SignTool Error: A certificate chain processed, but terminated in a root certificate which is not trusted by the trust provider.')
    \\    exit 1
    \\  }
    \\  $bytes = [IO.File]::ReadAllBytes($last)
    \\  $pe = [BitConverter]::ToInt32($bytes, 0x3C)
    \\  $magic = [BitConverter]::ToUInt16($bytes, $pe + 24)
    \\  $dirs = $pe + 24 + 96
    \\  if ($magic -eq 0x20B) { $dirs = $pe + 24 + 112 }
    \\  if ([BitConverter]::ToUInt32($bytes, $dirs + 32) -eq 0) {
    \\    [Console]::Error.WriteLine('SignTool Error: No signature found.')
    \\    exit 1
    \\  }
    \\  [Console]::Out.WriteLine('Successfully verified: ' + $last)
    \\  exit 0
    \\}
    \\if ($tool -eq 'codesign' -and $rest.Count -gt 0 -and $rest[0] -eq '--verify') {
    \\  if (Test-Path -LiteralPath (Join-Path $last 'Contents\_CodeSignature\CodeResources')) {
    \\    [Console]::Error.WriteLine($last + ': valid on disk')
    \\    exit 0
    \\  }
    \\  [Console]::Error.WriteLine($last + ': code object is not signed at all')
    \\  exit 1
    \\}
    \\if ($tool -eq 'codesign' -and $rest.Count -gt 0 -and $rest[0] -eq '-dv') {
    \\  [Console]::Error.WriteLine([IO.File]::ReadAllText($last))
    \\  exit 0
    \\}
    \\if ($tool -eq 'untrusted') { $tool = 'signtool' }
    \\switch ($tool) {
    \\  'signtool' {
    \\    $n = ([IO.File]::ReadAllLines($log)).Count
    \\    Copy-Item -LiteralPath $last -Destination (Join-Path '@SNAPSHOTS@' ("$n.bin"))
    \\    $bytes = [IO.File]::ReadAllBytes($last)
    \\    $pe = [BitConverter]::ToInt32($bytes, 0x3C)
    \\    $magic = [BitConverter]::ToUInt16($bytes, $pe + 24)
    \\    $dirs = $pe + 24 + 96
    \\    if ($magic -eq 0x20B) { $dirs = $pe + 24 + 112 }
    \\    $entry = $dirs + 32
    \\    $pad = (8 - ($bytes.Length % 8)) % 8
    \\    $offset = $bytes.Length + $pad
    \\    $blob = [Text.Encoding]::ASCII.GetBytes('FAKE-AUTHENTICODE-PKCS7-SIGNED-DATA')
    \\    $length = 8 + $blob.Length
    \\    $length = $length + ((8 - ($length % 8)) % 8)
    \\    $table = New-Object byte[] $length
    \\    [BitConverter]::GetBytes([UInt32]$length).CopyTo($table, 0)
    \\    [BitConverter]::GetBytes([UInt16]0x0200).CopyTo($table, 4)
    \\    [BitConverter]::GetBytes([UInt16]0x0002).CopyTo($table, 6)
    \\    $blob.CopyTo($table, 8)
    \\    [BitConverter]::GetBytes([UInt32]$offset).CopyTo($bytes, $entry)
    \\    [BitConverter]::GetBytes([UInt32]$length).CopyTo($bytes, $entry + 4)
    \\    $signed = New-Object byte[] ($offset + $length)
    \\    [Array]::Copy($bytes, $signed, $bytes.Length)
    \\    [Array]::Copy($table, 0, $signed, $offset, $length)
    \\    [IO.File]::WriteAllBytes($last, $signed)
    \\    [Console]::Out.WriteLine('Successfully signed: ' + $last)
    \\  }
    \\  'codesign' {
    \\    if (Test-Path -LiteralPath $last -PathType Leaf) { [IO.File]::AppendAllText($last, 'sealed'); exit 0 }
    \\    $seal = Join-Path $last 'Contents\_CodeSignature'
    \\    New-Item -ItemType Directory -Force -Path $seal | Out-Null
    \\    [IO.File]::WriteAllText((Join-Path $seal 'CodeResources'), 'sealed')
    \\  }
    \\  'ditto' { [IO.File]::WriteAllText($last, 'zip') }
    \\  'xcrun' {
    \\    if ($rest[0] -eq 'notarytool' -and $rest[1] -eq 'history') {
    \\      [Console]::Out.WriteLine('Successfully received submission history.')
    \\    } elseif ($rest[0] -eq 'notarytool') {
    \\      [Console]::Out.WriteLine('  id: 0f1e2d3c-4b5a')
    \\      [Console]::Out.WriteLine('  status: Accepted')
    \\    }
    \\  }
    \\  'failing' {
    \\    [Console]::Error.WriteLine('SignTool Error: No certificates were found that met all the given criteria.')
    \\    exit 1
    \\  }
    \\}
    \\exit 0
    \\
;

/// The POSIX fake: records, and does what the macOS tools leave behind.
const shell_fake =
    \\#!/bin/sh
    \\tool="$1"
    \\shift
    \\tab=$(printf '\t')
    \\line="$tool"
    \\last=""
    \\for arg in "$@"; do
    \\  line="$line$tab$arg"
    \\  last="$arg"
    \\done
    \\printf '%s\n' "$line" >> '@LOG@'
    \\if [ "$1" = verify ]; then
    \\  case "$tool" in
    \\    untrusted)
    \\      echo "SignTool Error: A certificate chain processed, but terminated in a root certificate which is not trusted by the trust provider." >&2
    \\      exit 1
    \\      ;;
    \\    signtool)
    \\      echo "Successfully verified: $last"
    \\      exit 0
    \\      ;;
    \\  esac
    \\fi
    \\if [ "$tool" = codesign ] && [ "$1" = --verify ]; then
    \\  if [ -f "$last/Contents/_CodeSignature/CodeResources" ]; then
    \\    echo "$last: valid on disk" >&2
    \\    exit 0
    \\  fi
    \\  echo "$last: code object is not signed at all" >&2
    \\  exit 1
    \\fi
    \\if [ "$tool" = codesign ] && [ "$1" = -dv ]; then
    \\  cat "$last" >&2
    \\  exit 0
    \\fi
    \\if [ "$tool" = untrusted ]; then tool=signtool; fi
    \\case "$tool" in
    \\  signtool)
    \\    n=$(wc -l < '@LOG@' | tr -d ' ')
    \\    cp "$last" "@SNAPSHOTS@/$n.bin"
    \\    echo "Successfully signed: $last"
    \\    ;;
    \\  codesign)
    \\    if [ -f "$last" ]; then printf sealed >> "$last"; exit 0; fi
    \\    mkdir -p "$last/Contents/_CodeSignature"
    \\    echo sealed > "$last/Contents/_CodeSignature/CodeResources"
    \\    ;;
    \\  ditto) echo zip > "$last" ;;
    \\  xcrun)
    \\    if [ "$1" = notarytool ] && [ "$2" = history ]; then
    \\      echo "Successfully received submission history."
    \\    elif [ "$1" = notarytool ]; then
    \\      echo "  id: 0f1e2d3c-4b5a"
    \\      echo "  status: Accepted"
    \\    fi
    \\    ;;
    \\  failing)
    \\    echo "SignTool Error: No certificates were found that met all the given criteria." >&2
    \\    exit 1
    \\    ;;
    \\esac
    \\exit 0
    \\
;
