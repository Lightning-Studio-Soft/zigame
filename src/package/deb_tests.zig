//! `zigame build --deb` (`deb.zig`): the package is read back apart — the `ar`
//! container, both gzipped tars, the control fields, the file tree, the modes,
//! the menu entry, the icon and the checksums — by parsers written here, not
//! by the writer's own code. Core tier: part of `zig build test`.
const std = @import("std");
const bundle = @import("bundle.zig");
const deb = @import("deb.zig");
const archive = @import("archive.zig");
const sign_key = @import("manifest_sign.zig");
const project_mod = @import("../project/project.zig");
const png = @import("../image/png.zig");
const support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "a .deb is an ar archive of debian-binary, control.tar.gz and data.tar.gz, in that order" {
    var sandbox = try Sandbox.init(.{});
    defer sandbox.deinit();
    var built = try sandbox.buildDeb(.{});
    defer built.deinit();

    try expect(std.mem.endsWith(u8, built.result.path, "my-game_1.2.0~beta.1_amd64.deb"));
    const members = try parseAr(built.bytes);
    defer allocator.free(members);
    try expectEqual(@as(usize, 3), members.len);
    try expectEqualStrings("debian-binary", members[0].name);
    try expectEqualStrings("2.0\n", members[0].data);
    try expectEqualStrings("control.tar.gz", members[1].name);
    try expectEqualStrings("data.tar.gz", members[2].name);
}

test "the control file names the package, a Debian version, the launcher's architecture and the size" {
    var sandbox = try Sandbox.init(.{});
    defer sandbox.deinit();
    var built = try sandbox.buildDeb(.{});
    defer built.deinit();
    const members = try parseAr(built.bytes);
    defer allocator.free(members);
    var control = try readTar(members[1].data);
    defer control.deinit();
    try expectEqualStrings("./", control.entries.items[0].path);
    const text = control.find("./control").?.content;

    try expectEqualStrings("my-game", field(text, "Package").?);
    // A semver pre-release sorts BELOW its release in dpkg only with `~`.
    try expectEqualStrings("1.2.0~beta.1", field(text, "Version").?);
    // Read from the launcher's own ELF header (x86-64), not from this machine.
    try expectEqualStrings("amd64", field(text, "Architecture").?);
    try expectEqualStrings("Moon Studio", field(text, "Maintainer").?);
    try expectEqualStrings("games", field(text, "Section").?);
    try expectEqualStrings("My Game", field(text, "Description").?);
    try expect(std.mem.endsWith(u8, text, "\n"));

    // Installed-Size is the data's file bytes, in KiB, rounded up.
    var data = try readTar(members[2].data);
    defer data.deinit();
    var total: u64 = 0;
    for (data.entries.items) |entry| total += entry.content.len;
    const kib = try std.fmt.parseInt(u64, field(text, "Installed-Size").?, 10);
    try expectEqual((total + 1023) / 1024, kib);
}

