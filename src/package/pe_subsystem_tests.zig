//! A packaged Windows launcher is a GUI program (`pe_subsystem.zig`,
//! docs/PACKAGING.md -> "The launcher is a GUI program"): the header patch on
//! its own, over every shape of bad input, and `zigame build`'s copies — the
//! folder's launcher, the single file, the update artefact, a cross-built
//! bundle's — read back as subsystem 2, patched before signing. Core tier, no
//! GPU: part of `zig build test`. Nothing here runs a real signing tool.
const std = @import("std");
const builtin = @import("builtin");
const pe_subsystem = @import("pe_subsystem.zig");
const bundle = @import("bundle.zig");
const single_file = @import("single_file.zig");
const launch = @import("launch.zig");
const signing = @import("signing.zig");
const sign_key = @import("manifest_sign.zig");
const project_mod = @import("../project/project.zig");
const support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const is_windows = builtin.os.tag == .windows;

/// Where `support.minimalPe` keeps `Subsystem`, worked out from the image's
/// own layout rather than the patcher's: the optional header starts after the
/// 20-byte COFF header, and the field is 68 bytes into it.
const subsystem_at: usize = support.coff_offset + 20 + 68;
/// Where it keeps the optional header's magic and `SizeOfOptionalHeader`.
const magic_at: usize = support.coff_offset + 20;
const optional_size_at: usize = support.coff_offset + 16;

/// `support.minimalPe` linked the way `zigame.exe` is: a console program.
fn consolePe() ![]u8 {
    const bytes = try support.minimalPe(allocator);
    std.mem.writeInt(u16, bytes[subsystem_at..][0..2], pe_subsystem.windows_console, .little);
    return bytes;
}

fn subsystemOf(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[subsystem_at..][0..2], .little);
}

// ─── The header ──────────────────────────────────────────────────────────────

test "a console launcher becomes a GUI program, and only the subsystem's two bytes change" {
    const original = try consolePe();
    defer allocator.free(original);
    const patched = try allocator.dupe(u8, original);
    defer allocator.free(patched);

    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.makeGui(patched));
    try expectEqual(pe_subsystem.windows_gui, subsystemOf(patched));
    for (original, patched, 0..) |before, after, index| {
        if (index == subsystem_at or index == subsystem_at + 1) continue;
        try expectEqual(before, after);
    }
    const field = try pe_subsystem.locate(patched);
    try expectEqual(subsystem_at, field.offset);
    try expectEqual(pe_subsystem.windows_gui, field.value);
}

test "a PE32 launcher keeps its subsystem at the same place" {
    const bytes = try consolePe();
    defer allocator.free(bytes);
    std.mem.writeInt(u16, bytes[magic_at..][0..2], 0x10B, .little);
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.makeGui(bytes));
    try expectEqual(pe_subsystem.windows_gui, subsystemOf(bytes));
}

test "a GUI launcher stays one, and patching twice changes nothing" {
    const bytes = try consolePe();
    defer allocator.free(bytes);
    _ = try pe_subsystem.makeGui(bytes);
    const once = try allocator.dupe(u8, bytes);
    defer allocator.free(once);
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.makeGui(bytes));
    try std.testing.expectEqualSlices(u8, once, bytes);
}

test "something that is not a Windows program is refused and left alone" {
    // No MZ at all: an ELF, a Mach-O, a text file.
    for ([_][]const u8{ "\x7fELF\x02\x01\x01", "\xcf\xfa\xed\xfe", "plain text", "M", "" }) |bytes| {
        try expectError(error.NotAWindowsProgram, pe_subsystem.locate(bytes));
    }

    // MZ, but the DOS header points at something that is not `PE\0\0`.
    const wrong_signature = try consolePe();
    defer allocator.free(wrong_signature);
    @memcpy(wrong_signature[support.coff_offset - 4 ..][0..4], "NE\x00\x00");
    const kept = try allocator.dupe(u8, wrong_signature);
    defer allocator.free(kept);
    try expectError(error.NotAWindowsProgram, pe_subsystem.makeGui(wrong_signature));
    try std.testing.expectEqualSlices(u8, kept, wrong_signature);

    // A PE signature over an optional header that is neither PE32 nor PE32+.
    const wrong_magic = try consolePe();
    defer allocator.free(wrong_magic);
    std.mem.writeInt(u16, wrong_magic[magic_at..][0..2], 0x107, .little); // a ROM image
    try expectError(error.NotAWindowsProgram, pe_subsystem.makeGui(wrong_magic));
    try expectEqual(pe_subsystem.windows_console, subsystemOf(wrong_magic));

    // The test suites' stand-in launcher: `MZ` and then prose.
    try expectError(error.HeaderTruncated, pe_subsystem.locate("MZ this stands in for the zigame launcher"));
}

