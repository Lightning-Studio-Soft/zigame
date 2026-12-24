//! **`.deb`** — `zigame build --deb`: the folder bundle as a
//! Debian package, written in pure Zig — no `dpkg-deb` on the machine that
//! builds it.
//!
//! ```
//! <out>/<package>_<version>_<arch>.deb        an `ar` archive of, in order:
//!   debian-binary     "2.0\n"
//!   control.tar.gz    ./control  ./md5sums
//!   data.tar.gz       ./opt/<package>/<Name>                   the launcher, 0755
//!                     ./opt/<package>/zigame-launch.json       without its `update` block
//!                     ./opt/<package>/game/**                  the project
//!                     ./usr/share/applications/<package>.desktop
//!                     ./usr/share/icons/hicolor/256x256/apps/<package>.png   when the game has an icon
//! ```
//!
//! What matters, each covered by `deb_tests.zig`, which reads the package back
//! with its own `ar` and gzip readers:
//!   * **every folder is an entry**, before anything in it: dpkg creates no
//!     directory it is not told about;
//!   * **the architecture is the launcher's own** (its ELF `e_machine`), not
//!     this machine's — a Windows machine packaging a fetched Linux runtime gets
//!     the runtime's; a launcher that is not a Linux program is refused;
//!   * **the version keeps semver's order**: a pre-release `-beta.1` becomes
//!     `~beta.1`, which dpkg sorts BELOW the release;
//!   * **no self-update under dpkg**: `/opt` belongs to the package manager, so
//!     the installed launch file drops its `update` block and a newer `.deb`
//!     is how the game updates;
//!   * **reproducible**: sorted entries, zeroed times and owners (root), so the
//!     same bundle makes the same bytes;
//!   * `Depends: libc6` only (the binary links nothing else it cannot load at
//!     run time); `Recommends: libvulkan1` for the GPU.
const std = @import("std");
const archive = @import("archive.zig");
const launch_mod = @import("launch.zig");
const name_mod = @import("name.zig");
const metadata = @import("metadata.zig");
const linux = @import("linux.zig");
const tree = @import("tree.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const flate = std.compress.flate;
const Md5 = std.crypto.hash.Md5;

/// Where a game installs: `/opt/<package>/`.
pub const install_dir = "opt";

/// Streaming buffer for files, the output and the deflate window.
const buffer_len = @max(64 * 1024, flate.max_window_len);

/// The `.desktop` file and icon folders every freedesktop menu reads.
const applications_dir = "./usr/share/applications/";
const icons_dir = "./usr/share/icons/hicolor/256x256/apps/";

pub const Options = struct {
    /// The game's display name; put through the packaging name rule.
    name: []const u8,
    /// Overrides the bundle's version (`zigame-launch.json`).
    version: ?[]const u8 = null,
    /// Overrides the Debian architecture read from the launcher.
    arch: ?[]const u8 = null,
    /// `Maintainer:`; null is the project's author, else the game's name.
    maintainer: ?[]const u8 = null,
    /// A Linux launcher to ship instead of the bundle's own — what a Windows
    /// machine packaging for Linux hands over (a fetched runtime).
    launcher: ?[]const u8 = null,
};

/// What `write` produced. Every string is owned by `allocator` except `arch`.
pub const Result = struct {
    allocator: Allocator,
    /// The package file.
    path: []u8,
    /// The Debian package name (lower case, `[a-z0-9-]`).
    package: []u8,
    /// The Debian version.
    version: []u8,
    arch: []const u8,
    /// Files the package installs (directories not counted).
    files: usize,
    /// `Installed-Size`: the files' bytes in KiB, rounded up.
    installed_kib: u64,
    /// Size of the `.deb` itself.
    bytes: u64,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.path);
        self.allocator.free(self.package);
        self.allocator.free(self.version);
        self.* = undefined;
    }
};

pub const Error = error{
    /// The name has no usable characters left (`--name` needed).
    EmptyName,
    /// `bundle_dir` is not a `zigame build` bundle.
    NotABundle,
    /// The launcher is not a Linux program (a Windows `.exe` built here): a
    /// `.deb` of it would install something that cannot run. Build on Linux,
    /// or hand over a Linux launcher.
    NotALinuxLauncher,
};