test "the data installs the game under /opt/<package> with its menu entry and icon" {
    var sandbox = try Sandbox.init(.{});
    defer sandbox.deinit();
    var built = try sandbox.buildDeb(.{});
    defer built.deinit();
    const members = try parseAr(built.bytes);
    defer allocator.free(members);
    var data = try readTar(members[2].data);
    defer data.deinit();

    // dpkg creates nothing it is not told to: every folder is an entry, and
    // it comes before anything inside it.
    for (data.entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, "./")) continue;
        const trimmed = std.mem.trimEnd(u8, entry.path, "/");
        const parent_end = std.mem.lastIndexOfScalar(u8, trimmed, '/').?;
        const parent = entry.path[0 .. parent_end + 1];
        const parent_index = data.indexOf(parent) orelse {
            std.debug.print("{s} has no folder entry {s}\n", .{ entry.path, parent });
            return error.MissingDirectory;
        };
        try expect(parent_index < index);
    }
    for ([_][]const u8{ "./opt/", "./opt/my-game/", "./opt/my-game/game/", "./usr/share/applications/", "./usr/share/icons/hicolor/256x256/apps/" }) |directory| {
        const entry = data.find(directory).?;
        try expect(entry.directory and entry.executable);
    }

    // The bundle, whole, under /opt/my-game; the launcher executable, the rest not.
    const launcher = data.find("./opt/my-game/My Game").?;
    try expect(launcher.executable and !launcher.directory);
    try expectEqualStrings(fake_elf, launcher.content);
    try expect(!data.find("./opt/my-game/game/project.json").?.executable);
    try expect(data.find("./opt/my-game/game/scenes/main.json") != null);

    // dpkg owns /opt, so the game never updates itself there: the launch file
    // keeps everything but its `update` block.
    const launch_json = data.find("./opt/my-game/zigame-launch.json").?.content;
    try expect(std.mem.indexOf(u8, launch_json, "\"update\"") == null);
    try expect(std.mem.indexOf(u8, launch_json, "\"version\": \"1.2.0-beta.1\"") != null);
    const bundled = try sandbox.readBundle("zigame-launch.json");
    defer allocator.free(bundled);
    try expect(std.mem.indexOf(u8, bundled, "\"update\"") != null);

    // The menu entry, and the icon it names.
    const desktop = data.find("./usr/share/applications/my-game.desktop").?.content;
    try expect(std.mem.startsWith(u8, desktop, "[Desktop Entry]\n"));
    try expect(std.mem.indexOf(u8, desktop, "\nType=Application\n") != null);
    try expect(std.mem.indexOf(u8, desktop, "\nName=My Game\n") != null);
    try expect(std.mem.indexOf(u8, desktop, "\nExec=\"/opt/my-game/My Game\"\n") != null);
    try expect(std.mem.indexOf(u8, desktop, "\nIcon=my-game\n") != null);
    try expect(std.mem.indexOf(u8, desktop, "\nCategories=Game;\n") != null);
    const icon = data.find("./usr/share/icons/hicolor/256x256/apps/my-game.png").?.content;
    const bundled_icon = try sandbox.readBundle("icon.png");
    defer allocator.free(bundled_icon);
    try expectEqualStrings(bundled_icon, icon);
}

test "md5sums lists every file the package installs, and each sum is right" {
    var sandbox = try Sandbox.init(.{});
    defer sandbox.deinit();
    var built = try sandbox.buildDeb(.{});
    defer built.deinit();
    const members = try parseAr(built.bytes);
    defer allocator.free(members);
    var control = try readTar(members[1].data);
    defer control.deinit();
    var data = try readTar(members[2].data);
    defer data.deinit();

    const sums = control.find("./md5sums").?.content;
    var listed: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, sums, '\n');
    while (lines.next()) |line| {
        // `<32 hex>  <path without ./>`, as `md5sum` writes it.
        try expectEqualStrings("  ", line[32..34]);
        const path = line[34..];
        const entry = data.findRelative(path) orelse {
            std.debug.print("md5sums names {s}, which is not in the data\n", .{path});
            return error.UnknownFile;
        };
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(entry.content, &digest, .{});
        var hex: [32]u8 = undefined;
        _ = try std.fmt.bufPrint(&hex, "{x}", .{digest});
        try expectEqualStrings(&hex, line[0..32]);
        listed += 1;
    }
    var files: usize = 0;
    for (data.entries.items) |entry| {
        if (!entry.directory) files += 1;
    }
    try expectEqual(files, listed);
    try expectEqual(files, built.result.files);
}

test "the same bundle makes the same .deb, byte for byte" {
    var sandbox = try Sandbox.init(.{});
    defer sandbox.deinit();
    var first = try sandbox.buildDeb(.{});
    defer first.deinit();
    var second = try sandbox.buildDeb(.{ .out = "again" });
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    // …and nothing is left beside it but the package.
    var out = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(first.result.path).?, .{ .iterate = true });
    defer out.close(io);
    var iterator = out.iterate();
    var names: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tmp")) return error.ScratchLeftBehind;
        names += 1;
    }
    try expect(names >= 1);
}

