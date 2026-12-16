//! The index: every `.zig` file under a checkout's root, outlined by
//! `extract.zig`, cached in `.zig-cache/graph/` and refreshed per file by
//! size and modification time, so a worktree's own edits are seen on the
//! next query. A file whose time changed but whose bytes did not (a fresh
//! checkout) keeps its outline: a new worktree's index starts from the main
//! tree's. The cache file's name carries a hash of this file and the
//! extractor, so a changed tool never reads an old index. The libraries the
//! code is built on follow the checkout's own files: libs.zig.
const std = @import("std");
const c_extract = @import("c_extract.zig");
const extract = @import("extract.zig");
const libs = @import("libs.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const none = extract.none;

pub const File = struct {
    /// From the root, with `/`.
    path: []const u8,
    size: u64,
    mtime: i64,
    /// Of its bytes, so a copy with another time is known as the same file.
    hash: u64 = 0,
    outline: extract.Outline,
    /// Per import: the file it names, or `none` for a module (`std`, `zigame`)
    /// or a file outside the index.
    targets: []u32 = &.{},
};

pub const Stats = struct {
    files: u32 = 0,
    parsed: u32 = 0,
    /// Read again but found unchanged (a new worktree, a touched file).
    same_bytes: u32 = 0,
    libs_ns: u64 = 0,
    walk_ns: u64 = 0,
    load_ns: u64 = 0,
    parse_ns: u64 = 0,
    save_ns: u64 = 0,
};

pub const source_hash = blk: {
    @setEvalBranchQuota(10_000_000);
    break :blk std.hash.Wyhash.hash(0, @embedFile("extract.zig") ++ @embedFile("c_extract.zig") ++ @embedFile("index.zig") ++ @import("builtin").zig_version_string);
};

/// `index-<hash>.bin`: a tool whose extractor or format changed reads none
/// of an older tool's files.
pub const cache_name = std.fmt.comptimePrint("index-{x:0>16}.bin", .{source_hash});

/// Directories never walked: hidden ones (`.git`, `.zig-cache`), the package
/// cache and build output.
pub fn skipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    if (std.mem.eql(u8, name, "zig-pkg") or std.mem.eql(u8, name, "node_modules")) return true;
    if (std.mem.startsWith(u8, name, "zig-out")) return true;
    return false;
}

pub const Index = struct {
    arena_state: std.heap.ArenaAllocator,
    /// This checkout's own files, its `vendor/` included.
    files: []File,
    /// `files`, then the libraries' when they were asked for: one numbering.
    all: []File,
    libraries: []libs.Library = &.{},
    by_path: std.StringHashMapUnmanaged(u32) = .empty,
    stats: Stats = .{},

    pub fn deinit(index: *Index) void {
        index.arena_state.deinit();
    }

    /// The library a file belongs to (a vendored one is in the checkout).
    pub fn libraryOf(index: *const Index, file: u32) ?*const libs.Library {
        for (index.libraries) |*library| {
            if (file >= library.first and file < library.end) return library;
        }
        return null;
    }

    pub fn find(index: *const Index, path: []const u8) ?u32 {
        return index.by_path.get(path);
    }

    /// Who imports `target`: (file, import) pairs.
    pub fn importers(index: *const Index, gpa: Allocator, target: u32) Allocator.Error![]const [2]u32 {
        var list: std.ArrayList([2]u32) = .empty;
        for (index.files, 0..) |file, i| {
            for (file.targets, 0..) |t, j| {
                if (t == target) try list.append(gpa, .{ @intCast(i), @intCast(j) });
            }
        }
        return list.toOwnedSlice(gpa);
    }
};

/// Where the code and the caches are.
pub const Places = struct {
    root: Dir,
    /// This checkout's index; null keeps nothing between runs.
    cache: ?Dir = null,
    /// What every worktree of the repo shares: the libraries' indexes, and the
    /// main tree's own, which seeds a new worktree's.
    shared: ?Dir = null,
    /// The pinned Zig's `lib/std`, and what names this copy of it.
    std_dir: ?Dir = null,
    std_version: []const u8 = "",
    /// As a compiler error names them, so `show` takes a pasted path.
    root_path: []const u8 = "",
    std_path: []const u8 = "",
};