/// Write `<out_dir>/<package>_<version>_<arch>.deb` from the folder bundle at
/// `bundle_dir`.
pub fn write(allocator: Allocator, io: std.Io, bundle_dir: []const u8, out_dir: []const u8, options: Options) !Result {
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const app_name = name_mod.sanitize(&name_buffer, options.name);
    if (app_name.len == 0) return Error.EmptyName;
    var package_buffer: [name_mod.max_len]u8 = undefined;
    const package = try allocator.dupe(u8, packageName(&package_buffer, app_name));
    errdefer allocator.free(package);

    const launch_path = try std.fs.path.join(allocator, &.{ bundle_dir, launch_mod.file_name });
    defer allocator.free(launch_path);
    if (!tree.exists(io, launch_path)) return Error.NotABundle;
    var saved = try metadata.read(allocator, io, bundle_dir);
    defer saved.deinit();
    const version = try debianVersion(allocator, options.version orelse saved.value.version);
    errdefer allocator.free(version);

    const bundle_launcher = try findBundleLauncher(allocator, io, bundle_dir, app_name);
    defer if (bundle_launcher) |name| allocator.free(name);
    const launcher_path = if (options.launcher) |given|
        try allocator.dupe(u8, given)
    else
        try std.fs.path.join(allocator, &.{ bundle_dir, bundle_launcher orelse return Error.NotABundle });
    defer allocator.free(launcher_path);
    const arch = options.arch orelse (try elfArch(io, launcher_path)) orelse return Error.NotALinuxLauncher;

    // ─── What goes where ─────────────────────────────────────────────────
    var plan = Plan{ .allocator = allocator };
    defer plan.deinit();
    const root = try std.fmt.allocPrint(allocator, "./{s}/{s}/", .{ install_dir, package });
    defer allocator.free(root);

    try plan.addBundle(io, bundle_dir, root, bundle_launcher);
    const installed_launcher = try std.fmt.allocPrint(allocator, "{s}{s}", .{ root, app_name });
    defer allocator.free(installed_launcher);
    try plan.addFile(installed_launcher, launcher_path, true);

    // The installed launch file: the bundle's, less the updater (dpkg owns
    // /opt; a newer .deb is the update).
    const launch_bytes = try Dir.cwd().readFileAlloc(io, launch_path, allocator, .limited(launch_mod.max_bytes));
    defer allocator.free(launch_bytes);
    var parsed = try launch_mod.parse(allocator, launch_bytes);
    defer parsed.deinit();
    var installed_config = parsed.value;
    installed_config.update = null;
    const launch_json = try launch_mod.render(allocator, installed_config);
    const launch_entry = try std.fmt.allocPrint(allocator, "{s}{s}", .{ root, launch_mod.file_name });
    defer allocator.free(launch_entry);
    try plan.addOwnedBytes(launch_entry, launch_json);

    const icon_source = try std.fs.path.join(allocator, &.{ bundle_dir, "icon.png" });
    defer allocator.free(icon_source);
    const has_icon = tree.exists(io, icon_source);
    if (has_icon) {
        const icon_entry = try std.fmt.allocPrint(allocator, "{s}{s}.png", .{ icons_dir, package });
        defer allocator.free(icon_entry);
        try plan.addFile(icon_entry, icon_source, false);
    }
    const desktop = try renderDesktopEntry(allocator, app_name, package, has_icon);
    const desktop_entry = try std.fmt.allocPrint(allocator, "{s}{s}.desktop", .{ applications_dir, package });
    defer allocator.free(desktop_entry);
    try plan.addOwnedBytes(desktop_entry, desktop);

    try plan.finish(io);

    // ─── The three members ───────────────────────────────────────────────
    const file_name = try std.fmt.allocPrint(allocator, "{s}_{s}_{s}.deb", .{ package, version, arch });
    defer allocator.free(file_name);
    const path = try std.fs.path.join(allocator, &.{ out_dir, file_name });
    errdefer allocator.free(path);
    const scratch_name = try std.fmt.allocPrint(allocator, ".{s}.data.tar.gz.tmp", .{file_name});
    defer allocator.free(scratch_name);
    const scratch = try std.fs.path.join(allocator, &.{ out_dir, scratch_name });
    defer allocator.free(scratch);
    defer Dir.cwd().deleteFile(io, scratch) catch {};

    try writeData(allocator, io, &plan, scratch);
    const maintainer = options.maintainer orelse if (saved.value.author.len > 0) saved.value.author else app_name;
    const control = try renderControl(allocator, .{
        .package = package,
        .version = version,
        .arch = arch,
        .maintainer = maintainer,
        .installed_kib = plan.installedKib(),
        .name = app_name,
    });
    defer allocator.free(control);
    const sums = try plan.md5sums(allocator);
    defer allocator.free(sums);
    const control_tar = try controlArchive(allocator, control, sums);
    defer allocator.free(control_tar);
    try writeAr(allocator, io, path, control_tar, scratch);

    const stat = try Dir.cwd().statFile(io, path, .{});
    return .{
        .allocator = allocator,
        .path = path,
        .package = package,
        .version = version,
        .arch = arch,
        .files = plan.files.items.len,
        .installed_kib = plan.installedKib(),
        .bytes = stat.size,
    };
}