test "a bundle whose launcher is not a Linux program is refused" {
    var sandbox = try Sandbox.init(.{ .launcher = .windows });
    defer sandbox.deinit();
    try expectError(error.NotALinuxLauncher, sandbox.buildDeb(.{}));
    // Unless a Linux launcher is handed over to ship instead (what building on
    // Windows with a fetched Linux runtime does).
    const runtime = try sandbox.sub("zigame-linux");
    defer allocator.free(runtime);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = runtime, .data = fake_elf });
    var built = try sandbox.buildDeb(.{ .launcher = runtime });
    defer built.deinit();
    const members = try parseAr(built.bytes);
    defer allocator.free(members);
    var data = try readTar(members[2].data);
    defer data.deinit();
    // Installed without the `.exe`, as a Linux program is; the Windows one stays out.
    try expectEqualStrings(fake_elf, data.find("./opt/my-game/My Game").?.content);
    try expect(data.find("./opt/my-game/My Game.exe") == null);
}

test "Debian versions keep the order semver means" {
    const cases = [_][2][]const u8{
        .{ "1.2.0", "1.2.0" },
        .{ "", "0.0.0" },
        .{ "1.2.0-beta.1", "1.2.0~beta.1" },
        .{ "1.2.0-rc-2+build.7", "1.2.0~rc~2+build.7" },
        .{ "2.0.0+linux-x64", "2.0.0+linux.x64" },
    };
    for (cases) |case| {
        const text = try deb.debianVersion(allocator, case[0]);
        defer allocator.free(text);
        try expectEqualStrings(case[1], text);
    }
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("my-game", deb.packageName(&buffer, "My Game"));
    try expectEqualStrings("x-game", deb.packageName(&buffer, "X"));
    try expectEqualStrings("deep-chapter-2", deb.packageName(&buffer, "Deep_ Chapter 2"));
}

// ─── Helpers: independent readers ────────────────────────────────────────────

/// An ELF64 x86-64 header and a little more: what `deb.zig` reads the
/// architecture from. It does not run.
const fake_elf = "\x7fELF\x02\x01\x01\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x02\x00\x3e\x00" ++ "\x01\x00\x00\x00" ++ " stands in for a Linux zigame";

const Member = struct { name: []const u8, data: []const u8 };

/// The members of an `ar` archive (the common format `dpkg` reads).
fn parseAr(bytes: []const u8) ![]Member {
    if (!std.mem.startsWith(u8, bytes, "!<arch>\n")) return error.NotAnArArchive;
    var members: std.ArrayList(Member) = .empty;
    errdefer members.deinit(allocator);
    var position: usize = 8;
    while (position < bytes.len) {
        if (position + 60 > bytes.len) return error.TruncatedHeader;
        const header = bytes[position..][0..60];
        if (!std.mem.eql(u8, header[58..60], "`\n")) return error.BadHeaderEnd;
        const name = std.mem.trimEnd(u8, std.mem.trimEnd(u8, header[0..16], " "), "/");
        const size = try std.fmt.parseInt(usize, std.mem.trim(u8, header[48..58], " "), 10);
        position += 60;
        if (position + size > bytes.len) return error.TruncatedMember;
        try members.append(allocator, .{ .name = name, .data = bytes[position..][0..size] });
        position += size + size % 2;
    }
    return members.toOwnedSlice(allocator);
}

const TarEntry = struct {
    path: []u8,
    content: []u8,
    directory: bool,
    executable: bool,
};

const Tar = struct {
    entries: std.ArrayList(TarEntry) = .empty,

    fn indexOf(self: *const Tar, path: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.path, path)) return index;
        }
        return null;
    }

    fn find(self: *const Tar, path: []const u8) ?TarEntry {
        return if (self.indexOf(path)) |index| self.entries.items[index] else null;
    }

    /// The entry `./<relative>`.
    fn findRelative(self: *const Tar, relative: []const u8) ?TarEntry {
        for (self.entries.items) |entry| {
            if (std.mem.startsWith(u8, entry.path, "./") and std.mem.eql(u8, entry.path[2..], relative)) return entry;
        }
        return null;
    }

    fn deinit(self: *Tar) void {
        for (self.entries.items) |entry| {
            allocator.free(entry.path);
            allocator.free(entry.content);
        }
        self.entries.deinit(allocator);
    }
};