/// Walk the root, reuse what the cache still describes, outline the rest;
/// then the libraries, when asked.
pub fn open(gpa: Allocator, io: Io, places: Places, want: struct { libraries: bool = false }) !Index {
    const root = places.root;
    var index: Index = .{ .arena_state = .init(gpa), .files = &.{}, .all = &.{} };
    errdefer index.deinit();
    const arena = index.arena_state.allocator();

    var timer = Timer.start(io);
    var old: std.StringHashMapUnmanaged(File) = .empty;
    var fresh = true;
    if (places.cache) |cache| {
        if (read(arena, io, cache, cache_name, &old)) fresh = false;
    }
    if (fresh) {
        if (places.shared) |shared| _ = read(arena, io, shared, cache_name, &old);
    }
    index.stats.load_ns = timer.lap(io);

    var paths: std.ArrayList(Entry) = .empty;
    defer paths.deinit(gpa);
    try walk(gpa, arena, io, root, ".zig", &paths);
    std.mem.sortUnstable(Entry, paths.items, {}, Entry.lessThan);
    index.stats.walk_ns = timer.lap(io);

    var files = try arena.alloc(File, paths.items.len);
    var changed = fresh or paths.items.len != old.count();
    for (paths.items, 0..) |entry, i| {
        const cached = old.get(entry.path);
        if (cached) |c| {
            // The main tree's times say nothing about this checkout's files.
            if (!fresh and c.size == entry.size and c.mtime == entry.mtime) {
                files[i] = c;
                continue;
            }
        }
        changed = true;
        files[i] = try readFile(arena, gpa, io, root, entry.path, entry.path, cached, &index.stats);
        files[i].size = entry.size;
        files[i].mtime = entry.mtime;
    }
    index.stats.parse_ns = timer.lap(io);
    index.files = files;
    index.all = files;
    index.stats.files = @intCast(files.len);

    if (changed) {
        if (places.cache) |cache| save(gpa, io, cache, cache_name, files) catch {};
        // The next new worktree starts from this one until the main tree has
        // an index of its own; times are never trusted across checkouts.
        if (places.shared) |shared| if (shared.access(io, cache_name, .{})) {} else |_| {
            save(gpa, io, shared, cache_name, files) catch {};
        };
    }
    index.stats.save_ns = timer.lap(io);

    for (files, 0..) |file, i| try index.by_path.put(arena, file.path, @intCast(i));
    if (want.libraries) try libs.attach(gpa, io, &index, places);
    for (index.all) |*file| {
        file.targets = try arena.alloc(u32, file.outline.imports.len);
        for (file.outline.imports, 0..) |import, j| {
            file.targets[j] = none;
            const target = try resolveImport(arena, file.path, import.path) orelse continue;
            file.targets[j] = index.find(target) orelse none;
        }
    }
    index.stats.libs_ns = timer.lap(io);
    return index;
}

/// `ops/ops.zig` importing `../cli/args.zig` names `cli/args.zig`. A module
/// name (no `.zig`/`.zon`) names no file.
pub fn resolveImport(arena: Allocator, importer: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.endsWith(u8, path, ".zig") and !std.mem.endsWith(u8, path, ".zon")) return null;
    const dir = std.fs.path.dirnamePosix(importer) orelse "";
    return try normalize(arena, dir, path);
}

/// Join `dir` and `rel` with `/`, folding `.` and `..`.
pub fn normalize(arena: Allocator, dir: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(arena);
    for ([_][]const u8{ dir, rel }) |piece| {
        var it = std.mem.tokenizeAny(u8, piece, "/\\");
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (parts.items.len > 0) _ = parts.pop();
                continue;
            }
            try parts.append(arena, part);
        }
    }
    return std.mem.join(arena, "/", parts.items);
}