test "a header cut short anywhere before the subsystem field is refused, never read past" {
    const bytes = try consolePe();
    defer allocator.free(bytes);
    // Every length that ends before the field's second byte: each is a
    // refusal (and, under the safety checks of a Debug test, not a panic).
    for (0..subsystem_at + 2) |length| {
        const cut = try allocator.dupe(u8, bytes[0..length]);
        defer allocator.free(cut);
        const refused = pe_subsystem.makeGui(cut);
        if (length < 2) {
            try expectError(error.NotAWindowsProgram, refused);
        } else {
            try expectError(error.HeaderTruncated, refused);
        }
    }
    // One byte more and it is all there.
    const enough = try allocator.dupe(u8, bytes[0 .. subsystem_at + 2]);
    defer allocator.free(enough);
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.makeGui(enough));
}

test "the header's own numbers cannot point the patch outside the file" {
    // `e_lfanew` near the top of a u32: `offset + length` would wrap on a
    // 32-bit usize (the browser build's), `span.fits` never computes it.
    const far = try consolePe();
    defer allocator.free(far);
    for ([_]u32{ 0xFFFF_FFFF, 0xFFFF_FFF0, @intCast(far.len - 3), @intCast(far.len) }) |lfanew| {
        std.mem.writeInt(u32, far[0x3C..][0..4], lfanew, .little);
        try expectError(error.HeaderTruncated, pe_subsystem.locate(far));
    }
    // An optional header the file declares too small to hold the field.
    const small = try consolePe();
    defer allocator.free(small);
    std.mem.writeInt(u16, small[optional_size_at..][0..2], 68, .little);
    try expectError(error.HeaderTruncated, pe_subsystem.makeGui(small));
    try expectEqual(pe_subsystem.windows_console, subsystemOf(small));
}

test "a driver or an EFI image is refused rather than turned into a game" {
    for ([_]u16{ 0, 1, 9, 10, 16 }) |value| {
        const bytes = try consolePe();
        defer allocator.free(bytes);
        std.mem.writeInt(u16, bytes[subsystem_at..][0..2], value, .little);
        try expectError(error.UnsupportedSubsystem, pe_subsystem.makeGui(bytes));
        try expectEqual(value, subsystemOf(bytes));
    }
    // Every refusal has its sentence.
    for ([_]pe_subsystem.Error{ error.NotAWindowsProgram, error.HeaderTruncated, error.UnsupportedSubsystem }) |err| {
        try expect(pe_subsystem.describe(err).len > 40);
    }
}

test "the file is patched in place: two bytes written, its length kept" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const path = try sandbox.write("launcher.exe", try consolePe());
    defer allocator.free(path);
    const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.readFile(io, path));
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.makeFileGui(io, path));
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, path));
    try expectEqual(size, (try std.Io.Dir.cwd().statFile(io, path, .{})).size);
    // Again: nothing to do.
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.makeFileGui(io, path));
}

test "the engine itself is linked as a console program, which is why its copy needs the patch" {
    // The test binary is linked like `zigame.exe` (no subsystem chosen, so
    // Zig's linker picks the console): 3. The CLI must stay one — only the
    // copy `zigame build` ships becomes a GUI program.
    if (!is_windows) return error.SkipZigTest;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &path_buffer);
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.readFile(io, path_buffer[0..length]));
}

// ─── What `zigame build` ships ───────────────────────────────────────────────

test "a Windows bundle's launcher, single file and update artefact are GUI programs that still play" {
    // The real thing: this test binary is a console PE (above), copied the
    // way `zigame build` copies the running zigame — resources stamped, then
    // the subsystem — into the folder, the single file and `--update`'s
    // artefact. Every one reads 2; the source is untouched; the single file
    // still verifies its payload and unpacks.
    if (!is_windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    try sign_key.writeSecret(allocator, io, project_dir, sign_key.generate(io));
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_path = path_buffer[0..try std.process.executablePath(io, &path_buffer)];

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .single_file = true,
        .update_url = "https://example.test/mygame",
    }, null);
    defer result.deinit();

    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, folder_exe));
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, result.single_file.?.path));
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, result.update.?.artefact_path));
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.readFile(io, self_path));
    // The folder's launcher is still the size the report says.
    try expectEqual((try std.Io.Dir.cwd().statFile(io, folder_exe, .{})).size, result.executable_bytes);

    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var damage: single_file.Damage = undefined;
    var prepared = (try single_file.launchIn(allocator, io, result.single_file.?.path, games, &damage)).?;
    defer prepared.deinit();
    try expect(prepared.extracted);
    var found = (try launch.findIn(allocator, io, prepared.dir)).?;
    defer found.deinit(allocator);
    try expectEqualStrings("My Game", found.config().title);
}

