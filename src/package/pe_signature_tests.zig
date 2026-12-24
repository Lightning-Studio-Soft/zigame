//! A game never ships the engine's own signature (`pe_signature.zig`,
//! docs/PACKAGING.md -> "What `zigame build` does with it"): what comes off a
//! signed program on its own, over every shape of bad input, and the bundles,
//! the single file and the editor's download made from a signed `zigame.exe`,
//! each held byte for byte to the one made from the same program unsigned.
//! Core tier, no GPU. The signature is `signing_test_support.zig`'s stand-in:
//! no real signing tool runs and no certificate store is opened.
const std = @import("std");
const builtin = @import("builtin");
const bundle = @import("bundle.zig");
const downloads = @import("editor_downloads.zig");
const pe_signature = @import("pe_signature.zig");
const pe_subsystem = @import("pe_subsystem.zig");
const project_mod = @import("../project/project.zig");
const signing = @import("signing.zig");
const single_file = @import("single_file.zig");
const support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

const is_windows = builtin.os.tag == .windows;

/// `support.minimalPe`'s fields, worked out from its own layout.
const optional_at: usize = support.coff_offset + 20;
const section_at: usize = optional_at + 240;

// ─── The signature on its own ────────────────────────────────────────────────

test "without its signature a program is, byte for byte, the program that was signed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const Shape = enum { whole, pe32, with_strings };
    for ([_]Shape{ .whole, .pe32, .with_strings }) |shape| {
        const original = try program(shape == .pe32, shape == .with_strings);
        defer allocator.free(original);
        // A program whose length is no multiple of 8 is padded before it is signed.
        try expectEqual(shape == .with_strings, original.len % 8 != 0);
        const path = try sandbox.write("signed.exe", original);
        defer allocator.free(path);
        try support.appendAuthenticode(allocator, io, path);
        const signed = try sandbox.read(path);
        defer allocator.free(signed);
        try expect(signed.len > original.len);
        try expect(!std.mem.allEqual(u8, signed[support.checksumOf(signed)..][0..4], 0));

        try expect(try pe_signature.checkFile(io, path));
        try expectEqual(@as(?u64, original.len), try pe_signature.removeFile(io, path));
        const after = try sandbox.read(path);
        defer allocator.free(after);
        try expectEqualSlices(u8, original, after);
        try expect(!try pe_signature.checkFile(io, path));
    }
}

test "a program without a signature is not written to" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const plain = try program(false, false);
    defer allocator.free(plain);
    // A checksum that no signature put there stays, and so do an entry with no
    // length and a program that declares no such entry at all.
    std.mem.writeInt(u32, plain[support.checksumOf(plain)..][0..4], 0x1234, .little);
    const half = try allocator.dupe(u8, plain);
    defer allocator.free(half);
    std.mem.writeInt(u32, half[support.security_entry_offset..][0..4], 0x400, .little);
    const few = try allocator.dupe(u8, half);
    defer allocator.free(few);
    std.mem.writeInt(u32, few[support.security_entry_offset + 4 ..][0..4], 0x40, .little);
    std.mem.writeInt(u32, few[optional_at + 108 ..][0..4], 4, .little);
    const elf = try support.minimalElf(allocator, 64);
    defer allocator.free(elf);
    for ([_][]const u8{ plain, half, few, elf, "MZ this stands in for the zigame launcher", "" }) |contents| {
        const path = try sandbox.write("plain.exe", contents);
        defer allocator.free(path);
        try expect(!try pe_signature.checkFile(io, path));
        try expectEqual(@as(?u64, null), try pe_signature.removeFile(io, path));
        const after = try sandbox.read(path);
        defer allocator.free(after);
        try expectEqualSlices(u8, contents, after);
    }
}

