//! The libraries our code is built on, in the same index as our own files
//! and after them: the packages build.zig.zon pins (dvui_ds, dvui, sdl3,
//! zlua …), the vendored ones under `vendor/`, and the pinned Zig's std.
//!
//! A package's folder comes from the `.hash` in build.zig.zon, followed from
//! the root: `zig-pkg/` also holds the versions of earlier pins, and a
//! search through it finds those as easily as the right one. Only packages
//! our code (or a library it uses) imports are here, and only the folder
//! their root file is in. A package never changes under its hash, so its
//! outline is made once and kept in the cache every worktree shares.
//!
//! What is C (wgpu, box2d, miniaudio, JoltC) is called through translate-c
//! by the names in its headers, so the headers are the library: c_extract.zig.
//!
//! Paths print as `dvui/src/dvui.zig` and `std/Io/Dir.zig`.
const std = @import("std");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const modules = @import("modules.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const none = extract.none;

pub const Library = struct {
    /// Its key in build.zig.zon, and the first part of its files' paths.
    name: []const u8,
    /// What our code calls it, most used first: `ds`, `dvui_ds`.
    names: []const []const u8,
    /// Where it is on disk: `zig-pkg/dvui-0.5.0-…`, `vendor/zmath`.
    where: []const u8,
    /// Its folder, closed by nobody: a query is one process. Null when its
    /// files are the checkout's own (`vendor/`).
    dir: ?Dir,
    /// The file `@import("name")` is.
    root_file: u32,
    /// Its files in `Index.all`.
    first: u32,
    end: u32,

    pub fn isCalled(library: Library, name: []const u8) bool {
        if (std.mem.eql(u8, library.name, name)) return true;
        for (library.names) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }
};

pub const Dependency = struct { key: []const u8, hash: ?[]const u8 = null, path: ?[]const u8 = null };

/// The `.dependencies` of a build.zig.zon: each key with its `.hash` or
/// `.path`.
pub fn parseZon(arena: Allocator, text: [:0]const u8) Allocator.Error![]const Dependency {
    var out: std.ArrayList(Dependency) = .empty;
    var tokenizer = std.zig.Tokenizer.init(text);
    var keys: [8][]const u8 = undefined;
    var depth: usize = 0;
    var key: []const u8 = "";
    var previous: std.zig.Token.Tag = .invalid;
    while (true) {
        const token = tokenizer.next();
        const slice = text[token.loc.start..token.loc.end];
        switch (token.tag) {
            .eof => break,
            .identifier => if (previous == .period) {
                key = if (slice[0] == '@') std.mem.trim(u8, slice[1..], "\"") else slice;
            },
            .l_brace => {
                if (depth < keys.len) keys[depth] = key;
                depth += 1;
            },
            .r_brace => depth -|= 1,
            // `.{ .dependencies = .{ .dvui = .{ .hash = "…"`: three deep.
            .string_literal => if (depth == 3 and previous == .equal and std.mem.eql(u8, keys[1], "dependencies")) {
                const value = slice[1 .. slice.len - 1];
                if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1].key, keys[2])) try out.append(arena, .{ .key = keys[2] });
                const last = &out.items[out.items.len - 1];
                if (std.mem.eql(u8, key, "hash")) last.hash = value;
                if (std.mem.eql(u8, key, "path")) last.path = value;
            },
            else => {},
        }
        previous = token.tag;
    }
    return out.items;
}

/// The headers in `vendor/` our code calls through translate-c. No
/// build.zig.zon names them, so they are named here: the library, its folder.
const vendored_headers = [_][2][]const u8{
    .{ "miniaudio", "vendor/miniaudio" },
    .{ "joltc", "vendor/zphysics/libs/JoltC" },
};

