//! **Every package against what `project.json` pins it to** — the check `zigame
//! check`, the `list_packages` op and every Session open run (docs/PROJECT_FORMAT.md
//! → "Packages").
//!
//! For each entry in `packages`, the folder `packages/<name>/` must exist, its
//! `package.json` must parse and carry the same name, and the files' content
//! hash must equal the recorded one. A folder under `packages/` that no entry
//! names is reported too (a package copied in by hand is not pinned to
//! anything). Reads only; the answers are words the doors print as they are.
const std = @import("std");
const content_hash = @import("content_hash.zig");
const package_json = @import("package_json.zig");
const entries = @import("entries.zig");
const install = @import("install.zig");
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where a package stands.
pub const State = enum {
    /// The files are exactly the ones recorded.
    ok,
    /// The files differ from the recorded hash (edited, added, deleted).
    modified,
    /// The entry names a folder that is not there.
    missing,
    /// The folder's `package.json` is missing, malformed or names another package.
    invalid,
    /// A folder under `packages/` no entry names.
    unrecorded,

    /// Whether `check` calls this an error (`unrecorded` is a warning).
    pub fn isError(self: State) bool {
        return switch (self) {
            .ok, .unrecorded => false,
            .modified, .missing, .invalid => true,
        };
    }
};

/// One package, as it stands on disk. Strings live in the `Report`'s arena.
pub const Package = struct {
    name: []const u8,
    state: State,
    /// What `project.json` records; null for an `unrecorded` folder.
    entry: ?entries.Entry,
    /// The hash of the files as they are ("" when the folder is missing or unreadable).
    actual_hash: []const u8,
    /// From its `package.json` ("" when it does not parse).
    version: []const u8,
    description: []const u8,
    /// Project-relative paths of its behaviours (`scripts/*.lua`) and prefabs
    /// (`prefabs/*.json`), sorted.
    scripts: []const []const u8,
    prefabs: []const []const u8,
    /// What is wrong, in words ("" when `state` is `ok`).
    problem: []const u8,
};

/// Every package, recorded ones first in `project.json`'s order, then the
/// unrecorded folders by name; plus the entries `project.json` could not use.
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    packages: []Package,
    skipped: []const entries.Skipped,

    /// Free the report and every string in it.
    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The package called `name`, or null.
    pub fn find(self: *const Report, name: []const u8) ?*const Package {
        for (self.packages) |*package| {
            if (std.mem.eql(u8, package.name, name)) return package;
        }
        return null;
    }

    /// Whether anything in it is an error for `check`.
    pub fn hasErrors(self: *const Report) bool {
        for (self.packages) |package| {
            if (package.state.isError()) return true;
        }
        return false;
    }
};

/// Inspect every package of the project at `root` (absolute) whose manifest's
/// `packages` value is `value`.
pub fn inspect(allocator: Allocator, io: std.Io, root: []const u8, value: ?std.json.Value) error{OutOfMemory}!Report {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    var list = try entries.read(scratch, value);
    var packages: std.ArrayList(Package) = .empty;
    for (list.entries) |entry| {
        try packages.append(scratch, try inspectOne(scratch, io, root, entry.name, entry));
    }
    // Folders nobody recorded.
    const packages_dir = try std.fs.path.join(scratch, &.{ root, install.folder });
    if (Dir.cwd().openDir(io, packages_dir, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |item| {
            if (item.kind != .directory) continue;
            if (list.find(item.name) != null) continue;
            try names.append(scratch, try scratch.dupe(u8, item.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.lessThan);
        for (names.items) |name| try packages.append(scratch, try inspectOne(scratch, io, root, name, null));
    } else |_| {}
    return .{ .arena = arena, .packages = try packages.toOwnedSlice(scratch), .skipped = list.skipped };
}

fn inspectOne(scratch: Allocator, io: std.Io, root: []const u8, name: []const u8, entry: ?entries.Entry) error{OutOfMemory}!Package {
    var package: Package = .{
        .name = name,
        .state = .ok,
        .entry = entry,
        .actual_hash = "",
        .version = "",
        .description = "",
        .scripts = &.{},
        .prefabs = &.{},
        .problem = "",
    };
    const folder = try std.fs.path.join(scratch, &.{ root, install.folder, name });
    Dir.cwd().access(io, folder, .{}) catch {
        package.state = .missing;
        package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/ is not there: `zigame packages update {f}` fetches it again", .{ name, shell_word.ofProject(name, "<package>") });
        return package;
    };
    // What it offers, whatever state it is in (the drawer lists them).
    package.scripts = try filesIn(scratch, io, folder, name, "scripts", ".lua");
    package.prefabs = try filesIn(scratch, io, folder, name, "prefabs", ".json");

    const manifest_path = try std.fs.path.join(scratch, &.{ folder, package_json.file_name });
    const bytes = Dir.cwd().readFileAlloc(io, manifest_path, scratch, .limited(package_json.max_bytes)) catch null;
    if (bytes) |text| {
        switch (try package_json.parse(scratch, text)) {
            .ok => |parsed| {
                package.version = parsed.info.version;
                package.description = parsed.info.description;
                if (!std.mem.eql(u8, parsed.info.name, name)) {
                    package.state = .invalid;
                    package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/package.json names the package \"{s}\"; a package's folder is its name", .{ name, parsed.info.name });
                }
            },
            .refused => |problem| {
                package.state = .invalid;
                var words: [package_json.max_words]u8 = undefined;
                package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/{s}", .{ name, package_json.whyNot(problem, scratch, text, &words) });
            },
        }
    } else {
        package.state = .invalid;
        package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/ has no readable package.json", .{name});
    }

    const hash = content_hash.ofDir(scratch, io, folder) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (package.state == .ok) {
            package.state = .invalid;
            package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/ could not be read whole ({s})", .{ name, @errorName(err) });
        }
        return package;
    };
    package.actual_hash = try scratch.dupe(u8, &hash);

    const recorded = entry orelse {
        if (package.state == .ok) {
            package.state = .unrecorded;
            package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/ is not in project.json's \"packages\", so nothing pins its files: add it with `zigame add`, or delete the folder", .{name});
        }
        return package;
    };
    if (package.state == .ok and !std.mem.eql(u8, recorded.hash, &hash)) {
        package.state = .modified;
        package.problem = try std.fmt.allocPrint(scratch, "packages/{s}/ does not match the hash project.json records ({s}, the files are {s}): its files were changed. A package's files are not edited — tune it through its Script fields, copy a script into scripts/ to make it yours, or put it back with `zigame packages update {f}`", .{ name, recorded.hash, &hash, shell_word.ofProject(name, "<package>") });
    }
    return package;
}

/// `packages/<name>/<sub>/*<extension>`, project-relative, sorted.
fn filesIn(scratch: Allocator, io: std.Io, folder: []const u8, name: []const u8, sub: []const u8, extension: []const u8) error{OutOfMemory}![]const []const u8 {
    const path = try std.fs.path.join(scratch, &.{ folder, sub });
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |item| {
        if (item.kind != .file or !std.mem.endsWith(u8, item.name, extension)) continue;
        try out.append(scratch, try std.fmt.allocPrint(scratch, "{s}/{s}/{s}/{s}", .{ install.folder, name, sub, item.name }));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    return out.toOwnedSlice(scratch);
}

test {
    _ = @import("verify_tests.zig");
}