// ─── Names, versions, architectures ──────────────────────────────────────────

/// A Debian package name from the game's name: the Linux slug (lower case,
/// letters, digits and `-`), at least two characters. Borrows `buffer`.
pub fn packageName(buffer: *[name_mod.max_len]u8, app_name: []const u8) []const u8 {
    var slug_buffer: [name_mod.max_len]u8 = undefined;
    const slug = linux.slugify(&slug_buffer, app_name);
    const base = if (slug.len > 0) slug else "game";
    @memcpy(buffer[0..base.len], base);
    if (base.len >= 2) return buffer[0..base.len];
    const suffix = "-game";
    @memcpy(buffer[base.len..][0..suffix.len], suffix);
    return buffer[0 .. base.len + suffix.len];
}

/// A project version (`1.2.0-beta.1+build.5`, docs/PROJECT_FORMAT.md) as a
/// Debian upstream version that sorts the same way: the pre-release after `~`
/// (below the release in dpkg's order), the build after `+`, and no `-` left
/// (dpkg would read one as a revision). Empty is `0.0.0`. Caller frees.
pub fn debianVersion(allocator: Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return allocator.dupe(u8, launch_mod.default_version);
    const plus = std.mem.indexOfScalar(u8, text, '+') orelse text.len;
    const head = text[0..plus];
    const dash = std.mem.indexOfScalar(u8, head, '-') orelse head.len;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, head[0..dash]);
    if (dash < head.len) {
        try out.append(allocator, '~');
        for (head[dash + 1 ..]) |char| try out.append(allocator, if (char == '-') '~' else char);
    }
    if (plus < text.len) {
        try out.append(allocator, '+');
        for (text[plus + 1 ..]) |char| try out.append(allocator, if (char == '-') '.' else char);
    }
    return out.toOwnedSlice(allocator);
}

/// The Debian architecture of an ELF executable, from its `e_machine`; null
/// when the file is not an ELF program this knows.
pub fn elfArch(io: std.Io, path: []const u8) !?[]const u8 {
    const file = Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |other| return other,
    };
    defer file.close(io);
    var head: [20]u8 = undefined;
    if (try file.readPositionalAll(io, &head, 0) != head.len) return null;
    if (!std.mem.eql(u8, head[0..4], "\x7fELF") or head[5] != 1) return null; // little-endian only
    return switch (std.mem.readInt(u16, head[18..20], .little)) {
        62 => "amd64",
        183 => "arm64",
        3 => "i386",
        40 => "armhf",
        243 => "riscv64",
        else => null,
    };
}

/// The bundle's launcher: `<Name>`, else `<Name>.exe` (a bundle built on
/// Windows). Null when there is neither. Caller frees.
fn findBundleLauncher(allocator: Allocator, io: std.Io, bundle_dir: []const u8, app_name: []const u8) !?[]u8 {
    for ([_][]const u8{ "", ".exe" }) |extension| {
        const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ app_name, extension });
        const path = try std.fs.path.join(allocator, &.{ bundle_dir, name });
        defer allocator.free(path);
        if (tree.exists(io, path)) return name;
        allocator.free(name);
    }
    return null;
}

// ─── The plan: every file, and the folders above them ────────────────────────