test "a single file that was signed loses the signature and keeps its game" {
    // What `zigame build` never copies, and what must not be cut wrongly if it
    // did: the payload stands between the image and the table.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const image = try program(false, false);
    defer allocator.free(image);
    const original = try std.mem.concat(allocator, u8, &.{ image, "\x00\x00\x00 the game! \x00\x00\x00" });
    defer allocator.free(original);
    const path = try sandbox.write("game.exe", original);
    defer allocator.free(path);
    try support.appendAuthenticode(allocator, io, path);
    _ = try pe_signature.removeFile(io, path);
    const after = try sandbox.read(path);
    defer allocator.free(after);
    // `signtool`'s own padding can't be told from the game's zeros, so it stays.
    try expectEqualSlices(u8, original, after[0..original.len]);
    try expectEqual(std.mem.alignForward(usize, original.len, single_file.signature_alignment), after.len);
    try expect(std.mem.allEqual(u8, after[original.len..], 0));
}

test "a single file packed around a signed program is the one packed around the same program unsigned" {
    // `zigame build` takes the signature off before it packs. The packer does it too, for whoever hands it a
    // signed launcher: the table, its entry and the checksum.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try sandbox.sub("bundle");
    defer allocator.free(root);
    const game = try sandbox.sub("bundle/game");
    defer allocator.free(game);
    try std.Io.Dir.cwd().createDirPath(io, game);
    const launch_file = try sandbox.write("bundle/zigame-launch.json", "{\"zigame_launch\":1}");
    defer allocator.free(launch_file);
    const manifest = try sandbox.write("bundle/game/project.json", "{\"name\":\"My Game\"}");
    defer allocator.free(manifest);
    const original = try program(false, false);
    defer allocator.free(original);

    var packed_files: [2][]u8 = undefined;
    var made: usize = 0;
    defer for (packed_files[0..made]) |bytes| allocator.free(bytes);
    for ([_]bool{ false, true }) |is_signed| {
        const host = try sandbox.write("host.exe", original);
        defer allocator.free(host);
        if (is_signed) try support.appendAuthenticode(allocator, io, host);
        const out_path = try sandbox.sub("game.exe");
        defer allocator.free(out_path);
        _ = try single_file.pack(.{
            .allocator = allocator,
            .io = io,
            .host = host,
            .bundle_root = root,
            .launch_file = "zigame-launch.json",
            .game_dir = "game",
            .out_path = out_path,
        });
        packed_files[made] = try sandbox.read(out_path);
        made += 1;
    }
    try expectEqualSlices(u8, packed_files[0], packed_files[1]);
    try expect(std.mem.allEqual(u8, packed_files[1][support.checksumOf(packed_files[1])..][0..4], 0));
}

test "a signature that does not end the file, or starts inside the program, is refused and nothing is written" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const original = try program(false, false);
    defer allocator.free(original);
    const image_len: u32 = @intCast(original.len);
    const path = try sandbox.write("signed.exe", original);
    defer allocator.free(path);
    try support.appendAuthenticode(allocator, io, path);
    const signed = try sandbox.read(path);
    defer allocator.free(signed);
    const table_len: u32 = @intCast(signed.len - image_len);

    const Entry = struct { table: u32, len: u32, headers: u32 = support.pe_header_size, more: usize = 0 };
    for ([_]Entry{
        .{ .table = image_len, .len = table_len, .more = 1 }, // something was added after it
        .{ .table = image_len, .len = table_len + 8 }, // cut short
        .{ .table = image_len, .len = table_len - 8 },
        .{ .table = 0xFFFF_FFF8, .len = 0x10 }, // whose sum wraps at 32 bits
        .{ .table = 0xFFFF_FFFF, .len = 0xFFFF_FFFF },
        .{ .table = image_len - 8, .len = table_len + 8 }, // over the last section
        .{ .table = 8, .len = @intCast(signed.len - 8) }, // over the headers
        .{ .table = image_len, .len = table_len, .headers = image_len + 1 },
    }) |case| {
        const bytes = try allocator.alloc(u8, signed.len + case.more);
        defer allocator.free(bytes);
        @memcpy(bytes[0..signed.len], signed);
        @memset(bytes[signed.len..], 'x');
        std.mem.writeInt(u32, bytes[support.security_entry_offset..][0..4], case.table, .little);
        std.mem.writeInt(u32, bytes[support.security_entry_offset + 4 ..][0..4], case.len, .little);
        std.mem.writeInt(u32, bytes[optional_at + 60 ..][0..4], case.headers, .little);
        const bad = try sandbox.write("bad.exe", bytes);
        defer allocator.free(bad);
        try expectError(error.SignatureDamaged, pe_signature.checkFile(io, bad));
        try expectError(error.SignatureDamaged, pe_signature.removeFile(io, bad));
        const after = try sandbox.read(bad);
        defer allocator.free(after);
        try expectEqualSlices(u8, bytes, after);
    }
}