const Builder = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    index: *index_mod.Index,
    places: index_mod.Places,
    files: std.ArrayList(index_mod.File),
    libraries: std.ArrayList(Library) = .empty,

    fn isImported(b: *Builder, module: []const u8) bool {
        for (b.files.items) |file| {
            for (file.outline.imports) |import| {
                if (std.mem.eql(u8, import.path, module)) return true;
            }
        }
        return false;
    }

    /// The module names a dependency's key may go by: `zwgpu` is imported as
    /// `wgpu`.
    fn moduleNames(key: []const u8) [2][]const u8 {
        return .{ key, if (key.len > 1 and key[0] == 'z') key[1..] else key };
    }

    /// What our own code names `@import("module")`, most used first.
    fn aliases(b: *Builder, key: []const u8) ![]const []const u8 {
        const Count = struct { name: []const u8, n: usize };
        var counts: std.ArrayList(Count) = .empty;
        const wanted = moduleNames(key);
        for (b.index.files) |file| {
            for (file.outline.imports) |import| {
                if (import.context != .decl or import.owner == none) continue;
                if (!std.mem.eql(u8, import.path, wanted[0]) and !std.mem.eql(u8, import.path, wanted[1])) continue;
                const decl = file.outline.decls[import.owner];
                // `const x = @import("dvui").tagGet(…)` names something in it.
                if (decl.kind != .import or decl.alias_end - decl.alias_start != "@import(\"\")".len + import.path.len) continue;
                for (counts.items) |*c| {
                    if (std.mem.eql(u8, c.name, decl.name)) {
                        c.n += 1;
                        break;
                    }
                } else try counts.append(b.arena, .{ .name = decl.name, .n = 1 });
            }
        }
        std.mem.sort(Count, counts.items, {}, struct {
            fn less(_: void, x: Count, y: Count) bool {
                return x.n > y.n;
            }
        }.less);
        var out: std.ArrayList([]const u8) = .empty;
        // A name one file chose (`c`, `native`) is not what the code calls it.
        for (counts.items, 0..) |c, i| {
            if (i == 0 or c.n > 1) try out.append(b.arena, c.name);
        }
        for (wanted, 0..) |w, i| {
            if (i == 1 and !b.isImported(w)) continue;
            for (out.items) |o| {
                if (std.mem.eql(u8, o, w)) break;
            } else try out.append(b.arena, w);
        }
        return out.items;
    }

    /// The file a package's module is, from its own folder.
    fn rootPath(b: *Builder, dir: Dir, key: []const u8) !?[]const u8 {
        if (dir.readFileAlloc(b.io, "build.zig", b.arena, .limited(4 * 1024 * 1024))) |text| {
            for ([_][]const u8{ key, "root" }) |wanted| {
                for (try modules.parse(b.arena, text)) |m| {
                    if (std.mem.eql(u8, m.name, wanted) and std.mem.endsWith(u8, m.path, ".zig")) return m.path;
                }
            }
        } else |_| {}
        const own = try std.fmt.allocPrint(b.arena, "src/{s}.zig", .{key});
        for ([_][]const u8{ own, "src/root.zig", "src/lib.zig" }) |path| {
            if (dir.access(b.io, path, .{})) return path else |_| {}
        }
        return null;
    }

    /// Every `extension` file of `dir/sub`, from the shared cache or read and
    /// kept there. `root_path` is the file the module is; the first one when
    /// null (headers).
    fn add(b: *Builder, name: []const u8, where: []const u8, dir: Dir, sub: []const u8, extension: []const u8, root_path: ?[]const u8, version: []const u8) !void {
        const cache_name = try std.fmt.allocPrint(b.arena, "lib-{s}-{x:0>16}-{x:0>16}.bin", .{ name, std.hash.Wyhash.hash(0, version), index_mod.source_hash });
        const first: u32 = @intCast(b.files.items.len);
        const cache = b.places.shared orelse b.places.cache;
        var kept: std.StringHashMapUnmanaged(index_mod.File) = .empty;
        if (cache != null and index_mod.read(b.arena, b.io, cache.?, cache_name, &kept)) {
            var it = kept.valueIterator();
            while (it.next()) |file| try b.files.append(b.arena, file.*);
        } else {
            var folder = dir.openDir(b.io, sub, .{ .iterate = true }) catch return;
            defer folder.close(b.io);
            var entries: std.ArrayList(index_mod.Entry) = .empty;
            defer entries.deinit(b.gpa);
            try index_mod.walk(b.gpa, b.arena, b.io, folder, extension, &entries);
            for (entries.items) |entry| {
                const path = try index_mod.normalize(b.arena, name, try std.fs.path.join(b.arena, &.{ sub, entry.path }));
                try b.files.append(b.arena, try index_mod.readFile(b.arena, b.gpa, b.io, folder, entry.path, path, null, &b.index.stats));
            }
            if (cache) |c| index_mod.save(b.gpa, b.io, c, cache_name, b.files.items[first..]) catch {};
        }
        const added = b.files.items[first..];
        std.mem.sortUnstable(index_mod.File, added, {}, struct {
            fn less(_: void, x: index_mod.File, y: index_mod.File) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.less);
        const root_name = if (root_path) |path| try std.fmt.allocPrint(b.arena, "{s}/{s}", .{ name, path }) else null;
        const root_file = for (added, first..) |file, i| {
            if (root_name == null or std.mem.eql(u8, file.path, root_name.?)) break @as(u32, @intCast(i));
        } else {
            b.files.shrinkRetainingCapacity(first);
            return;
        };
        try b.libraries.append(b.arena, .{ .name = name, .names = try b.aliases(name), .where = where, .dir = dir, .root_file = root_file, .first = first, .end = @intCast(b.files.items.len) });
    }

    /// A package of C: its own headers, or those of the one package of its
    /// own that is fetched for this machine (`zwgpu` pins one a platform).
    fn addHeaders(b: *Builder, key: []const u8, where: []const u8, dir: Dir, version: []const u8) !void {
        if (hasHeaders(b.io, dir)) return b.add(key, where, dir, "include", ".h", null, version);
        for (try b.dependencies(dir)) |dependency| {
            const hash = dependency.hash orelse continue;
            const path = try std.fmt.allocPrint(b.arena, "zig-pkg/{s}", .{hash});
            const inner = b.places.root.openDir(b.io, path, .{ .iterate = true }) catch continue;
            if (hasHeaders(b.io, inner)) return b.add(key, path, inner, "include", ".h", null, hash);
        }
    }

    fn hasHeaders(io: Io, dir: Dir) bool {
        // A folder in it, as `#include <webgpu/webgpu.h>` needs; a package of
        // one shim header has none.
        var include = dir.openDir(io, "include", .{ .iterate = true }) catch return false;
        defer include.close(io);
        var it = include.iterate();
        while (it.next(io) catch null) |entry| if (entry.kind == .directory) return true;
        return false;
    }

    /// Vendored headers change with the checkout, so their bytes are their
    /// version.
    fn addVendoredHeaders(b: *Builder, key: []const u8, path: []const u8) !void {
        const dir = b.places.root.openDir(b.io, path, .{ .iterate = true }) catch return;
        var hash: std.hash.Wyhash = .init(0);
        var it = dir.iterate();
        var entries: std.ArrayList([]const u8) = .empty;
        while (it.next(b.io) catch null) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".h")) try entries.append(b.arena, try b.arena.dupe(u8, entry.name));
        }
        std.mem.sortUnstable([]const u8, entries.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (entries.items) |name| {
            const bytes = dir.readFileAlloc(b.io, name, b.gpa, .limited(64 * 1024 * 1024)) catch continue;
            defer b.gpa.free(bytes);
            hash.update(name);
            hash.update(bytes);
        }
        if (entries.items.len > 0) try b.add(key, path, dir, ".", ".h", null, try std.fmt.allocPrint(b.arena, "{x}", .{hash.final()}));
    }

    /// A package in the checkout: its files are already in the index.
    fn addVendored(b: *Builder, key: []const u8, path: []const u8) !void {
        var dir = b.places.root.openDir(b.io, path, .{}) catch return;
        defer dir.close(b.io);
        const root_path = try b.rootPath(dir, key) orelse return;
        const root_name = try index_mod.normalize(b.arena, path, root_path);
        const root_file = b.index.by_path.get(root_name) orelse return;
        const prefix = try std.fmt.allocPrint(b.arena, "{s}/", .{path});
        var first = root_file;
        while (first > 0 and std.mem.startsWith(u8, b.index.files[first - 1].path, prefix)) first -= 1;
        var end = root_file + 1;
        while (end < b.index.files.len and std.mem.startsWith(u8, b.index.files[end].path, prefix)) end += 1;
        try b.libraries.append(b.arena, .{ .name = key, .names = try b.aliases(key), .where = path, .dir = null, .root_file = root_file, .first = first, .end = end });
    }

    fn dependencies(b: *Builder, dir: Dir) ![]const Dependency {
        const text = dir.readFileAllocOptions(b.io, "build.zig.zon", b.arena, .limited(1024 * 1024), .of(u8), 0) catch return &.{};
        return parseZon(b.arena, text);
    }

    fn has(b: *Builder, name: []const u8) bool {
        for (b.libraries.items) |library| {
            if (std.mem.eql(u8, library.name, name)) return true;
        }
        return false;
    }

    /// The packages `list` pins that are fetched and imported, then theirs.
    fn follow(b: *Builder, list: []const Dependency, depth: u32) !void {
        for (list) |dependency| {
            if (b.has(dependency.key)) continue;
            const module = moduleNames(dependency.key);
            if (!b.isImported(module[0]) and !b.isImported(module[1])) continue;
            if (dependency.path) |path| {
                if (depth == 0) try b.addVendored(dependency.key, path);
                continue;
            }
            const hash = dependency.hash orelse continue;
            const where = try std.fmt.allocPrint(b.arena, "zig-pkg/{s}", .{hash});
            const dir = b.places.root.openDir(b.io, where, .{ .iterate = true }) catch continue;
            if (try b.rootPath(dir, dependency.key)) |root_path| {
                try b.add(dependency.key, where, dir, std.fs.path.dirnamePosix(root_path) orelse ".", ".zig", root_path, hash);
            } else try b.addHeaders(dependency.key, where, dir, hash);
            if (depth < 2) try b.follow(try b.dependencies(dir), depth + 1);
        }
    }
};

