//! A packaged game ships without the engine's debug information (`strip.zig`,
//! docs/PACKAGING.md -> "Debug information"): the rewrite on its own, on both
//! layouts real linkers write and on every shape it must leave alone, and
//! `zigame build`'s copies — the folder's launcher, the single file, the
//! update artefact and a bundle cross-built from a Linux runtime — with the
//! project setting that keeps it all. Core tier, no GPU: part of
//! `zig build test`.
const std = @import("std");
const builtin = @import("builtin");
const strip = @import("strip.zig");
const fixture = @import("strip_test_support.zig");
const bundle = @import("bundle.zig");
const single_file = @import("single_file.zig");
const launch = @import("launch.zig");
const sign_key = @import("manifest_sign.zig");
const project_mod = @import("../project/project.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;

fn readAll(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
}

test "the debug sections go and the loaded image stays byte for byte (LLD's layout)" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const original = try fixture.executable(allocator, .tail);
    defer allocator.free(original);
    const path = try sandbox.write("game", try allocator.dupe(u8, original));
    defer allocator.free(path);

    const outcome = try strip.stripFile(allocator, io, path);
    try expect(outcome == .stripped);
    try expectEqual(@as(u32, 3), outcome.stripped.sections);
    try expectEqual(@as(u64, original.len), outcome.stripped.before);

    const after = try readAll(path);
    defer allocator.free(after);
    try expectEqual(outcome.stripped.after, after.len);
    try expect(after.len + 0x300 + 0x200 < original.len);
    var parsed = try fixture.Parsed.init(allocator, after);
    defer parsed.deinit(allocator);
    try expect(!parsed.hasDebug());
    try expectEqual(@as(usize, 6), parsed.sections.len);

    // The headers and the one loaded segment did not move: every byte of
    // it is the original's, the ELF header's section fields aside.
    try expectEqualSlices(u8, original[0x40..0x200], after[0x40..0x200]);
    try expectEqualSlices(u8, original[0..0x28], after[0..0x28]);
    try expectEqual(@as(u64, 0), parsed.segments[0].offset);

    try checkKeptSections(&parsed, after);
}

test "a loaded segment behind a debug section moves to close the gap, its page offset kept (Zig's own linker's layout)" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const original = try fixture.executable(allocator, .interleaved);
    defer allocator.free(original);
    const path = try sandbox.write("game", try allocator.dupe(u8, original));
    defer allocator.free(path);

    const outcome = try strip.stripFile(allocator, io, path);
    try expect(outcome == .stripped);
    const after = try readAll(path);
    defer allocator.free(after);
    var parsed = try fixture.Parsed.init(allocator, after);
    defer parsed.deinit(allocator);
    try expect(!parsed.hasDebug());

    // `.text`'s segment came forward a whole page, so its offset and its
    // address still agree modulo the page, and the bytes are the same.
    const text_segment = parsed.segments[1];
    try expectEqual(@as(u32, fixture.PT_LOAD), text_segment.kind);
    try expectEqual(@as(u64, 0x1000), text_segment.offset);
    try expectEqual(text_segment.address % text_segment.alignment, text_segment.offset % text_segment.alignment);
    try expectEqual(fixture.textAddress(.interleaved), text_segment.address);
    try checkKeptSections(&parsed, after);
}

/// What both layouts keep: `.text` intact where its segment says, `.comment`,
/// the symbol table linked to its strings, and the symbols' sections followed.
fn checkKeptSections(parsed: *const fixture.Parsed, after: []const u8) !void {
    const text = parsed.sections[parsed.find(".text").?];
    for (text.bytes(after)) |byte| try expectEqual(fixture.text_fill, byte);
    try expectEqual(@as(u64, fixture.text_size), text.size);
    var text_in_segment = false;
    for (parsed.segments) |segment| {
        if (segment.kind == fixture.PT_LOAD and text.offset >= segment.offset and text.offset + text.size <= segment.offset + segment.file_size) {
            try expectEqual(fixture.textAddress(if (parsed.segments.len == 2) .tail else .interleaved), segment.address + (text.offset - segment.offset));
            text_in_segment = true;
        }
    }
    try expect(text_in_segment);

    const comment_index = parsed.find(".comment").?;
    try expectEqualStrings(fixture.comment, parsed.sections[comment_index].bytes(after));
    try expectEqual(@as(usize, 5), parsed.shstrndx);

    const symtab_index = parsed.find(".symtab").?;
    const symtab = parsed.sections[symtab_index];
    try expectEqual(@as(u32, @intCast(parsed.find(".strtab").?)), symtab.link);
    try expectEqual(@as(u32, 3), symtab.info);
    const symbols = symtab.bytes(after);
    // The section symbol of `.debug_info` points at nothing that exists now;
    // `note` follows `.comment` from index 3 to 2; `main` stays in `.text`.
    try expectEqual(@as(u16, fixture.SHN_ABS), fixture.get(u16, symbols, 1 * fixture.sym_size + 6));
    try expectEqual(@as(u16, @intCast(comment_index)), fixture.get(u16, symbols, 2 * fixture.sym_size + 6));
    try expectEqual(@as(u16, 1), fixture.get(u16, symbols, 3 * fixture.sym_size + 6));
    const strings = parsed.sections[parsed.find(".strtab").?].bytes(after);
    const main_name = fixture.get(u32, symbols, 3 * fixture.sym_size);
    try expect(std.mem.startsWith(u8, strings[main_name..], "main\x00"));
}