test "a header cut short anywhere is never read past" {
    const original = try program(false, false);
    defer allocator.free(original);
    std.mem.writeInt(u32, original[support.security_entry_offset..][0..4], @intCast(original.len), .little);
    std.mem.writeInt(u32, original[support.security_entry_offset + 4 ..][0..4], 0x40, .little);
    const size = original.len + 0x40;
    for (0..section_at + 40) |length| {
        // An exact allocation, so that a read past its end is one the test sees.
        const head = try allocator.dupe(u8, original[0..length]);
        defer allocator.free(head);
        const answer = pe_signature.plan(head, size) catch |err| {
            try expectEqual(error.HeaderTruncated, err);
            continue;
        };
        try expectEqual(@as(?pe_signature.Cut, null), answer);
    }
    try expectEqual(@as(u64, original.len), (try pe_signature.plan(original[0 .. section_at + 40], size)).?.size);
    // More sections than the header has room for.
    std.mem.writeInt(u16, original[support.coff_offset + 2 ..][0..2], 0xFFFF, .little);
    try expectError(error.HeaderTruncated, pe_signature.plan(original, size));
}

// ─── What is made from a signed zigame ───────────────────────────────────────

test "a game made from a signed runtime is the game made from the same runtime unsigned" {
    // On any host, a bundle for Windows from a release's `zigame.exe`: the
    // folder's launcher and the single file. Before, the subsystem's two bytes
    // were changed under the signature, which stayed on the folder's launcher:
    // one that does not hold, with the engine's publisher in it.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const console = try program(false, true);
    defer allocator.free(console);

    var made: [2]Made = undefined;
    for (&made, [_]bool{ false, true }, [_][]const u8{ "plain", "signed" }) |*slot, sign, name| {
        const runtime = try sandbox.write(name, console);
        defer allocator.free(runtime);
        if (sign) try support.appendAuthenticode(allocator, io, runtime);
        const before = try sandbox.read(runtime);
        defer allocator.free(before);
        const out_dir = try sandbox.sub(if (sign) "out-signed" else "out-plain");
        defer allocator.free(out_dir);
        slot.* = try Made.from(&sandbox, .{ .allocator = allocator, .io = io, .project_dir = project_dir, .out_dir = out_dir, .executable = runtime, .target = .windows_x86_64, .host = .linux_x86_64, .single_file = true });
        // The cached runtime itself is never written to.
        const after = try sandbox.read(runtime);
        defer allocator.free(after);
        try expectEqualSlices(u8, before, after);
    }
    defer for (&made) |*slot| slot.deinit();
    try expectEqualSlices(u8, made[0].launcher, made[1].launcher);
    try expectEqualSlices(u8, made[0].single, made[1].single);
    try expectEqual(made[0].launcher.len, made[1].reported);
    try expect(std.mem.allEqual(u8, made[1].launcher[support.security_entry_offset..][0..8], 0));
}

