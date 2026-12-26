//! **What is in a packed file of a project** (docs/PACKAGING.md → "What is copied,
//! and what is not"): an older build of a game, which no later one takes along, or
//! something of the game's own, as its levels in a `levels.zip`. The name says
//! nothing: every build holds a `zigame-launch.json`, and that is looked for.
//!
//! Only names are read, and only so many: of a `.zip` its list, of a `.tar` its
//! headers, of a `.tar.gz` the first part, of a `.deb` its list of sums, of a
//! program its last bytes. A file is a stranger's: what cannot be read, or has no
//! end, goes along as the game's own, and a build names it (`Inside.sealed`).
//!
//! **What was found is remembered** (`Seen`): to unpack an older build of 200 MB
//! takes half a second, and an agent has a project checked over and over. In the
//! editor a check has a limit too (`Patience`), for no frame is drawn meanwhile.
const std = @import("std");
const archive = @import("../package/archive.zig");
const asset_import = @import("../assets/import.zig");
const asset_path = @import("../assets/asset_path.zig");
const inno = @import("../package/inno.zig");
const launch = @import("../package/launch.zig");
const linux = @import("../package/linux.zig");
const mac_app = @import("../package/mac_app.zig");
const notices = @import("../package/notices.zig");
const private_files = @import("private_files.zig");
const single_file = @import("../package/single_file.zig");
const web_archive = @import("../package/web_archive.zig");

const Dir = std.Io.Dir;
const Reader = std.Io.Reader;
const flate = std.compress.flate;

/// Longest path that `Inside.private` gives.
pub const max_path = 256;

/// How far a look goes.
pub const Limits = struct {
    /// So many entries are read, of a `.zip` ten times as many: it has them in one place.
    entries: usize = 100_000,
    /// So much of a `.tar.gz` is unpacked to pass over it, and so much of the programs
    /// in it: the launcher comes before what a build is known by, and has up to 215 MB.
    unpacked: u64 = 32 << 20,
    programs: u64 = 512 << 20,
    /// Nothing more is read after this.
    until: ?struct { io: std.Io, at: std.Io.Timestamp } = null,
};

/// How long the looks into a project's archives may take together.
pub const Patience = struct {
    left: std.Io.Duration,

    /// Of a check in the editor: the window stands still for it. A test makes it short.
    pub var of_editor: Patience = .{ .left = .fromMilliseconds(500) };
};

pub const Inside = union(enum) {
    /// The game's own, or nothing that can be read.
    nothing,
    /// An older build of a game.
    build,
    /// Not a build, but this is in it, a name under which tools keep their keys.
    private: []const u8,
    /// Not known to be a build, and there is more in it than can be read: an
    /// installer, another kind of archive, one that is cut off or has no end.
    sealed,
    /// `Patience` was over before it was known.
    unlooked,
};

/// Look into the file `name` of `dir`. `buffer` holds the path of `private`.
/// Without a `patience` it takes as long as it takes.
pub fn look(io: std.Io, dir: Dir, name: []const u8, buffer: *[max_path]u8, patience: ?*Patience) Inside {
    if (isGames(name)) return .nothing;
    if (liesByItsRecipe(io, dir, name)) return .build;
    const file = dir.openFile(io, name, .{}) catch return .nothing;
    defer file.close(io);
    const source: Source = .{ .file = .{ .io = io, .file = file } };
    const sealed = endsAsOneOf(name, &sealed_endings);
    const kind = Kind.of(source) orelse return if (sealed) .sealed else .nothing;
    if (kind == .program) {
        if (hasGameBehind(io, file)) return .build;
        const found = lookIn(source, .{}, buffer);
        return if (found == .nothing and sealed) .sealed else found;
    }
    const given: std.Io.Duration = if (patience) |some| some.left else .max;
    const known = Seen.keyOf(io, file, name);
    if (known) |key| if (Seen.recall(key, given, buffer)) |found| return found;
    if (given.nanoseconds <= 0) return .unlooked;
    const began = std.Io.Timestamp.now(io, .awake);
    const found = lookIn(source, .{ .until = if (patience == null) null else .{ .io = io, .at = began.addDuration(given) } }, buffer);
    if (patience) |some| some.left.nanoseconds = @max(0, given.nanoseconds - began.durationTo(.now(io, .awake)).nanoseconds);
    if (known) |key| Seen.keep(key, given, found);
    return found;
}