test "stripping twice changes nothing the second time" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const path = try sandbox.write("game", try fixture.executable(allocator, .tail));
    defer allocator.free(path);
    try expect(try strip.stripFile(allocator, io, path) == .stripped);
    const once = try readAll(path);
    defer allocator.free(once);
    const outcome = try strip.stripFile(allocator, io, path);
    try expect(outcome == .none);
    try expectEqual(strip.Format.elf, outcome.none);
    const twice = try readAll(path);
    defer allocator.free(twice);
    try expectEqualSlices(u8, once, twice);
}

test "a Windows executable, a Mach-O and a file that is no executable are never written to" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cases = [_]struct { bytes: []const u8, format: strip.Format }{
        .{ .bytes = "MZ\x90\x00 a Windows program keeps its debug information in its .pdb", .format = .pe },
        .{ .bytes = "\xcf\xfa\xed\xfe a Mach-O", .format = .mach_o },
        .{ .bytes = "#!/bin/sh\necho not a program\n", .format = .unknown },
        .{ .bytes = "", .format = .unknown },
    };
    for (cases) |case| {
        const path = try sandbox.write("other", try allocator.dupe(u8, case.bytes));
        defer allocator.free(path);
        const outcome = try strip.stripFile(allocator, io, path);
        try expect(outcome == .none);
        try expectEqual(case.format, outcome.none);
        const after = try readAll(path);
        defer allocator.free(after);
        try expectEqualSlices(u8, case.bytes, after);
    }
}

test "an ELF it does not understand is left exactly as it was, with the reason" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const Damage = enum { thirty_two_bit, big_endian, header_cut_short, section_headers_outside, odd_section_header_size, debug_inside_segment, names_outside, segment_outside, extended_indices, overlapping_sections };
    for (std.enums.values(Damage)) |damage| {
        const bytes = try fixture.executable(allocator, .tail);
        var length = bytes.len;
        const shoff: usize = @intCast(fixture.get(u64, bytes, 0x28));
        const header_of = struct {
            fn at(file: []const u8, index: usize) usize {
                return @as(usize, @intCast(fixture.get(u64, file, 0x28))) + index * fixture.shdr_size;
            }
        }.at;
        switch (damage) {
            .thirty_two_bit => bytes[4] = 1,
            .big_endian => bytes[5] = 2,
            .header_cut_short => length = 40,
            .section_headers_outside => fixture.put(u64, bytes, 0x28, bytes.len - 10),
            .odd_section_header_size => fixture.put(u16, bytes, 0x3A, 40),
            // `.debug_info` claims bytes the program maps.
            .debug_inside_segment => fixture.put(u64, bytes, header_of(bytes, fixture.index_debug_info) + 24, 0x100),
            .names_outside => fixture.put(u64, bytes, header_of(bytes, fixture.index_shstrtab) + 24, bytes.len + 4),
            .segment_outside => fixture.put(u64, bytes, fixture.ehdr_size + 32, bytes.len * 2),
            .extended_indices => fixture.put(u32, bytes, header_of(bytes, fixture.index_strtab) + 4, 18),
            // `.strtab` claims `.symtab`'s bytes too.
            .overlapping_sections => fixture.put(u64, bytes, header_of(bytes, fixture.index_strtab) + 24, fixture.get(u64, bytes, header_of(bytes, fixture.index_symtab) + 24)),
        }
        _ = shoff;
        const path = try sandbox.write("odd", try allocator.dupe(u8, bytes[0..length]));
        defer allocator.free(path);
        const outcome = try strip.stripFile(allocator, io, path);
        if (outcome != .unchanged) {
            std.debug.print("{t}: {any}\n", .{ damage, outcome });
            return error.TestUnexpectedResult;
        }
        try expect(outcome.unchanged.len > 0);
        const after = try readAll(path);
        defer allocator.free(after);
        try expectEqualSlices(u8, bytes[0..length], after);
        allocator.free(bytes);
    }
}