const Source = union(enum) {
    /// A file on disk (owned path).
    file: []u8,
    /// Bytes made here (owned).
    bytes: []u8,
};

const PlannedFile = struct {
    /// `./opt/<package>/…`, `/`-separated (owned).
    path: []u8,
    source: Source,
    executable: bool,
    size: u64 = 0,
    md5: [Md5.digest_length]u8 = undefined,

    fn lessThan(_: void, left: PlannedFile, right: PlannedFile) bool {
        return std.mem.lessThan(u8, left.path, right.path);
    }
};

const Plan = struct {
    allocator: Allocator,
    files: std.ArrayList(PlannedFile) = .empty,
    /// Every folder above a file, `./` included, sorted (owned).
    directories: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Plan) void {
        for (self.files.items) |file| {
            self.allocator.free(file.path);
            switch (file.source) {
                .file => |path| self.allocator.free(path),
                .bytes => |bytes| self.allocator.free(bytes),
            }
        }
        self.files.deinit(self.allocator);
        for (self.directories.items) |directory| self.allocator.free(directory);
        self.directories.deinit(self.allocator);
    }

    fn addFile(self: *Plan, path: []const u8, source: []const u8, executable: bool) !void {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_source = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(owned_source);
        try archive.checkPath(owned_path);
        try self.files.append(self.allocator, .{ .path = owned_path, .source = .{ .file = owned_source }, .executable = executable });
    }

    /// Takes ownership of `bytes`.
    fn addOwnedBytes(self: *Plan, path: []const u8, bytes: []u8) !void {
        errdefer self.allocator.free(bytes);
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        try archive.checkPath(owned_path);
        try self.files.append(self.allocator, .{ .path = owned_path, .source = .{ .bytes = bytes }, .executable = false, .size = bytes.len });
    }

    /// Every file of the bundle under `root`, except its launcher and its
    /// launch file (both placed by the caller).
    fn addBundle(self: *Plan, io: std.Io, bundle_dir: []const u8, root: []const u8, launcher: ?[]const u8) !void {
        var source = try Dir.cwd().openDir(io, bundle_dir, .{ .iterate = true });
        defer source.close(io);
        var walker = try source.walk(self.allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const relative = try self.allocator.dupe(u8, entry.path);
            defer self.allocator.free(relative);
            for (relative) |*byte| {
                if (byte.* == '\\') byte.* = '/';
            }
            if (std.mem.eql(u8, relative, launch_mod.file_name)) continue;
            if (launcher) |name| {
                if (std.mem.eql(u8, relative, name)) continue;
            }
            const path = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ root, relative });
            defer self.allocator.free(path);
            const absolute = try std.fs.path.join(self.allocator, &.{ bundle_dir, entry.path });
            defer self.allocator.free(absolute);
            const stat = try entry.dir.statFile(io, entry.basename, .{});
            try self.addFile(path, absolute, isExecutable(stat.permissions));
        }
    }

    /// Measure and checksum every file, list the folders above them, sort.
    fn finish(self: *Plan, io: std.Io) !void {
        const buffer = try self.allocator.alloc(u8, buffer_len);
        defer self.allocator.free(buffer);
        for (self.files.items) |*file| {
            switch (file.source) {
                .bytes => |bytes| Md5.hash(bytes, &file.md5, .{}),
                .file => |source| {
                    const handle = try Dir.cwd().openFile(io, source, .{});
                    defer handle.close(io);
                    var reader = handle.reader(io, buffer);
                    var hasher = Md5.init(.{});
                    var size: u64 = 0;
                    while (true) {
                        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                            error.EndOfStream => break,
                            else => |other| return other,
                        };
                        hasher.update(chunk);
                        size += chunk.len;
                        reader.interface.toss(chunk.len);
                    }
                    hasher.final(&file.md5);
                    file.size = size;
                },
            }
        }
        std.mem.sort(PlannedFile, self.files.items, {}, PlannedFile.lessThan);

        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        try self.addDirectory(&seen, "./");
        for (self.files.items) |file| {
            var index: usize = 2; // past "./"
            while (std.mem.indexOfScalarPos(u8, file.path, index, '/')) |slash| : (index = slash + 1) {
                try self.addDirectory(&seen, file.path[0 .. slash + 1]);
            }
        }
        std.mem.sort([]u8, self.directories.items, {}, lessThanPath);
    }

    fn addDirectory(self: *Plan, seen: *std.StringHashMap(void), path: []const u8) !void {
        if (seen.contains(path)) return;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.directories.append(self.allocator, owned);
        try seen.put(owned, {});
    }

    fn installedKib(self: *const Plan) u64 {
        var total: u64 = 0;
        for (self.files.items) |file| total += file.size;
        return (total + 1023) / 1024;
    }

    /// `md5sums`: `<hex>  <path without ./>` per file, in path order.
    fn md5sums(self: *const Plan, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        for (self.files.items) |file| try out.writer.print("{x}  {s}\n", .{ file.md5, file.path[2..] });
        return out.toOwnedSlice();
    }
};