/// `look` into what is packed, wherever its bytes are.
pub fn lookIn(source: Source, limits: Limits, buffer: *[max_path]u8) Inside {
    var names: Names = .{ .limits = limits, .buffer = buffer };
    names.read(source);
    if (names.build) return .build;
    if (names.late) return .unlooked;
    if (names.private_len > 0) return .{ .private = buffer[0..names.private_len] };
    return if (names.partly) .sealed else .nothing;
}

/// **What was found in the archives that were looked into**, for as long as zigame
/// runs. An archive is known by its name, its number on the disk, its size and its
/// time, so one that changes is looked into again.
const Seen = struct {
    key: u64 = 0,
    /// It had so long: with more it is looked into again when it was `unlooked`.
    given: i96 = 0,
    found: std.meta.Tag(Inside) = .nothing,
    path_len: u16 = 0,
    path: [max_path]u8 = @splat(0),

    /// A build may look from another thread. Held for a copy of one of them.
    var lock: std.atomic.Mutex = .unlocked;
    var all: [512]Seen = @splat(.{});
    /// So many places one of them may be at.
    const places = 4;

    fn acquire() void {
        while (!lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// Null: it is not to be remembered. What is written now may be written again
    /// within the same tick of the disk's clock, and nothing would show it.
    fn keyOf(io: std.Io, file: std.Io.File, name: []const u8) ?u64 {
        const stat = file.stat(io) catch return null;
        const age = stat.mtime.durationTo(.now(io, .real)).nanoseconds;
        if (@abs(age) < 2 * std.time.ns_per_s) return null;
        var hash: std.hash.Wyhash = .init(0);
        hash.update(name);
        std.hash.autoHash(&hash, .{ stat.inode, stat.size, stat.mtime.nanoseconds });
        return @max(1, hash.final());
    }

    fn placeOf(key: u64, step: usize) *Seen {
        return &all[@intCast((key +% step) % all.len)];
    }

    /// Null: it was not looked into yet, or had less time for it than `given`.
    fn recall(key: u64, given: std.Io.Duration, buffer: *[max_path]u8) ?Inside {
        acquire();
        defer lock.unlock();
        for (0..places) |step| {
            const one = placeOf(key, step);
            if (one.key != key) continue;
            switch (one.found) {
                .unlooked => return if (given.nanoseconds <= one.given) .unlooked else null,
                .private => {
                    @memcpy(buffer[0..one.path_len], one.path[0..one.path_len]);
                    return .{ .private = buffer[0..one.path_len] };
                },
                inline .nothing, .build, .sealed => |found| return found,
            }
        }
        return null;
    }

    fn keep(key: u64, given: std.Io.Duration, found: Inside) void {
        acquire();
        defer lock.unlock();
        const at = for (0..places) |step| {
            const one = placeOf(key, step);
            if (one.key == key or one.key == 0) break one;
        } else placeOf(key, 0);
        at.key = key;
        at.given = given.nanoseconds;
        at.found = found;
        const path = if (found == .private) found.private else "";
        at.path_len = @intCast(path.len);
        @memcpy(at.path[0..path.len], path);
    }
};

pub const Source = union(enum) {
    file: struct { io: std.Io, file: std.Io.File },
    bytes: []const u8,

    /// How much of `into` there was to read.
    fn readAt(self: Source, into: []u8, offset: u64) usize {
        switch (self) {
            .file => |on_disk| return on_disk.file.readPositionalAll(on_disk.io, into, offset) catch 0,
            .bytes => |bytes| {
                const from: usize = @intCast(@min(offset, bytes.len));
                const len = @min(into.len, bytes.len - from);
                @memcpy(into[0..len], bytes[from..][0..len]);
                return len;
            },
        }
    }

    fn size(self: Source) u64 {
        return switch (self) {
            .file => |on_disk| (on_disk.file.stat(on_disk.io) catch return 0).size,
            .bytes => |bytes| bytes.len,
        };
    }
};

/// What a game is made of is no packed file, and is not opened to find out.
fn isGames(name: []const u8) bool {
    if (asset_import.classify(name) != null or asset_path.kindOf(name) != .unknown) return true;
    for ([_][]const u8{ ".lua", ".txt", ".md", ".csv" }) |ending| if (std.ascii.endsWithIgnoreCase(name, ending)) return true;
    return false;
}

/// What is made of a build by its recipe, and lies in the recipe's folder: the
/// Mac's image and the AppImage beside their scripts, Windows' installer beside
/// the script with the game's name.
const Installer = struct { ending: []const u8, recipe: ?[]const u8 };
const installers = [_]Installer{
    .{ .ending = ".dmg", .recipe = mac_app.dmg_script_name },
    .{ .ending = ".appimage", .recipe = linux.appimage_script_name },
    .{ .ending = inno.setup_suffix ++ ".exe", .recipe = null },
};

/// Archives that are not looked into, by their names. One that is something else by
/// what is in it is looked into all the same.
const other_archives = [_][]const u8{ ".tar.xz", ".txz", ".tar.bz2", ".tbz", ".tbz2", ".tar.zst", ".tzst", ".7z", ".rar" };
const sealed_endings: [installers.len + other_archives.len][]const u8 = endings: {
    var endings: [installers.len][]const u8 = undefined;
    for (&endings, installers) |*ending, installer| ending.* = installer.ending;
    break :endings endings ++ other_archives;
};
/// What is packed inside an archive is not looked into either.
const packed_endings = sealed_endings ++ [_][]const u8{ ".zip", ".tar", ".tar.gz", ".tgz", ".deb" };

fn endsAsOneOf(name: []const u8, endings: []const []const u8) bool {
    for (endings) |ending| if (std.ascii.endsWithIgnoreCase(name, ending)) return true;
    return false;
}

fn liesByItsRecipe(io: std.Io, dir: Dir, name: []const u8) bool {
    for (installers) |installer| {
        if (!std.ascii.endsWithIgnoreCase(name, installer.ending)) continue;
        var buffer: [Dir.max_name_bytes + ".iss".len]u8 = undefined;
        const recipe = installer.recipe orelse std.fmt.bufPrint(&buffer, "{s}.iss", .{name[0 .. name.len - installer.ending.len]}) catch return false;
        dir.access(io, recipe, .{}) catch return false;
        return true;
    }
    return false;
}

fn isProgram(head: *const [4]u8) bool {
    return std.mem.eql(u8, head[0..2], "MZ") or std.mem.eql(u8, head, "\x7fELF") or std.mem.eql(u8, head, "\xcf\xfa\xed\xfe");
}

/// Whether the file `name` of `dir` is a program with a game behind it
/// (`single_file.zig`), whole or damaged.
pub fn isOneFileGame(io: std.Io, dir: Dir, name: []const u8) bool {
    const file = dir.openFile(io, name, .{}) catch return false;
    defer file.close(io);
    return hasGameBehind(io, file);
}

fn hasGameBehind(io: std.Io, file: std.Io.File) bool {
    var head: [4]u8 = undefined;
    if ((file.readPositionalAll(io, &head, 0) catch 0) != head.len or !isProgram(&head)) return false;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return switch (single_file.locate(&reader) catch return false) {
        .payload, .damaged => true,
        .none => false,
    };
}

/// What a file is by its first bytes.
const Kind = enum {
    zip,
    gzip,
    deb,
    tar,
    program,

    /// Null: nothing that is looked into.
    fn of(source: Source) ?Kind {
        var block: [archive.block_size]u8 = undefined;
        const head = block[0..source.readAt(&block, 0)];
        if (std.mem.startsWith(u8, head, "PK\x03\x04")) return .zip;
        if (std.mem.startsWith(u8, head, "\x1f\x8b")) return .gzip;
        // A library of C code begins with the first line alone.
        if (std.mem.startsWith(u8, head, "!<arch>\ndebian-binary")) return .deb;
        if (head.len >= 4 and isProgram(head[0..4])) return .program;
        var path: [archive.max_path_len]u8 = undefined;
        return if (head.len == block.len and Header.parse(&block, &path) != null) .tar else null;
    }
};

/// The names in a packed file, as far as they say what it is.
const Names = struct {
    limits: Limits,
    buffer: *[max_path]u8,
    private_len: usize = 0,
    build: bool = false,
    /// So many names were in it.
    count: usize = 0,
    /// There is more in it than was read, or another archive.
    partly: bool = false,
    /// A `.deb`'s list of sums was read: it names all that is in the package.
    listed: bool = false,
    /// `Limits.until` is over.
    late: bool = false,
    /// What a browser build is known by, zipped (`out_folder.web_marks`).
    page: bool = false,
    page_game: bool = false,

    /// True: that is enough.
    fn saw(self: *Names, path: []const u8) bool {
        self.count += 1;
        var parts = std.mem.tokenizeAny(u8, path, "/\\");
        var last: []const u8 = "";
        while (parts.next()) |part| {
            last = part;
            if (self.private_len > 0 or path.len > max_path) continue;
            // `_agents/` is an agent's only at the top of a project.
            if (private_files.isEnv(part) or private_files.isKey(part) or private_files.isAgents(part, 1)) self.keep(path);
        }
        if (std.mem.eql(u8, last, launch.file_name)) self.build = true;
        if (std.mem.eql(u8, last, "zigame.js")) self.page = true;
        if (std.mem.eql(u8, last, web_archive.file_name)) self.page_game = true;
        if (self.page and self.page_game) self.build = true;
        if (endsAsOneOf(last, &packed_endings)) self.partly = true;
        return self.build or self.isLate();
    }

    fn isLate(self: *Names) bool {
        const until = self.limits.until orelse return false;
        if (until.at.durationTo(.now(until.io, .awake)).nanoseconds >= 0) self.late = true;
        return self.late;
    }

    /// It is printed: nothing in it may speak to a terminal.
    fn keep(self: *Names, path: []const u8) void {
        const plain = std.unicode.utf8ValidateSlice(path);
        for (path, self.buffer[0..path.len]) |byte, *kept| kept.* = switch (byte) {
            0...0x1f, 0x7f => '?',
            '\\' => '/',
            else => if (byte < 0x80 or plain) byte else '?',
        };
        self.private_len = path.len;
    }

    fn read(self: *Names, source: Source) void {
        switch (Kind.of(source) orelse return) {
            .zip => if (!self.readZip(source)) {
                self.partly = true;
            },
            .gzip => self.readGzip(source, 0, false),
            .deb => self.readDeb(source),
            .tar => self.readTar(source),
            // One that unpacks itself: a `.zip` behind a program.
            .program => _ = self.readZip(source),
        }
    }

    /// `block` is no header of a `.tar`. An empty one is its end, and the `.gz` of any
    /// other file has no header at all.
    fn endsTar(self: *Names, block: []const u8) void {
        if (self.count > 0 and !std.mem.allEqual(u8, block, 0)) self.partly = true;
    }

    fn readTar(self: *Names, source: Source) void {
        var offset: u64 = 0;
        for (0..self.limits.entries) |_| {
            var block: [archive.block_size]u8 = undefined;
            if (source.readAt(&block, offset) != block.len) break;
            var path: [archive.max_path_len]u8 = undefined;
            const header = Header.parse(&block, &path) orelse return self.endsTar(&block);
            if (self.saw(header.path)) return;
            offset += block.len + header.held();
        }
        self.partly = true;
    }

    /// The `.tar.gz` at `offset`. `sums`: it is a `.deb`'s, where a list says what is
    /// in the package.
    fn readGzip(self: *Names, source: Source, offset: u64, sums: bool) void {
        var window: [flate.max_window_len]u8 = undefined;
        var buffer: [8192]u8 = undefined;
        var fixed: Reader = undefined;
        var from_file: std.Io.File.Reader = undefined;
        const packed_bytes: *Reader = switch (source) {
            .bytes => |bytes| from: {
                fixed = .fixed(bytes[@intCast(@min(offset, bytes.len))..]);
                break :from &fixed;
            },
            .file => |on_disk| from: {
                from_file = on_disk.file.reader(on_disk.io, &buffer);
                from_file.seekTo(offset) catch return;
                break :from &from_file.interface;
            },
        };
        var unpacked: flate.Decompress = .init(packed_bytes, .gzip, &window);
        self.readStream(&unpacked.reader, sums) catch {
            if (self.count > 0) self.partly = true;
        };
    }

    fn readStream(self: *Names, in: *Reader, sums: bool) !void {
        var left = self.limits.unpacked;
        var left_of_programs = self.limits.programs;
        for (0..self.limits.entries) |_| {
            var path: [archive.max_path_len]u8 = undefined;
            const block = try in.takeArray(archive.block_size);
            const header = Header.parse(block, &path) orelse return self.endsTar(block);
            if (self.saw(header.path)) return;
            const name = std.fs.path.basenamePosix(header.path);
            if (std.mem.eql(u8, name, notices.notices_name) and header.size >= notices_head.len) {
                // Before the project's files, which may be more than is looked at.
                self.build = std.mem.eql(u8, try in.peek(notices_head.len), notices_head);
                if (self.build) return;
            }
            const passed = if (header.size >= 4 and isProgram(try in.peekArray(4))) &left_of_programs else &left;
            const held = header.held();
            if (held + archive.block_size > passed.*) break;
            passed.* -= held + archive.block_size;
            if (sums and std.mem.eql(u8, name, "md5sums")) {
                try self.readSums(in, header.size);
                self.listed = true;
                return;
            }
            var rest = held;
            while (rest > 0) {
                const step = @min(rest, 1 << 20);
                try in.discardAll64(step);
                rest -= step;
                if (self.isLate()) return;
            }
        }
        self.partly = true;
    }

    /// `<sum>  <path>` in each line. By the byte: what is unpacked has room for no line
    /// of any length, and a stranger's may have no end.
    fn readSums(self: *Names, in: *Reader, size: u64) !void {
        var line: [archive.max_path_len + 64]u8 = undefined;
        var len: usize = 0;
        for (0..@intCast(size)) |_| {
            const byte = try in.takeByte();
            if (byte != '\n') {
                if (len < line.len) line[len] = byte;
                len +|= 1;
                continue;
            }
            defer len = 0;
            if (len > line.len) continue;
            const path = std.mem.cutScalar(u8, line[0..len], ' ') orelse continue;
            if (self.saw(std.mem.trimStart(u8, path[1], " *"))) return;
        }
    }

    fn readDeb(self: *Names, source: Source) void {
        defer if (!self.listed) {
            self.partly = true;
        };
        var offset: u64 = "!<arch>\n".len;
        for (0..4) |_| {
            var header: [60]u8 = undefined;
            if (source.readAt(&header, offset) != header.len or !std.mem.eql(u8, header[58..60], "`\n")) return;
            const size = std.fmt.parseInt(u32, std.mem.trimEnd(u8, header[48..58], " "), 10) catch return;
            offset += header.len;
            if (std.mem.startsWith(u8, &header, "control.tar.gz")) {
                self.readGzip(source, offset, true);
                break;
            }
            offset += @as(u64, size) + size % 2;
        }
    }

    /// The list at its end. False when there is none that can be read to its own end.
    fn readZip(self: *Names, source: Source) bool {
        // One of 65,535 files or 4 GB has a second record before the last one, and
        // between them where that is.
        const record_len = 22;
        const large_len = 56 + 20;
        var tail: [large_len + record_len + std.math.maxInt(u16)]u8 = undefined;
        const from = source.size() -| tail.len;
        const read_len = source.readAt(&tail, from);
        const at = std.mem.lastIndexOf(u8, tail[0..read_len], "PK\x05\x06") orelse return false;
        if (read_len - at < record_len) return false;
        var end = from + at;
        var list_len: u64 = std.mem.readInt(u32, tail[at + 12 ..][0..4], .little);
        if (at >= large_len and std.mem.startsWith(u8, tail[at - 20 ..], "PK\x06\x07") and std.mem.startsWith(u8, tail[at - large_len ..], "PK\x06\x06")) {
            end -= large_len;
            list_len = std.mem.readInt(u64, tail[at - large_len + 40 ..][0..8], .little);
        }
        var offset = std.math.sub(u64, end, list_len) catch return false;
        var part: Part = .{ .source = source };
        for (0..self.limits.entries * 10) |_| {
            if (offset >= end) return offset == end;
            const header = part.at(offset, 46) orelse return false;
            if (!std.mem.startsWith(u8, header, "PK\x01\x02")) return false;
            const name_len = std.mem.readInt(u16, header[28..30], .little);
            const behind = @as(u64, std.mem.readInt(u16, header[30..32], .little)) + std.mem.readInt(u16, header[32..34], .little);
            if (part.at(offset + 46, name_len)) |name| if (self.saw(name)) return true;
            offset += @as(u64, 46) + name_len + behind;
        }
        return false;
    }
};

/// How the notices begin that every game carries (`THIRD_PARTY_NOTICES.md`).
pub const notices_head = "# Third-party notices\n\nzigame is made by ";

/// A `.tar` header, of any program that writes them.
const Header = struct {
    path: []const u8,
    size: u64,

    /// Null: it is none, or the end.
    fn parse(block: *const [archive.block_size]u8, buffer: *[archive.max_path_len]u8) ?Header {
        var sum: u64 = 0;
        for (block, 0..) |byte, index| sum += if (index >= 148 and index < 156) ' ' else byte;
        if ((octal(block[148..156]) orelse return null) != sum) return null;
        const name = std.mem.sliceTo(block[0..100], 0);
        // Another kind has something else where the prefix is.
        const prefix = if (std.mem.eql(u8, block[257..263], "ustar\x00")) std.mem.sliceTo(block[345..500], 0) else "";
        const path = std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ prefix, if (prefix.len > 0) "/" else "", name }) catch unreachable;
        return .{ .path = path, .size = octal(block[124..136]) orelse return null };
    }

    /// What it takes in the archive, in whole blocks.
    fn held(self: Header) u64 {
        return std.mem.alignForward(u64, self.size, archive.block_size);
    }

    /// At most twelve digits, so 64 GB.
    fn octal(field: []const u8) ?u64 {
        const digits = std.mem.trim(u8, std.mem.sliceTo(field, 0), " ");
        return std.fmt.parseInt(u36, digits, 8) catch null;
    }
};

/// A part of a file, read as a whole for many small looks at it.
const Part = struct {
    source: Source,
    bytes: [8192]u8 = undefined,
    from: u64 = 0,
    len: usize = 0,

    /// Null: there is not so much, or it is longer than a part. Until the next call.
    fn at(self: *Part, offset: u64, len: usize) ?[]const u8 {
        if (len > self.bytes.len) return null;
        if (offset < self.from or offset + len > self.from + self.len) {
            self.len = self.source.readAt(&self.bytes, offset);
            self.from = offset;
            if (self.len < len) return null;
        }
        return self.bytes[@intCast(offset - self.from)..][0..len];
    }
};

test {
    _ = @import("packed_files_tests.zig");
}