test "a Windows bundle built on another machine from a console runtime is a GUI program too" {
    // The pinned runtime path: another host packages a Windows game from
    // a ReleaseFast `zigame.exe`, which is a console program. The patch is
    // bytes, so it happens on every host; the resource stamp (this machine's
    // Win32 API) is only ever for a bundle of this machine's own.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const runtime = try sandbox.write("zigame-windows.exe", try consolePe());
    defer allocator.free(runtime);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = runtime,
        .target = .windows_x86_64,
        .host = .linux_x86_64,
        .single_file = true,
    }, null);
    defer result.deinit();

    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    try expectEqualStrings("My Game.exe", result.executable_name);
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, folder_exe));
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, result.single_file.?.path));
    // The cached runtime itself is never written to.
    try expectEqual(pe_subsystem.windows_console, try pe_subsystem.readFile(io, runtime));
    // And the single file is still one: packed from the patched launcher,
    // its payload after the image, its digest intact.
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var damage: single_file.Damage = undefined;
    var prepared = (try single_file.launchIn(allocator, io, result.single_file.?.path, games, &damage)).?;
    defer prepared.deinit();
    try expect(prepared.extracted);
}

test "the subsystem is set before anything is signed" {
    // D27's order with the new step in it: signtool (the fake, which snapshots
    // the file it is handed) already sees subsystem 2 in the folder's
    // launcher and in the single file, and the signed files keep it.
    if (!is_windows) return error.SkipZigTest; // the fake signtool signs like the Windows one
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const config = try sandbox.signingConfig(signtool);
    defer allocator.free(config);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const runtime = try sandbox.write("zigame-windows.exe", try consolePe());
    defer allocator.free(runtime);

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

    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 2), calls.len);
    for (1..3) |index| {
        const snapshot = try fakes.snapshot(allocator, index);
        defer allocator.free(snapshot);
        try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, snapshot));
    }
    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, folder_exe));
    try expectEqual(pe_subsystem.windows_gui, try pe_subsystem.readFile(io, result.single_file.?.path));
}

test "a Windows launcher that cannot be made a GUI program refuses the build before anything is written" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);

    const Case = enum { stand_in, efi_application };
    for ([_]Case{ .stand_in, .efi_application }) |case| {
        const contents = switch (case) {
            .stand_in => try allocator.dupe(u8, "MZ this stands in for the zigame launcher"),
            .efi_application => blk: {
                const bytes = try consolePe();
                std.mem.writeInt(u16, bytes[subsystem_at..][0..2], 10, .little);
                break :blk bytes;
            },
        };
        const refusal: anyerror = switch (case) {
            .stand_in => error.HeaderTruncated,
            .efi_application => error.UnsupportedSubsystem,
        };
        const launcher = try sandbox.write("bad.exe", contents);
        defer allocator.free(launcher);
        try expectError(refusal, bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .out_dir = out_dir,
            .executable = launcher,
            .target = .windows_x86_64,
            .host = .linux_x86_64,
        }, null));
        // Refused before the output folder was even made.
        try expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, out_dir, .{}));
    }
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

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

    /// Write `contents` (taken over and freed) to `<sandbox>/<name>`; returns
    /// the path (caller frees).
    fn write(self: *const Sandbox, name: []const u8, contents: []u8) ![]u8 {
        defer allocator.free(contents);
        const full = try self.sub(name);
        errdefer allocator.free(full);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = contents });
        return full;
    }

    /// A sandbox3d project called "My Game" (caller frees).
    fn project(self: *const Sandbox) ![]u8 {
        const dir = try self.sub("project");
        errdefer allocator.free(dir);
        var created = try project_mod.Project.createWithOptions(allocator, dir, "sandbox3d", "My Game", .{ .git = false });
        created.deinit();
        return dir;
    }

    /// A `signing.json` in the sandbox (never the person's own) naming a
    /// store certificate and `signtool`. Returns its path (caller frees).
    fn signingConfig(self: *const Sandbox, signtool: []const u8) ![]u8 {
        const config_path = try self.sub("signing.json");
        errdefer allocator.free(config_path);
        const patch = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"thumbprint\":\"0123456789ABCDEF0123456789ABCDEF01234567\",\"timestamp_url\":\"http://timestamp.example\",\"signtool\":{f}}}}}", .{std.json.fmt(signtool, .{})});
        defer allocator.free(patch);
        try signing.saveAt(allocator, io, config_path, patch, null);
        return config_path;
    }
};