fn lessThanPath(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn isExecutable(permissions: std.Io.File.Permissions) bool {
    return if (comptime std.Io.File.Permissions.has_executable_bit)
        permissions.toMode() & 0o111 != 0
    else
        false;
}

// ─── Writing ─────────────────────────────────────────────────────────────────

/// `data.tar.gz` into `scratch`: folders and files merged in path order, so
/// every folder precedes what is in it.
fn writeData(allocator: Allocator, io: std.Io, plan: *const Plan, scratch: []const u8) !void {
    const out_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(out_buffer);
    const window = try allocator.alloc(u8, buffer_len);
    defer allocator.free(window);
    const entry_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(entry_buffer);

    var file = try Dir.cwd().createFile(io, scratch, .{});
    defer file.close(io);
    var file_writer = file.writer(io, out_buffer);
    const compressor = try allocator.create(flate.Compress);
    defer allocator.destroy(compressor);
    compressor.* = try flate.Compress.init(&file_writer.interface, window, .gzip, .default);
    var tar = archive.Writer{ .out = &compressor.writer };

    var next_file: usize = 0;
    var next_directory: usize = 0;
    while (next_file < plan.files.items.len or next_directory < plan.directories.items.len) {
        const take_directory = next_directory < plan.directories.items.len and
            (next_file == plan.files.items.len or std.mem.lessThan(u8, plan.directories.items[next_directory], plan.files.items[next_file].path));
        if (take_directory) {
            try tar.writeDirectory(plan.directories.items[next_directory]);
            next_directory += 1;
            continue;
        }
        const planned = plan.files.items[next_file];
        next_file += 1;
        switch (planned.source) {
            .bytes => |bytes| try tar.writeBytes(planned.path, bytes, planned.executable),
            .file => |source| {
                const handle = try Dir.cwd().openFile(io, source, .{});
                defer handle.close(io);
                var reader = handle.reader(io, entry_buffer);
                try tar.writeStream(planned.path, planned.size, &reader.interface, planned.executable);
            },
        }
    }
    try tar.finish();
    try compressor.finish();
    try file_writer.end();
}

/// `control.tar.gz`, in memory (it is two small files). Caller frees.
fn controlArchive(allocator: Allocator, control: []const u8, sums: []const u8) ![]u8 {
    // With capacity: `flate.Compress.init` asserts its output already has a
    // buffer (more than 8 bytes), and `.init` starts with none.
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, 16 * 1024);
    defer out.deinit();
    const window = try allocator.alloc(u8, buffer_len);
    defer allocator.free(window);
    const compressor = try allocator.create(flate.Compress);
    defer allocator.destroy(compressor);
    compressor.* = try flate.Compress.init(&out.writer, window, .gzip, .default);
    var tar = archive.Writer{ .out = &compressor.writer };
    try tar.writeDirectory("./");
    try tar.writeBytes("./control", control, false);
    try tar.writeBytes("./md5sums", sums, false);
    try tar.finish();
    try compressor.finish();
    return out.toOwnedSlice();
}