test "an ELF without debug sections, or without section headers, is left alone" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const bytes = try fixture.executable(allocator, .tail);
    defer allocator.free(bytes);
    // Rename the debug sections to something else.
    const shoff: usize = @intCast(fixture.get(u64, bytes, 0x28));
    const names_at: usize = @intCast(fixture.get(u64, bytes, shoff + fixture.index_shstrtab * fixture.shdr_size + 24));
    for ([_]usize{ fixture.index_debug_info, fixture.index_debug_line }) |index| {
        const name_at = names_at + fixture.get(u32, bytes, shoff + index * fixture.shdr_size);
        bytes[name_at + 1] = 'X';
    }
    const renamed = try sandbox.write("renamed", try allocator.dupe(u8, bytes));
    defer allocator.free(renamed);
    try expectEqual(strip.Outcome{ .none = .elf }, try strip.stripFile(allocator, io, renamed));

    fixture.put(u16, bytes, 0x3C, 0);
    const headless = try sandbox.write("headless", try allocator.dupe(u8, bytes));
    defer allocator.free(headless);
    try expectEqual(strip.Outcome{ .none = .elf }, try strip.stripFile(allocator, io, headless));
}

test "this test binary, stripped, is smaller, keeps its symbols and still parses (Linux)" {
    // The real thing: an executable Zig linked, as `zigame build` meets it
    // on Linux. Whichever linker made it, the debug sections go, the symbol
    // table stays and every loaded segment keeps its page offset.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_path = path_buffer[0..try std.process.executablePath(io, &path_buffer)];
    const copy = try sandbox.sub("self");
    defer allocator.free(copy);
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), self_path, std.Io.Dir.cwd(), copy, io, .{});

    const outcome = try strip.stripFile(allocator, io, copy);
    if (outcome != .stripped) {
        std.debug.print("{any}\n", .{outcome});
        return error.TestUnexpectedResult;
    }
    try expect(outcome.stripped.after < outcome.stripped.before);
    const after = try readAll(copy);
    defer allocator.free(after);
    var parsed = try fixture.Parsed.init(allocator, after);
    defer parsed.deinit(allocator);
    try expect(!parsed.hasDebug());
    try expect(parsed.find(".symtab") != null);
    try expect(parsed.find(".text") != null);
    for (parsed.segments) |segment| {
        if (segment.kind != fixture.PT_LOAD or segment.file_size == 0 or segment.alignment == 0) continue;
        try expectEqual(segment.address % segment.alignment, segment.offset % segment.alignment);
        try expect(segment.offset + segment.file_size <= after.len);
    }
}

// ─── zigame build ──────────────────────────────────────────────────────────

test "a Linux bundle's launcher, single file and update artefact ship without the debug sections" {
    // The pinned-runtime path on every host: a Linux game built from a
    // Linux runtime with DWARF inside. The cached runtime is never written.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const runtime_bytes = try fixture.executable(allocator, .tail);
    defer allocator.free(runtime_bytes);
    const runtime = try sandbox.write("zigame-linux", try allocator.dupe(u8, runtime_bytes));
    defer allocator.free(runtime);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = runtime,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
        .single_file = true,
    }, null);
    defer result.deinit();

    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    const shipped = try readAll(folder_exe);
    defer allocator.free(shipped);
    var parsed = try fixture.Parsed.init(allocator, shipped);
    defer parsed.deinit(allocator);
    try expect(!parsed.hasDebug());
    try expectEqual(@as(u64, shipped.len), result.executable_bytes);
    try expect(result.debug_info == .stripped);
    try expectEqual(@as(u64, runtime_bytes.len), result.debug_info.stripped.before);

    // The single file starts with that same stripped launcher, and is still
    // one: its payload verifies and unpacks.
    const single = try readAll(result.single_file.?.path);
    defer allocator.free(single);
    try expectEqualSlices(u8, shipped, single[0..shipped.len]);
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var damage: single_file.Damage = undefined;
    var prepared = (try single_file.launchIn(allocator, io, result.single_file.?.path, games, &damage)).?;
    defer prepared.deinit();
    try expect(prepared.extracted);

    // The runtime in the cache is untouched.
    const cached = try readAll(runtime);
    defer allocator.free(cached);
    try expectEqualSlices(u8, runtime_bytes, cached);
}