/// One file's entry: `cached`'s outline when its bytes are the same, else a
/// parse. `path` names it in the index, `sub_path` under `dir`.
pub fn readFile(arena: Allocator, gpa: Allocator, io: Io, dir: Dir, sub_path: []const u8, path: []const u8, cached: ?File, stats: *Stats) !File {
    const source = dir.readFileAllocOptions(io, sub_path, gpa, .limited(64 * 1024 * 1024), .of(u8), 0) catch
        return .{ .path = path, .size = 0, .mtime = 0, .outline = .{ .decls = &.{}, .imports = &.{}, .parse_errors = 1 } };
    defer gpa.free(source);
    const hash = std.hash.Wyhash.hash(0, source);
    if (cached) |c| {
        if (c.hash == hash and c.size == source.len) {
            stats.same_bytes += 1;
            return .{ .path = path, .size = source.len, .mtime = 0, .hash = hash, .outline = c.outline };
        }
    }
    stats.parsed += 1;
    return .{ .path = path, .size = source.len, .mtime = 0, .hash = hash, .outline = if (std.mem.endsWith(u8, path, ".h")) try c_extract.outline(arena, gpa, source) else try extract.outline(arena, gpa, source) };
}

pub const Entry = struct {
    path: []const u8,
    size: u64,
    mtime: i64,

    pub fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub fn walk(gpa: Allocator, arena: Allocator, io: Io, root: Dir, extension: []const u8, out: *std.ArrayList(Entry)) !void {
    var walker = try root.walkSelectively(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (!skipDir(entry.basename)) try walker.enter(io, entry),
            .file => {
                if (!std.mem.endsWith(u8, entry.basename, extension)) continue;
                const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
                const path = try arena.dupe(u8, entry.path);
                std.mem.replaceScalar(u8, path, '\\', '/');
                try out.append(gpa, .{ .path = path, .size = stat.size, .mtime = @truncate(stat.mtime.nanoseconds) });
            },
            else => {},
        }
    }
}

// ─── The cache file ──────────────────────────────────────────────────────────

const magic = "ZGRAPH2\n";

/// What the cache file `name` holds, by path; false when there is none or it
/// cannot be read.
pub fn read(arena: Allocator, io: Io, cache: Dir, name: []const u8, out: *std.StringHashMapUnmanaged(File)) bool {
    const bytes = cache.readFileAlloc(io, name, arena, .unlimited) catch return false;
    decode(arena, bytes, out) catch {
        out.clearRetainingCapacity();
        return false;
    };
    return true;
}

pub fn save(gpa: Allocator, io: Io, cache: Dir, name: []const u8, files: []const File) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    var w: Writer = .{ .gpa = gpa, .bytes = &bytes };
    try w.raw(magic);
    try w.int(u32, @intCast(files.len));
    for (files) |file| {
        try w.str(file.path);
        try w.int(u64, file.size);
        try w.int(i64, file.mtime);
        try w.int(u64, file.hash);
        try w.int(u32, file.outline.parse_errors);
        try w.int(u32, @intCast(file.outline.decls.len));
        for (file.outline.decls) |decl| {
            try w.str(decl.name);
            try w.int(u32, decl.parent);
            try w.int(u8, @backingInt(decl.kind));
            try w.int(u8, @as(u8, @intFromBool(decl.is_pub)) | (@as(u8, @intFromBool(decl.has_members)) << 1) | (@as(u8, @intFromBool(decl.whole_file)) << 2));
            inline for (.{ "line", "end_line", "sig_start", "sig_end", "doc_start", "doc_end", "doc_line", "alias_start", "alias_end" }) |field| {
                try w.int(u32, @field(decl, field));
            }
        }
        try w.int(u32, @intCast(file.outline.imports.len));
        for (file.outline.imports) |import| {
            try w.str(import.path);
            try w.int(u32, import.line);
            try w.int(u8, @backingInt(import.context));
            try w.int(u32, import.owner);
            try w.int(u8, @as(u8, @intFromBool(import.strong)) | (@as(u8, @intFromBool(import.all_pub)) << 1) | (@as(u8, @intFromBool(import.used)) << 2));
        }
    }
    // A name of its own, so two queries saving at once never write one file;
    // the rename makes the last one whole.
    var name_buffer: [256]u8 = undefined;
    const stamp: u64 = @truncate(@as(u96, @bitCast(Io.Clock.awake.now(io).nanoseconds)));
    const tmp_name = try std.fmt.bufPrint(&name_buffer, "{s}.{x}.tmp", .{ name, stamp ^ @intFromPtr(bytes.items.ptr) });
    try cache.writeFile(io, .{ .sub_path = tmp_name, .data = bytes.items });
    Dir.rename(cache, tmp_name, cache, name, io) catch |err| {
        cache.deleteFile(io, tmp_name) catch {};
        return err;
    };
}