/// Put the libraries after the checkout's own files in `index.all`.
pub fn attach(gpa: Allocator, io: Io, index: *index_mod.Index, places: index_mod.Places) !void {
    const arena = index.arena_state.allocator();
    var b: Builder = .{ .gpa = gpa, .arena = arena, .io = io, .index = index, .places = places, .files = .empty };
    try b.files.appendSlice(arena, index.files);
    try b.follow(try b.dependencies(places.root), 0);
    for (vendored_headers) |headers| try b.addVendoredHeaders(headers[0], headers[1]);
    // Last: every name is in std too.
    if (places.std_dir) |dir| try b.add("std", places.std_path, dir, ".", ".zig", "std.zig", places.std_version);
    const own = index.files.len;
    index.all = b.files.items;
    index.files = index.all[0..own];
    index.libraries = b.libraries.items;
    for (index.all[own..], own..) |file, i| try index.by_path.put(arena, file.path, @intCast(i));
}

// ─── A name read as the code reads it ────────────────────────────────────────

/// A file (`decl` is `none`) or a declaration in one.
pub const Place = struct { file: u32, decl: u32 = none };

/// `@import(path)` written in `importer`: a relative path, a library, or a
/// module build.zig makes from one of our files.
pub fn importPlace(index: *const index_mod.Index, mods: []const modules.Module, importer: u32, import: u32) ?u32 {
    const file = index.all[importer];
    if (file.targets[import] != none) return file.targets[import];
    const path = file.outline.imports[import].path;
    for (index.libraries) |library| {
        if (std.mem.eql(u8, library.name, path)) return library.root_file;
    }
    for (index.libraries) |library| {
        if (library.isCalled(path)) return library.root_file;
    }
    for (mods) |m| {
        if (std.mem.eql(u8, m.name, path)) return index.find(m.path);
    }
    return null;
}