test "on Windows a game stamped with its own icon and version comes out the same from a signed zigame" {
    // The real resource API over a real program: this test, signed by the
    // stand-in. It rewrites the file, so a signature still on it then would
    // be carried along or left pointing at other bytes.
    if (!is_windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self = try sandbox.read(path_buffer[0..try std.process.executablePath(io, &path_buffer)]);
    defer allocator.free(self);

    var made: [2]Made = undefined;
    for (&made, [_]bool{ false, true }, [_][]const u8{ "plain.exe", "signed.exe" }) |*slot, sign, name| {
        const zigame = try sandbox.write(name, self);
        defer allocator.free(zigame);
        if (sign) try support.appendAuthenticode(allocator, io, zigame);
        const out_dir = try sandbox.sub(if (sign) "out-signed" else "out-plain");
        defer allocator.free(out_dir);
        slot.* = try Made.from(&sandbox, .{ .allocator = allocator, .io = io, .project_dir = project_dir, .out_dir = out_dir, .executable = zigame, .single_file = true });
    }
    defer for (&made) |*slot| slot.deinit();
    try expect(std.mem.eql(u8, made[0].launcher, made[1].launcher));
    try expect(std.mem.eql(u8, made[0].single, made[1].single));
}

test "a person signs a game made from a signed zigame, and theirs is the only signature on it" {
    // signtool (the fake, which keeps the file as it was handed over) gets
    // programs without a signature.
    if (!is_windows) return error.SkipZigTest; // the fake signtool signs like the Windows one
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const config = try sandbox.sub("signing.json");
    defer allocator.free(config);
    const patch = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"thumbprint\":\"0123456789ABCDEF0123456789ABCDEF01234567\",\"timestamp_url\":\"http://timestamp.example\",\"signtool\":{f}}}}}", .{std.json.fmt(signtool, .{})});
    defer allocator.free(patch);
    try signing.saveAt(allocator, io, config, patch, null);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const console = try program(false, false);
    defer allocator.free(console);
    const runtime = try sandbox.write("zigame-windows.exe", console);
    defer allocator.free(runtime);
    try support.appendAuthenticode(allocator, io, runtime);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = runtime,
        .target = .windows_x86_64,
        .host = .linux_x86_64,
        .single_file = true,
        .signing = .{ .source = .{ .file = config } },
    }, null);
    defer result.deinit();
    for (1..3) |index| {
        const handed = try fakes.snapshot(allocator, index);
        defer allocator.free(handed);
        try expect(!try pe_signature.checkFile(io, handed));
    }
    const launcher = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(launcher);
    try expect(try pe_signature.checkFile(io, launcher));
    try expect(try pe_signature.checkFile(io, result.single_file.?.path));
}

test "a zigame that was changed after it was signed packages no game, and writes nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);
    const console = try program(false, false);
    defer allocator.free(console);
    const runtime = try sandbox.write("zigame-windows.exe", console);
    defer allocator.free(runtime);
    try support.appendAuthenticode(allocator, io, runtime);
    const signed = try sandbox.read(runtime);
    defer allocator.free(signed);
    const longer = try std.mem.concat(allocator, u8, &.{ signed, "and more" });
    defer allocator.free(longer);
    const changed = try sandbox.write("changed.exe", longer);
    defer allocator.free(changed);
    try expectError(error.SignatureDamaged, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = out_dir,
        .executable = changed,
        .target = .windows_x86_64,
        .host = .linux_x86_64,
    }, null));
    try expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, out_dir, .{}));
    try expect(std.mem.indexOf(u8, pe_signature.describe(error.SignatureDamaged), "download zigame again") != null);
}

test "the editor's download made by a signed zigame carries no signature that its stamp voids" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const console = try program(false, true);
    defer allocator.free(console);
    const zigame = try sandbox.write("zigame.exe", console);
    defer allocator.free(zigame);
    try support.appendAuthenticode(allocator, io, zigame);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);
    var result = try downloads.write(allocator, io, zigame, out, .{ .target = .windows_x86_64, .version = "1.0.0", .windows_resources = false });
    defer result.deinit();
    const inside = try sandbox.sub("downloads" ++ std.fs.path.sep_str ++ "zigame" ++ std.fs.path.sep_str ++ "zigame.exe");
    defer allocator.free(inside);
    const bytes = try sandbox.read(inside);
    defer allocator.free(bytes);
    try expectEqualSlices(u8, console, bytes);
}