/// What a program installed for everybody carries: nobody may write it (0555,
/// or Windows' read-only attribute).
const read_only: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    @fromBackingInt(@bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true }))
else
    .fromMode(0o555);

fn setPermissions(path: []const u8, permissions: std.Io.File.Permissions) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = if (builtin.os.tag == .windows) .read_write else .read_only });
    defer file.close(io);
    try file.setPermissions(io, permissions);
}

test "a program installed read-only packages a game, and the game's launcher is a file of its own" {
    // A package manager's store, a system folder or a shared drive gives the
    // program out read-only. The bundle's copy took that along, so the next
    // step, which rewrites the copy, stopped the build with AccessDenied.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    try sandbox.tmp.dir.createDirPath(io, "install");
    const runtime = try sandbox.write("install/zigame-linux", try fixture.executable(allocator, .tail));
    defer allocator.free(runtime);
    try setPermissions(runtime, read_only);
    // …and nothing is written beside it, where files may not be made either.
    if (builtin.os.tag != .windows) try sandbox.tmp.dir.setFilePermissions(io, "install", read_only, .{});
    defer if (builtin.os.tag == .windows)
        setPermissions(runtime, .default_file) catch {}
    else
        sandbox.tmp.dir.setFilePermissions(io, "install", .default_dir, .{}) catch {};

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = runtime,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
        .single_file = true,
    }, null);
    defer result.deinit();
    try expect(result.debug_info == .stripped);

    const launcher = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(launcher);
    const file = try std.Io.Dir.cwd().openFile(io, launcher, .{ .mode = .read_write });
    defer file.close(io);
    if (builtin.os.tag != .windows) try expect((try file.stat(io)).permissions.toMode() & 0o100 != 0);
}

test "this machine's own bundle, its single file and its update artefact ship stripped (Linux)" {
    // The running executable is the launcher, as `zigame build` copies it.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    try sign_key.writeSecret(allocator, io, project_dir, sign_key.generate(io));

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .single_file = true,
        .update_url = "https://example.test/mygame",
    }, null);
    defer result.deinit();
    try expect(result.debug_info == .stripped);

    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    for ([_][]const u8{ folder_exe, result.single_file.?.path, result.update.?.artefact_path }) |path| {
        const bytes = try readAll(path);
        defer allocator.free(bytes);
        var parsed = try fixture.Parsed.init(allocator, bytes);
        defer parsed.deinit(allocator);
        try expect(!parsed.hasDebug());
    }
    try expectEqual((try std.Io.Dir.cwd().statFile(io, folder_exe, .{})).size, result.executable_bytes);
}

test "\"keep_debug_symbols\": true ships the launcher exactly as it was" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    try sandbox.setPublish(project_dir, "{\"keep_debug_symbols\":true}");
    const runtime_bytes = try fixture.executable(allocator, .tail);
    defer allocator.free(runtime_bytes);
    const runtime = try sandbox.write("zigame-linux", try allocator.dupe(u8, runtime_bytes));
    defer allocator.free(runtime);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = runtime,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
    }, null);
    defer result.deinit();
    try expect(result.debug_info == .kept);
    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    const shipped = try readAll(folder_exe);
    defer allocator.free(shipped);
    try expectEqualSlices(u8, runtime_bytes, shipped);
}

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

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.buffer[0..self.len], relative });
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

    /// Merge `patch` into the project's `publish` block, the way
    /// `zigame publish <dir> set` does.
    fn setPublish(self: *const Sandbox, project_dir: []const u8, patch: []const u8) !void {
        _ = self;
        var opened = try project_mod.Project.open(allocator, project_dir);
        defer opened.deinit();
        const publish_settings = @import("../project/publish_settings.zig");
        const wrapped = try publish_settings.manifestPatch(allocator, patch);
        defer allocator.free(wrapped);
        const candidate = try opened.manifestWithPatch(allocator, wrapped);
        defer allocator.free(candidate);
        try opened.replaceManifest(candidate);
    }
};