/// The `.deb`: `!<arch>\n`, then the three members, each padded to an even
/// size, each header with zero time and owner (reproducible).
fn writeAr(allocator: Allocator, io: std.Io, path: []const u8, control_tar: []const u8, data_scratch: []const u8) !void {
    const out_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(out_buffer);
    var file = try Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var file_writer = file.writer(io, out_buffer);
    const out = &file_writer.interface;
    try out.writeAll("!<arch>\n");
    try writeMember(out, "debian-binary", "2.0\n");
    try writeMember(out, "control.tar.gz", control_tar);

    const data_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(data_buffer);
    var data = try Dir.cwd().openFile(io, data_scratch, .{});
    defer data.close(io);
    var data_reader = data.reader(io, data_buffer);
    const size = try data_reader.getSize();
    try writeMemberHeader(out, "data.tar.gz", size);
    _ = try out.sendFileAll(&data_reader, .limited64(size));
    if (size % 2 == 1) try out.writeByte('\n');
    try file_writer.end();
}

fn writeMember(out: *std.Io.Writer, name: []const u8, bytes: []const u8) !void {
    try writeMemberHeader(out, name, bytes.len);
    try out.writeAll(bytes);
    if (bytes.len % 2 == 1) try out.writeByte('\n');
}

/// The 60-byte `ar` header dpkg writes: name, mtime 0, uid/gid 0, mode
/// 100644, the size in decimal, and the "`\n" terminator.
fn writeMemberHeader(out: *std.Io.Writer, name: []const u8, size: u64) !void {
    var header: [60]u8 = @splat(' ');
    @memcpy(header[0..name.len], name);
    _ = std.fmt.bufPrint(header[16..28], "0", .{}) catch unreachable;
    _ = std.fmt.bufPrint(header[28..34], "0", .{}) catch unreachable;
    _ = std.fmt.bufPrint(header[34..40], "0", .{}) catch unreachable;
    _ = std.fmt.bufPrint(header[40..48], "100644", .{}) catch unreachable;
    _ = std.fmt.bufPrint(header[48..58], "{d}", .{size}) catch return error.FileTooBig;
    header[58] = '`';
    header[59] = '\n';
    try out.writeAll(&header);
}

// ─── The two texts ───────────────────────────────────────────────────────────

const ControlFields = struct {
    package: []const u8,
    version: []const u8,
    arch: []const u8,
    maintainer: []const u8,
    installed_kib: u64,
    name: []const u8,
};

/// The `control` file. Caller frees.
pub fn renderControl(allocator: Allocator, fields: ControlFields) ![]u8 {
    // One line each: a newline in a field would start another field.
    const maintainer = try oneLine(allocator, fields.maintainer);
    defer allocator.free(maintainer);
    return std.fmt.allocPrint(allocator,
        \\Package: {[package]s}
        \\Version: {[version]s}
        \\Architecture: {[arch]s}
        \\Maintainer: {[maintainer]s}
        \\Installed-Size: {[kib]d}
        \\Depends: libc6
        \\Recommends: libvulkan1
        \\Section: games
        \\Priority: optional
        \\Description: {[name]s}
        \\ {[name]s}, made with zigame. It installs in /opt/{[package]s} and adds a menu
        \\ entry; remove it with the package manager.
        \\
    , .{
        .package = fields.package,
        .version = fields.version,
        .arch = fields.arch,
        .maintainer = maintainer,
        .kib = fields.installed_kib,
        .name = fields.name,
    });
}

fn oneLine(allocator: Allocator, text: []const u8) ![]u8 {
    const copy = try allocator.dupe(u8, std.mem.trim(u8, text, " \r\n\t"));
    for (copy) |*byte| {
        if (byte.* < 0x20) byte.* = ' ';
    }
    return copy;
}

/// The menu entry. Caller frees.
pub fn renderDesktopEntry(allocator: Allocator, app_name: []const u8, package: []const u8, has_icon: bool) ![]u8 {
    var icon_buffer: [name_mod.max_len + 8]u8 = undefined;
    const icon_line: []const u8 = if (has_icon) std.fmt.bufPrint(&icon_buffer, "Icon={s}\n", .{package}) catch unreachable else "";
    return std.fmt.allocPrint(allocator,
        \\[Desktop Entry]
        \\Type=Application
        \\Name={[name]s}
        \\Comment={[name]s}
        \\Exec="/{[dir]s}/{[package]s}/{[name]s}"
        \\{[icon]s}Categories=Game;
        \\Terminal=false
        \\
    , .{ .name = app_name, .dir = install_dir, .package = package, .icon = icon_line });
}