/// Every entry of a gzipped tar held in memory, through std's own inflate.
fn readTar(gzipped: []const u8) !Tar {
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var input: std.Io.Reader = .fixed(gzipped);
    var decompress: std.compress.flate.Decompress = .init(&input, .gzip, window);
    var entries = archive.Reader{ .in = &decompress.reader };
    var tar = Tar{};
    errdefer tar.deinit();
    while (try entries.next()) |entry| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        if (entry.kind == .file) try entries.streamEntry(&out.writer);
        const path = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(path);
        try tar.entries.append(allocator, .{
            .path = path,
            .content = try out.toOwnedSlice(),
            .directory = entry.kind == .directory,
            .executable = entry.executable,
        });
    }
    return tar;
}

/// The value of a `Field: value` line of a control file.
fn field(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > name.len + 1 and std.mem.startsWith(u8, line, name) and line[name.len] == ':') {
            return std.mem.trim(u8, line[name.len + 1 ..], " ");
        }
    }
    return null;
}

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,
    bundle_root: ?[]u8 = null,

    const Setup = struct {
        launcher: enum { linux, windows } = .linux,
    };

    const Deb = struct {
        result: deb.Result,
        bytes: []u8,

        fn deinit(self: *Deb) void {
            self.result.deinit();
            allocator.free(self.bytes);
        }
    };

    /// A project with a version, an author and an icon, built as a folder
    /// bundle (with `--update`, so its launch file has a block to drop) over
    /// a stand-in launcher.
    fn init(setup: Setup) !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer sandbox.tmp.cleanup();
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);

        const project_dir = try sandbox.sub("project");
        defer allocator.free(project_dir);
        var created = try project_mod.Project.createWithOptions(allocator, project_dir, "sandbox3d", "My Game", .{ .git = false });
        created.deinit();
        var project = try project_mod.Project.open(allocator, project_dir);
        defer project.deinit();
        try project.setManifestKey(allocator, "version", "\"1.2.0-beta.1\"");
        try project.setManifestKey(allocator, "author", "\"Moon Studio\"");
        try project.setManifestKey(allocator, "icon", "\"assets/icon.png\"");
        const pixels: [32 * 32 * 4]u8 = @splat(200);
        const icon = try png.encodeRgba(allocator, 32, 32, &pixels);
        defer allocator.free(icon);
        const icon_path = try std.fs.path.join(allocator, &.{ project_dir, "assets", "icon.png" });
        defer allocator.free(icon_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = icon_path, .data = icon });
        try sign_key.writeSecret(allocator, io, project_dir, sign_key.generate(io));

        const executable = try sandbox.sub(if (setup.launcher == .linux) "zigame" else "zigame.exe");
        defer allocator.free(executable);
        switch (setup.launcher) {
            .linux => try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = fake_elf }),
            .windows => try support.writeMinimalPe(allocator, io, executable),
        }
        const out_dir = try sandbox.sub("dist");
        defer allocator.free(out_dir);
        var result = try bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .out_dir = out_dir,
            .executable = executable,
            .customize_windows_executable = false,
            .update_url = "https://example.test/mygame",
        }, null);
        defer result.deinit();
        sandbox.bundle_root = try allocator.dupe(u8, result.root);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        if (self.bundle_root) |root| allocator.free(root);
        self.tmp.cleanup();
    }

    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.buffer[0..self.len], relative });
    }

    fn readBundle(self: *const Sandbox, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.bundle_root.?, name });
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 22));
    }

    fn buildDeb(self: *const Sandbox, options: struct { out: []const u8 = "debs", launcher: ?[]const u8 = null }) !Deb {
        const out_dir = try self.sub(options.out);
        defer allocator.free(out_dir);
        try std.Io.Dir.cwd().createDirPath(io, out_dir);
        var result = try deb.write(allocator, io, self.bundle_root.?, out_dir, .{ .name = "My Game", .launcher = options.launcher });
        errdefer result.deinit();
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, result.path, allocator, .limited(1 << 26));
        return .{ .result = result, .bytes = bytes };
    }
};