test "a signed program is zipped again as it is, and one that was not signed is refused" {
    // What a release does on Windows: the folder of the first zip is signed,
    // and the download is that folder, not a program made from it.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const console = try program(false, true);
    defer allocator.free(console);
    const zigame = try sandbox.write("runtime.exe", console);
    defer allocator.free(zigame);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);
    var first = try downloads.write(allocator, io, zigame, out, .{ .target = .windows_x86_64, .version = "1.0.0", .windows_resources = false });
    defer first.deinit();
    const folder = try sandbox.sub("downloads" ++ std.fs.path.sep_str ++ "zigame");
    defer allocator.free(folder);
    const again = try sandbox.sub("again");
    defer allocator.free(again);
    try expectError(error.NotSigned, downloads.zipSigned(allocator, io, folder, again));

    const inside = try std.fs.path.join(allocator, &.{ folder, "zigame.exe" });
    defer allocator.free(inside);
    try support.appendAuthenticode(allocator, io, inside);
    const signed = try sandbox.read(inside);
    defer allocator.free(signed);
    const zip_path = try downloads.zipSigned(allocator, io, folder, again);
    defer allocator.free(zip_path);
    try expect(std.mem.endsWith(u8, zip_path, "zigame-windows-x86_64.zip"));

    const unzipped = try sandbox.sub("unzipped");
    defer allocator.free(unzipped);
    try std.Io.Dir.cwd().createDirPath(io, unzipped);
    {
        var into = try std.Io.Dir.cwd().openDir(io, unzipped, .{});
        defer into.close(io);
        const zip_file = try std.Io.Dir.cwd().openFile(io, zip_path, .{});
        defer zip_file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = zip_file.reader(io, &buffer);
        try std.zip.extract(into, &reader, .{});
    }
    for ([_][]const u8{ "zigame.exe", "LICENSE", "THIRD_PARTY_NOTICES.md" }) |name| {
        const from = try std.fs.path.join(allocator, &.{ folder, name });
        defer allocator.free(from);
        const to = try std.fs.path.join(allocator, &.{ unzipped, "zigame", name });
        defer allocator.free(to);
        const want = try sandbox.read(from);
        defer allocator.free(want);
        const got = try sandbox.read(to);
        defer allocator.free(got);
        try expectEqualSlices(u8, want, got);
    }
    // A folder that is not one of a Windows download.
    try expectError(error.FileNotFound, downloads.zipSigned(allocator, io, unzipped, again));
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// A console program as `zigame.exe` is; as a PE32, or with a COFF symbol table
/// and its strings after the sections, which end anywhere. Caller frees.
fn program(pe32: bool, strings: bool) ![]u8 {
    const image = try support.minimalPe(allocator);
    defer allocator.free(image);
    std.mem.writeInt(u16, image[optional_at + 68 ..][0..2], pe_subsystem.windows_console, .little);
    if (pe32) {
        // The same fields, 16 bytes earlier from the directories on.
        std.mem.writeInt(u16, image[optional_at..][0..2], 0x10B, .little);
        std.mem.writeInt(u32, image[optional_at + 92 ..][0..4], 16, .little);
    }
    const table = "\x0d\x00\x00\x00.debug_x\x00"; // its own length first: 13 bytes
    if (strings) std.mem.writeInt(u32, image[support.coff_offset + 8 ..][0..4], @intCast(image.len), .little);
    return std.mem.concat(allocator, u8, &.{ image, if (strings) table else "" });
}

/// The bytes of a build's launcher and single file.
const Made = struct {
    launcher: []u8,
    single: []u8,
    /// The launcher's size as the build reports it.
    reported: u64,

    fn from(sandbox: *const Sandbox, options: bundle.Options) !Made {
        var result = try bundle.build(options, null);
        defer result.deinit();
        const path = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
        defer allocator.free(path);
        const launcher = try sandbox.read(path);
        errdefer allocator.free(launcher);
        return .{ .launcher = launcher, .single = try sandbox.read(result.single_file.?.path), .reported = result.executable_bytes };
    }

    fn deinit(self: *Made) void {
        allocator.free(self.launcher);
        allocator.free(self.single);
    }
};

/// A temp directory with its absolute path.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }

    /// Write `contents` to `<sandbox>/<name>`. Returns the path (caller frees).
    fn write(self: *const Sandbox, name: []const u8, contents: []const u8) ![]u8 {
        const full = try self.sub(name);
        errdefer allocator.free(full);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = contents });
        return full;
    }

    /// The bytes of the file at `full`. Caller frees.
    fn read(_: *const Sandbox, full: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(1 << 30));
    }

    /// A sandbox3d project called "My Game". Caller frees the path.
    fn project(self: *const Sandbox) ![]u8 {
        const dir = try self.sub("project");
        errdefer allocator.free(dir);
        var created = try project_mod.Project.createWithOptions(allocator, dir, "sandbox3d", "My Game", .{ .git = false });
        created.deinit();
        return dir;
    }
};