const Writer = struct {
    gpa: Allocator,
    bytes: *std.ArrayList(u8),

    fn raw(w: Writer, data: []const u8) !void {
        try w.bytes.appendSlice(w.gpa, data);
    }

    fn int(w: Writer, comptime T: type, value: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try w.bytes.appendSlice(w.gpa, &buffer);
    }

    fn str(w: Writer, text: []const u8) !void {
        try w.int(u32, @intCast(text.len));
        try w.raw(text);
    }
};

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn int(r: *Reader, comptime T: type) error{Corrupt}!T {
        if (r.bytes.len - r.at < @sizeOf(T)) return error.Corrupt;
        const value = std.mem.readInt(T, r.bytes[r.at..][0..@sizeOf(T)], .little);
        r.at += @sizeOf(T);
        return value;
    }

    fn str(r: *Reader) error{Corrupt}![]const u8 {
        const len = try r.int(u32);
        if (r.bytes.len - r.at < len) return error.Corrupt;
        const text = r.bytes[r.at..][0..len];
        r.at += len;
        return text;
    }

    fn enumValue(r: *Reader, comptime E: type) error{Corrupt}!E {
        return std.enums.fromInt(E, try r.int(u8)) orelse error.Corrupt;
    }
};

fn decode(arena: Allocator, bytes: []const u8, out: *std.StringHashMapUnmanaged(File)) !void {
    if (!std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
    var r: Reader = .{ .bytes = bytes, .at = magic.len };
    const count = try r.int(u32);
    try out.ensureTotalCapacity(arena, count);
    for (0..count) |_| {
        var file: File = .{ .path = try r.str(), .size = try r.int(u64), .mtime = try r.int(i64), .hash = try r.int(u64), .outline = undefined };
        const parse_errors = try r.int(u32);
        const decls = try arena.alloc(extract.Decl, try r.int(u32));
        for (decls) |*decl| {
            decl.* = .{ .name = try r.str(), .parent = try r.int(u32), .kind = try r.enumValue(extract.Kind), .line = 0, .end_line = 0, .sig_start = 0, .sig_end = 0 };
            const flags = try r.int(u8);
            decl.is_pub = flags & 1 != 0;
            decl.has_members = flags & 2 != 0;
            decl.whole_file = flags & 4 != 0;
            inline for (.{ "line", "end_line", "sig_start", "sig_end", "doc_start", "doc_end", "doc_line", "alias_start", "alias_end" }) |field| {
                @field(decl, field) = try r.int(u32);
            }
        }
        const imports = try arena.alloc(extract.Import, try r.int(u32));
        for (imports) |*import| {
            import.* = .{ .path = try r.str(), .line = try r.int(u32), .context = try r.enumValue(extract.Context), .owner = try r.int(u32) };
            const flags = try r.int(u8);
            import.strong = flags & 1 != 0;
            import.all_pub = flags & 2 != 0;
            import.used = flags & 4 != 0;
        }
        file.outline = .{ .decls = decls, .imports = imports, .parse_errors = parse_errors };
        out.putAssumeCapacity(file.path, file);
    }
}

pub const Timer = struct {
    last: Io.Timestamp,

    pub fn start(io: Io) Timer {
        return .{ .last = Io.Clock.awake.now(io) };
    }

    pub fn lap(timer: *Timer, io: Io) u64 {
        const now = Io.Clock.awake.now(io);
        const ns = now.nanoseconds - timer.last.nanoseconds;
        timer.last = now;
        return @intCast(@max(ns, 0));
    }
};
